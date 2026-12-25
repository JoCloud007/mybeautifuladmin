import Foundation

// MARK: - Configuration

/// Vue publique de `GET /seedbox/config`.
///
/// Les quatre secrets (mot de passe Transmission, clés d'API Jackett / Sonarr /
/// Radarr) ne quittent jamais le serveur : ils ne sont représentés ici que par
/// un booléen `has_*`. Un champ secret laissé vide à l'écran signifie donc
/// « inchangé », jamais « effacé ».
struct SeedboxConfig: Decodable, Hashable, Sendable {
    var transmissionURL: String = ""
    var transmissionUser: String = ""
    var hasTransmissionPassword: Bool = false
    var jackettURL: String = ""
    var hasJackettAPIKey: Bool = false
    var sonarrURL: String = ""
    var hasSonarrAPIKey: Bool = false
    var radarrURL: String = ""
    var hasRadarrAPIKey: Bool = false
    var bazarrURL: String = ""
    var flaresolverrURL: String = ""
    var downloadDir: String = ""

    enum CodingKeys: String, CodingKey {
        case transmissionURL = "transmission_url"
        case transmissionUser = "transmission_user"
        case hasTransmissionPassword = "has_transmission_password"
        case jackettURL = "jackett_url"
        case hasJackettAPIKey = "has_jackett_api_key"
        case sonarrURL = "sonarr_url"
        case hasSonarrAPIKey = "has_sonarr_api_key"
        case radarrURL = "radarr_url"
        case hasRadarrAPIKey = "has_radarr_api_key"
        case bazarrURL = "bazarr_url"
        case flaresolverrURL = "flaresolverr_url"
        case downloadDir = "download_dir"
    }

    init() {}

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        transmissionURL = (try? c.decode(String.self, forKey: .transmissionURL)) ?? ""
        transmissionUser = (try? c.decode(String.self, forKey: .transmissionUser)) ?? ""
        hasTransmissionPassword = (try? c.decode(Bool.self, forKey: .hasTransmissionPassword)) ?? false
        jackettURL = (try? c.decode(String.self, forKey: .jackettURL)) ?? ""
        hasJackettAPIKey = (try? c.decode(Bool.self, forKey: .hasJackettAPIKey)) ?? false
        sonarrURL = (try? c.decode(String.self, forKey: .sonarrURL)) ?? ""
        hasSonarrAPIKey = (try? c.decode(Bool.self, forKey: .hasSonarrAPIKey)) ?? false
        radarrURL = (try? c.decode(String.self, forKey: .radarrURL)) ?? ""
        hasRadarrAPIKey = (try? c.decode(Bool.self, forKey: .hasRadarrAPIKey)) ?? false
        bazarrURL = (try? c.decode(String.self, forKey: .bazarrURL)) ?? ""
        flaresolverrURL = (try? c.decode(String.self, forKey: .flaresolverrURL)) ?? ""
        downloadDir = (try? c.decode(String.self, forKey: .downloadDir)) ?? ""
    }

    /// Aucun secret enregistré : la seedbox n'a jamais été configurée, et
    /// l'écran doit le dire plutôt que d'afficher sept maillons en erreur.
    var hasAnySecret: Bool {
        hasTransmissionPassword || hasJackettAPIKey || hasSonarrAPIKey || hasRadarrAPIKey
    }
}

/// Corps de `PUT /seedbox/config`.
///
/// Tout est optionnel : un champ `nil` n'est pas envoyé, donc un secret vide
/// reste celui du coffre. Les URL vides valent « revenir à l'URL par défaut ».
struct SeedboxConfigPayload: Encodable, Sendable {
    var transmission_url: String?
    var transmission_user: String?
    var transmission_password: String?
    var jackett_url: String?
    var jackett_api_key: String?
    var sonarr_url: String?
    var sonarr_api_key: String?
    var radarr_url: String?
    var radarr_api_key: String?
    var bazarr_url: String?
    var flaresolverr_url: String?
    var download_dir: String?
}

