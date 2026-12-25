import CoreGraphics
import Foundation
import Observation

/// Transport de l'écran graphique d'un invité Proxmox.
///
/// Deux temps : d'abord `GET …/guests/{kind}/{vmid}/vnc`, qui rend un ticket et
/// un `handle` ; ensuite le WebSocket binaire `/proxmox/{id}/vnc/{kind}/{vmid}`,
/// qui relaie le flux RFB brut. Le ticket est le mot de passe RFB *et* la clé du
/// canal : demander deux tickets donnerait deux sessions VNC différentes, dont
/// les mots de passe ne correspondraient pas.
///
/// Le protocole lui-même vit dans `RFBClient` ; ici il n'y a que le réseau.
@MainActor
@Observable
final class RFBConnection {
    enum Phase: Equatable {
        case idle
        case connecting
        case open
        case closed(reason: String?)
    }

    private(set) var phase: Phase = .idle
    private(set) var desktopName = ""
    /// Dernier texte reçu par le presse-papiers distant (`ServerCutText`).
    private(set) var clipboard: String?
    private(set) var framebuffer = RFBFramebuffer()
    /// L'image prête à dessiner : reconstruite une fois par mise à jour, pas à
    /// chaque rendu SwiftUI.
    private(set) var image: CGImage?

    private var client: RFBClient?
    private var socket: URLSessionWebSocketTask?
    private var session: URLSession?
    private var delegate: RFBTransportDelegate?
    private var connectTask: Task<Void, Never>?
    private var receiveTask: Task<Void, Never>?

    /// Au-delà, une seule mise à jour Raw couvrirait la mémoire de l'appareil.
    private static let maximumMessageSize = 24 * 1024 * 1024

    var isOpen: Bool { phase == .open }

    // MARK: - Cycle de vie

    func connect(api: APIClient, profile: ServerProfile, hostID: Int, kind: GuestKind,
                 vmid: Int) {
        disconnect()
        phase = .connecting

        connectTask = Task { [weak self] in
            do {
                // Le ticket ne vit qu'une minute : on le demande au dernier
                // moment, juste avant d'ouvrir le canal.
                let ticket: PVEVNCSession = try await api.get(
                    "/proxmox/\(hostID)/guests/\(kind.rawValue)/\(vmid)/vnc")
                guard let self, !Task.isCancelled else { return }
                self.open(ticket: ticket, profile: profile, hostID: hostID, kind: kind,
                          vmid: vmid)
            } catch {
                guard let self, !Task.isCancelled else { return }
                let message = (error as? APIError)?.message ?? APIError.transport(error).message
                self.phase = .closed(reason: message)
            }
        }
    }

    func disconnect() {
        connectTask?.cancel()
        connectTask = nil
        receiveTask?.cancel()
        receiveTask = nil
        socket?.cancel(with: .goingAway, reason: nil)
        socket = nil
        session?.invalidateAndCancel()
        session = nil
        delegate = nil
        client = nil
        if phase != .idle { phase = .idle }
    }

    private func open(ticket: PVEVNCSession, profile: ServerProfile, hostID: Int,
                      kind: GuestKind, vmid: Int) {
        var query = ["handle": ticket.handle]
        if !ticket.node.isEmpty { query["node"] = ticket.node }

        guard let url = profile.webSocketURL(
            path: "/proxmox/\(hostID)/vnc/\(kind.rawValue)/\(vmid)", query: query)
        else {
            phase = .closed(reason: "Adresse de serveur invalide")
            return
        }

        let client = RFBClient(password: ticket.password)
        self.client = client

        let configuration = URLSessionConfiguration.ephemeral
        configuration.timeoutIntervalForRequest = 0
        configuration.shouldUseExtendedBackgroundIdleMode = true

        // Un certificat non vérifié n'est accepté que si l'utilisateur l'a
        // explicitement coché pour ce serveur, comme pour le terminal et l'API.
        let urlSession: URLSession
        if profile.allowsUntrustedCertificates {
            let delegate = RFBTransportDelegate(host: profile.url?.host()) { [weak self] in
                Task { @MainActor in self?.markOpen() }
            }
            self.delegate = delegate
            urlSession = URLSession(configuration: configuration, delegate: delegate,
                                    delegateQueue: nil)
        } else {
            self.delegate = nil
            urlSession = URLSession(configuration: configuration)
        }
        session = urlSession

        // `URLSessionWebSocketTask` n'offre pas de réglage de sous-protocole :
        // l'en-tête posé à la main est la seule façon de négocier « binary »,
        // que le relais exige avant d'accepter le canal.
        var request = URLRequest(url: url)
        request.setValue("binary", forHTTPHeaderField: "Sec-WebSocket-Protocol")

        let task = urlSession.webSocketTask(with: request)
        task.maximumMessageSize = Self.maximumMessageSize
        socket = task
        task.resume()

        receiveTask = Task { [weak self] in
            await self?.receiveLoop(on: task)
        }
    }

    private func markOpen() {
        guard phase == .connecting else { return }
        phase = .open
    }

    // MARK: - Réception

    private func receiveLoop(on task: URLSessionWebSocketTask) async {
        while !Task.isCancelled {
            do {
                let message = try await task.receive()
                switch message {
                case .data(let data): ingest(data)
                case .string(let text): ingest(Data(text.utf8))
                @unknown default: break
                }
            } catch {
                guard !Task.isCancelled else { return }
                phase = .closed(reason: closureReason(for: task, error: error))
                return
            }
        }
    }

