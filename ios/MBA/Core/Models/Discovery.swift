import Foundation

/// Preuve de ce qu'est une machine, telle que le balayage l'a observée :
/// bannière SSH, titre HTTP/DSM, ou simple présence d'un port connu.
struct DiscoveryEvidence: Identifiable, Hashable, Sendable {
    var id: String
    var label: String
    var value: String
    var symbol: String
}

/// Une adresse repérée par la découverte réseau.
struct DiscoveryResult: Codable, Identifiable, Hashable, Sendable {
    let id: Int
    var address: String
    var hostname: String?
    var guessedKind: String
    var openPorts: [Int]
    var adopted: Bool
    var ignored: Bool
    var seenAt: Date?
    var source: String?
    /// Renseigné quand une machine du parc porte déjà cette adresse.
    var hostID: Int?
    /// Empreintes relevées au moment du balayage (SSH, HTTP, DSM…).
    var evidence: [String: JSONValue]
    /// Métadonnées propres à la source — pour Tailscale : OS, version, compte.
    var meta: [String: JSONValue]

    enum CodingKeys: String, CodingKey {
        case id, address, hostname, adopted, ignored, source, evidence, meta
        case guessedKind = "guessed_kind"
        case openPorts = "open_ports"
        case seenAt = "seen_at"
        case hostID = "host_id"
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decode(Int.self, forKey: .id)
        address = (try? c.decode(String.self, forKey: .address)) ?? "—"
        hostname = try c.decodeIfPresent(String.self, forKey: .hostname)
        guessedKind = (try? c.decode(String.self, forKey: .guessedKind)) ?? "generic"
        openPorts = (try? c.decode([Int].self, forKey: .openPorts)) ?? []
        adopted = (try? c.decode(Bool.self, forKey: .adopted)) ?? false
        ignored = (try? c.decode(Bool.self, forKey: .ignored)) ?? false
        seenAt = try c.decodeIfPresent(Date.self, forKey: .seenAt)
        source = try c.decodeIfPresent(String.self, forKey: .source)
        hostID = try c.decodeIfPresent(Int.self, forKey: .hostID)
        evidence = (try? c.decode([String: JSONValue].self, forKey: .evidence)) ?? [:]
        meta = (try? c.decode([String: JSONValue].self, forKey: .meta)) ?? [:]
    }

    var kind: HostKind { HostKind(rawValue: guessedKind) ?? .generic }
    /// Déjà dans le parc : la proposer à l'adoption n'aurait pas de sens.
    var isKnown: Bool { adopted || hostID != nil }
    var displayName: String { hostname?.isEmpty == false ? hostname! : address }
    var isTailscale: Bool { source == "tailscale" }

    var evidenceLines: [DiscoveryEvidence] { DiscoveryEvidence.lines(from: evidence) }

    func matches(_ query: String) -> Bool {
        guard !query.isEmpty else { return true }
        return address.lowercased().contains(query)
            || (hostname?.lowercased().contains(query) ?? false)
            || openPorts.contains { String($0).contains(query) }
    }
}

extension DiscoveryEvidence {
    /// Traduit le dictionnaire `evidence` du serveur en lignes lisibles.
    ///
    /// Les clés sont stables : `ssh` porte la bannière, les autres un
    /// dictionnaire `{status, server, title, product}`.
    static func lines(from evidence: [String: JSONValue]) -> [DiscoveryEvidence] {
        var result: [DiscoveryEvidence] = []

        if let banner = evidence["ssh"]?.stringValue, !banner.isEmpty {
            result.append(DiscoveryEvidence(id: "ssh", label: "Bannière SSH",
                                            value: banner, symbol: "terminal"))
        }

        let services: [(key: String, label: String, symbol: String)] = [
            ("proxmox", "Proxmox (8006)", "square.stack.3d.up"),
            ("dsm", "DSM", "externaldrive.connected.to.line.below"),
            ("ubiquiti", "UniFi (8443)", "wifi.router"),
            ("https", "HTTPS (443)", "lock"),
            ("http", "HTTP (80)", "globe"),
            ("ollama", "Ollama (11434)", "brain"),
        ]

        for service in services {
            guard let object = evidence[service.key]?.objectValue else { continue }
            var parts: [String] = []
            if let product = object.string("product"), !product.isEmpty { parts.append(product) }
            if let title = object.string("title"), !title.isEmpty { parts.append(title) }
            if let server = object.string("server"), !server.isEmpty { parts.append(server) }
            if let status = object.int("status") { parts.append("HTTP \(status)") }
            if let error = object.string("error"), !error.isEmpty { parts.append(error) }
            guard !parts.isEmpty else { continue }
            result.append(DiscoveryEvidence(id: service.key, label: service.label,
                                            value: parts.joined(separator: " · "),
                                            symbol: service.symbol))
        }

        return result
    }
}