/// Corps de `POST /seedbox/config/autodetect`.
struct SeedboxAutodetectPayload: Encodable, Sendable {
    var host_id: Int
    var apply: Bool
}

/// Une ligne du rapport de détection SSH : `{'ok': True, 'url': …}` ou
/// `{'ok': False, 'error': …}`.
struct SeedboxAutodetectEntry: Hashable, Sendable, Identifiable {
    var service: String
    var ok: Bool
    var url: String
    var port: Int
    var container: String
    var saved: Bool
    var error: String?

    var id: String { service }

    var label: String { SeedboxService.displayName(for: service) }
}

/// Rapport par service renvoyé par `POST /seedbox/config/autodetect`.
///
/// Les clés JSON sont les noms des six maillons : on les remet dans l'ordre de
/// la page plutôt que de laisser le dictionnaire les disperser.
struct SeedboxAutodetectReport: Decodable, Sendable {
    var entries: [SeedboxAutodetectEntry] = []

    private struct DynamicKey: CodingKey {
        var stringValue: String
        var intValue: Int?

        init?(stringValue: String) { self.stringValue = stringValue }
        init?(intValue: Int) {
            self.stringValue = String(intValue)
            self.intValue = intValue
        }
    }

    static let order = ["transmission", "jackett", "sonarr", "radarr", "bazarr", "flaresolverr"]

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: DynamicKey.self)
        var found: [String: SeedboxAutodetectEntry] = [:]
        for key in container.allKeys {
            guard let object = try? container.decode([String: JSONValue].self, forKey: key) else { continue }
            let ok = object.bool("ok") ?? false
            found[key.stringValue] = SeedboxAutodetectEntry(
                service: key.stringValue,
                ok: ok,
                url: object.string("url") ?? "",
                port: object.int("port") ?? 0,
                container: object.string("container") ?? "",
                saved: object.bool("saved") ?? false,
                error: object.string("error"))
        }
        entries = Self.order.compactMap { found[$0] }
            + found.keys.filter { !Self.order.contains($0) }.sorted().compactMap { found[$0] }
    }
}

// MARK: - Agrégat

/// État d'un maillon de la pile seedbox dans `GET /seedbox/overview`.
///
/// La forme varie d'un service à l'autre (Sonarr rend une file d'attente et des
/// avertissements de santé, Jackett seulement une sonde HTTP) : tout est donc
/// optionnel et lu avec un défaut.
struct SeedboxApp: Decodable, Hashable, Sendable {
    var name: String = ""
    var online: Bool = false
    var dot: String = "unknown"
    var url: String = ""
    var version: String = ""
    var queue: Int = 0
    var warnings: Int = 0
    var healthErrors: [String] = []
    var detail: String = ""
    var error: String?

    enum CodingKeys: String, CodingKey {
        case name, online, dot, url, version, queue, warnings, detail, error
        case healthErrors = "health_errors"
    }

    init() {}

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        name = (try? c.decode(String.self, forKey: .name)) ?? ""
        online = (try? c.decode(Bool.self, forKey: .online)) ?? false
        dot = (try? c.decode(String.self, forKey: .dot)) ?? "unknown"
        url = (try? c.decode(String.self, forKey: .url)) ?? ""
        version = (try? c.decode(String.self, forKey: .version)) ?? ""
        queue = (try? c.decode(Int.self, forKey: .queue)) ?? 0
        warnings = (try? c.decode(Int.self, forKey: .warnings)) ?? 0
        healthErrors = (try? c.decode([String].self, forKey: .healthErrors)) ?? []
        detail = (try? c.decode(String.self, forKey: .detail)) ?? ""
        error = try? c.decodeIfPresent(String.self, forKey: .error)
    }
}

