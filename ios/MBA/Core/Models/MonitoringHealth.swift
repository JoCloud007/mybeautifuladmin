import Foundation
import SwiftUI

/// Modèles du moteur de santé (`GET /monitoring/health*`, api/app/health.py).
///
/// Le moteur persiste ses constats dans la table `health_findings` et publie
/// des compteurs plats `health.*` dans l'hypertable. Ces types sont partagés
/// entre l'écran Monitoring (onglets Logs, Montages, Processus), la tuile
/// « Santé » du tableau de bord et les fiches d'hôte : une seule déclaration,
/// donc un seul décodage tolérant.

// MARK: - Familles et sévérités

/// Les quatre familles de constats du moteur (`FAMILIES` côté API).
enum HealthFamily: String, CaseIterable, Identifiable, Sendable {
    case log, mount, process, backup

    var id: String { rawValue }

    var label: String {
        switch self {
        case .log: "Journal"
        case .mount: "Montages"
        case .process: "Processus"
        case .backup: "Sauvegardes"
        }
    }

    var symbol: String {
        switch self {
        case .log: "text.alignleft"
        case .mount: "externaldrive"
        case .process: "cpu"
        case .backup: "archivebox"
        }
    }

    /// Libellé d'une famille telle que le serveur l'écrit dans une ligne de
    /// constat — une famille inconnue garde son nom brut plutôt que « — ».
    static func label(for raw: String?) -> String {
        guard let raw, !raw.isEmpty else { return Format.placeholder }
        return HealthFamily(rawValue: raw)?.label ?? raw
    }
}

/// Sévérité d'un constat santé : trois niveaux, comme `SEVERITIES` côté API.
enum HealthSeverity: String, CaseIterable, Identifiable, Sendable {
    case critical, warning, info

    var id: String { rawValue }

    var label: String {
        switch self {
        case .critical: "critique"
        case .warning: "avertissement"
        case .info: "information"
        }
    }

    var symbol: String {
        switch self {
        case .critical: "exclamationmark.octagon.fill"
        case .warning: "exclamationmark.triangle.fill"
        case .info: "info.circle.fill"
        }
    }

    var color: Color {
        switch self {
        case .critical: Palette.danger
        case .warning: Palette.warn
        case .info: Color.accentColor
        }
    }

    static func resolved(_ raw: String?) -> HealthSeverity {
        HealthSeverity(rawValue: raw ?? "") ?? .info
    }
}

// MARK: - Vue d'ensemble (GET /monitoring/health)

/// Synthèse du parc : score moyen, constats actifs par sévérité.
///
/// C'est le seul bloc dont la tuile « Santé » du tableau de bord a besoin —
/// `avgScore` et `critical`.
struct HealthSummary: Decodable, Sendable {
    var hosts: Int
    var hostsScored: Int
    var worstScore: Double?
    var avgScore: Double?
    var activeFindings: Int
    var critical: Int
    var warning: Int
    var days: Int

    enum CodingKeys: String, CodingKey {
        case hosts, critical, warning, days
        case hostsScored = "hosts_scored"
        case worstScore = "worst_score"
        case avgScore = "avg_score"
        case activeFindings = "active_findings"
    }

    init(avgScore: Double? = nil, critical: Int = 0) {
        hosts = 0
        hostsScored = 0
        worstScore = nil
        self.avgScore = avgScore
        activeFindings = 0
        self.critical = critical
        warning = 0
        days = 7
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        hosts = (try? c.decode(Int.self, forKey: .hosts)) ?? 0
        hostsScored = (try? c.decode(Int.self, forKey: .hostsScored)) ?? 0
        worstScore = try? c.decode(Double.self, forKey: .worstScore)
        avgScore = try? c.decode(Double.self, forKey: .avgScore)
        activeFindings = (try? c.decode(Int.self, forKey: .activeFindings)) ?? 0
        critical = (try? c.decode(Int.self, forKey: .critical)) ?? 0
        warning = (try? c.decode(Int.self, forKey: .warning)) ?? 0
        days = (try? c.decode(Int.self, forKey: .days)) ?? 7
    }
}

/// Réponse de `GET /monitoring/health` : scores par hôte, constats par famille,
/// top signatures et synthèse.
struct HealthOverview: Decodable, Sendable {
    var hosts: [HealthHostScore]
    var families: [String: HealthFamilyCounts]
    var topSignatures: [HealthSignature]
    var summary: HealthSummary

