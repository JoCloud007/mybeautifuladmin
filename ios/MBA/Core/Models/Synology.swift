import Foundation

/// Un NAS Synology, tel que `GET /synology/hosts` le rend : la ligne d'hôte,
/// enrichie du dernier échantillon du flux (volumes, disques, groupes).
struct SynologyHost: Codable, Identifiable, Hashable, Sendable {
    let id: Int
    var name: String
    var address: String
    var status: HostStatus
    var volumes: [SynoVolume]
    var disks: [SynoDisk]
    var pools: [SynoPool]
    var info: SynoInfo
    var live: [String: Double]

    enum CodingKeys: String, CodingKey {
        case id, name, address, status, volumes, disks, pools, info, live
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decode(Int.self, forKey: .id)
        name = (try? c.decode(String.self, forKey: .name)) ?? "—"
        address = (try? c.decode(String.self, forKey: .address)) ?? ""
        status = (try? c.decode(HostStatus.self, forKey: .status)) ?? .unknown
        volumes = (try? c.decode([SynoVolume].self, forKey: .volumes)) ?? []
        disks = (try? c.decode([SynoDisk].self, forKey: .disks)) ?? []
        pools = (try? c.decode([SynoPool].self, forKey: .pools)) ?? []
        info = (try? c.decode(SynoInfo.self, forKey: .info)) ?? SynoInfo()
        live = (try? c.decode([String: Double].self, forKey: .live)) ?? [:]
    }

    /// Le volume le plus rempli : c'est lui qui décidera du jour où le NAS
    /// refusera d'écrire.
    var fullestVolume: SynoVolume? {
        volumes.max { $0.percent < $1.percent }
    }

    /// Un disque dont le SMART n'est plus « normal » condamne tout le groupe.
    var failingDisks: [SynoDisk] {
        disks.filter { !$0.isHealthy }
    }

    var hottestDisk: SynoDisk? {
        disks.compactMap { $0.temp == nil ? nil : $0 }.max { ($0.temp ?? 0) < ($1.temp ?? 0) }
    }

    var uptime: Double? { live["uptime"] }
    var cpuUsage: Double? { live["cpu.usage"] }
    var memoryPercent: Double? { live["mem.percent"] }
}

struct SynoInfo: Codable, Hashable, Sendable {
    var model: String?
    var serial: String?
    var dsmVersion: String?
    var temperature: Double?
    var tempWarn: Bool = false
    var ntp: String?
    var time: String?

    enum CodingKeys: String, CodingKey {
        case model, serial, ntp, time, temperature
        case dsmVersion = "dsm_version"
        case tempWarn = "temp_warn"
    }

    init() {}

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        model = try c.decodeIfPresent(String.self, forKey: .model)
        serial = try c.decodeIfPresent(String.self, forKey: .serial)
        dsmVersion = try c.decodeIfPresent(String.self, forKey: .dsmVersion)
        temperature = try c.decodeIfPresent(Double.self, forKey: .temperature)
        tempWarn = (try? c.decode(Bool.self, forKey: .tempWarn)) ?? false
        ntp = try c.decodeIfPresent(String.self, forKey: .ntp)
        time = try c.decodeIfPresent(String.self, forKey: .time)
    }
}

struct SynoVolume: Codable, Identifiable, Hashable, Sendable {
    var id: String
    var name: String
    var fs: String?
    var status: String
    var total: Double
    var used: Double
    var percent: Double
    var raid: String?

    var isHealthy: Bool { status == "normal" }
    var free: Double { max(0, total - used) }
}

struct SynoDisk: Codable, Identifiable, Hashable, Sendable {
    var id: String
    var name: String
    var model: String?
    var vendor: String?
    var size: Double
    var temp: Double?
    var status: String
    var smart: String?
    var type: String?

    /// DSM distingue l'état du disque et le verdict SMART : les deux doivent
    /// être « normal » pour qu'on puisse dormir tranquille.
    var isHealthy: Bool {
        status == "normal" && (smart == nil || smart == "normal")
    }