/// Bloc Transmission de l'agrégat : débits, compteurs, ratio, espace libre.
struct SeedboxTransmission: Decodable, Hashable, Sendable {
    var online: Bool = false
    var dot: String = "unknown"
    var url: String = ""
    var version: String = ""
    var downloadDir: String = ""
    var speedLimitDown: Double = 0
    var speedLimitUp: Double = 0
    var downloadRate: Double = 0
    var uploadRate: Double = 0
    var active: Int = 0
    var paused: Int = 0
    var downloading: Int = 0
    var seeding: Int = 0
    var verifying: Int = 0
    var errors: Int = 0
    var total: Int = 0
    var ratio: Double = 0
    var downloaded: Double = 0
    var uploaded: Double = 0
    var free: Double = 0
    var freePath: String = ""
    var error: String?

    enum CodingKeys: String, CodingKey {
        case online, dot, url, version, active, paused, downloading, seeding, verifying
        case errors, total, ratio, downloaded, uploaded, free, error
        case downloadDir = "download_dir"
        case speedLimitDown = "speed_limit_down"
        case speedLimitUp = "speed_limit_up"
        case downloadRate = "download_rate"
        case uploadRate = "upload_rate"
        case freePath = "free_path"
    }

    init() {}

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        online = (try? c.decode(Bool.self, forKey: .online)) ?? false
        dot = (try? c.decode(String.self, forKey: .dot)) ?? "unknown"
        url = (try? c.decode(String.self, forKey: .url)) ?? ""
        version = (try? c.decode(String.self, forKey: .version)) ?? ""
        downloadDir = (try? c.decode(String.self, forKey: .downloadDir)) ?? ""
        speedLimitDown = (try? c.decode(Double.self, forKey: .speedLimitDown)) ?? 0
        speedLimitUp = (try? c.decode(Double.self, forKey: .speedLimitUp)) ?? 0
        downloadRate = (try? c.decode(Double.self, forKey: .downloadRate)) ?? 0
        uploadRate = (try? c.decode(Double.self, forKey: .uploadRate)) ?? 0
        active = (try? c.decode(Int.self, forKey: .active)) ?? 0
        paused = (try? c.decode(Int.self, forKey: .paused)) ?? 0
        downloading = (try? c.decode(Int.self, forKey: .downloading)) ?? 0
        seeding = (try? c.decode(Int.self, forKey: .seeding)) ?? 0
        verifying = (try? c.decode(Int.self, forKey: .verifying)) ?? 0
        errors = (try? c.decode(Int.self, forKey: .errors)) ?? 0
        total = (try? c.decode(Int.self, forKey: .total)) ?? 0
        ratio = (try? c.decode(Double.self, forKey: .ratio)) ?? 0
        downloaded = (try? c.decode(Double.self, forKey: .downloaded)) ?? 0
        uploaded = (try? c.decode(Double.self, forKey: .uploaded)) ?? 0
        free = (try? c.decode(Double.self, forKey: .free)) ?? 0
        freePath = (try? c.decode(String.self, forKey: .freePath)) ?? ""
        error = try? c.decodeIfPresent(String.self, forKey: .error)
    }
}

/// État du tunnel VPN, lu sur le conteneur Transmission via le socket Docker.
struct SeedboxVPN: Decodable, Hashable, Sendable {
    var available: Bool = false
    var container: String = ""
    var running: Bool = false
    var health: String = ""
    var healthy: Bool = true
    var country: String = ""
    var provider: String = ""
    var server: String = ""
    var state: String = ""
    var detail: String = ""
    var dot: String = "unknown"

    enum CodingKeys: String, CodingKey {
        case available, container, running, health, healthy, country, provider, server
        case state, detail, dot
    }

    init() {}

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        available = (try? c.decode(Bool.self, forKey: .available)) ?? false
        container = (try? c.decode(String.self, forKey: .container)) ?? ""
        running = (try? c.decode(Bool.self, forKey: .running)) ?? false
        health = (try? c.decode(String.self, forKey: .health)) ?? ""
        healthy = (try? c.decode(Bool.self, forKey: .healthy)) ?? true
        country = (try? c.decode(String.self, forKey: .country)) ?? ""
        provider = (try? c.decode(String.self, forKey: .provider)) ?? ""
        server = (try? c.decode(String.self, forKey: .server)) ?? ""
        state = (try? c.decode(String.self, forKey: .state)) ?? ""
        detail = (try? c.decode(String.self, forKey: .detail)) ?? ""
        dot = (try? c.decode(String.self, forKey: .dot)) ?? "unknown"
    }
}