    enum CodingKeys: String, CodingKey {
        case hosts, families, summary
        case topSignatures = "top_signatures"
    }

    init(hosts: [HealthHostScore] = [], families: [String: HealthFamilyCounts] = [:],
         topSignatures: [HealthSignature] = [], summary: HealthSummary = HealthSummary()) {
        self.hosts = hosts
        self.families = families
        self.topSignatures = topSignatures
        self.summary = summary
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        hosts = (try? c.decode([HealthHostScore].self, forKey: .hosts)) ?? []
        families = (try? c.decode([String: HealthFamilyCounts].self, forKey: .families)) ?? [:]
        topSignatures = (try? c.decode([HealthSignature].self, forKey: .topSignatures)) ?? []
        summary = (try? c.decode(HealthSummary.self, forKey: .summary)) ?? HealthSummary()
    }

    /// Compteurs d'une famille, dans l'ordre canonique du moteur.
    var orderedFamilies: [(family: HealthFamily, counts: HealthFamilyCounts)] {
        HealthFamily.allCases.compactMap { family in
            guard let counts = families[family.rawValue] else { return nil }
            return (family, counts)
        }
    }

    func counts(_ family: HealthFamily) -> HealthFamilyCounts {
        families[family.rawValue] ?? HealthFamilyCounts()
    }
}

/// Score santé d'un hôte (`hosts[]` de `GET /monitoring/health`).
struct HealthHostScore: Decodable, Identifiable, Hashable, Sendable {
    var hostID: Int
    var name: String
    var status: HostStatus
    var score: Double?
    var updated: String?

    var id: Int { hostID }

    enum CodingKeys: String, CodingKey {
        case name, status, score, updated
        case hostID = "host_id"
    }

    init(hostID: Int, name: String, status: HostStatus = .unknown,
         score: Double? = nil, updated: String? = nil) {
        self.hostID = hostID
        self.name = name
        self.status = status
        self.score = score
        self.updated = updated
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        hostID = (try? c.decode(Int.self, forKey: .hostID)) ?? 0
        name = (try? c.decode(String.self, forKey: .name)) ?? "Machine \(hostID)"
        status = (try? c.decode(HostStatus.self, forKey: .status)) ?? .unknown
        score = try? c.decode(Double.self, forKey: .score)
        updated = try? c.decode(String.self, forKey: .updated)
    }
}

/// Compteurs d'une famille (`families.<clé>`).
struct HealthFamilyCounts: Decodable, Sendable {
    var critical: Int
    var warning: Int
    var info: Int
    var total: Int

    enum CodingKeys: String, CodingKey {
        case critical, warning, info, total
    }

    init(critical: Int = 0, warning: Int = 0, info: Int = 0, total: Int = 0) {
        self.critical = critical
        self.warning = warning
        self.info = info
        self.total = total
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        critical = (try? c.decode(Int.self, forKey: .critical)) ?? 0
        warning = (try? c.decode(Int.self, forKey: .warning)) ?? 0
        info = (try? c.decode(Int.self, forKey: .info)) ?? 0
        total = (try? c.decode(Int.self, forKey: .total)) ?? (critical + warning + info)
    }
}

/// Entrée de `top_signatures` : une signature agrégée sur la période.
struct HealthSignature: Decodable, Identifiable, Hashable, Sendable {
    var signature: String
    var family: String
    var severity: HealthSeverity
    var occurrences: Int
    var lines: Int
    var lastSeen: Date?

    var id: String { "\(family):\(signature)" }

    enum CodingKeys: String, CodingKey {
        case signature, family, severity, occurrences, lines
        case lastSeen = "last_seen"
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        signature = (try? c.decode(String.self, forKey: .signature)) ?? Format.placeholder
        family = (try? c.decode(String.self, forKey: .family)) ?? ""
        severity = HealthSeverity.resolved(try? c.decode(String.self, forKey: .severity))
        occurrences = (try? c.decode(Int.self, forKey: .occurrences)) ?? 0
        lines = (try? c.decode(Int.self, forKey: .lines)) ?? 0
        lastSeen = try? c.decode(Date.self, forKey: .lastSeen)
    }
}

// MARK: - Constats (GET /monitoring/health/findings)

