import Foundation
import SwiftUI

/// Réponse de `GET /checks` : tous les checks, leur dernier état par cible et
/// le résumé Nagios (api/app/routers/checks.py).
struct CheckListResponse: Decodable, Sendable {
    var checks: [Check]
    var summary: CheckSummary

    init(checks: [Check] = [], summary: CheckSummary = CheckSummary()) {
        self.checks = checks
        self.summary = summary
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        checks = (try? c.decode([Check].self, forKey: .checks)) ?? []
        summary = (try? c.decode(CheckSummary.self, forKey: .summary)) ?? CheckSummary()
    }

    enum CodingKeys: String, CodingKey {
        case checks, summary
    }
}

/// Comptes par état sur l'ensemble des résultats (`summary` de `GET /checks`).
struct CheckSummary: Decodable, Sendable {
    var ok: Int
    var warning: Int
    var critical: Int
    var unknown: Int

    init() {
        ok = 0
        warning = 0
        critical = 0
        unknown = 0
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        ok = (try? c.decode(Int.self, forKey: .ok)) ?? 0
        warning = (try? c.decode(Int.self, forKey: .warning)) ?? 0
        critical = (try? c.decode(Int.self, forKey: .critical)) ?? 0
        unknown = (try? c.decode(Int.self, forKey: .unknown)) ?? 0
    }

    enum CodingKeys: String, CodingKey {
        case ok, warning, critical, unknown
    }
}

/// Un check façon Nagios : intégré (`builtin`) ou personnalisé (`custom`),
/// exécuté en SSH à intervalle régulier sur ses cibles.
struct Check: Decodable, Identifiable, Hashable, Sendable {
    var id: Int
    var name: String
    /// Famille d'affichage : mount, process, backup, log, service, disk,
    /// network, material, ups, custom.
    var family: String
    /// `builtin` (désactivable, non supprimable) ou `custom`.
    var kind: String
    /// Clé stable d'un check intégré.
    var builtinKey: String?
    /// Commande SSH (custom) ; paramètres JSON (builtin).
    var command: String?
    /// `all` (tous les hôtes) ou `hosts` (liste explicite).
    var hostMode: String
    var hostIDs: [Int]
    var intervalS: Int
    var timeoutS: Int
    /// Regex sur la sortie : présence → WARNING / CRITICAL.
    var warnPattern: String?
    var critPattern: String?
    var notify: Bool
    var enabled: Bool
    var createdAt: Date?
    /// Pire état de ses résultats courants.
    var state: CheckState
    /// Dernier résultat par cible (`result_key`), triés du pire au meilleur.
    var results: [CheckResult]

    enum CodingKeys: String, CodingKey {
        case id, name, family, kind, command, notify, enabled, state, results
        case builtinKey = "builtin_key"
        case hostMode = "host_mode"
        case hostIDs = "host_ids"
        case intervalS = "interval_s"
        case timeoutS = "timeout_s"
        case warnPattern = "warn_pattern"
        case critPattern = "crit_pattern"
        case createdAt = "created_at"
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = (try? c.decode(Int.self, forKey: .id)) ?? 0
        name = (try? c.decode(String.self, forKey: .name)) ?? "—"
        family = (try? c.decode(String.self, forKey: .family)) ?? "custom"
        kind = (try? c.decode(String.self, forKey: .kind)) ?? "custom"
        builtinKey = try? c.decode(String.self, forKey: .builtinKey)
        command = try? c.decode(String.self, forKey: .command)
        hostMode = (try? c.decode(String.self, forKey: .hostMode)) ?? "all"
        hostIDs = (try? c.decode([Int].self, forKey: .hostIDs)) ?? []
        intervalS = (try? c.decode(Int.self, forKey: .intervalS)) ?? 60
        timeoutS = (try? c.decode(Int.self, forKey: .timeoutS)) ?? 10
        warnPattern = try? c.decode(String.self, forKey: .warnPattern)
        critPattern = try? c.decode(String.self, forKey: .critPattern)
        notify = (try? c.decode(Bool.self, forKey: .notify)) ?? true
        enabled = (try? c.decode(Bool.self, forKey: .enabled)) ?? true
        createdAt = try? c.decode(Date.self, forKey: .createdAt)
        state = (try? c.decode(CheckState.self, forKey: .state)) ?? .unknown
        results = (try? c.decode([CheckResult].self, forKey: .results)) ?? []
    }