/// Réponse de `GET /seedbox/overview`.
struct SeedboxOverview: Decodable, Sendable {
    var checkedAt: Double = 0
    var durationMS: Int = 0
    var transmission = SeedboxTransmission()
    var vpn = SeedboxVPN()
    var apps: [String: SeedboxApp] = [:]
    var down: [String] = []

    /// Les six maillons, dans l'ordre de la page.
    static let appOrder = ["transmission", "jackett", "sonarr", "radarr", "bazarr", "flaresolverr"]

    enum CodingKeys: String, CodingKey {
        case transmission, vpn, apps, down
        case checkedAt = "checked_at"
        case durationMS = "duration_ms"
    }

    init() {}

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        checkedAt = (try? c.decode(Double.self, forKey: .checkedAt)) ?? 0
        durationMS = (try? c.decode(Int.self, forKey: .durationMS)) ?? 0
        transmission = (try? c.decode(SeedboxTransmission.self, forKey: .transmission)) ?? SeedboxTransmission()
        vpn = (try? c.decode(SeedboxVPN.self, forKey: .vpn)) ?? SeedboxVPN()
        apps = (try? c.decode([String: SeedboxApp].self, forKey: .apps)) ?? [:]
        down = (try? c.decode([String].self, forKey: .down)) ?? []
    }

    /// Vue unifiée des six maillons : Transmission vient du bloc dédié, les cinq
    /// autres du dictionnaire `apps`.
    var services: [SeedboxService] {
        Self.appOrder.compactMap { key in
            if key == "transmission" {
                var app = SeedboxApp()
                app.name = "Transmission"
                app.online = transmission.online
                app.dot = transmission.dot
                app.url = transmission.url
                app.version = transmission.version
                app.queue = transmission.active
                app.error = transmission.error
                return SeedboxService(id: key, app: app)
            }
            guard let app = apps[key] else { return nil }
            return SeedboxService(id: key, app: app)
        }
    }
}

/// Un maillon nommé — itérer sur un dictionnaire JSON ne garantit aucun ordre,
/// alors que la page, elle, en impose un.
struct SeedboxService: Identifiable, Hashable, Sendable {
    var id: String
    var app: SeedboxApp

    var label: String { SeedboxService.displayName(for: id) }

    static func displayName(for key: String) -> String {
        switch key {
        case "transmission": "Transmission"
        case "jackett": "Jackett"
        case "sonarr": "Sonarr"
        case "radarr": "Radarr"
        case "bazarr": "Bazarr"
        case "flaresolverr": "FlareSolverr"
        default: key.capitalized
        }
    }
}

// MARK: - Torrents

/// Compteurs par état renvoyés avec la liste des torrents.
struct SeedboxTorrentCounts: Decodable, Hashable, Sendable {
    var downloading: Int = 0
    var seeding: Int = 0
    var verifying: Int = 0
    var stopped: Int = 0
    var errored: Int = 0
    var active: Int = 0
    var total: Int = 0

    enum CodingKeys: String, CodingKey {
        case downloading, seeding, verifying, stopped, errored, active, total
    }

    init() {}

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        downloading = (try? c.decode(Int.self, forKey: .downloading)) ?? 0
        seeding = (try? c.decode(Int.self, forKey: .seeding)) ?? 0
        verifying = (try? c.decode(Int.self, forKey: .verifying)) ?? 0
        stopped = (try? c.decode(Int.self, forKey: .stopped)) ?? 0
        errored = (try? c.decode(Int.self, forKey: .errored)) ?? 0
        active = (try? c.decode(Int.self, forKey: .active)) ?? 0
        total = (try? c.decode(Int.self, forKey: .total)) ?? 0
    }
}