    private func ingest(_ data: Data) {
        guard let client else { return }
        for effect in client.ingest(data) {
            switch effect {
            case .send(let payload):
                socket?.send(.data(payload)) { _ in }
            case .ready:
                desktopName = client.desktopName
                framebuffer = client.framebuffer
                image = framebuffer.image()
                phase = .open
            case .updated:
                framebuffer = client.framebuffer
                image = framebuffer.image()
            case .cutText(let text):
                clipboard = text
            case .bell:
                break
            case .failed(let message):
                phase = .closed(reason: message)
                socket?.cancel(with: .normalClosure, reason: nil)
                return
            }
        }
    }

    private func closureReason(for task: URLSessionWebSocketTask, error: Error) -> String? {
        switch task.closeCode {
        case .normalClosure, .goingAway: return nil
        case .invalid:
            let nsError = error as NSError
            return nsError.domain == NSURLErrorDomain
                ? APIError.transport(error).message
                : nil
        default:
            switch task.closeCode.rawValue {
            case 4401: return "Ticket VNC expiré — rouvre la console."
            case 4404: return "Hyperviseur introuvable."
            case 4500: return "L'hyperviseur a refusé le canal VNC."
            default: return "Écran graphique interrompu."
            }
        }
    }

    // MARK: - Entrées

    func sendKey(keysym: UInt32, down: Bool) {
        guard let client, phase == .open else { return }
        socket?.send(.data(client.keyEvent(keysym: keysym, down: down))) { _ in }
    }

    /// Un caractère saisi au clavier : appui puis relâchement, comme une vraie
    /// touche — certains systèmes n'envoient jamais d'événement au relâchement.
    func sendCharacter(_ character: Character) {
        guard let keysym = RFBKeysym.keysym(for: character) else { return }
        tapKey(keysym)
    }

    func sendKey(_ key: TerminalKey) {
        guard let keysym = Self.keysym(for: key) else { return }
        tapKey(keysym)
    }

    /// Appui puis relâchement d'un symbole X11 : la barre de touches et le
    /// clavier matériel ne composent jamais d'appui maintenu.
    func tapKey(_ keysym: UInt32) {
        sendKey(keysym: keysym, down: true)
        sendKey(keysym: keysym, down: false)
    }

    /// Ctrl+lettre sur un clavier matériel : le symbole de la lettre, encadré
    /// par un appui sur Control_L, seule façon dont le protocole rend un
    /// modificateur.
    func sendControl(_ character: Character) {
        guard let scalar = character.uppercased().unicodeScalars.first,
              scalar.isASCII, scalar.value >= 0x40, scalar.value < 0x7F else { return }
        sendKey(keysym: RFBKeysym.controlLeft, down: true)
        sendKey(keysym: scalar.value, down: true)
        sendKey(keysym: scalar.value, down: false)
        sendKey(keysym: RFBKeysym.controlLeft, down: false)
    }

    /// `mask` : bit 0 bouton gauche, 1 milieu, 2 droit.
    func sendPointer(x: Int, y: Int, mask: Int) {
        guard let client, phase == .open else { return }
        socket?.send(.data(client.pointerEvent(x: x, y: y, mask: mask))) { _ in }
    }

    /// Envoie le presse-papiers de l'iPhone à l'invité.
    func sendCutText(_ text: String) {
        guard let client, phase == .open, !text.isEmpty else { return }
        socket?.send(.data(client.cutText(text))) { _ in }
    }

    /// Ctrl+Alt+Suppr : la seule combinaison qu'un écran tactile ne peut pas
    /// composer autrement.
    func sendCtrlAltDel() {
        let keys = [RFBKeysym.controlLeft, RFBKeysym.altLeft, RFBKeysym.delete]
        for keysym in keys { sendKey(keysym: keysym, down: true) }
        for keysym in keys.reversed() { sendKey(keysym: keysym, down: false) }
    }

    private static func keysym(for key: TerminalKey) -> UInt32? {
        switch key {
        case .up: return RFBKeysym.up
        case .down: return RFBKeysym.down
        case .left: return RFBKeysym.left
        case .right: return RFBKeysym.right
        case .tab: return RFBKeysym.tab
        case .escape: return RFBKeysym.escape
        case .enter: return RFBKeysym.enter
        case .backspace: return RFBKeysym.backspace
        case .home: return RFBKeysym.home
        case .end: return RFBKeysym.end
        case .pageUp: return RFBKeysym.pageUp
        case .pageDown: return RFBKeysym.pageDown
        // Un Ctrl+A ne se compose pas d'un seul symbole X11 : la barre de
        // touches de l'écran graphique n'expose donc que Ctrl+Alt+Suppr.
        case .control: return nil
        }
    }
}

// MARK: - Transport

/// Ouvre le canal binaire en acceptant le certificat auto-signé du serveur MBA,
/// et lui seul.
private final class RFBTransportDelegate: NSObject, URLSessionWebSocketDelegate, Sendable {
    private let host: String?
    private let onOpen: @Sendable () -> Void

    init(host: String?, onOpen: @escaping @Sendable () -> Void) {
        self.host = host
        self.onOpen = onOpen
    }

    func urlSession(_ session: URLSession, webSocketTask: URLSessionWebSocketTask,
                    didOpenWithProtocol protocol: String?) {
        onOpen()
    }

    func urlSession(_ session: URLSession,
                    didReceive challenge: URLAuthenticationChallenge) async
        -> (URLSession.AuthChallengeDisposition, URLCredential?) {
        guard challenge.protectionSpace.authenticationMethod == NSURLAuthenticationMethodServerTrust,
              let trust = challenge.protectionSpace.serverTrust,
              challenge.protectionSpace.host == host
        else {
            return (.performDefaultHandling, nil)
        }
        return (.useCredential, URLCredential(trust: trust))
    }
}