/// Un constat du moteur de santé — ligne `health_findings` enrichie du nom de
/// l'hôte par l'API.
struct HealthFinding: Decodable, Identifiable, Hashable, Sendable {
    var id: Int
    var time: Date?
    var hostID: Int?
    var hostName: String?
    var family: String
    var signature: String
    var severity: HealthSeverity
    var title: String
    var detail: String?
    var sourceRef: String?
    var count: Int
    var firstSeen: Date?
    var lastSeen: Date?
    var resolvedAt: Date?
    var acknowledgedAt: Date?

    /// Clé stable : l'hypertable peut porter deux lignes du même `id` à deux
    /// instants différents (upsert applicatif sur `(host_id, signature)`).
    var key: String { "\(id):\(time?.timeIntervalSince1970 ?? 0)" }

    var familyLabel: String { HealthFamily.label(for: family) }
    var isActive: Bool { resolvedAt == nil }
    var isAcknowledged: Bool { acknowledgedAt != nil }

    enum CodingKeys: String, CodingKey {
        case id, time, family, signature, severity, title, detail, count
        case hostID = "host_id"
        case hostName = "host_name"
        case sourceRef = "source_ref"
        case firstSeen = "first_seen"
        case lastSeen = "last_seen"
        case resolvedAt = "resolved_at"
        case acknowledgedAt = "acknowledged_at"
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = (try? c.decode(Int.self, forKey: .id)) ?? 0
        time = try? c.decode(Date.self, forKey: .time)
        hostID = try? c.decode(Int.self, forKey: .hostID)
        hostName = try? c.decode(String.self, forKey: .hostName)
        family = (try? c.decode(String.self, forKey: .family)) ?? ""
        signature = (try? c.decode(String.self, forKey: .signature)) ?? Format.placeholder
        severity = HealthSeverity.resolved(try? c.decode(String.self, forKey: .severity))
        title = (try? c.decode(String.self, forKey: .title)) ?? signature
        detail = try? c.decode(String.self, forKey: .detail)
        sourceRef = try? c.decode(String.self, forKey: .sourceRef)
        count = (try? c.decode(Int.self, forKey: .count)) ?? 1
        firstSeen = try? c.decode(Date.self, forKey: .firstSeen)
        lastSeen = try? c.decode(Date.self, forKey: .lastSeen)
        resolvedAt = try? c.decode(Date.self, forKey: .resolvedAt)
        acknowledgedAt = try? c.decode(Date.self, forKey: .acknowledgedAt)
    }
}

/// Réponse paginée de `GET /monitoring/health/findings`.
struct HealthFindingsPage: Decodable, Sendable {
    var findings: [HealthFinding]
    var total: Int
    var limit: Int
    var offset: Int

    enum CodingKeys: String, CodingKey {
        case findings, total, limit, offset
    }

    init(findings: [HealthFinding] = [], total: Int = 0, limit: Int = 0, offset: Int = 0) {
        self.findings = findings
        self.total = total
        self.limit = limit
        self.offset = offset
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        findings = (try? c.decode([HealthFinding].self, forKey: .findings)) ?? []
        total = (try? c.decode(Int.self, forKey: .total)) ?? findings.count
        limit = (try? c.decode(Int.self, forKey: .limit)) ?? findings.count
        offset = (try? c.decode(Int.self, forKey: .offset)) ?? 0
    }
}

/// Filtres de la liste des constats — mêmes paramètres que la route.
struct HealthFindingFilters: Equatable, Sendable {
    var host: Int?
    var family: HealthFamily?
    var severity: HealthSeverity?
    var active: Bool = true
    var days: Int = 7

    /// Périodes proposées par la console web (`FINDING_DAYS`).
    static let periods = [1, 7, 30, 90, 180]

    var query: [String: String?] {
        [
            "host": host.map(String.init),
            "family": family?.rawValue,
            "severity": severity?.rawValue,
            "active": active ? "true" : "false",
            "days": String(days),
            "limit": "200",
        ]
    }
}

// MARK: - Montages (GET /monitoring/health/mounts)

/// État d'un montage réseau testé par la sonde : OK, STALE (handle périmé) ou KO.
enum MountState: String, Sendable {
    case ok = "OK"
    case stale = "STALE"
    case ko = "KO"

    init(raw: String?) {
        switch (raw ?? "").uppercased() {
        case "OK": self = .ok
        case "STALE": self = .stale
        default: self = .ko
        }
    }