    var isBuiltin: Bool { kind == "builtin" }

    /// « Tous les hôtes » ou « N hôte(s) ».
    var hostModeLabel: String {
        hostMode == "hosts" ? "\(hostIDs.count) hôte(s)" : "Tous les hôtes"
    }

    /// Périodicité, via `Format.duration`.
    var intervalText: String { Format.duration(Double(intervalS)) }
}

/// Un résultat de check : le dernier état connu pour une cible
/// (`result_key` = « host-<id> » ou « all »).
struct CheckResult: Decodable, Identifiable, Hashable, Sendable {
    var resultKey: String
    var hostID: Int?
    var hostName: String?
    var state: CheckState
    var output: String
    var durationMS: Double?
    var time: Date?

    var id: String { resultKey }

    enum CodingKeys: String, CodingKey {
        case state, output, time
        case resultKey = "result_key"
        case hostID = "host_id"
        case hostName = "host_name"
        case durationMS = "duration_ms"
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        resultKey = (try? c.decode(String.self, forKey: .resultKey)) ?? "all"
        hostID = try? c.decode(Int.self, forKey: .hostID)
        hostName = try? c.decode(String.self, forKey: .hostName)
        state = (try? c.decode(CheckState.self, forKey: .state)) ?? .unknown
        output = (try? c.decode(String.self, forKey: .output)) ?? ""
        durationMS = try? c.decode(Double.self, forKey: .durationMS)
        if let date = try? c.decode(Date.self, forKey: .time) {
            time = date
        } else if let epoch = try? c.decode(Double.self, forKey: .time) {
            time = Date(timeIntervalSince1970: epoch > 10_000_000_000 ? epoch / 1000 : epoch)
        } else {
            time = nil
        }
    }

    /// Durée d'exécution, via `Format.duration`.
    var durationText: String { Format.duration(durationMS.map { $0 / 1000 }) }
}

/// État d'un check ou d'un résultat, comme `_classify` côté serveur.
enum CheckState: String, Codable, Sendable {
    case ok, warning, critical, unknown

    init(from decoder: Decoder) throws {
        let raw = (try? decoder.singleValueContainer().decode(String.self)) ?? ""
        self = CheckState(raw: raw)
    }

    init(raw: String) {
        self = CheckState(rawValue: raw.lowercased()) ?? .unknown
    }

    var label: String {
        switch self {
        case .ok: "OK"
        case .warning: "Avertissement"
        case .critical: "Critique"
        case .unknown: "Inconnu"
        }
    }

    var color: Color {
        switch self {
        case .ok: Palette.ok
        case .warning: Palette.warn
        case .critical: Palette.danger
        case .unknown: Palette.idle
        }
    }

    /// Ordre Nagios (`STATE_ORDER` côté serveur) : critique d'abord.
    var severityOrder: Int {
        switch self {
        case .critical: 0
        case .warning: 1
        case .unknown: 2
        case .ok: 3
        }
    }
}

/// Réponse de `GET /checks/{id}/history` : points horodatés par cible.
struct CheckHistoryResponse: Decodable, Sendable {
    var range: String
    var history: [Point]

    struct Point: Decodable, Hashable, Sendable {
        /// Horodatage epoch (extract(epoch FROM time) côté SQL).
        var t: Double
        var resultKey: String
        var state: CheckState
        var durationMS: Double?