    var label: String {
        [vendor, model].compactMap { $0 }.joined(separator: " ")
    }
}

struct SynoPool: Codable, Identifiable, Hashable, Sendable {
    var id: String
    var raid: String?
    var status: String
    var size: Double

    var isHealthy: Bool { status == "normal" }
}

/// Un dossier partagé.
struct SynoShare: Codable, Identifiable, Hashable, Sendable {
    var name: String
    var desc: String?
    var uuid: String?
    var volPath: String?
    var isUSBShare: Bool
    /// DSM renvoie tantôt un booléen, tantôt l'objet de chiffrement lui-même :
    /// seule la présence compte à l'écran.
    var encryption: Bool
    var enableRecycleBin: Bool

    var id: String { uuid ?? name }

    enum CodingKeys: String, CodingKey {
        case name, desc, uuid, encryption
        case volPath = "vol_path"
        case isUSBShare = "is_usb_share"
        case enableRecycleBin = "enable_recycle_bin"
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        name = (try? c.decode(String.self, forKey: .name)) ?? "—"
        desc = try c.decodeIfPresent(String.self, forKey: .desc)
        uuid = try c.decodeIfPresent(String.self, forKey: .uuid)
        volPath = try c.decodeIfPresent(String.self, forKey: .volPath)
        isUSBShare = (try? c.decode(Bool.self, forKey: .isUSBShare)) ?? false
        encryption = Self.flag(try? c.decodeIfPresent(JSONValue.self, forKey: .encryption))
        enableRecycleBin = Self.flag(try? c.decodeIfPresent(JSONValue.self, forKey: .enableRecycleBin))
    }

    /// Un drapeau DSM : booléen, chaîne « yes », ou objet non vide.
    private static func flag(_ value: JSONValue?) -> Bool {
        guard let value else { return false }
        if let boolean = value.boolValue { return boolean }
        if let object = value.objectValue { return !object.isEmpty }
        if let text = value.stringValue {
            return ["yes", "true", "1", "on"].contains(text.lowercased())
        }
        return false
    }

    func matches(_ query: String) -> Bool {
        guard !query.isEmpty else { return true }
        return name.lowercased().contains(query)
            || (desc?.lowercased().contains(query) ?? false)
    }
}

/// Réponse de `GET /synology/{id}/services`.
///
/// `reason` porte l'explication quand DSM refuse : selon la version, l'API
/// existe mais renvoie une erreur 103 au lieu d'une liste.
struct SynoServicesResponse: Codable, Sendable {
    var services: [SynoService]
    var reason: String?

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        services = (try? c.decode([SynoService].self, forKey: .services)) ?? []
        reason = try c.decodeIfPresent(String.self, forKey: .reason)
    }
}

struct SynoService: Codable, Identifiable, Hashable, Sendable {
    var id: String
    var name: String?
    var enabled: Bool
    var status: String?
    var packagename: String?

    enum CodingKeys: String, CodingKey {
        case id, name, enabled, status, packagename
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = (try? c.decode(String.self, forKey: .id)) ?? UUID().uuidString
        name = try c.decodeIfPresent(String.self, forKey: .name)
        enabled = (try? c.decode(Bool.self, forKey: .enabled)) ?? false
        status = try c.decodeIfPresent(String.self, forKey: .status)
        packagename = try c.decodeIfPresent(String.self, forKey: .packagename)
    }

    var label: String { name ?? id }
}

/// Réponse de `GET /synology/{id}/access` : qui peut entrer, qui est entré.
struct SynoAccess: Codable, Sendable {
    var users: [SynoUser]
    var connections: [SynoConnection]
    var usersReason: String?
    var connectionsReason: String?

    enum CodingKeys: String, CodingKey {
        case users, connections
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        // Chaque bloc est lui-même enveloppé par le collecteur, avec sa propre
        // explication en cas de refus de DSM.
        let userBlock = try? c.decode(UserBlock.self, forKey: .users)
        let connectionBlock = try? c.decode(ConnectionBlock.self, forKey: .connections)
        users = userBlock?.users ?? []
        usersReason = userBlock?.reason
        connections = connectionBlock?.connections ?? []
        connectionsReason = connectionBlock?.reason
    }