    var label: String { rawValue }

    var color: Color {
        switch self {
        case .ok: Palette.ok
        case .stale: Palette.warn
        case .ko: Palette.danger
        }
    }

    var symbol: String {
        switch self {
        case .ok: "checkmark.circle.fill"
        case .stale: "clock.badge.exclamationmark"
        case .ko: "xmark.octagon.fill"
        }
    }
}

/// Un montage suivi (`mounts[]` de `GET /monitoring/health/mounts`).
struct HealthMount: Decodable, Identifiable, Hashable, Sendable {
    var mount: String
    var fstype: String?
    var device: String?
    var status: String
    var error: String?
    var consecutiveKo: Int
    var okRatio7d: Double?
    var score: Double?
    var lastOk: Date?
    var lastKo: Date?
    var percent: Double?

    var id: String { mount }

    var state: MountState { MountState(raw: status) }

    /// Métrique de score publiée par le moteur (`health.mount_score.<point>`).
    /// Le nom doit rester compatible avec la grammaire acceptée par
    /// `/monitoring/series` (`[A-Za-z0-9._/-]`), sinon toute la requête part en
    /// 400 : un point de montage exotique est donc ignoré.
    var scoreMetric: String? {
        guard !mount.isEmpty,
              mount.allSatisfy({ $0.isLetter || $0.isNumber || "._/-".contains($0) })
        else { return nil }
        return "health.mount_score.\(mount)"
    }

    /// Ratio de réussite sur 7 jours, en pourcentage.
    var okRatioPercent: Double? { okRatio7d.map { $0 * 100 } }

    enum CodingKeys: String, CodingKey {
        case mount, fstype, device, status, error, score, percent
        case consecutiveKo = "consecutive_ko"
        case okRatio7d = "ok_ratio_7d"
        case lastOk = "last_ok"
        case lastKo = "last_ko"
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        mount = (try? c.decode(String.self, forKey: .mount)) ?? Format.placeholder
        fstype = try? c.decode(String.self, forKey: .fstype)
        device = try? c.decode(String.self, forKey: .device)
        status = (try? c.decode(String.self, forKey: .status)) ?? "KO"
        error = try? c.decode(String.self, forKey: .error)
        consecutiveKo = (try? c.decode(Int.self, forKey: .consecutiveKo)) ?? 0
        okRatio7d = try? c.decode(Double.self, forKey: .okRatio7d)
        score = try? c.decode(Double.self, forKey: .score)
        lastOk = try? c.decode(Date.self, forKey: .lastOk)
        lastKo = try? c.decode(Date.self, forKey: .lastKo)
        percent = try? c.decode(Double.self, forKey: .percent)
    }
}

/// Réponse de `GET /monitoring/health/mounts`.
struct HealthMountsReport: Decodable, Sendable {
    var hosts: [HealthMountHost]
    var summary: HealthMountTotals

    enum CodingKeys: String, CodingKey {
        case hosts, summary
    }

    init(hosts: [HealthMountHost] = [], summary: HealthMountTotals = HealthMountTotals()) {
        self.hosts = hosts
        self.summary = summary
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        hosts = (try? c.decode([HealthMountHost].self, forKey: .hosts)) ?? []
        summary = (try? c.decode(HealthMountTotals.self, forKey: .summary)) ?? HealthMountTotals()
    }
}

struct HealthMountTotals: Decodable, Sendable {
    var mounts: Int
    var ko: Int
    var stale: Int

    enum CodingKeys: String, CodingKey {
        case mounts, ko, stale
    }

    init(mounts: Int = 0, ko: Int = 0, stale: Int = 0) {
        self.mounts = mounts
        self.ko = ko
        self.stale = stale
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        mounts = (try? c.decode(Int.self, forKey: .mounts)) ?? 0
        ko = (try? c.decode(Int.self, forKey: .ko)) ?? 0
        stale = (try? c.decode(Int.self, forKey: .stale)) ?? 0
    }
}

/// Un hôte et ses montages suivis (`hosts[]` de `/monitoring/health/mounts`).
struct HealthMountHost: Decodable, Identifiable, Sendable {
    var hostID: Int
    var hostName: String
    var status: HostStatus
    var mounts: [HealthMount]
    var summary: MountSummary

    var id: Int { hostID }

    struct MountSummary: Decodable, Sendable {
        var mounts: Int
        var ko: Int
        var worstScore: Double?

