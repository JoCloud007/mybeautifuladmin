import Foundation

/// Nature d'une machine supervisée. Détermine ce qui est collecté, ce qui est
/// affiché sur sa fiche et les actions proposées.
enum HostKind: String, Codable, CaseIterable, Sendable {
    case linux, proxmox, synology, docker, pbs, homeassistant, ipmi, ups, ubiquiti, generic

    var label: String {
        switch self {
        case .linux: "Linux"
        case .proxmox: "Proxmox"
        case .synology: "Synology"
        case .docker: "Docker"
        case .pbs: "Backup Server"
        case .homeassistant: "Home Assistant"
        case .ipmi: "IPMI / BMC"
        case .ups: "Onduleur NUT"
        case .ubiquiti: "UniFi"
        case .generic: "Générique"
        }
    }

    var symbol: String {
        switch self {
        case .linux: "terminal"
        case .proxmox: "square.stack.3d.up"
        case .synology: "externaldrive.connected.to.line.below"
        case .docker: "shippingbox"
        case .pbs: "archivebox"
        case .homeassistant: "house"
        case .ipmi: "cpu"
        case .ups: "battery.100.bolt"
        case .ubiquiti: "wifi.router"
        case .generic: "network"
        }
    }

    var defaultPort: Int {
        switch self {
        case .linux, .docker: 22
        case .proxmox: 8006
        case .synology: 5001
        case .pbs: 8007
        case .homeassistant: 8123
        case .ipmi: 443
        case .ubiquiti: 443
        case .ups: 3493
        case .generic: 80
        }
    }

    /// Un BMC n'a ni processeur ni système de fichiers : sa fiche ne montre pas
    /// les mêmes choses qu'un serveur Linux. Un contrôleur UniFi se consulte par
    /// son API, il n'expose aucun système d'exploitation à superviser.
    var hasSystemMetrics: Bool {
        switch self {
        case .ipmi, .generic, .ups, .ubiquiti: false
        default: true
        }
    }

    var supportsTerminal: Bool { self == .linux || self == .docker }
    var supportsPackageUpgrade: Bool { self == .linux || self == .docker }

    /// Types d'identifiant que le serveur accepte pour ce type d'hôte
    /// (`EXPECTED_KINDS` côté API). Vide : aucun rapprochement n'est imposé, on
    /// propose donc tout le coffre plutôt que de barrer un choix légitime.
    var acceptedCredentialKinds: [CredentialKind] {
        switch self {
        case .linux, .docker: [.sshKey, .sshPassword]
        case .proxmox: [.apiToken, .token, .sshPassword]
        case .pbs: [.apiToken, .token]
        case .synology: [.sshPassword, .basic]
        case .homeassistant: [.token, .apiToken]
        case .ipmi: [.sshPassword, .basic, .apiToken]
        case .ubiquiti: [.unifi]
        case .ups, .generic: []
        }
    }

    /// Une phrase pour expliquer ce qu'attend ce type d'hôte, quand il l'impose.
    var credentialHint: String? {
        switch self {
        case .linux, .docker: "Une clé SSH ou un mot de passe SSH."
        case .proxmox: "Un jeton d'API Proxmox."
        case .pbs: "Un jeton d'API PBS."
        case .synology: "Un compte DSM (mot de passe)."
        case .homeassistant: "Un jeton d'accès longue durée."
        case .ipmi: "Un compte du contrôleur BMC."
        case .ubiquiti: "Une clé d'API UniFi."
        case .ups, .generic: nil
        }
    }
}

enum HostStatus: String, Codable, Sendable {
    case online, offline, warning, unknown

    var label: String {
        switch self {
        case .online: "En ligne"
        case .offline: "Hors ligne"
        case .warning: "Dégradé"
        case .unknown: "Inconnu"
        }
    }
}

struct Host: Codable, Identifiable, Hashable, Sendable {
    let id: Int
    var name: String
    var kind: HostKind
    var address: String
    var port: Int?
    var credentialID: Int?
    var parentID: Int?
    var tags: [String]
    var enabled: Bool
    var status: HostStatus
    var lastSeen: Date?
    var lastError: String?
    var meta: [String: JSONValue]
    var category: String?
    var location: String?
    var notes: String?
    var bmcAddress: String?

    /// Dernier échantillon numérique, injecté par l'API depuis le bus temps réel.
    var live: [String: Double]
    /// Échantillon complet (tableaux compris) — présent sur `GET /hosts/{id}`.
    var sample: [String: JSONValue]?
    var children: [HostChild]?