    private struct UserBlock: Decodable {
        var users: [SynoUser] = []
        var reason: String?

        init(from decoder: Decoder) throws {
            let c = try decoder.container(keyedBy: CodingKeys.self)
            users = (try? c.decode([SynoUser].self, forKey: .users)) ?? []
            reason = try c.decodeIfPresent(String.self, forKey: .reason)
        }

        enum CodingKeys: String, CodingKey { case users, reason }
    }

    private struct ConnectionBlock: Decodable {
        var connections: [SynoConnection] = []
        var reason: String?

        init(from decoder: Decoder) throws {
            let c = try decoder.container(keyedBy: CodingKeys.self)
            connections = (try? c.decode([SynoConnection].self, forKey: .connections)) ?? []
            reason = try c.decodeIfPresent(String.self, forKey: .reason)
        }

        enum CodingKeys: String, CodingKey { case connections, reason }
    }

    var admins: [SynoUser] { users.filter(\.admin) }
}

struct SynoUser: Codable, Identifiable, Hashable, Sendable {
    var name: String
    var description: String?
    var email: String?
    var expired: String?
    var admin: Bool

    var id: String { name }

    enum CodingKeys: String, CodingKey {
        case name, description, email, expired, admin
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        name = (try? c.decode(String.self, forKey: .name)) ?? "—"
        description = try c.decodeIfPresent(String.self, forKey: .description)
        email = try c.decodeIfPresent(String.self, forKey: .email)
        expired = try c.decodeIfPresent(String.self, forKey: .expired)
        admin = (try? c.decode(Bool.self, forKey: .admin)) ?? false
    }

    /// DSM renvoie « now » pour un compte désactivé, « normal » pour un compte
    /// valide — un vocabulaire qui ne se devine pas.
    var isDisabled: Bool { expired == "now" }
}

struct SynoConnection: Codable, Identifiable, Hashable, Sendable {
    var who: String?
    var from: String
    var type: String
    var descr: String?
    var time: String?

    var id: String { "\(from)-\(type)-\(time ?? "")" }

    enum CodingKeys: String, CodingKey {
        case who, from, type, descr, time
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        who = try c.decodeIfPresent(String.self, forKey: .who)
        from = (try? c.decode(String.self, forKey: .from)) ?? "—"
        type = (try? c.decode(String.self, forKey: .type)) ?? "—"
        descr = try c.decodeIfPresent(String.self, forKey: .descr)
        time = try c.decodeIfPresent(String.self, forKey: .time)
    }

    /// Un montage NFS n'a pas d'utilisateur : le champ revient vide.
    var user: String {
        let trimmed = who?.trimmingCharacters(in: .whitespaces) ?? ""
        return trimmed.isEmpty ? "anonyme" : trimmed
    }

    var detail: String? {
        let trimmed = descr?.trimmingCharacters(in: .whitespaces) ?? ""
        return trimmed.isEmpty || trimmed == "-" ? nil : trimmed
    }
}

/// Réponse de `GET /synology/{id}/tasks` : le planificateur de DSM.
struct SynoTasksResponse: Codable, Sendable {
    var tasks: [SynoTask]
    var reason: String?

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        tasks = (try? c.decode([SynoTask].self, forKey: .tasks)) ?? []
        reason = try c.decodeIfPresent(String.self, forKey: .reason)
    }
}

struct SynoTask: Codable, Identifiable, Hashable, Sendable {
    let id: Int
    var name: String
    var owner: String?
    var type: String?
    var enabled: Bool
    var schedule: String?
    /// Tantôt une date « 2026-08-19 05:00 », tantôt un déclencheur « bootup » :
    /// DSM mélange les deux dans le même champ, on le garde tel quel.
    var nextRun: String?
    var lastRun: String?
    var lastStatus: String?
    var canRun: Bool
    var canEdit: Bool