        enum CodingKeys: String, CodingKey {
            case mounts, ko
            case worstScore = "worst_score"
        }

        init(mounts: Int = 0, ko: Int = 0, worstScore: Double? = nil) {
            self.mounts = mounts
            self.ko = ko
            self.worstScore = worstScore
        }

        init(from decoder: Decoder) throws {
            let c = try decoder.container(keyedBy: CodingKeys.self)
            mounts = (try? c.decode(Int.self, forKey: .mounts)) ?? 0
            ko = (try? c.decode(Int.self, forKey: .ko)) ?? 0
            worstScore = try? c.decode(Double.self, forKey: .worstScore)
        }
    }

    enum CodingKeys: String, CodingKey {
        case status, mounts, summary
        case hostID = "host_id"
        case hostName = "host_name"
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        hostID = (try? c.decode(Int.self, forKey: .hostID)) ?? 0
        hostName = (try? c.decode(String.self, forKey: .hostName)) ?? "Machine \(hostID)"
        status = (try? c.decode(HostStatus.self, forKey: .status)) ?? .unknown
        mounts = (try? c.decode([HealthMount].self, forKey: .mounts)) ?? []
        summary = (try? c.decode(MountSummary.self, forKey: .summary)) ?? MountSummary()
    }
}

// MARK: - Sauvegardes (GET /monitoring/health/backups)

/// Verdict d'une tâche de sauvegarde — les mêmes quatre états que la console
/// web : `ok` → OK, `late` → LATE, `failed` → FAILED, `unknown` → NEVER.
enum HealthBackupStatus: String, Sendable {
    case ok, late, failed, unknown

    init(raw: String?) {
        self = HealthBackupStatus(rawValue: (raw ?? "").lowercased()) ?? .unknown
    }

    var badge: String {
        switch self {
        case .ok: "OK"
        case .late: "LATE"
        case .failed: "FAILED"
        case .unknown: "NEVER"
        }
    }

    var color: Color {
        switch self {
        case .ok: Palette.ok
        case .late: Palette.warn
        case .failed: Palette.danger
        case .unknown: Palette.idle
        }
    }
}

/// Une tâche de sauvegarde suivie pour un hôte.
struct HealthBackupTask: Decodable, Identifiable, Hashable, Sendable {
    var key: String
    var label: String
    var source: String?
    /// Dernier succès connu, en secondes epoch (le serveur envoie un flottant).
    var lastSuccess: Double?
    var ageHours: Double?
    var rpoHours: Double?
    var status: HealthBackupStatus

    var id: String { key }

    var lastSuccessDate: Date? {
        lastSuccess.map { Date(timeIntervalSince1970: $0) }
    }

    /// Retard sur le RPO, en heures — nil quand la tâche est dans les temps.
    var rpoOverrunHours: Double? {
        guard status != .ok, status != .failed,
              let age = ageHours, let rpo = rpoHours, age > rpo else { return nil }
        return age - rpo
    }

    enum CodingKeys: String, CodingKey {
        case key, label, source, status
        case lastSuccess = "last_success"
        case ageHours = "age_hours"
        case rpoHours = "rpo_hours"
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        key = (try? c.decode(String.self, forKey: .key)) ?? Format.placeholder
        label = (try? c.decode(String.self, forKey: .label)) ?? key
        source = try? c.decode(String.self, forKey: .source)
        lastSuccess = try? c.decode(Double.self, forKey: .lastSuccess)
        ageHours = try? c.decode(Double.self, forKey: .ageHours)
        rpoHours = try? c.decode(Double.self, forKey: .rpoHours)
        status = HealthBackupStatus(raw: try? c.decode(String.self, forKey: .status))
    }
}

/// Compteurs par état pour un hôte (ou pour le parc).
struct HealthBackupCounts: Decodable, Sendable {
    var failed: Int
    var late: Int
    var ok: Int
    var unknown: Int

    enum CodingKeys: String, CodingKey {
        case failed, late, ok, unknown
    }

    init(failed: Int = 0, late: Int = 0, ok: Int = 0, unknown: Int = 0) {
        self.failed = failed
        self.late = late
        self.ok = ok
        self.unknown = unknown
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        failed = (try? c.decode(Int.self, forKey: .failed)) ?? 0
        late = (try? c.decode(Int.self, forKey: .late)) ?? 0
        ok = (try? c.decode(Int.self, forKey: .ok)) ?? 0
        unknown = (try? c.decode(Int.self, forKey: .unknown)) ?? 0
    }

