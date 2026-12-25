import Foundation
import Observation

/// Balayage réseau en direct, sur `WS /discovery/ws`.
///
/// Le serveur diffuse sa progression et ses trouvailles au fil de l'eau : une
/// adresse qui répond s'affiche tout de suite, sans attendre la fin du /24. La
/// socket reste ouverte jusqu'au message `done`, et la couper interrompt le
/// balayage côté serveur (`Stop`).
@MainActor
@Observable
final class DiscoveryScanClient {
    enum Phase: Equatable {
        case idle
        case scanning
        case finished(count: Int)
        case failed(String)
    }

    private(set) var phase: Phase = .idle
    private(set) var done = 0
    private(set) var total = 0
    private(set) var found: [DiscoveryCandidate] = []

    private var socket: URLSessionWebSocketTask?
    private var scanSession: URLSession?
    private var delegate: DiscoveryTLSDelegate?
    private var receiveTask: Task<Void, Never>?

    var isScanning: Bool { phase == .scanning }

    // MARK: - Cycle de vie

    func start(profile: ServerProfile, targets: String, ports: [Int]? = nil) {
        cancel()
        found = []
        done = 0
        total = 0

        guard !targets.trimmingCharacters(in: .whitespaces).isEmpty else {
            phase = .failed("Indique au moins une cible (192.168.1.0/24, une adresse ou une plage).")
            return
        }
        guard let url = profile.webSocketURL(path: "/discovery/ws") else {
            phase = .failed("Adresse de serveur invalide")
            return
        }

        phase = .scanning

        let configuration = URLSessionConfiguration.ephemeral
        configuration.timeoutIntervalForRequest = 0
        configuration.waitsForConnectivity = false

        let urlSession: URLSession
        if profile.allowsUntrustedCertificates {
            let tlsDelegate = DiscoveryTLSDelegate(host: profile.url?.host())
            delegate = tlsDelegate
            urlSession = URLSession(configuration: configuration, delegate: tlsDelegate, delegateQueue: nil)
        } else {
            urlSession = URLSession(configuration: configuration)
        }
        scanSession = urlSession

        let task = urlSession.webSocketTask(with: url)
        socket = task
        task.resume()

        // Le serveur attend la demande en premier message, puis il travaille.
        let payload = DiscoveryScanPayload(targets: targets, ports: ports)
        if let data = try? JSONEncoder().encode(payload),
           let text = String(data: data, encoding: .utf8) {
            task.send(.string(text)) { _ in }
        }

        receiveTask = Task { [weak self] in
            await self?.receiveLoop(on: task)
        }
    }

    /// Arrête le balayage : la socket tombe, le serveur interrompt son scan.
    func stop() {
        cancel()
        if phase == .scanning { phase = .idle }
    }

    private func cancel() {
        receiveTask?.cancel()
        receiveTask = nil
        socket?.cancel(with: .goingAway, reason: nil)
        socket = nil
        scanSession?.invalidateAndCancel()
        scanSession = nil
        delegate = nil
    }

    // MARK: - Réception

    private func receiveLoop(on task: URLSessionWebSocketTask) async {
        while !Task.isCancelled {
            do {
                let message = try await task.receive()
                let text: String
                switch message {
                case .string(let value): text = value
                case .data(let value): text = String(decoding: value, as: UTF8.self)
                @unknown default: continue
                }
                handle(text)
            } catch {
                guard !Task.isCancelled else { return }
                if phase == .scanning {
                    phase = .failed("Connexion interrompue : \(error.localizedDescription)")
                }
                return
            }
        }
    }

    private func handle(_ text: String) {
        guard let data = text.data(using: .utf8),
              let message = try? APIClient.decoder.decode(DiscoveryScanMessage.self, from: data)
        else { return }

        switch message.type {
        case "progress":
            if let value = message.done { done = value }
            if let value = message.total { total = value }
        case "found":
            if let host = message.host, !host.address.isEmpty {
                found.append(host)
            }
        case "done":
            if let results = message.results { found = results }
            if let value = message.total { total = value }
            done = max(done, total)
            phase = .finished(count: message.count ?? found.count)
        case "error":
            phase = .failed(message.message ?? "Le serveur a refusé le balayage.")
        default:
            break
        }
    }
}

/// Accepte le certificat du serveur configuré pour la socket du balayage —
/// même exception bornée que le client HTTP et la socket du terminal.
private final class DiscoveryTLSDelegate: NSObject, URLSessionDelegate, Sendable {
    private let host: String?

    init(host: String?) {
        self.host = host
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
