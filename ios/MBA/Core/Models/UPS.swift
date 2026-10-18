import Foundation
import SwiftUI

/// Réponse de `GET /ups/overview` : les serveurs NUT suivis, leurs onduleurs
/// et la synthèse du parc.
///
/// L'API (api/app/routers/ups.py) aplatit la ligne `hosts` de chaque serveur et
/// y joint le dernier échantillon publié par le collecteur NUT
/// (api/app/collectors/nut.py) : `devices` (inventaire), `info` (état global),
/// `live` (métriques numériques à plat, clefs `ups.<device>.<champ>`) et
/// `collect` (fraîcheur de la collecte). Endpoint strictement en lecture.
struct UPSOverview: Decodable, Sendable {
    var ups: [UPSHost]
    var summary: UPSSummary

    init(ups: [UPSHost] = [], summary: UPSSummary = UPSSummary()) {
        self.ups = ups
        self.summary = summary
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        ups = (try? c.decode([UPSHost].self, forKey: .ups)) ?? []
        summary = (try? c.decode(UPSSummary.self, forKey: .summary)) ?? UPSSummary()
    }

    enum CodingKeys: String, CodingKey {
        case ups, summary
    }
}

/// Synthèse du parc (`summary` de `GET /ups/overview`).
struct UPSSummary: Decodable, Sendable {
    var hostsTotal: Int
    var hostsOnline: Int
    var hostsOffline: Int
    var devices: Int
    /// Comptes par état résolu (« OL », « OB », « LB »…).
    var states: [String: Int]
    /// Pire état du parc, comme `global_state` du collecteur NUT.
    var worstState: UPSState
    var loadAvg: Double?
    var chargeAvg: Double?

    enum CodingKeys: String, CodingKey {
        case devices, states
        case hostsTotal = "hosts_total"
        case hostsOnline = "hosts_online"
        case hostsOffline = "hosts_offline"
        case worstState = "worst_state"
        case loadAvg = "load_avg"
        case chargeAvg = "charge_avg"
    }

    init() {
        hostsTotal = 0
        hostsOnline = 0
        hostsOffline = 0
        devices = 0
        states = [:]
        worstState = .unknown
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        hostsTotal = (try? c.decode(Int.self, forKey: .hostsTotal)) ?? 0
        hostsOnline = (try? c.decode(Int.self, forKey: .hostsOnline)) ?? 0
        hostsOffline = (try? c.decode(Int.self, forKey: .hostsOffline)) ?? 0
        devices = (try? c.decode(Int.self, forKey: .devices)) ?? 0
        states = (try? c.decode([String: Int].self, forKey: .states)) ?? [:]
        worstState = (try? c.decode(UPSState.self, forKey: .worstState)) ?? .unknown
        loadAvg = try? c.decode(Double.self, forKey: .loadAvg)
        chargeAvg = try? c.decode(Double.self, forKey: .chargeAvg)
    }
}

/// Un serveur NUT : sa ligne `hosts` à plat, ses onduleurs et sa collecte.
struct UPSHost: Decodable, Identifiable, Sendable {
    /// Ligne `hosts` (id, nom, statut…) fondue dans le même objet JSON.
    var host: Host
    var devices: [UPSDevice]
    var info: UPSInfo
    /// Dernier échantillon numérique du bus (clefs `ups.<device>.<champ>`).
    var live: [String: Double]
    var collect: UPSCollectState

    var id: Int { host.id }
    var name: String { host.name }

    init(from decoder: Decoder) throws {
        host = try Host(from: decoder)
        let c = try decoder.container(keyedBy: CodingKeys.self)
        devices = (try? c.decode([UPSDevice].self, forKey: .devices)) ?? []
        info = (try? c.decode(UPSInfo.self, forKey: .info)) ?? UPSInfo()
        live = (try? c.decode([String: Double].self, forKey: .live)) ?? [:]
        collect = (try? c.decode(UPSCollectState.self, forKey: .collect)) ?? UPSCollectState()
    }

    enum CodingKeys: String, CodingKey {
        case devices, info, live, collect
    }
}

/// `info` du collecteur NUT : serveur joint et état global des onduleurs.
struct UPSInfo: Decodable, Sendable {
    var server: String?
    var deviceCount: Int
    var status: UPSState

    enum CodingKeys: String, CodingKey {
        case server, status
        case deviceCount = "device_count"
    }

    init() {
        server = nil
        deviceCount = 0
        status = .unknown
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        server = try? c.decode(String.self, forKey: .server)
        deviceCount = (try? c.decode(Int.self, forKey: .deviceCount)) ?? 0
        status = (try? c.decode(UPSState.self, forKey: .status)) ?? .unknown
    }
}

