import Foundation
import SwiftUI

/// Réponse de `GET /ubiquiti/{id}/devices` : les équipements du contrôleur
/// UniFi (api/app/routers/ubiquiti.py).
///
/// L'API joint le snapshot du collecteur (api/app/collectors/ubiquiti.py) et
/// injecte les mesures temps réel du bus (`ubiquiti.device.<id>.*`) dans les
/// champs `live_*` de chaque équipement.
struct UbiquitiDevicesResponse: Decodable, Sendable {
    var devices: [UbiquitiDevice]
    var info: UbiquitiInfo
    var errors: [UbiquitiDeviceError]

    init(devices: [UbiquitiDevice] = [], info: UbiquitiInfo = UbiquitiInfo(),
         errors: [UbiquitiDeviceError] = []) {
        self.devices = devices
        self.info = info
        self.errors = errors
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        devices = (try? c.decode([UbiquitiDevice].self, forKey: .devices)) ?? []
        info = (try? c.decode(UbiquitiInfo.self, forKey: .info)) ?? UbiquitiInfo()
        errors = (try? c.decode([UbiquitiDeviceError].self, forKey: .errors)) ?? []
    }

    enum CodingKeys: String, CodingKey {
        case devices, info, errors
    }
}

/// Synthèse du site (`info` du snapshot UniFi).
struct UbiquitiInfo: Decodable, Sendable {
    var devicesTotal: Int
    var devicesAdopted: Int
    var devicesPending: Int
    var devicesDisconnected: Int
    var devicesUpgradable: Int
    var clientsTotal: Int
    var guestsTotal: Int
    var siteName: String?
    var cloudMode: Bool

    enum CodingKeys: String, CodingKey {
        case devicesTotal = "devices_total"
        case devicesAdopted = "devices_adopted"
        case devicesPending = "devices_pending"
        case devicesDisconnected = "devices_disconnected"
        case devicesUpgradable = "devices_upgradable"
        case clientsTotal = "clients_total"
        case guestsTotal = "guests_total"
        case siteName = "site_name"
        case cloudMode = "cloud_mode"
    }

    init() {
        devicesTotal = 0
        devicesAdopted = 0
        devicesPending = 0
        devicesDisconnected = 0
        devicesUpgradable = 0
        clientsTotal = 0
        guestsTotal = 0
        cloudMode = false
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        devicesTotal = (try? c.decode(Int.self, forKey: .devicesTotal)) ?? 0
        devicesAdopted = (try? c.decode(Int.self, forKey: .devicesAdopted)) ?? 0
        devicesPending = (try? c.decode(Int.self, forKey: .devicesPending)) ?? 0
        devicesDisconnected = (try? c.decode(Int.self, forKey: .devicesDisconnected)) ?? 0
        devicesUpgradable = (try? c.decode(Int.self, forKey: .devicesUpgradable)) ?? 0
        clientsTotal = (try? c.decode(Int.self, forKey: .clientsTotal)) ?? 0
        guestsTotal = (try? c.decode(Int.self, forKey: .guestsTotal)) ?? 0
        siteName = try? c.decode(String.self, forKey: .siteName)
        cloudMode = (try? c.decode(Bool.self, forKey: .cloudMode)) ?? false
    }
}

/// Un équipement UniFi (point d'accès, switch, passerelle, Dream Machine).
struct UbiquitiDevice: Decodable, Identifiable, Hashable, Sendable {
    var id: String
    var name: String
    var mac: String?
    /// Type court UniFi : `uap`, `usw`, `ugw`, `udm`…
    var type: String
    var model: String?
    var version: String?
    /// État UniFi : `1` = connecté, tout autre valeur = déconnecté.
    var state: Int
    var adopted: Bool?
    var upgradable: Bool?
    var cpu: Double?
    var mem: Double?
    var uptime: Double?
    var clients: Double?
    var guests: Double?
    var satisfaction: Double?
    var ip: String?
    /// Mesures temps réel injectées par l'API depuis le bus
    /// (clefs `ubiquiti.device.<id>.cpu|mem|clients|score`).
    var liveCpu: Double?
    var liveMem: Double?
    var liveClients: Double?
    var liveScore: Double?