    enum CodingKeys: String, CodingKey {
        case id, name, owner, type, enabled, schedule
        case nextRun = "next_run"
        case lastRun = "last_run"
        case lastStatus = "last_status"
        case canRun = "can_run"
        case canEdit = "can_edit"
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = (try? c.decode(Int.self, forKey: .id)) ?? 0
        name = (try? c.decode(String.self, forKey: .name)) ?? "—"
        owner = try c.decodeIfPresent(String.self, forKey: .owner)
        type = try c.decodeIfPresent(String.self, forKey: .type)
        enabled = (try? c.decode(Bool.self, forKey: .enabled)) ?? false
        schedule = try c.decodeIfPresent(String.self, forKey: .schedule)
        nextRun = try c.decodeIfPresent(String.self, forKey: .nextRun)
        lastRun = try c.decodeIfPresent(String.self, forKey: .lastRun)
        lastStatus = try c.decodeIfPresent(String.self, forKey: .lastStatus)
        canRun = (try? c.decode(Bool.self, forKey: .canRun)) ?? false
        canEdit = (try? c.decode(Bool.self, forKey: .canEdit)) ?? false
    }

    var typeLabel: String {
        switch type {
        case "script": "Script"
        case "event_script": "Au démarrage"
        case "custom": "Système"
        case "service": "Service"
        default: type ?? "Tâche"
        }
    }

    var lastSucceeded: Bool? {
        guard let lastStatus else { return nil }
        return lastStatus.lowercased() == "success" || lastStatus == "0"
    }

    func matches(_ query: String) -> Bool {
        guard !query.isEmpty else { return true }
        return name.lowercased().contains(query)
            || (owner?.lowercased().contains(query) ?? false)
    }
}

/// Corps de `POST /synology/{id}/tasks`.
struct SynoTaskPayload: Encodable, Sendable {
    var taskID: Int
    var action: String

    enum CodingKeys: String, CodingKey {
        case action
        case taskID = "task_id"
    }
}

// MARK: - Paquets

/// Réponse de `GET /synology/{id}/packages` : ce qui est installé, ce que le
/// catalogue propose en plus, et la raison quand DSM refuse de répondre.
struct SynoPackagesResponse: Codable, Sendable {
    var packages: [SynoPackage]
    var updates: [SynoPackageUpdate]
    /// Version d'API qui a fini par répondre — utile pour diagnostiquer un DSM
    /// qui négocie mal ses propres API.
    var api: String?
    var reason: String?

    enum CodingKeys: String, CodingKey {
        case packages, updates, api, reason
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        packages = (try? c.decode([SynoPackage].self, forKey: .packages)) ?? []
        updates = (try? c.decode([SynoPackageUpdate].self, forKey: .updates)) ?? []
        api = try c.decodeIfPresent(String.self, forKey: .api)
        reason = try c.decodeIfPresent(String.self, forKey: .reason)
    }

    /// Index des mises à jour par identifiant de paquet : une seule lecture
    /// pour toutes les lignes de la liste.
    var updatesByID: [String: SynoPackageUpdate] {
        Dictionary(updates.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
    }
}

struct SynoPackage: Codable, Identifiable, Hashable, Sendable {
    var id: String
    var name: String
    var version: String?
    var status: String?
    var description: String?
    var startable: Bool
    var removable: Bool

    enum CodingKeys: String, CodingKey {
        case id, name, version, status, description, startable, removable
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = (try? c.decode(String.self, forKey: .id)) ?? UUID().uuidString
        name = (try? c.decode(String.self, forKey: .name)) ?? id
        version = try c.decodeIfPresent(String.self, forKey: .version)
        status = try c.decodeIfPresent(String.self, forKey: .status)
        description = try c.decodeIfPresent(String.self, forKey: .description)
        startable = (try? c.decode(Bool.self, forKey: .startable)) ?? true
        removable = (try? c.decode(Bool.self, forKey: .removable)) ?? true
    }