        enum CodingKeys: String, CodingKey {
            case t, state
            case resultKey = "result_key"
            case durationMS = "duration_ms"
        }

        init(from decoder: Decoder) throws {
            let c = try decoder.container(keyedBy: CodingKeys.self)
            t = (try? c.decode(Double.self, forKey: .t)) ?? 0
            resultKey = (try? c.decode(String.self, forKey: .resultKey)) ?? "all"
            state = (try? c.decode(CheckState.self, forKey: .state)) ?? .unknown
            durationMS = try? c.decode(Double.self, forKey: .durationMS)
        }

        var date: Date { Date(timeIntervalSince1970: t) }
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        range = (try? c.decode(String.self, forKey: .range)) ?? "24h"
        history = (try? c.decode([Point].self, forKey: .history)) ?? []
    }

    enum CodingKeys: String, CodingKey {
        case range, history
    }
}

/// Réponse de `POST /checks/{id}/run` : résultats de l'exécution immédiate.
struct CheckRunResponse: Decodable, Sendable {
    var results: [CheckResult]

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        results = (try? c.decode([CheckResult].self, forKey: .results)) ?? []
    }

    enum CodingKeys: String, CodingKey {
        case results
    }
}

/// Réponse de `POST /checks/{id}/ack` : cible acquittée et durée.
struct CheckAckResponse: Decodable, Sendable {
    /// « all » ou la cible acquittée.
    var acked: String
    var hours: Double

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        acked = (try? c.decode(String.self, forKey: .acked)) ?? "all"
        hours = (try? c.decode(Double.self, forKey: .hours)) ?? 0
    }

    enum CodingKeys: String, CodingKey {
        case acked, hours
    }
}

/// Réponse de `POST /checks/preview` : sortie d'une commande test, sans
/// sauvegarder le check.
struct CheckPreviewResult: Decodable, Sendable {
    var exitCode: Int
    var output: String
    var state: CheckState

    enum CodingKeys: String, CodingKey {
        case output, state
        case exitCode = "exit_code"
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        exitCode = (try? c.decode(Int.self, forKey: .exitCode)) ?? -1
        output = (try? c.decode(String.self, forKey: .output)) ?? ""
        state = (try? c.decode(CheckState.self, forKey: .state)) ?? .unknown
    }
}

/// Corps de `POST /checks` et `PATCH /checks/{id}` : un check à créer ou à
/// modifier. Les champs `nil` sont omis de l'encodage (le PATCH est partiel).
struct CheckDraft: Encodable, Sendable {
    var name: String?
    var command: String?
    var hostMode: String?
    var hostIDs: [Int]?
    var intervalS: Int?
    var timeoutS: Int?
    var warnPattern: String?
    var critPattern: String?
    var notify: Bool?
    var enabled: Bool?

    enum CodingKeys: String, CodingKey {
        case name, command, notify, enabled
        case hostMode = "host_mode"
        case hostIDs = "host_ids"
        case intervalS = "interval_s"
        case timeoutS = "timeout_s"
        case warnPattern = "warn_pattern"
        case critPattern = "crit_pattern"
    }

    /// Brouillon de création : une commande SSH, sinon les valeurs par défaut
    /// de l'API (intervalle 60 s, timeout 10 s, tous les hôtes, notification).
    init(name: String? = nil, command: String? = nil, hostMode: String? = nil,
         hostIDs: [Int]? = nil, intervalS: Int? = nil, timeoutS: Int? = nil,
         warnPattern: String? = nil, critPattern: String? = nil,
         notify: Bool? = nil, enabled: Bool? = nil) {
        self.name = name
        self.command = command
        self.hostMode = hostMode
        self.hostIDs = hostIDs
        self.intervalS = intervalS
        self.timeoutS = timeoutS
        self.warnPattern = warnPattern
        self.critPattern = critPattern
        self.notify = notify
        self.enabled = enabled
    }
}