/// État de collecte d'un serveur NUT (`collect` de `GET /ups/overview`) :
/// fraîcheur du dernier échantillon, santé du worker, dernière erreur.
struct UPSCollectState: Decodable, Sendable {
    var status: HostStatus
    var lastSeen: Date?
    var lastError: String?
    /// Âge du dernier échantillon, en secondes.
    var sampleAgeS: Double?
    /// Vrai tant que l'échantillon a moins de trois cycles de collecte.
    var fresh: Bool
    var pollInterval: Double
    var failStreak: Int?
    var polling: Bool

    enum CodingKeys: String, CodingKey {
        case status, fresh, polling
        case lastSeen = "last_seen"
        case lastError = "last_error"
        case sampleAgeS = "sample_age_s"
        case pollInterval = "poll_interval"
        case failStreak = "fail_streak"
    }

    init() {
        status = .unknown
        fresh = false
        pollInterval = 60
        polling = false
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        status = (try? c.decode(HostStatus.self, forKey: .status)) ?? .unknown
        lastSeen = try? c.decode(Date.self, forKey: .lastSeen)
        lastError = try? c.decode(String.self, forKey: .lastError)
        sampleAgeS = try? c.decode(Double.self, forKey: .sampleAgeS)
        fresh = (try? c.decode(Bool.self, forKey: .fresh)) ?? false
        pollInterval = (try? c.decode(Double.self, forKey: .pollInterval)) ?? 60
        failStreak = try? c.decode(Int.self, forKey: .failStreak)
        polling = (try? c.decode(Bool.self, forKey: .polling)) ?? false
    }
}

/// Un onduleur vu par un serveur NUT (`devices[]` du collecteur).
struct UPSDevice: Decodable, Identifiable, Hashable, Sendable {
    var name: String
    /// Description libre saisie dans NUT.
    var deviceDescription: String?
    var model: String?
    var mfr: String?
    var serial: String?
    /// Chaîne d'état brute de NUT, par exemple « OL CHRG » ou « OB LB ».
    var status: String?
    /// Pire drapeau déjà calculé par le collecteur (`worst_flag`).
    var state: UPSState
    var charge: Double?
    var chargeLow: Double?
    /// Charge électrique du convertisseur, en %.
    var load: Double?
    /// Autonomie restante estimée, en secondes.
    var runtime: Double?
    var runtimeLow: Double?
    var inputVoltage: Double?
    var outputVoltage: Double?
    var power: Double?
    var temperature: Double?

    var id: String { name }

    enum CodingKeys: String, CodingKey {
        case name, model, mfr, serial, status, state
        case deviceDescription = "description"
        case charge, load, runtime, power, temperature
        case chargeLow = "charge_low"
        case runtimeLow = "runtime_low"
        case inputVoltage = "input_voltage"
        case outputVoltage = "output_voltage"
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        name = (try? c.decode(String.self, forKey: .name)) ?? "—"
        deviceDescription = try? c.decode(String.self, forKey: .deviceDescription)
        model = try? c.decode(String.self, forKey: .model)
        mfr = try? c.decode(String.self, forKey: .mfr)
        serial = try? c.decode(String.self, forKey: .serial)
        status = try? c.decode(String.self, forKey: .status)
        state = (try? c.decode(UPSState.self, forKey: .state)) ?? .unknown
        charge = try? c.decode(Double.self, forKey: .charge)
        chargeLow = try? c.decode(Double.self, forKey: .chargeLow)
        load = try? c.decode(Double.self, forKey: .load)
        runtime = try? c.decode(Double.self, forKey: .runtime)
        runtimeLow = try? c.decode(Double.self, forKey: .runtimeLow)
        inputVoltage = try? c.decode(Double.self, forKey: .inputVoltage)
        outputVoltage = try? c.decode(Double.self, forKey: .outputVoltage)
        power = try? c.decode(Double.self, forKey: .power)
        temperature = try? c.decode(Double.self, forKey: .temperature)
    }

    // MARK: - État

    /// L'état à afficher : le drapeau publié par le collecteur s'il est connu,
    /// sinon le pire drapeau recalculé depuis la chaîne brute — même logique
    /// que `displayState()` de la console web, elle-même adossée à `worstFlag`.
    var resolvedState: UPSState {
        state == .unknown ? UPSState.worstFlag(status ?? "") : state
    }

    /// Libellé d'état : « Secteur », « Sur batterie », « Batterie basse »…
    var displayState: String { resolvedState.displayState }

    /// Couleur d'état (Palette) : ok, warn, danger ou idle.
    var stateColor: Color { resolvedState.color }

    // MARK: - Valeurs formatées

    /// Autonomie restante, via `Format.duration` (« 2 h 15 min »).
    var runtimeText: String { Format.duration(runtime) }