/// Un torrent tel que Transmission le décrit, état traduit par le serveur.
struct SeedboxTorrent: Decodable, Identifiable, Hashable, Sendable {
    let id: Int
    var name: String = "—"
    var hash: String = ""
    var status: Int = 0
    var statusLabel: String = "inconnu"
    var percent: Double = 0
    var rateDownload: Double = 0
    var rateUpload: Double = 0
    var uploadRatio: Double = 0
    var etaSeconds: Int?
    var totalSize: Double = 0
    var leftUntilDone: Double = 0
    var peersConnected: Int = 0
    var addedDate: Date?
    var doneDate: Date?
    var errorString: String = ""
    var isFinished: Bool = false
    var isStalled: Bool = false
    var active: Bool = false

    enum CodingKeys: String, CodingKey {
        case id, name, status, percent, active
        case hash = "hashString"
        case statusLabel = "status_label"
        case rateDownload, rateUpload, uploadRatio
        case etaSeconds = "eta_seconds"
        case totalSize, leftUntilDone, peersConnected
        case addedDate, doneDate, errorString, isFinished, isStalled
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = (try? c.decode(Int.self, forKey: .id)) ?? 0
        name = (try? c.decode(String.self, forKey: .name)) ?? "—"
        hash = (try? c.decode(String.self, forKey: .hash)) ?? ""
        status = (try? c.decode(Int.self, forKey: .status)) ?? 0
        statusLabel = (try? c.decode(String.self, forKey: .statusLabel)) ?? "inconnu"
        percent = (try? c.decode(Double.self, forKey: .percent)) ?? 0
        rateDownload = (try? c.decode(Double.self, forKey: .rateDownload)) ?? 0
        rateUpload = (try? c.decode(Double.self, forKey: .rateUpload)) ?? 0
        uploadRatio = (try? c.decode(Double.self, forKey: .uploadRatio)) ?? 0
        etaSeconds = try? c.decodeIfPresent(Int.self, forKey: .etaSeconds)
        totalSize = (try? c.decode(Double.self, forKey: .totalSize)) ?? 0
        leftUntilDone = (try? c.decode(Double.self, forKey: .leftUntilDone)) ?? 0
        peersConnected = (try? c.decode(Int.self, forKey: .peersConnected)) ?? 0
        errorString = (try? c.decode(String.self, forKey: .errorString)) ?? ""
        isFinished = (try? c.decode(Bool.self, forKey: .isFinished)) ?? false
        isStalled = (try? c.decode(Bool.self, forKey: .isStalled)) ?? false
        active = (try? c.decode(Bool.self, forKey: .active)) ?? false
        // Transmission date ses torrents en secondes Unix, pas en ISO 8601 : le
        // décodeur de dates global échouerait dessus.
        addedDate = (try? c.decode(Double.self, forKey: .addedDate))
            .map { Date(timeIntervalSince1970: $0) }
        doneDate = (try? c.decode(Double.self, forKey: .doneDate))
            .map { Date(timeIntervalSince1970: $0) }
    }

    var isStopped: Bool { status == 0 }
    var hasError: Bool { !errorString.isEmpty }
    var progress: Double { min(max(percent / 100, 0), 1) }

    var etaLabel: String? {
        guard let etaSeconds, etaSeconds > 0 else { return nil }
        return Format.duration(Double(etaSeconds))
    }
}

/// Réponse de `GET /seedbox/torrents`.
struct SeedboxTorrents: Decodable, Sendable {
    var torrents: [SeedboxTorrent] = []
    var count: Int = 0
    var total: Int = 0
    var filter: String = "all"
    var sort: String = "added"
    var counts = SeedboxTorrentCounts()

    enum CodingKeys: String, CodingKey {
        case torrents, count, total, filter, sort, counts
    }

    init() {}

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        torrents = (try? c.decode([SeedboxTorrent].self, forKey: .torrents)) ?? []
        count = (try? c.decode(Int.self, forKey: .count)) ?? torrents.count
        total = (try? c.decode(Int.self, forKey: .total)) ?? torrents.count
        filter = (try? c.decode(String.self, forKey: .filter)) ?? "all"
        sort = (try? c.decode(String.self, forKey: .sort)) ?? "added"
        counts = (try? c.decode(SeedboxTorrentCounts.self, forKey: .counts)) ?? SeedboxTorrentCounts()
    }
}