    enum CodingKeys: String, CodingKey {
        case id, name, mac, type, model, version, state
        case adopted, upgradable, cpu, mem, uptime, clients, guests, satisfaction, ip
        case liveCpu = "live_cpu"
        case liveMem = "live_mem"
        case liveClients = "live_clients"
        case liveScore = "live_score"
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = (try? c.decode(String.self, forKey: .id)) ?? ""
        name = (try? c.decode(String.self, forKey: .name)) ?? "—"
        mac = try? c.decode(String.self, forKey: .mac)
        type = (try? c.decode(String.self, forKey: .type)) ?? "unknown"
        model = try? c.decode(String.self, forKey: .model)
        version = try? c.decode(String.self, forKey: .version)
        state = (try? c.decode(Int.self, forKey: .state)) ?? 0
        adopted = try? c.decode(Bool.self, forKey: .adopted)
        upgradable = try? c.decode(Bool.self, forKey: .upgradable)
        cpu = try? c.decode(Double.self, forKey: .cpu)
        mem = try? c.decode(Double.self, forKey: .mem)
        uptime = try? c.decode(Double.self, forKey: .uptime)
        clients = try? c.decode(Double.self, forKey: .clients)
        guests = try? c.decode(Double.self, forKey: .guests)
        satisfaction = try? c.decode(Double.self, forKey: .satisfaction)
        ip = try? c.decode(String.self, forKey: .ip)
        liveCpu = try? c.decode(Double.self, forKey: .liveCpu)
        liveMem = try? c.decode(Double.self, forKey: .liveMem)
        liveClients = try? c.decode(Double.self, forKey: .liveClients)
        liveScore = try? c.decode(Double.self, forKey: .liveScore)
    }

    // MARK: - État

    /// `state == 1` : l'équipement est connecté au contrôleur.
    var isConnected: Bool { state == 1 }

    /// « Connecté » / « Déconnecté ».
    var displayState: String { isConnected ? "Connecté" : "Déconnecté" }

    /// Type en capitales pour l'affichage (« UAP », « USW »…).
    var typeLabel: String { type.uppercased() }

    /// Icône par type : uap (point d'accès Wi-Fi), usw (switch), ugw
    /// (passerelle), udm (Dream Machine) ; le reste en antenne générique.
    var symbol: String {
        switch type {
        case "uap": "wifi"
        case "usw": "switch.2"
        case "ugw": "wifi.router"
        case "udm": "server.rack"
        default: "antenna.radiowaves.left.and.right"
        }
    }

    // MARK: - Temps réel

    /// Clef temps réel plate : `ubiquiti.device.<id>.<champ>` (cpu, mem,
    /// clients, score, guests, tx_bytes, rx_bytes…), lisible via
    /// `LiveStore.sample(for:)` / `LiveStore.metric(_:for:)`.
    static func liveKey(_ champ: String, device: String) -> String {
        "ubiquiti.device.\(device).\(champ)"
    }

    /// Valeur live de cet équipement dans l'échantillon de son contrôleur.
    func live(_ champ: String, in sample: [String: JSONValue]) -> Double? {
        sample[Self.liveKey(champ, device: id)]?.doubleValue
    }
}

/// Une anomalie remontée par le collecteur (`errors` du snapshot).
struct UbiquitiDeviceError: Decodable, Hashable, Sendable {
    var device: String?
    var mac: String?
    var type: String?
    var severity: String?
    var message: String?

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        device = try? c.decode(String.self, forKey: .device)
        mac = try? c.decode(String.self, forKey: .mac)
        type = try? c.decode(String.self, forKey: .type)
        severity = try? c.decode(String.self, forKey: .severity)
        message = try? c.decode(String.self, forKey: .message)
    }

    enum CodingKeys: String, CodingKey {
        case device, mac, type, severity, message
    }
}

/// Réponse de `GET /ubiquiti/{id}/clients` : les clients sans fil du site.
struct UbiquitiClientsResponse: Decodable, Sendable {
    var clients: [UbiquitiClient]
    var total: Int

    init(clients: [UbiquitiClient] = [], total: Int = 0) {
        self.clients = clients
        self.total = total
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        clients = (try? c.decode([UbiquitiClient].self, forKey: .clients)) ?? []
        total = (try? c.decode(Int.self, forKey: .total)) ?? clients.count
    }

    enum CodingKeys: String, CodingKey {
        case clients, total
    }
}