    var total: Int { failed + late + ok + unknown }
}

/// Réponse de `GET /monitoring/health/backups`.
struct HealthBackupsReport: Decodable, Sendable {
    var hosts: [HealthBackupHost]
    var findings: [HealthFinding]
    var summary: HealthBackupCounts

    enum CodingKeys: String, CodingKey {
        case hosts, findings, summary
    }

    init(hosts: [HealthBackupHost] = [], findings: [HealthFinding] = [],
         summary: HealthBackupCounts = HealthBackupCounts()) {
        self.hosts = hosts
        self.findings = findings
        self.summary = summary
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        hosts = (try? c.decode([HealthBackupHost].self, forKey: .hosts)) ?? []
        findings = (try? c.decode([HealthFinding].self, forKey: .findings)) ?? []
        summary = (try? c.decode(HealthBackupCounts.self, forKey: .summary)) ?? HealthBackupCounts()
    }
}

/// Chaîne de sauvegarde d'un hôte : RPO applicable, tâches et constats.
struct HealthBackupHost: Decodable, Identifiable, Sendable {
    var hostID: Int
    var hostName: String
    var status: HostStatus
    var rpoHours: Double
    var tasks: [HealthBackupTask]
    var findings: [HealthFinding]
    var summary: HealthBackupCounts

    var id: Int { hostID }

    enum CodingKeys: String, CodingKey {
        case status, tasks, findings, summary
        case hostID = "host_id"
        case hostName = "host_name"
        case rpoHours = "rpo_hours"
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        hostID = (try? c.decode(Int.self, forKey: .hostID)) ?? 0
        hostName = (try? c.decode(String.self, forKey: .hostName)) ?? "Machine \(hostID)"
        status = (try? c.decode(HostStatus.self, forKey: .status)) ?? .unknown
        rpoHours = (try? c.decode(Double.self, forKey: .rpoHours)) ?? 24
        tasks = (try? c.decode([HealthBackupTask].self, forKey: .tasks)) ?? []
        findings = (try? c.decode([HealthFinding].self, forKey: .findings)) ?? []
        summary = (try? c.decode(HealthBackupCounts.self, forKey: .summary)) ?? HealthBackupCounts()
    }
}

// MARK: - Processus (GET /monitoring/health/processes)

/// Un processus suspect relevé par la sonde (`d_state` / `zombies`).
struct HealthProcess: Decodable, Identifiable, Hashable, Sendable {
    var pid: Int
    var ppid: Int
    var wchan: String
    /// Temps écoulé depuis le lancement, en secondes (`ps etimes`).
    var etimes: Double
    var stat: String
    var comm: String

    var id: Int { pid }

    var isZombie: Bool { stat.uppercased().hasPrefix("Z") }
    var isUninterruptibleWait: Bool { stat.uppercased().hasPrefix("D") }

    enum CodingKeys: String, CodingKey {
        case pid, ppid, wchan, etimes, stat, comm
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        pid = (try? c.decode(Int.self, forKey: .pid)) ?? 0
        ppid = (try? c.decode(Int.self, forKey: .ppid)) ?? 0
        wchan = (try? c.decode(String.self, forKey: .wchan)) ?? ""
        etimes = (try? c.decode(Double.self, forKey: .etimes)) ?? 0
        stat = (try? c.decode(String.self, forKey: .stat)) ?? ""
        comm = (try? c.decode(String.self, forKey: .comm)) ?? Format.placeholder
    }
}

/// Réponse de `GET /monitoring/health/processes`.
struct HealthProcessesReport: Decodable, Sendable {
    var hosts: [HealthProcessHost]
    var findings: [HealthFinding]
    var summary: HealthProcessSummary

    enum CodingKeys: String, CodingKey {
        case hosts, findings, summary
    }

    init(hosts: [HealthProcessHost] = [], findings: [HealthFinding] = [],
         summary: HealthProcessSummary = HealthProcessSummary()) {
        self.hosts = hosts
        self.findings = findings
        self.summary = summary
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        hosts = (try? c.decode([HealthProcessHost].self, forKey: .hosts)) ?? []
        findings = (try? c.decode([HealthFinding].self, forKey: .findings)) ?? []
        summary = (try? c.decode(HealthProcessSummary.self, forKey: .summary)) ?? HealthProcessSummary()
    }
}