/// Filtres acceptés par `GET /seedbox/torrents?filter=`.
enum SeedboxTorrentFilter: String, CaseIterable, Identifiable, Sendable {
    case all, active, downloading, seeding, verifying, paused, errored, complete

    var id: String { rawValue }

    var label: String {
        switch self {
        case .all: "Tous"
        case .active: "Actifs"
        case .downloading: "Téléchargement"
        case .seeding: "Partage"
        case .verifying: "Vérification"
        case .paused: "En pause"
        case .errored: "En erreur"
        case .complete: "Terminés"
        }
    }
}

/// Tris acceptés par `GET /seedbox/torrents?sort=`.
enum SeedboxTorrentSort: String, CaseIterable, Identifiable, Sendable {
    case added, name, progress, ratio, rate, size, eta

    var id: String { rawValue }

    var label: String {
        switch self {
        case .added: "Ajout"
        case .name: "Nom"
        case .progress: "Progression"
        case .ratio: "Ratio"
        case .rate: "Débit"
        case .size: "Taille"
        case .eta: "Temps restant"
        }
    }
}

/// Actions applicables à une sélection de torrents.
enum SeedboxTorrentAction: String, CaseIterable, Identifiable, Sendable {
    case start, stop, verify, reannounce

    var id: String { rawValue }

    var label: String {
        switch self {
        case .start: "Démarrer"
        case .stop: "Mettre en pause"
        case .verify: "Vérifier"
        case .reannounce: "Réannoncer"
        }
    }

    var symbol: String {
        switch self {
        case .start: "play.fill"
        case .stop: "pause.fill"
        case .verify: "checkmark.seal"
        case .reannounce: "antenna.radiowaves.left.and.right"
        }
    }
}

struct SeedboxTorrentAddPayload: Encodable, Sendable {
    var magnet: String?
    var url: String?
    var metainfo: String?
    var paused: Bool
}

struct SeedboxTorrentActionPayload: Encodable, Sendable {
    var ids: [Int]
    var action: String
}

struct SeedboxTorrentRemovePayload: Encodable, Sendable {
    var ids: [Int]
    var delete_data: Bool
}

/// Réponse de `POST /seedbox/torrents` : le nom retenu et le drapeau doublon.
struct SeedboxTorrentAdded: Decodable, Sendable {
    var ok: Bool = false
    var source: String = ""
    var id: Int?
    var name: String = ""
    var hash: String = ""
    var duplicate: Bool = false

    enum CodingKeys: String, CodingKey {
        case ok, source, id, name, hash, duplicate
    }

    init() {}

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        ok = (try? c.decode(Bool.self, forKey: .ok)) ?? false
        source = (try? c.decode(String.self, forKey: .source)) ?? ""
        id = try? c.decodeIfPresent(Int.self, forKey: .id)
        name = (try? c.decode(String.self, forKey: .name)) ?? ""
        hash = (try? c.decode(String.self, forKey: .hash)) ?? ""
        duplicate = (try? c.decode(Bool.self, forKey: .duplicate)) ?? false
    }
}

// MARK: - Recherche Jackett

/// Un résultat de `GET /seedbox/search` — la clé Jackett y est masquée (`***`).
struct SeedboxSearchResult: Decodable, Identifiable, Hashable, Sendable {
    var title: String = ""
    var infoHash: String = ""
    var seeders: Int = 0
    var peers: Int = 0
    var size: Double = 0
    var publishDate: Date?
    var magnet: String = ""
    var link: String = ""
    var tracker: String = ""
    var indexer: String = ""
    var categoryDesc: String = ""

    var id: String { infoHash.isEmpty ? "\(title)|\(link)" : infoHash }

