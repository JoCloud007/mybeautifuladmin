import Foundation

/// Réponse de `GET /network` : tout ce que MBA voit sur le réseau, supervisé
/// ou simplement aperçu par la découverte.
struct NetworkOverview: Codable, Sendable {
    var assets: [NetworkAsset]
    var groups: [NetworkGroup]
    var groupBy: String
    var summary: Summary

    enum CodingKeys: String, CodingKey {
        case assets, groups, summary
        case groupBy = "group_by"
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        assets = (try? c.decode([NetworkAsset].self, forKey: .assets)) ?? []
        groups = (try? c.decode([NetworkGroup].self, forKey: .groups)) ?? []
        groupBy = (try? c.decode(String.self, forKey: .groupBy)) ?? "subnet"
        summary = (try? c.decode(Summary.self, forKey: .summary)) ?? Summary()
    }

    struct Summary: Codable, Sendable {
        var total: Int = 0
        var supervised: Int = 0
        var unmanaged: Int = 0
        var online: Int = 0
        var subnets: Int = 0
        var tailscale: Int = 0

        init() {}
    }
}

/// Un groupe d'équipements — sous-réseau, étiquette, lieu, type ou catégorie
/// selon le regroupement demandé.
struct NetworkGroup: Codable, Identifiable, Hashable, Sendable {
    var key: String
    var count: Int
    var online: Int
    var supervised: Int
    var assets: [NetworkAsset]

    var id: String { key }

    /// Des équipements vus mais non supervisés : c'est là que se cachent les
    /// machines qu'on a oublié de déclarer.
    var unmanaged: Int { count - supervised }
}

/// Un équipement : machine déclarée dans MBA, ou adresse repérée par la
/// découverte réseau et jamais adoptée.
struct NetworkAsset: Codable, Identifiable, Hashable, Sendable {
    var kind: String
    var hostID: Int?
    var name: String
    var address: String
    var subnet: String
    var hostKind: String
    var status: String
    var tags: [String]
    var category: String?
    var location: String?
    var macs: [String: String]
    var os: String?
    var model: String?
    var ports: [Int]
    /// Rôles déduits des ports ouverts : « PostgreSQL », « SSH »…
    var roles: [String]
    var supervised: Bool
    var firstSeen: Date?
    var lastSeen: Date?
    var uptime: Double?
    var tailscale: Bool

    /// Une adresse découverte n'a pas d'identifiant : l'adresse fait l'affaire.
    var id: String { hostID.map { "host-\($0)" } ?? "found-\(address)" }

    enum CodingKeys: String, CodingKey {
        case kind, name, address, subnet, status, tags, category, location
        case macs, os, model, ports, roles, supervised, uptime, tailscale
        case hostID = "id"
        case hostKind = "host_kind"
        case firstSeen = "first_seen"
        case lastSeen = "last_seen"
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        kind = (try? c.decode(String.self, forKey: .kind)) ?? "host"
        hostID = try c.decodeIfPresent(Int.self, forKey: .hostID)
        name = (try? c.decode(String.self, forKey: .name)) ?? "—"
        address = (try? c.decode(String.self, forKey: .address)) ?? ""
        subnet = (try? c.decode(String.self, forKey: .subnet)) ?? "—"
        hostKind = (try? c.decode(String.self, forKey: .hostKind)) ?? "generic"
        status = (try? c.decode(String.self, forKey: .status)) ?? "unknown"
        tags = (try? c.decode([String].self, forKey: .tags)) ?? []
        category = try c.decodeIfPresent(String.self, forKey: .category)
        location = try c.decodeIfPresent(String.self, forKey: .location)
        macs = (try? c.decode([String: String].self, forKey: .macs)) ?? [:]
        os = try c.decodeIfPresent(String.self, forKey: .os)
        model = try c.decodeIfPresent(String.self, forKey: .model)
        ports = (try? c.decode([Int].self, forKey: .ports)) ?? []
        roles = (try? c.decode([String].self, forKey: .roles)) ?? []
        supervised = (try? c.decode(Bool.self, forKey: .supervised)) ?? false
        firstSeen = try c.decodeIfPresent(Date.self, forKey: .firstSeen)
        lastSeen = try c.decodeIfPresent(Date.self, forKey: .lastSeen)
        uptime = try c.decodeIfPresent(Double.self, forKey: .uptime)
        tailscale = (try? c.decode(Bool.self, forKey: .tailscale)) ?? false
    }

    var hostStatus: HostStatus { HostStatus(rawValue: status) ?? .unknown }
    var kindIcon: HostKind { HostKind(rawValue: hostKind) ?? .generic }
    var isDiscovered: Bool { kind != "host" }

    func matches(_ query: String) -> Bool {
        guard !query.isEmpty else { return true }
        return [name, address, os, model, subnet].compactMap { $0?.lowercased() }
            .contains { $0.contains(query) }
            || roles.contains { $0.lowercased().contains(query) }
            || ports.contains { String($0).contains(query) }
    }
}

/// Réponse de `GET /network/history` : ce qui est apparu, ce qui a été détecté,
/// et jusqu'où la collecte a été continue sur la période.
struct NetworkHistory: Decodable, Sendable {
    var events: [Event]
    var appeared: [Appearance]
    var detected: [Detection]
    var continuity: [Continuity]
    var days: Int