    /// Couleur de batterie : basse = mauvais (logique inverse des jauges
    /// d'occupation) — ≤ 20 % danger, ≤ 50 % warn, sinon ok.
    var chargeColor: Color {
        guard let charge, charge.isFinite else { return Palette.idle }
        if charge <= 20 { return Palette.danger }
        if charge <= 50 { return Palette.warn }
        return Palette.ok
    }

    /// Couleur de charge électrique : haute = mauvaise (sévérité usuelle) —
    /// ≥ 90 % danger, ≥ 75 % warn, sinon ok.
    var loadColor: Color {
        guard let load, load.isFinite else { return Palette.idle }
        if load >= 90 { return Palette.danger }
        if load >= 75 { return Palette.warn }
        return Palette.ok
    }

    // MARK: - Temps réel

    /// Clef temps réel plate publiée par le collecteur : `ups.<device>.<champ>`
    /// (charge, load, runtime, input_voltage, output_voltage, power,
    /// temperature…), lisible via `LiveStore.sample(for:)` /
    /// `LiveStore.metric(_:for:)`.
    static func liveKey(_ champ: String, device: String) -> String {
        "ups.\(device).\(champ)"
    }

    /// Valeur live de ce onduleur dans l'échantillon de son hôte.
    func live(_ champ: String, in sample: [String: JSONValue]) -> Double? {
        sample[Self.liveKey(champ, device: name)]?.doubleValue
    }
}

/// État d'un onduleur : les drapeaux de `ups.status` (« OL », « OB LB »…),
/// réduits au pire par `worstFlag` comme le collecteur NUT.
enum UPSState: String, Codable, Sendable {
    /// Sur secteur.
    case line = "OL"
    /// Sur batterie.
    case onBattery = "OB"
    /// Batterie basse.
    case lowBattery = "LB"
    /// Extinction forcée (FSD).
    case forcedShutdown = "FSD"
    /// Drapeaux bénins : en charge, en décharge, battement, prêt.
    case charging = "CHRG"
    case discharging = "DISCHRG"
    case healthy = "HB"
    case ready = "READY"
    /// Drapeau inconnu, absent ou illisible.
    case unknown

    init(flag: String) {
        self = UPSState(rawValue: flag.uppercased()) ?? .unknown
    }

    init(from decoder: Decoder) throws {
        let raw = (try? decoder.singleValueContainer().decode(String.self)) ?? ""
        self = UPSState(flag: raw)
    }

    // MARK: - worstFlag (collecteur NUT)

    /// Rangs des drapeaux, comme `FLAG_RANK` de api/app/collectors/nut.py :
    /// les drapeaux bénins valent 0, l'inconnu 1, OB 2, LB 3, FSD 4.
    private static let flagRank: [String: Int] = [
        "OL": 0, "HB": 0, "CHRG": 0, "DISCHRG": 0, "READY": 0,
        "OB": 2, "LB": 3, "FSD": 4,
    ]

    /// `UNKNOWN_RANK` côté serveur : pire que « tout va bien », mieux que
    /// « sur batterie ».
    private static let unknownRank = 1

    /// Reprend `worst_flag` du collecteur NUT : pire drapeau d'une chaîne
    /// d'état (« OL LB » → `lowBattery`, « » → `unknown`). Un drapeau absent
    /// de la table (RB, BYPASS…) compte comme `unknown`.
    static func worstFlag(_ status: String) -> UPSState {
        let flags = status.split(whereSeparator: \.isWhitespace).map { $0.uppercased() }
        guard let worst = flags.max(by: { (flagRank[$0] ?? unknownRank) < (flagRank[$1] ?? unknownRank) })
        else { return .unknown }
        return flagRank[worst] != nil ? UPSState(flag: worst) : .unknown
    }

    // MARK: - Affichage

    /// L'état tel qu'on l'affiche — la logique `worstFlag` du collecteur NUT,
    /// où OL et les drapeaux bénins (HB, CHRG, DISCHRG, READY) passent pour
    /// « Secteur » : « Secteur » (ok), « Sur batterie » (warn),
    /// « Batterie basse » / « Extinction forcée » (danger),
    /// « Inconnu » (idle).
    var displayState: String {
        switch self {
        case .line, .healthy, .charging, .discharging, .ready: "Secteur"
        case .onBattery: "Sur batterie"
        case .lowBattery: "Batterie basse"
        case .forcedShutdown: "Extinction forcée"
        case .unknown: "Inconnu"
        }
    }

    /// Couleur associée (Palette) : ok, warn, danger, idle.
    var color: Color {
        switch self {
        case .line, .healthy, .charging, .discharging, .ready: Palette.ok
        case .onBattery: Palette.warn
        case .lowBattery, .forcedShutdown: Palette.danger
        case .unknown: Palette.idle
        }
    }
}