    /// DSM emploie « running » ou « start » selon les versions pour un paquet
    /// en cours d'exécution.
    var isRunning: Bool {
        let state = (status ?? "").lowercased()
        return state == "running" || state == "start"
    }

    var statusLabel: String { status ?? (isRunning ? "running" : "stopped") }

    func matches(_ query: String) -> Bool {
        guard !query.isEmpty else { return true }
        return [name, id, description]
            .compactMap { $0?.lowercased() }
            .contains { $0.contains(query) }
    }
}

/// Une mise à jour proposée par le catalogue Synology pour un paquet installé.
struct SynoPackageUpdate: Codable, Identifiable, Hashable, Sendable {
    var id: String
    var name: String
    var version: String?
    var installedVersion: String?
    /// Mise à jour de sécurité : Synology la distingue du reste du catalogue.
    var security: Bool
    var changelog: String?

    enum CodingKeys: String, CodingKey {
        case id, name, version, security, changelog
        case installedVersion = "installed_version"
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = (try? c.decode(String.self, forKey: .id)) ?? UUID().uuidString
        name = (try? c.decode(String.self, forKey: .name)) ?? id
        version = try c.decodeIfPresent(String.self, forKey: .version)
        installedVersion = try c.decodeIfPresent(String.self, forKey: .installedVersion)
        security = (try? c.decode(Bool.self, forKey: .security)) ?? false
        changelog = try c.decodeIfPresent(String.self, forKey: .changelog)
    }

    /// « 1.2.3 → 1.2.4 » — la version d'avant et celle qui attend.
    var transition: String {
        [installedVersion ?? "?", version ?? "?"].joined(separator: " → ")
    }
}

/// Corps de `POST /synology/{id}/package`.
struct SynoPackageActionPayload: Encodable, Sendable {
    var packageID: String
    var action: String

    enum CodingKeys: String, CodingKey {
        case action
        case packageID = "package_id"
    }
}

/// Corps de `POST /synology/{id}/package/upgrade`.
struct SynoPackageUpgradePayload: Encodable, Sendable {
    var packageID: String

    enum CodingKeys: String, CodingKey {
        case packageID = "package_id"
    }
}

/// Corps de `POST /synology/{id}/packages/upgrade-all`.
struct SynoUpgradeAllPayload: Encodable, Sendable {
    var packageIDs: [String]?

    enum CodingKeys: String, CodingKey {
        case packageIDs = "package_ids"
    }
}

/// Réponse de `POST /synology/{id}/packages/upgrade-all` : ce qui est parti et
/// ce que DSM a refusé, paquet par paquet.
struct SynoUpgradeAllResult: Decodable, Sendable {
    var ok: Bool
    var done: [String]
    var errors: [Failure]
    var detail: String?

    struct Failure: Decodable, Hashable, Sendable {
        var packageID: String
        var error: String

        enum CodingKeys: String, CodingKey {
            case error
            case packageID = "package_id"
        }

        init(from decoder: Decoder) throws {
            let c = try decoder.container(keyedBy: CodingKeys.self)
            packageID = (try? c.decode(String.self, forKey: .packageID)) ?? "?"
            error = (try? c.decode(String.self, forKey: .error)) ?? "échec"
        }
    }

    enum CodingKeys: String, CodingKey {
        case ok, done, errors, detail
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        ok = (try? c.decode(Bool.self, forKey: .ok)) ?? false
        done = (try? c.decode([String].self, forKey: .done)) ?? []
        errors = (try? c.decode([Failure].self, forKey: .errors)) ?? []
        detail = try c.decodeIfPresent(String.self, forKey: .detail)
    }