/// Un candidat tel que le balayage WebSocket le diffuse, avant enregistrement.
struct DiscoveryCandidate: Decodable, Identifiable, Hashable, Sendable {
    var address: String = ""
    var hostname: String?
    var openPorts: [Int] = []
    var guessedKind: String = "generic"
    var evidence: [String: JSONValue] = [:]
    var known: Bool = false

    var id: String { address }
    var kind: HostKind { HostKind(rawValue: guessedKind) ?? .generic }
    var displayName: String { hostname?.isEmpty == false ? hostname! : address }
    var evidenceLines: [DiscoveryEvidence] { DiscoveryEvidence.lines(from: evidence) }

    enum CodingKeys: String, CodingKey {
        case address, hostname, evidence, known
        case openPorts = "open_ports"
        case guessedKind = "guessed_kind"
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        address = (try? c.decode(String.self, forKey: .address)) ?? ""
        hostname = try c.decodeIfPresent(String.self, forKey: .hostname)
        openPorts = (try? c.decode([Int].self, forKey: .openPorts)) ?? []
        guessedKind = (try? c.decode(String.self, forKey: .guessedKind)) ?? "generic"
        evidence = (try? c.decode([String: JSONValue].self, forKey: .evidence)) ?? [:]
        known = (try? c.decode(Bool.self, forKey: .known)) ?? false
    }
}

/// Message diffusé par `WS /discovery/ws` : progression, résultat au fil de
/// l'eau, puis bilan final (ou erreur).
struct DiscoveryScanMessage: Decodable, Sendable {
    var type: String = ""
    var host: DiscoveryCandidate?
    var results: [DiscoveryCandidate]?
    var done: Int?
    var total: Int?
    var count: Int?
    var message: String?

    enum CodingKeys: String, CodingKey {
        case type, host, results, done, total, count, message
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        type = (try? c.decode(String.self, forKey: .type)) ?? ""
        host = try? c.decodeIfPresent(DiscoveryCandidate.self, forKey: .host)
        results = try? c.decodeIfPresent([DiscoveryCandidate].self, forKey: .results)
        done = try? c.decodeIfPresent(Int.self, forKey: .done)
        total = try? c.decodeIfPresent(Int.self, forKey: .total)
        count = try? c.decodeIfPresent(Int.self, forKey: .count)
        message = try? c.decodeIfPresent(String.self, forKey: .message)
    }
}

/// Réponse de `GET /discovery/suggestions` : quoi scanner, et sur quels ports.
struct DiscoverySuggestions: Codable, Sendable {
    var subnets: [String]
    var ports: [Int]

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        subnets = (try? c.decode([String].self, forKey: .subnets)) ?? []
        ports = (try? c.decode([Int].self, forKey: .ports)) ?? []
    }
}

/// Réponse de `POST /discovery/scan`.
struct DiscoveryScanResult: Codable, Sendable {
    var count: Int

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        count = (try? c.decode(Int.self, forKey: .count)) ?? 0
    }
}

/// Corps de `POST /discovery/scan` et de la demande envoyée sur le WebSocket.
struct DiscoveryScanPayload: Encodable, Sendable {
    var targets: String
    var ports: [Int]?
    var concurrency: Int = 256
}

/// Corps de `POST /discovery/adopt`.
struct DiscoveryAdoptPayload: Encodable, Sendable {
    var address: String
    var name: String?
    var kind: String?
    var port: Int?
    /// Identifiant du coffre à rattacher à l'hôte créé.
    var credential_id: Int?
    var tags: [String] = []
    var category: String?

    enum CodingKeys: String, CodingKey {
        case address, name, kind, port, tags, category
        case credential_id
    }
}

// MARK: - Tailscale

/// Corps de `POST /discovery/tailscale` et `/discovery/tailscale/test`.
struct TailscalePayload: Encodable, Sendable {
    var source: String
    var credential_id: Int?
    var api_key: String?
    var tailnet: String
    var host_id: Int?
    var probe_ports: Bool
}

/// Réponse de `POST /discovery/tailscale/test`.
struct TailscaleTestReport: Decodable, Sendable {
    var ok: Bool = false
    var detail: String = ""

    enum CodingKeys: String, CodingKey {
        case ok, detail
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        ok = (try? c.decode(Bool.self, forKey: .ok)) ?? false
        detail = (try? c.decode(String.self, forKey: .detail)) ?? ""
    }
}

