import Foundation

/// Une tuile du tableau de bord personnel (`GET|PUT /dashboards/default`).
///
/// Chaque tuile est un petit objet JSON typé ; l'API
/// (api/app/routers/dashboards.py) accepte large à la lecture et normalise à
/// l'écriture, un layout invalide ne doit jamais bloquer l'éditeur.
struct Tile: Codable, Identifiable, Hashable, Sendable {
    var id: String
    var type: TileType
    var title: String?
    /// Largeur en colonnes de la grille 4 colonnes (1 à 4).
    var w: Int
    /// `type=stat` : hosts | cpu | ram | containers | services | updates |
    /// health ; `type=hosts-group` : filtre sur un kind d'hôtes.
    var metric: String?
    /// `type=hass-entity` / `type=host` : hôte source.
    var hostID: Int?
    var entityID: String?

    enum CodingKeys: String, CodingKey {
        case id, type, title, w, metric
        case hostID = "host_id"
        case entityID = "entity_id"
    }

    /// Identifiant de la tuile « Santé » injectée par `withHealthTile`.
    static let healthTileID = "stat-health"

    init(id: String, type: TileType, title: String? = nil, w: Int = 1,
         metric: String? = nil, hostID: Int? = nil, entityID: String? = nil) {
        self.id = id
        self.type = type
        self.title = title
        self.w = w
        self.metric = metric
        self.hostID = hostID
        self.entityID = entityID
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = (try? c.decode(String.self, forKey: .id)) ?? ""
        type = (try? c.decode(TileType.self, forKey: .type)) ?? .unknown
        title = try? c.decode(String.self, forKey: .title)
        // L'API borne `w` entre 1 et 4 : on reprend la même fourchette.
        w = min(max((try? c.decode(Int.self, forKey: .w)) ?? 1, 1), 4)
        metric = try? c.decode(String.self, forKey: .metric)
        hostID = try? c.decode(Int.self, forKey: .hostID)
        entityID = try? c.decode(String.self, forKey: .entityID)
    }

    /// La tuile « Santé » (stat metric=health) : injectée systématiquement à
    /// l'affichage, elle ne compte pas comme une personnalisation.
    var isHealthTile: Bool { type == .stat && metric == "health" }
}

/// Type de tuile — les valeurs brutes de l'API (`TILE_TYPES`).
enum TileType: String, Codable, Sendable {
    case stat
    case hassEntity = "hass-entity"
    case hostsGroup = "hosts-group"
    case events
    case host
    /// Type inconnu d'une version d'API plus récente.
    case unknown

    init(from decoder: Decoder) throws {
        let raw = (try? decoder.singleValueContainer().decode(String.self)) ?? ""
        self = TileType(rawValue: raw) ?? .unknown
    }

    /// Libellés — même wording que `TILE_TYPE_LABEL` (web/src/lib/dashboards.ts).
    var label: String {
        switch self {
        case .stat: "Statistique"
        case .hassEntity: "Capteur Home Assistant"
        case .hostsGroup: "Groupe d'hôtes"
        case .events: "Journal d'activité"
        case .host: "Hôte individuel"
        case .unknown: "Tuile inconnue"
        }
    }
}

/// Le layout du tableau de bord — `{"layout": [...]}` de `GET /dashboards/default`
/// et corps de `PUT /dashboards/default`.
struct DashboardLayout: Codable, Sendable {
    var layout: [Tile]

    init(layout: [Tile] = []) {
        self.layout = layout
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        layout = (try? c.decode([Tile].self, forKey: .layout)) ?? []
    }

    enum CodingKeys: String, CodingKey {
        case layout
    }

    // MARK: - STAT_METRICS

    /// Les métriques `stat` (`STAT_METRICS` de api/app/routers/dashboards.py) :
    /// hosts, cpu, ram, containers, services, updates, health — seules valeurs
    /// acceptées par `PUT /dashboards/default` pour une tuile `stat`.
    static let statMetrics: [String] = TileStatMetric.allCases.map(\.rawValue)

    /// Libellés des métriques `stat`, clefés comme `STAT_METRICS`.
    static let statLabels: [String: String] = Dictionary(
        uniqueKeysWithValues: TileStatMetric.allCases.map { ($0.rawValue, $0.label) })

    // MARK: - Helpers de layout