/// Un client sans fil rattaché à un point d'accès.
struct UbiquitiClient: Decodable, Identifiable, Hashable, Sendable {
    var mac: String
    var name: String
    var ip: String?
    /// MAC du point d'accès qui sert ce client.
    var device: String?
    var ssid: String?
    var signal: Double?
    var rssi: Double?
    var noise: Double?
    var txRate: Double?
    var rxRate: Double?
    var uptime: Double?
    var isGuest: Bool

    var id: String { mac }

    enum CodingKeys: String, CodingKey {
        case mac, name, ip, device, ssid, signal, rssi, noise, uptime
        case txRate = "tx_rate"
        case rxRate = "rx_rate"
        case isGuest = "is_guest"
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        mac = (try? c.decode(String.self, forKey: .mac)) ?? ""
        name = (try? c.decode(String.self, forKey: .name)) ?? mac
        ip = try? c.decode(String.self, forKey: .ip)
        device = try? c.decode(String.self, forKey: .device)
        ssid = try? c.decode(String.self, forKey: .ssid)
        signal = try? c.decode(Double.self, forKey: .signal)
        rssi = try? c.decode(Double.self, forKey: .rssi)
        noise = try? c.decode(Double.self, forKey: .noise)
        txRate = try? c.decode(Double.self, forKey: .txRate)
        rxRate = try? c.decode(Double.self, forKey: .rxRate)
        uptime = try? c.decode(Double.self, forKey: .uptime)
        isGuest = (try? c.decode(Bool.self, forKey: .isGuest)) ?? false
    }
}

/// Réponse de `GET /ubiquiti/{id}/alarms` : les alarmes du contrôleur.
struct UbiquitiAlarmsResponse: Decodable, Sendable {
    var alarms: [UbiquitiAlarm]
    var total: Int

    init(alarms: [UbiquitiAlarm] = [], total: Int = 0) {
        self.alarms = alarms
        self.total = total
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        alarms = (try? c.decode([UbiquitiAlarm].self, forKey: .alarms)) ?? []
        total = (try? c.decode(Int.self, forKey: .total)) ?? alarms.count
    }

    enum CodingKeys: String, CodingKey {
        case alarms, total
    }
}

/// Une alarme UniFi (`stat/alarm`), déjà réduite par l'API.
struct UbiquitiAlarm: Decodable, Identifiable, Hashable, Sendable {
    var id: String
    var message: String?
    var type: String?
    var severity: Severity
    var device: String?
    var time: Date?

    enum CodingKeys: String, CodingKey {
        case id, message, type, severity, device, time
    }

    /// Gravité calculée par l'API (`_alarm_severity`).
    enum Severity: String, Codable, Sendable {
        case critical, high, warning, info
        case unknown

        init(raw: String) {
            self = Severity(rawValue: raw.lowercased()) ?? .unknown
        }

        var label: String {
            switch self {
            case .critical: "Critique"
            case .high: "Élevé"
            case .warning: "Avertissement"
            case .info: "Information"
            case .unknown: "Inconnu"
            }
        }

        var color: Color {
            switch self {
            case .critical, .high: Palette.danger
            case .warning: Palette.warn
            case .info: Color.accentColor
            case .unknown: Palette.idle
            }
        }
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = (try? c.decode(String.self, forKey: .id)) ?? ""
        message = try? c.decode(String.self, forKey: .message)
        type = try? c.decode(String.self, forKey: .type)
        severity = Severity(raw: (try? c.decode(String.self, forKey: .severity)) ?? "")
        device = try? c.decode(String.self, forKey: .device)
        // UniFi renvoie un horodatage epoch ; l'API peut aussi relayer une date
        // ISO — on essaie les deux.
        if let date = try? c.decode(Date.self, forKey: .time) {
            time = date
        } else if let epoch = try? c.decode(Double.self, forKey: .time) {
            time = Date(timeIntervalSince1970: epoch > 10_000_000_000 ? epoch / 1000 : epoch)
        } else {
            time = nil
        }
    }
}

/// Réponse de `POST /ubiquiti/{id}/devices/{mac}/restart`.
struct UbiquitiRestartResponse: Decodable, Sendable {
    var ok: Bool
    /// Détail brut renvoyé par le contrôleur.
    var result: JSONValue?

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        ok = (try? c.decode(Bool.self, forKey: .ok)) ?? false
        result = try? c.decode(JSONValue.self, forKey: .result)
    }

    enum CodingKeys: String, CodingKey {
        case ok, result
    }
}