    enum CodingKeys: String, CodingKey {
        case title, seeders, peers, size, magnet, link, tracker, indexer
        case infoHash = "info_hash"
        case publishDate = "publish_date"
        case categoryDesc = "category_desc"
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        title = (try? c.decode(String.self, forKey: .title)) ?? ""
        infoHash = (try? c.decode(String.self, forKey: .infoHash)) ?? ""
        seeders = (try? c.decode(Int.self, forKey: .seeders)) ?? 0
        peers = (try? c.decode(Int.self, forKey: .peers)) ?? 0
        size = (try? c.decode(Double.self, forKey: .size)) ?? 0
        magnet = (try? c.decode(String.self, forKey: .magnet)) ?? ""
        link = (try? c.decode(String.self, forKey: .link)) ?? ""
        tracker = (try? c.decode(String.self, forKey: .tracker)) ?? ""
        indexer = (try? c.decode(String.self, forKey: .indexer)) ?? ""
        categoryDesc = (try? c.decode(String.self, forKey: .categoryDesc)) ?? ""
        publishDate = try? c.decodeIfPresent(Date.self, forKey: .publishDate)
    }

    /// Ce qui partira vers Transmission : le magnet quand il existe, sinon le
    /// lien Jackett que le serveur résigne et télécharge lui-même.
    var addSource: (magnet: String?, url: String?) {
        if !magnet.isEmpty { return (magnet, nil) }
        if !link.isEmpty { return (nil, link) }
        return (nil, nil)
    }

    var canAdd: Bool { !magnet.isEmpty || !link.isEmpty }
}

/// Santé d'un indexer Jackett pour la requête en cours.
struct SeedboxIndexer: Decodable, Identifiable, Hashable, Sendable {
    var id: String = ""
    var name: String = ""
    var statusLabel: String = ""
    var results: Int = 0
    var error: String = ""
    var ok: Bool = false

    enum CodingKeys: String, CodingKey {
        case id, name, results, error, ok
        case statusLabel = "status_label"
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = (try? c.decode(String.self, forKey: .id)) ?? ""
        name = (try? c.decode(String.self, forKey: .name)) ?? ""
        statusLabel = (try? c.decode(String.self, forKey: .statusLabel)) ?? ""
        results = (try? c.decode(Int.self, forKey: .results)) ?? 0
        error = (try? c.decode(String.self, forKey: .error)) ?? ""
        ok = (try? c.decode(Bool.self, forKey: .ok)) ?? false
    }
}

/// Réponse de `GET /seedbox/search?q=&category=`.
struct SeedboxSearchResponse: Decodable, Sendable {
    var query: String = ""
    var category: String = "all"
    var elapsedMS: Int = 0
    var results: [SeedboxSearchResult] = []
    var count: Int = 0
    var total: Int = 0
    var indexers: [SeedboxIndexer] = []
    var indexersOK: Int = 0
    var indexersFailed: Int = 0

    enum CodingKeys: String, CodingKey {
        case query, category, results, count, total, indexers
        case elapsedMS = "elapsed_ms"
        case indexersOK = "indexers_ok"
        case indexersFailed = "indexers_failed"
    }

    init() {}

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        query = (try? c.decode(String.self, forKey: .query)) ?? ""
        category = (try? c.decode(String.self, forKey: .category)) ?? "all"
        elapsedMS = (try? c.decode(Int.self, forKey: .elapsedMS)) ?? 0
        results = (try? c.decode([SeedboxSearchResult].self, forKey: .results)) ?? []
        count = (try? c.decode(Int.self, forKey: .count)) ?? results.count
        total = (try? c.decode(Int.self, forKey: .total)) ?? results.count
        indexers = (try? c.decode([SeedboxIndexer].self, forKey: .indexers)) ?? []
        indexersOK = (try? c.decode(Int.self, forKey: .indexersOK)) ?? 0
        indexersFailed = (try? c.decode(Int.self, forKey: .indexersFailed)) ?? 0
    }
}

/// Catégories proposées à la recherche.
enum SeedboxSearchCategory: String, CaseIterable, Identifiable, Sendable {
    case all, movies, tv

    var id: String { rawValue }

    var label: String {
        switch self {
        case .all: "Tout"
        case .movies: "Films"
        case .tv: "Séries"
        }
    }
}
