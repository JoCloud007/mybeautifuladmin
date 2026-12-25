import Foundation
import Observation

/// Console texte d'un invité Proxmox, relayée par l'API.
///
/// Le protocole est celui de `TerminalConnection`, en plus court : `{"t":"o"}`
/// et `{"t":"e"}` pour la sortie et les erreurs du relais, `{"t":"i"}` pour la
/// frappe, `{"t":"r"}` pour le redimensionnement, `{"t":"ping"}` pour garder le
/// canal ouvert. Le relais MBA parle `termproxy` à la place de l'app : ni jeton
/// d'API, ni certificat Proxmox à accepter côté iPhone.
///
/// Aucune session n'est reprise ici : la console d'un invité est liée à un canal
/// `termproxy` unique, que le serveur ferme avec l'invité.
@MainActor
@Observable
final class PVETerminalConnection {
    enum Phase: Equatable {
        case idle
        case connecting
        case open
        case closed(reason: String?)
    }

    /// Le canal vit tant que le relais ne l'a pas fermé : un ping toutes les
    /// 25 s évite qu'un intermédiaire réseau ne coupe pour inactivité pendant
    /// qu'un `apt upgrade` travaille sans rien dire.
    private static let keepAlive: Duration = .seconds(25)

    private(set) var phase: Phase = .idle
    let emulator: TerminalEmulator

    private var socket: URLSessionWebSocketTask?
    private var session: URLSession?
    private var delegate: PVETerminalDelegate?
    private var receiveTask: Task<Void, Never>?
    private var flushTask: Task<Void, Never>?
    private var keepAliveTask: Task<Void, Never>?
    private var pendingOutput = ""

    init(columns: Int = 80, rows: Int = 24) {
        emulator = TerminalEmulator(columns: columns, rows: rows)
    }

    var isOpen: Bool { phase == .open }

    var statusLabel: String {
        switch phase {
        case .idle: "Inactive"
        case .connecting: "Connexion…"
        case .open: "Connectée"
        case .closed: "Fermée"
        }
    }

    // MARK: - Cycle de vie

    func connect(profile: ServerProfile, hostID: Int, kind: GuestKind, vmid: Int,
                 node: String?) {
        disconnect()
        phase = .connecting

        // `node` est facultatif côté serveur, mais le donner évite une recherche
        // dans l'inventaire — le nœud est déjà connu de la fiche.
        var query = ["cols": String(emulator.columns), "rows": String(emulator.rows)]
        if let node, !node.isEmpty { query["node"] = node }

        guard let url = profile.webSocketURL(
            path: "/proxmox/\(hostID)/console/\(kind.rawValue)/\(vmid)", query: query)
        else {
            phase = .closed(reason: "Adresse de serveur invalide")
            return
        }

        let configuration = URLSessionConfiguration.ephemeral
        configuration.timeoutIntervalForRequest = 0
        configuration.shouldUseExtendedBackgroundIdleMode = true

        let urlSession: URLSession
        if profile.allowsUntrustedCertificates {
            let delegate = PVETerminalDelegate(host: profile.url?.host()) { [weak self] in
                Task { @MainActor in self?.markOpen() }
            }
            self.delegate = delegate
            urlSession = URLSession(configuration: configuration, delegate: delegate,
                                    delegateQueue: nil)
        } else {
            // Sans exception TLS il n'y a pas de délégué, donc pas de rappel
            // d'ouverture : la première trame reçue vaut ouverture.
            urlSession = URLSession(configuration: configuration)
        }
        session = urlSession

        let task = urlSession.webSocketTask(with: url)
        socket = task
        task.resume()

        receiveTask = Task { [weak self] in
            await self?.receiveLoop(on: task)
        }
        startFlushing()
        startKeepAlive()
    }

    func disconnect() {
        receiveTask?.cancel()
        receiveTask = nil
        flushTask?.cancel()
        flushTask = nil
        keepAliveTask?.cancel()
        keepAliveTask = nil
        socket?.cancel(with: .goingAway, reason: nil)
        socket = nil
        session?.invalidateAndCancel()
        session = nil
        delegate = nil
        if phase != .idle { phase = .idle }
    }

    // MARK: - Émission

    func send(_ text: String) {
        guard !text.isEmpty else { return }
        send(payload: ["t": "i", "d": text])
    }

    /// Séquence d'échappement d'une touche spéciale (flèches, Ctrl, Tab…).
    func sendKey(_ key: TerminalKey) {
        let sequence = key.sequence
        guard !sequence.isEmpty else { return }
        send(sequence)
    }

    func resize(columns: Int, rows: Int) {
        guard columns != emulator.columns || rows != emulator.rows else { return }
        emulator.resize(columns: columns, rows: rows)
        send(payload: ["t": "r", "cols": columns, "rows": rows])
    }

    private func send(payload: [String: Any]) {
        guard let socket, phase == .open || phase == .connecting,
              let data = try? JSONSerialization.data(withJSONObject: payload),
              let text = String(data: data, encoding: .utf8)
        else { return }
        socket.send(.string(text)) { _ in }
    }

    // MARK: - Réception

    private func markOpen() {
        guard phase == .connecting else { return }
        phase = .open
    }

    private func receiveLoop(on task: URLSessionWebSocketTask) async {
        while !Task.isCancelled {
            do {
                let message = try await task.receive()
                markOpen()
                switch message {
                case .string(let text): handle(text)
                case .data(let data): handle(String(decoding: data, as: UTF8.self))
                @unknown default: break
                }
            } catch {
                guard !Task.isCancelled else { return }
                flushPending()
                phase = .closed(reason: closureReason(for: task, error: error))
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
            case 4404: return "Hyperviseur introuvable."
            case 4401: return "Session expirée — reconnecte-toi."
            // Le serveur a déjà écrit son propre message dans le terminal.
            case 4500: return nil
            default: return "Connexion interrompue."
            }
        }
    }

    private func handle(_ text: String) {
        guard let data = text.data(using: .utf8),
              let payload = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let kind = payload["t"] as? String
        else { return }

        switch kind {
        // `e` porte les fautes du relais, écrites avec leurs propres couleurs :
        // on les affiche telles quelles plutôt que de les paraphraser.
        case "o", "e":
            pendingOutput += (payload["d"] as? String) ?? ""
        case "pong":
            break
        default:
            break
        }
    }

    /// Regroupe la sortie avant de la donner à l'émulateur : un `dmesg` arrive
    /// en dizaines de trames par seconde, et chacune coûterait un rendu.
    private func startFlushing() {
        flushTask = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .milliseconds(33))
                guard let self, !Task.isCancelled else { return }
                flushPending()
            }
        }
    }

    private func flushPending() {
        guard !pendingOutput.isEmpty else { return }
        let chunk = pendingOutput
        pendingOutput = ""
        emulator.feed(chunk)
    }

    private func startKeepAlive() {
        keepAliveTask = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: Self.keepAlive)
                guard let self, !Task.isCancelled else { return }
                guard phase == .open else { continue }
                send(payload: ["t": "ping"])
            }
        }
    }
}

// MARK: - Session WebSocket

/// Ouvre le canal en acceptant le certificat auto-signé du serveur MBA, et lui
/// seul, puis signale l'ouverture pour que l'écran quitte « Connexion… ».
private final class PVETerminalDelegate: NSObject, URLSessionWebSocketDelegate, Sendable {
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