    enum CodingKeys: String, CodingKey {
        case events, appeared, discovered, availability, days
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        events = (try? c.decode([Event].self, forKey: .events)) ?? []
        appeared = (try? c.decode([Appearance].self, forKey: .appeared)) ?? []
        detected = (try? c.decode([Detection].self, forKey: .discovered)) ?? []
        continuity = (try? c.decode([Continuity].self, forKey: .availability)) ?? []
        days = (try? c.decode(Int.self, forKey: .days)) ?? 30
    }

    /// Évènement de collecte ou d'inventaire rattaché au réseau.
    struct Event: Decodable, Identifiable, Hashable, Sendable {
        var time: Date?
        var level: String
        var source: String
        var message: String
        var hostName: String?
        var address: String?

        var id: String { "\(time?.timeIntervalSince1970 ?? 0)-\(source)-\(message.prefix(24))" }

        enum CodingKeys: String, CodingKey {
            case time, level, source, message, address
            case hostName = "host_name"
        }

        init(from decoder: Decoder) throws {
            let c = try decoder.container(keyedBy: CodingKeys.self)
            time = try c.decodeIfPresent(Date.self, forKey: .time)
            level = (try? c.decode(String.self, forKey: .level)) ?? "info"
            source = (try? c.decode(String.self, forKey: .source)) ?? "—"
            message = (try? c.decode(String.self, forKey: .message)) ?? ""
            hostName = try c.decodeIfPresent(String.self, forKey: .hostName)
            address = try c.decodeIfPresent(String.self, forKey: .address)
        }
    }

    /// Machine déclarée dans MBA pendant la période.
    struct Appearance: Decodable, Identifiable, Hashable, Sendable {
        var name: String
        var address: String
        var kind: String
        var createdAt: Date?

        var id: String { "\(address)-\(createdAt?.timeIntervalSince1970 ?? 0)" }

        enum CodingKeys: String, CodingKey {
            case name, address, kind
            case createdAt = "created_at"
        }

        init(from decoder: Decoder) throws {
            let c = try decoder.container(keyedBy: CodingKeys.self)
            name = (try? c.decode(String.self, forKey: .name)) ?? "—"
            address = (try? c.decode(String.self, forKey: .address)) ?? ""
            kind = (try? c.decode(String.self, forKey: .kind)) ?? "generic"
            createdAt = try c.decodeIfPresent(Date.self, forKey: .createdAt)
        }
    }

    /// Adresse repérée par la découverte, adoptée ou non.
    struct Detection: Decodable, Identifiable, Hashable, Sendable {
        var address: String
        var hostname: String?
        var guessedKind: String?
        var seenAt: Date?
        var adopted: Bool
        var source: String?

        var id: String { "\(address)-\(seenAt?.timeIntervalSince1970 ?? 0)" }

        var label: String { hostname?.isEmpty == false ? hostname! : address }
        var isTailscale: Bool { source == "tailscale" }

        enum CodingKeys: String, CodingKey {
            case address, hostname, adopted, source
            case guessedKind = "guessed_kind"
            case seenAt = "seen_at"
        }

        init(from decoder: Decoder) throws {
            let c = try decoder.container(keyedBy: CodingKeys.self)
            address = (try? c.decode(String.self, forKey: .address)) ?? ""
            hostname = try c.decodeIfPresent(String.self, forKey: .hostname)
            guessedKind = try c.decodeIfPresent(String.self, forKey: .guessedKind)
            seenAt = try c.decodeIfPresent(Date.self, forKey: .seenAt)
            adopted = (try? c.decode(Bool.self, forKey: .adopted)) ?? false
            source = try c.decodeIfPresent(String.self, forKey: .source)
        }
    }

    /// Continuité de la collecte : un trou dans les points révèle une coupure.
    struct Continuity: Decodable, Identifiable, Hashable, Sendable {
        var hostID: Int
        var name: String
        var points: Int
        var firstPoint: Date?
        var lastPoint: Date?

        var id: Int { hostID }

        enum CodingKeys: String, CodingKey {
            case name, points
            case hostID = "id"
            case firstPoint = "first_point"
            case lastPoint = "last_point"
        }

        init(from decoder: Decoder) throws {
            let c = try decoder.container(keyedBy: CodingKeys.self)
            hostID = (try? c.decode(Int.self, forKey: .hostID)) ?? 0
            name = (try? c.decode(String.self, forKey: .name)) ?? "—"
            points = (try? c.decode(Int.self, forKey: .points)) ?? 0
            firstPoint = try c.decodeIfPresent(Date.self, forKey: .firstPoint)
            lastPoint = try c.decodeIfPresent(Date.self, forKey: .lastPoint)
        }
    }
}

/// Fenêtres proposées par l'onglet Historique du réseau.
enum NetworkHistoryWindow: Int, CaseIterable, Identifiable, Sendable {
    case week = 7, month = 30, quarter = 90

    var id: Int { rawValue }
    var label: String { "\(rawValue) jours" }
}

/// Regroupements acceptés par `GET /network?group_by=`.
enum NetworkGrouping: String, CaseIterable, Identifiable, Sendable {
    case subnet, kind, tag, location, category

    var id: String { rawValue }

    var label: String {
        switch self {
        case .subnet: "Sous-réseau"
        case .kind: "Type"
        case .tag: "Étiquette"
        case .location: "Lieu"
        case .category: "Catégorie"
        }
    }
}