struct HealthProcessSummary: Decodable, Sendable {
    var dState: Int
    var zombies: Int
    var hostsWithSuspects: Int
    var findings: Int

    enum CodingKeys: String, CodingKey {
        case dState = "d_state"
        case zombies
        case hostsWithSuspects = "hosts_with_suspects"
        case findings
    }

    init(dState: Int = 0, zombies: Int = 0, hostsWithSuspects: Int = 0, findings: Int = 0) {
        self.dState = dState
        self.zombies = zombies
        self.hostsWithSuspects = hostsWithSuspects
        self.findings = findings
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        dState = (try? c.decode(Int.self, forKey: .dState)) ?? 0
        zombies = (try? c.decode(Int.self, forKey: .zombies)) ?? 0
        hostsWithSuspects = (try? c.decode(Int.self, forKey: .hostsWithSuspects)) ?? 0
        findings = (try? c.decode(Int.self, forKey: .findings)) ?? 0
    }
}

/// Suspects processus d'un hôte au dernier passage de sonde, avec les pics 24 h.
struct HealthProcessHost: Decodable, Identifiable, Sendable {
    var hostID: Int
    var hostName: String
    var sampled: Date?
    var dState: [HealthProcess]
    var zombies: [HealthProcess]
    var dStateCount: Int
    var zombieCount: Int
    var dStatePeak24h: Double?
    var zombiePeak24h: Double?

    var id: Int { hostID }

    /// Le plus ancien d'abord : un processus bloqué depuis dix minutes inquiète
    /// plus qu'un processus bloqué depuis deux secondes.
    var suspects: [HealthProcess] {
        dState.sorted { $0.etimes > $1.etimes }
    }

    /// Vrai quand le compte courant atteint le pic des 24 dernières heures.
    var isAtDailyPeak: Bool {
        guard let peak = dStatePeak24h, peak > 0 else { return false }
        return Double(dStateCount) >= peak
    }

    struct ZombieGroup: Identifiable, Sendable {
        let ppid: Int
        let count: Int
        let comms: [String]
        var id: Int { ppid }
    }

    /// Zombies regroupés par processus parent : dix zombies du même parent sont
    /// un seul problème, pas dix.
    var zombiesByParent: [ZombieGroup] {
        var counts: [Int: Int] = [:]
        var names: [Int: [String]] = [:]
        for zombie in zombies {
            counts[zombie.ppid, default: 0] += 1
            guard !zombie.comm.isEmpty else { continue }
            var known = names[zombie.ppid] ?? []
            if !known.contains(zombie.comm) { known.append(zombie.comm) }
            names[zombie.ppid] = known
        }
        return counts.keys.sorted().map { ppid in
            ZombieGroup(ppid: ppid, count: counts[ppid] ?? 0, comms: names[ppid] ?? [])
        }
    }

    enum CodingKeys: String, CodingKey {
        case sampled, zombies
        case hostID = "host_id"
        case hostName = "host_name"
        case dState = "d_state"
        case dStateCount = "d_state_count"
        case zombieCount = "zombie_count"
        case dStatePeak24h = "d_state_peak_24h"
        case zombiePeak24h = "zombie_peak_24h"
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        hostID = (try? c.decode(Int.self, forKey: .hostID)) ?? 0
        hostName = (try? c.decode(String.self, forKey: .hostName)) ?? "Machine \(hostID)"
        // `sampled` est un epoch flottant (bus), pas une date ISO.
        if let epoch = try? c.decode(Double.self, forKey: .sampled) {
            sampled = Date(timeIntervalSince1970: epoch)
        } else {
            sampled = try? c.decode(Date.self, forKey: .sampled)
        }
        dState = (try? c.decode([HealthProcess].self, forKey: .dState)) ?? []
        zombies = (try? c.decode([HealthProcess].self, forKey: .zombies)) ?? []
        dStateCount = (try? c.decode(Int.self, forKey: .dStateCount)) ?? dState.count
        zombieCount = (try? c.decode(Int.self, forKey: .zombieCount)) ?? zombies.count
        dStatePeak24h = try? c.decode(Double.self, forKey: .dStatePeak24h)
        zombiePeak24h = try? c.decode(Double.self, forKey: .zombiePeak24h)
    }
}