    /// Le compte rendu affiché après l'opération, échecs compris.
    var report: String {
        if let detail, !detail.isEmpty { return detail }
        var lines = ["\(Format.plural(done.count, "paquet")) mis à jour\(done.count > 1 ? "s" : "")."]
        if done.isEmpty { lines = ["Aucun paquet mis à jour."] }
        if !errors.isEmpty {
            lines.append("Échecs :\n" + errors.map { "\($0.packageID) — \($0.error)" }
                .prefix(5).joined(separator: "\n"))
        }
        return lines.joined(separator: "\n\n")
    }
}

// MARK: - Mise à jour DSM

/// Réponse de `GET /synology/{id}/dsm-update` : le système DSM lui-même.
struct SynoDSMUpdate: Decodable, Hashable, Sendable {
    var current: String?
    var available: Bool
    var version: String?
    /// « reboot », « none », … : ce que l'installation exigera du NAS.
    var reboot: String?
    var type: String?
    var download: Download?
    var autoUpdate: Bool?
    var canDownload: Bool
    var canInstall: Bool
    var reason: String?

    struct Download: Decodable, Hashable, Sendable {
        var status: String?
        var percent: Double?
        var finished: Bool

        enum CodingKeys: String, CodingKey {
            case status, percent, finished
        }

        init(from decoder: Decoder) throws {
            let c = try decoder.container(keyedBy: CodingKeys.self)
            status = try c.decodeIfPresent(String.self, forKey: .status)
            // La progression arrive tantôt en nombre, tantôt en chaîne selon
            // la version de DSM.
            if let number = try? c.decode(Double.self, forKey: .percent) {
                percent = number
            } else if let text = try? c.decode(String.self, forKey: .percent) {
                percent = Double(text)
            } else {
                percent = nil
            }
            finished = (try? c.decode(Bool.self, forKey: .finished)) ?? false
        }
    }

    enum CodingKeys: String, CodingKey {
        case current, available, version, reboot, type, download, reason
        case autoUpdate = "auto_update"
        case canDownload = "can_download"
        case canInstall = "can_install"
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        current = try c.decodeIfPresent(String.self, forKey: .current)
        available = (try? c.decode(Bool.self, forKey: .available)) ?? false
        version = try c.decodeIfPresent(String.self, forKey: .version)
        reboot = try c.decodeIfPresent(String.self, forKey: .reboot)
        type = try c.decodeIfPresent(String.self, forKey: .type)
        download = (try? c.decode(Download.self, forKey: .download))
        autoUpdate = try c.decodeIfPresent(Bool.self, forKey: .autoUpdate)
        canDownload = (try? c.decode(Bool.self, forKey: .canDownload)) ?? false
        canInstall = (try? c.decode(Bool.self, forKey: .canInstall)) ?? false
        reason = try c.decodeIfPresent(String.self, forKey: .reason)
    }

    /// « critical », « security », « important »… traduit pour l'écran.
    var typeLabel: String? {
        guard let type, !type.isEmpty else { return nil }
        return switch type.lowercased() {
        case "security": "mise à jour de sécurité"
        case "critical": "mise à jour critique"
        case "important": "mise à jour importante"
        case "normal", "latest": "mise à jour courante"
        default: "mise à jour \(type)"
        }
    }

    /// DSM annonce « none » quand aucun redémarrage n'est nécessaire.
    var requiresReboot: Bool {
        guard let reboot, !reboot.isEmpty else { return false }
        return reboot.lowercased() != "none"
    }

    var isDownloaded: Bool { download?.finished ?? false }
}

/// Réponse de `POST /synology/{id}/dsm-update/{step}`.
struct SynoDSMStepResult: Decodable, Sendable {
    var ok: Bool
    var step: String?

    enum CodingKeys: String, CodingKey {
        case ok, step
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        ok = (try? c.decode(Bool.self, forKey: .ok)) ?? false
        step = try c.decodeIfPresent(String.self, forKey: .step)
    }
}

/// Les deux étapes d'une mise à jour DSM, dans l'ordre où on les enchaîne.
enum SynoDSMStep: String, CaseIterable, Identifiable, Sendable {
    case download, install

    var id: String { rawValue }

    var label: String { self == .download ? "Télécharger" : "Installer" }
}