    /// La tuile « Santé » (stat metric=health) est une pièce maîtresse du
    /// socle : réinjectée après le dernier bloc de statistiques si le layout ne
    /// la contient plus — sans jamais modifier le layout persisté.
    /// Reprend `withHealthTile` de web/src/pages/Dashboard.tsx.
    static func withHealthTile(_ layout: [Tile]) -> [Tile] {
        if layout.contains(where: \.isHealthTile) { return layout }
        let insertAt = (layout.lastIndex(where: { $0.type == .stat }).map { $0 + 1 }) ?? 0
        var next = layout
        next.insert(Tile(id: Tile.healthTileID, type: .stat, title: "Santé", metric: "health"),
                    at: insertAt)
        return next
    }

    /// Égalité canonique entre deux layouts, comme le `canonical` de
    /// web/src/pages/Dashboard.tsx : on ignore `w` (la largeur) et la tuile
    /// « Santé » injectée automatiquement. Sert à distinguer le layout par
    /// défaut d'un layout personnalisé.
    static func isCanonicallyEqual(_ a: [Tile], _ b: [Tile]) -> Bool {
        canonical(a) == canonical(b)
    }

    /// Les tuiles normalisées pour la comparaison : sans « Santé », sans `w`.
    private static func canonical(_ tiles: [Tile]) -> [Tile] {
        tiles.filter { !$0.isHealthTile }.map {
            Tile(id: $0.id, type: $0.type, title: $0.title, metric: $0.metric,
                 hostID: $0.hostID, entityID: $0.entityID)
        }
    }
}

/// Les métriques d'une tuile `stat` — `STAT_METRICS` côté API, `STAT_LABEL`
/// côté web.
enum TileStatMetric: String, CaseIterable, Identifiable, Sendable {
    case hosts, cpu, ram, containers, services, updates, health

    var id: String { rawValue }

    /// Libellé français — même wording que `STAT_LABEL`
    /// (web/src/lib/dashboards.ts).
    var label: String {
        switch self {
        case .hosts: "Hôtes"
        case .cpu: "CPU moyen"
        case .ram: "RAM moyenne"
        case .containers: "Conteneurs"
        case .services: "Services web"
        case .updates: "Mises à jour"
        case .health: "Santé"
        }
    }
}

/// Réponse de `GET /dashboards/catalog` : tout ce dont le sélecteur de tuiles
/// a besoin — hubs Home Assistant + entités, métriques stat, kinds d'hôtes.
struct DashboardCatalog: Decodable, Sendable {
    /// `STAT_METRICS` renvoyé par l'API.
    var statMetrics: [String]
    var hubs: [Hub]
    var hostKinds: [HostKindCount]
    var hosts: [HostChild]

    enum CodingKeys: String, CodingKey {
        case hubs, hosts
        case statMetrics = "stat_metrics"
        case hostKinds = "host_kinds"
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        statMetrics = (try? c.decode([String].self, forKey: .statMetrics))
            ?? TileStatMetric.allCases.map(\.rawValue)
        hubs = (try? c.decode([Hub].self, forKey: .hubs)) ?? []
        hostKinds = (try? c.decode([HostKindCount].self, forKey: .hostKinds)) ?? []
        hosts = (try? c.decode([HostChild].self, forKey: .hosts)) ?? []
    }

    /// Un hub Home Assistant et ses entités (même forme que l'échantillon du
    /// collecteur, décodé comme `HomeEntity`).
    struct Hub: Decodable, Identifiable, Sendable {
        var id: Int
        var name: String
        var kind: String
        var status: String
        var entities: [HomeEntity]

        init(from decoder: Decoder) throws {
            let c = try decoder.container(keyedBy: CodingKeys.self)
            id = (try? c.decode(Int.self, forKey: .id)) ?? 0
            name = (try? c.decode(String.self, forKey: .name)) ?? "—"
            kind = (try? c.decode(String.self, forKey: .kind)) ?? "homeassistant"
            status = (try? c.decode(String.self, forKey: .status)) ?? "unknown"
            entities = (try? c.decode([HomeEntity].self, forKey: .entities)) ?? []
        }

        enum CodingKeys: String, CodingKey {
            case id, name, kind, status, entities
        }
    }

    /// Décompte d'un kind d'hôtes (`host_kinds`).
    struct HostKindCount: Decodable, Hashable, Sendable {
        var kind: String
        var count: Int

        init(from decoder: Decoder) throws {
            let c = try decoder.container(keyedBy: CodingKeys.self)
            kind = (try? c.decode(String.self, forKey: .kind)) ?? ""
            count = (try? c.decode(Int.self, forKey: .count)) ?? 0
        }

        enum CodingKeys: String, CodingKey {
            case kind, count
        }
    }
}