/// Bilan d'un inventaire Tailscale.
struct TailscaleSummary: Decodable, Hashable, Sendable {
    var total: Int = 0
    var online: Int = 0
    var known: Int = 0
    var updates: Int = 0

    enum CodingKeys: String, CodingKey {
        case total, online, known, updates
    }

    init() {}

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        total = (try? c.decode(Int.self, forKey: .total)) ?? 0
        online = (try? c.decode(Int.self, forKey: .online)) ?? 0
        known = (try? c.decode(Int.self, forKey: .known)) ?? 0
        updates = (try? c.decode(Int.self, forKey: .updates)) ?? 0
    }
}

/// Une machine du tailnet.
struct TailscaleDevice: Decodable, Identifiable, Hashable, Sendable {
    var tailscaleID: String = ""
    var hostname: String = ""
    var dnsName: String = ""
    var address: String = ""
    var os: String = ""
    var version: String = ""
    var tags: [String] = []
    var online: Bool = false
    var user: String?
    var updateAvailable: Bool = false
    var guessedKind: String = "generic"
    var openPorts: [Int] = []
    var evidence: [String: JSONValue] = [:]
    var reachable: Bool?
    var known: Bool = false

    var id: String { address.isEmpty ? tailscaleID : address }
    var kind: HostKind { HostKind(rawValue: guessedKind) ?? .generic }
    var displayName: String { hostname.isEmpty ? address : hostname }
    var evidenceLines: [DiscoveryEvidence] { DiscoveryEvidence.lines(from: evidence) }

    enum CodingKeys: String, CodingKey {
        case hostname, address, os, version, tags, online, user, evidence, reachable, known
        case tailscaleID = "tailscale_id"
        case dnsName = "dns_name"
        case updateAvailable = "update_available"
        case guessedKind = "guessed_kind"
        case openPorts = "open_ports"
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        tailscaleID = (try? c.decode(String.self, forKey: .tailscaleID)) ?? ""
        hostname = (try? c.decode(String.self, forKey: .hostname)) ?? ""
        dnsName = (try? c.decode(String.self, forKey: .dnsName)) ?? ""
        address = (try? c.decode(String.self, forKey: .address)) ?? ""
        os = (try? c.decode(String.self, forKey: .os)) ?? ""
        version = (try? c.decode(String.self, forKey: .version)) ?? ""
        tags = (try? c.decode([String].self, forKey: .tags)) ?? []
        online = (try? c.decode(Bool.self, forKey: .online)) ?? false
        user = try? c.decodeIfPresent(String.self, forKey: .user)
        updateAvailable = (try? c.decode(Bool.self, forKey: .updateAvailable)) ?? false
        guessedKind = (try? c.decode(String.self, forKey: .guessedKind)) ?? "generic"
        openPorts = (try? c.decode([Int].self, forKey: .openPorts)) ?? []
        evidence = (try? c.decode([String: JSONValue].self, forKey: .evidence)) ?? [:]
        reachable = try? c.decodeIfPresent(Bool.self, forKey: .reachable)
        known = (try? c.decode(Bool.self, forKey: .known)) ?? false
    }
}

/// Réponse de `POST /discovery/tailscale`.
struct TailscaleResponse: Decodable, Sendable {
    var devices: [TailscaleDevice] = []
    var summary = TailscaleSummary()

    enum CodingKeys: String, CodingKey {
        case devices, summary
    }

    init() {}

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        devices = (try? c.decode([TailscaleDevice].self, forKey: .devices)) ?? []
        summary = (try? c.decode(TailscaleSummary.self, forKey: .summary)) ?? TailscaleSummary()
    }
}

/// Ports que MBA sait interpréter, pour deviner ce qui tourne derrière une
/// adresse inconnue.
enum WellKnownPort {
    static let roles: [Int: String] = [
        22: "SSH", 80: "HTTP", 443: "HTTPS", 445: "SMB", 548: "AFP",
        1883: "MQTT", 2375: "Docker", 2376: "Docker TLS", 3000: "Grafana",
        3306: "MySQL", 5000: "DSM", 5001: "DSM TLS", 5432: "PostgreSQL",
        6379: "Redis", 8006: "Proxmox", 8080: "HTTP alt", 8123: "Home Assistant",
        8443: "HTTPS alt", 9090: "Prometheus", 11434: "Ollama", 32400: "Plex",
    ]

    static func label(_ port: Int) -> String? { roles[port] }

    /// Rôles déduits d'une liste de ports, sans doublon et dans un ordre stable.
    static func labels(for ports: [Int]) -> [String] {
        Array(Set(ports.compactMap { roles[$0] })).sorted()
    }
}