    enum CodingKeys: String, CodingKey {
        case id, name, kind, address, port, tags, enabled, status, meta
        case category, location, notes, live, sample, children
        case credentialID = "credential_id"
        case parentID = "parent_id"
        case lastSeen = "last_seen"
        case lastError = "last_error"
        case bmcAddress = "bmc_address"
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        id = try container.decode(Int.self, forKey: .id)
        name = try container.decode(String.self, forKey: .name)
        // Un collecteur peut introduire un type que cette version d'app ignore ;
        // mieux vaut l'afficher en « générique » que refuser toute la liste.
        kind = (try? container.decode(HostKind.self, forKey: .kind)) ?? .generic
        address = try container.decode(String.self, forKey: .address)
        port = try container.decodeIfPresent(Int.self, forKey: .port)
        credentialID = try container.decodeIfPresent(Int.self, forKey: .credentialID)
        parentID = try container.decodeIfPresent(Int.self, forKey: .parentID)
        tags = (try? container.decode([String].self, forKey: .tags)) ?? []
        enabled = (try? container.decode(Bool.self, forKey: .enabled)) ?? true
        status = (try? container.decode(HostStatus.self, forKey: .status)) ?? .unknown
        lastSeen = try container.decodeIfPresent(Date.self, forKey: .lastSeen)
        lastError = try container.decodeIfPresent(String.self, forKey: .lastError)
        meta = (try? container.decode([String: JSONValue].self, forKey: .meta)) ?? [:]
        category = try container.decodeIfPresent(String.self, forKey: .category)
        location = try container.decodeIfPresent(String.self, forKey: .location)
        notes = try container.decodeIfPresent(String.self, forKey: .notes)
        bmcAddress = try container.decodeIfPresent(String.self, forKey: .bmcAddress)
        live = (try? container.decode([String: Double].self, forKey: .live)) ?? [:]
        sample = try container.decodeIfPresent([String: JSONValue].self, forKey: .sample)
        children = try container.decodeIfPresent([HostChild].self, forKey: .children)
    }

    // MARK: - Lectures pratiques

    var cpuUsage: Double? { live["cpu.usage"] }
    var memoryPercent: Double? { live["mem.percent"] }
    var swapPercent: Double? { live["swap.percent"] }
    var uptime: Double? { live["uptime"] }
    var loadAverage: Double? { live["load.1"] }
    var temperature: Double? { live["temp.max"] ?? live["temp.cpu"] }
    var pendingUpdates: Int? { meta.int("updates") }

    /// Occupation du système de fichiers racine, la plus parlante des jauges disque.
    var rootDiskPercent: Double? {
        live["disk.percent./"] ?? live.first { $0.key.hasPrefix("disk.percent.") }?.value
    }

    var displayAddress: String {
        guard let port, port != kind.defaultPort, port != 0 else { return address }
        return "\(address):\(port)"
    }

    var isReachable: Bool { status == .online }
}

struct HostChild: Codable, Identifiable, Hashable, Sendable {
    let id: Int
    let name: String
    let kind: String
    let status: String
}

// MARK: - Corps de requêtes

/// Corps de `POST /hosts` : la machine telle que le formulaire la déclare.
struct HostCreateBody: Encodable, Sendable {
    var name: String
    var kind: HostKind
    var address: String
    var port: Int?
    var credentialID: Int?
    var tags: [String]
    var enabled: Bool

    init(name: String, kind: HostKind, address: String, port: Int? = nil,
         credentialID: Int? = nil, tags: [String] = [], enabled: Bool = true) {
        self.name = name
        self.kind = kind
        self.address = address
        self.port = port
        self.credentialID = credentialID
        self.tags = tags
        self.enabled = enabled
    }

    enum CodingKeys: String, CodingKey {
        case name, kind, address, port, tags, enabled
        case credentialID = "credential_id"
    }
}

/// Corps de `PATCH /hosts/{id}`. Le serveur ne modifie que les clés envoyées :
/// les optionnels à `nil` disparaissent donc à l'encodage, ce qui est le
/// comportement voulu.
struct HostPatchBody: Encodable, Sendable {
    var name: String?
    var kind: HostKind?
    var address: String?
    var port: Int?
    var credentialID: Int?
    var tags: [String]?
    var enabled: Bool?

    init(name: String? = nil, kind: HostKind? = nil, address: String? = nil, port: Int? = nil,
         credentialID: Int? = nil, tags: [String]? = nil, enabled: Bool? = nil) {
        self.name = name
        self.kind = kind
        self.address = address
        self.port = port
        self.credentialID = credentialID
        self.tags = tags
        self.enabled = enabled
    }

    enum CodingKeys: String, CodingKey {
        case name, kind, address, port, tags, enabled
        case credentialID = "credential_id"
    }
}

/// Corps de `POST /hosts/{id}/service`.
struct ServiceActionBody: Encodable, Sendable {
    var service: String
    var action: String
}

/// Corps de `POST /hosts/{id}/guest` : une action sur un invité Proxmox.
struct GuestActionBody: Encodable, Sendable {
    var vmid: Int
    var kind: String
    var action: String
    var node: String?
}
