import Foundation

/// Réponse de `GET /inventory` : le parc avec sa fiche matérielle.
struct InventoryList: Codable, Sendable {
    var hosts: [InventoryItem]
    var tags: [TagCount]
    var categories: [CategoryCount]
    var summary: Summary

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        hosts = (try? c.decode([InventoryItem].self, forKey: .hosts)) ?? []
        tags = (try? c.decode([TagCount].self, forKey: .tags)) ?? []
        categories = (try? c.decode([CategoryCount].self, forKey: .categories)) ?? []
        summary = (try? c.decode(Summary.self, forKey: .summary)) ?? Summary()
    }

    struct TagCount: Codable, Identifiable, Hashable, Sendable {
        var tag: String
        var count: Int
        var id: String { tag }
    }

    struct CategoryCount: Codable, Identifiable, Hashable, Sendable {
        var category: String
        var count: Int
        var id: String { category }
    }

    struct Summary: Codable, Sendable {
        var total: Int = 0
        var byKind: [String: Int] = [:]
        var byCategory: [String: Int] = [:]
        var untagged: Int = 0
        var updates: Int = 0
        var rebootRequired: Int = 0

        enum CodingKeys: String, CodingKey {
            case total, untagged, updates
            case byKind = "by_kind"
            case byCategory = "by_category"
            case rebootRequired = "reboot_required"
        }

        init() {}

        init(from decoder: Decoder) throws {
            let c = try decoder.container(keyedBy: CodingKeys.self)
            total = (try? c.decode(Int.self, forKey: .total)) ?? 0
            byKind = (try? c.decode([String: Int].self, forKey: .byKind)) ?? [:]
            byCategory = (try? c.decode([String: Int].self, forKey: .byCategory)) ?? [:]
            untagged = (try? c.decode(Int.self, forKey: .untagged)) ?? 0
            updates = (try? c.decode(Int.self, forKey: .updates)) ?? 0
            rebootRequired = (try? c.decode(Int.self, forKey: .rebootRequired)) ?? 0
        }
    }
}

/// Une machine du parc, avec sa fiche matérielle relevée automatiquement.
struct InventoryItem: Codable, Identifiable, Hashable, Sendable {
    let id: Int
    var name: String
    var kind: String
    var address: String
    var port: Int?
    var status: String
    var tags: [String]
    var enabled: Bool
    var category: String?
    var location: String?
    var notes: String?
    var credentialID: Int?
    var credentialName: String?
    var lastSeen: Date?
    var containers: Int
    var identity: HardwareIdentity

    enum CodingKeys: String, CodingKey {
        case id, name, kind, address, port, status, tags, enabled
        case category, location, notes, containers, identity
        case credentialID = "credential_id"
        case credentialName = "credential_name"
        case lastSeen = "last_seen"
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decode(Int.self, forKey: .id)
        name = (try? c.decode(String.self, forKey: .name)) ?? "—"
        kind = (try? c.decode(String.self, forKey: .kind)) ?? "generic"
        address = (try? c.decode(String.self, forKey: .address)) ?? ""
        port = try c.decodeIfPresent(Int.self, forKey: .port)
        status = (try? c.decode(String.self, forKey: .status)) ?? "unknown"
        tags = (try? c.decode([String].self, forKey: .tags)) ?? []
        enabled = (try? c.decode(Bool.self, forKey: .enabled)) ?? true
        category = try c.decodeIfPresent(String.self, forKey: .category)
        location = try c.decodeIfPresent(String.self, forKey: .location)
        notes = try c.decodeIfPresent(String.self, forKey: .notes)
        credentialID = try c.decodeIfPresent(Int.self, forKey: .credentialID)
        credentialName = try c.decodeIfPresent(String.self, forKey: .credentialName)
        lastSeen = try c.decodeIfPresent(Date.self, forKey: .lastSeen)
        containers = (try? c.decode(Int.self, forKey: .containers)) ?? 0
        identity = (try? c.decode(HardwareIdentity.self, forKey: .identity)) ?? HardwareIdentity()
    }

    var hostKind: HostKind { HostKind(rawValue: kind) ?? .generic }
    var hostStatus: HostStatus { HostStatus(rawValue: status) ?? .unknown }

    /// Une machine dont le type attend un identifiant mais qui n'en a aucun :
    /// sans ce rappel, la collecte échoue en silence et la fiche reste vide.
    var isMissingCredential: Bool {
        credentialID == nil && !hostKind.acceptedCredentialKinds.isEmpty
    }

    /// Recherche large : ce qu'on tape dans la barre, c'est aussi bien un nom
    /// d'hôte qu'un numéro de série, un modèle, un processeur ou une note.
    func matches(_ query: String) -> Bool {
        guard !query.isEmpty else { return true }
        let haystack: [String?] = [
            name, address, category, location, notes,
            credentialName,
            identity.model, identity.vendor, identity.serial, identity.cpuModel,
            identity.bios, identity.chassis, identity.virt, identity.rack,
            identity.assetTag, identity.supplier, identity.comment, identity.version,
            identity.ipManagement,
        ]
        return haystack.compactMap { $0?.lowercased() }.contains { $0.contains(query) }
            || tags.contains { $0.lowercased().contains(query) }
            || hostKind.label.lowercased().contains(query)
    }
}

/// Fiche matérielle : ce que la collecte a relevé, et ce qui a été corrigé
/// à la main par-dessus.
struct HardwareIdentity: Codable, Hashable, Sendable {
    var vendor: String?
    var model: String?
    var version: String?
    var serial: String?
    var kernel: String?
    var cpuModel: String?
    var cpuCount: Int?
    var memTotal: Double?
    var diskTotal: Double?
    var macs: [String: String] = [:]
    var bios: String?
    var chassis: String?
    var virt: String?
    var updates: Int?
    var securityUpdates: Int?
    var rebootRequired: Bool = false
    var uptime: Double?
    // Champs techniques saisis à la main (les dix derniers de `EDITABLE`).
    var assetTag: String?
    var purchasedAt: String?
    var warrantyUntil: String?
    var supplier: String?
    var cost: Double?
    var powerWatts: Double?
    var rack: String?
    var rackUnit: String?
    var ipManagement: String?
    var comment: String?
    /// Champs corrigés à la main : ils priment sur le relevé automatique.
    var overridden: [String] = []
    /// Relevé brut du serveur, avant correction — sert le « détecté : … » de
    /// l'éditeur quand un champ a été écrasé.
    var detected: [String: JSONValue] = [:]

    enum CodingKeys: String, CodingKey {
        case vendor, model, version, serial, kernel, macs, bios, chassis, virt, updates, uptime
        case cpuModel = "cpu_model"
        case cpuCount = "cpu_count"
        case memTotal = "mem_total"
        case diskTotal = "disk_total"
        case securityUpdates = "security_updates"
        case rebootRequired = "reboot_required"
        case overridden = "_overridden"
        case detected = "_detected"
        case assetTag = "asset_tag"
        case purchasedAt = "purchased_at"
        case warrantyUntil = "warranty_until"
        case supplier, cost, rack
        case powerWatts = "power_watts"
        case rackUnit = "rack_unit"
        case ipManagement = "ip_management"
        case comment
    }

    init() {}

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        vendor = try c.decodeIfPresent(String.self, forKey: .vendor)?.trimmedOrNil
        model = try c.decodeIfPresent(String.self, forKey: .model)?.trimmedOrNil
        version = try c.decodeIfPresent(String.self, forKey: .version)?.trimmedOrNil
        serial = try c.decodeIfPresent(String.self, forKey: .serial)?.trimmedOrNil
        kernel = try c.decodeIfPresent(String.self, forKey: .kernel)?.trimmedOrNil
        cpuModel = try c.decodeIfPresent(String.self, forKey: .cpuModel)?.trimmedOrNil
        cpuCount = try c.decodeIfPresent(Int.self, forKey: .cpuCount)
        memTotal = try c.decodeIfPresent(Double.self, forKey: .memTotal)
        diskTotal = try c.decodeIfPresent(Double.self, forKey: .diskTotal)
        macs = (try? c.decode([String: String].self, forKey: .macs)) ?? [:]
        bios = try c.decodeIfPresent(String.self, forKey: .bios)?.trimmedOrNil
        chassis = try c.decodeIfPresent(String.self, forKey: .chassis)?.trimmedOrNil
        virt = try c.decodeIfPresent(String.self, forKey: .virt)?.trimmedOrNil
        updates = try c.decodeIfPresent(Int.self, forKey: .updates)
        securityUpdates = try c.decodeIfPresent(Int.self, forKey: .securityUpdates)
        rebootRequired = (try? c.decode(Bool.self, forKey: .rebootRequired)) ?? false
        uptime = try c.decodeIfPresent(Double.self, forKey: .uptime)
        assetTag = try c.decodeIfPresent(String.self, forKey: .assetTag)?.trimmedOrNil
        purchasedAt = try c.decodeIfPresent(String.self, forKey: .purchasedAt)?.trimmedOrNil
        warrantyUntil = try c.decodeIfPresent(String.self, forKey: .warrantyUntil)?.trimmedOrNil
        supplier = try c.decodeIfPresent(String.self, forKey: .supplier)?.trimmedOrNil
        cost = try c.decodeIfPresent(Double.self, forKey: .cost)
        powerWatts = try c.decodeIfPresent(Double.self, forKey: .powerWatts)
        rack = try c.decodeIfPresent(String.self, forKey: .rack)?.trimmedOrNil
        rackUnit = try c.decodeIfPresent(String.self, forKey: .rackUnit)?.trimmedOrNil
        ipManagement = try c.decodeIfPresent(String.self, forKey: .ipManagement)?.trimmedOrNil
        comment = try c.decodeIfPresent(String.self, forKey: .comment)?.trimmedOrNil
        overridden = (try? c.decode([String].self, forKey: .overridden)) ?? []
        detected = (try? c.decode([String: JSONValue].self, forKey: .detected)) ?? [:]
    }

    /// Une machine dont rien n'a été relevé : la fiche n'a rien à montrer.
    var isEmpty: Bool {
        vendor == nil && model == nil && serial == nil && cpuModel == nil
            && memTotal == nil && diskTotal == nil && macs.isEmpty
            && assetTag == nil && supplier == nil && rack == nil && comment == nil
    }

    func isOverridden(_ field: String) -> Bool { overridden.contains(field) }

    /// Valeur courante d'un champ technique, telle que l'éditeur la montre.
    func text(for field: IdentityField) -> String {
        switch field {
        case .vendor: vendor ?? ""
        case .model: model ?? ""
        case .version: version ?? ""
        case .serial: serial ?? ""
        case .cpuModel: cpuModel ?? ""
        case .cpuCount: cpuCount.map(String.init) ?? ""
        case .memTotal: Self.scaled(memTotal, by: field.scale)
        case .diskTotal: Self.scaled(diskTotal, by: field.scale)
        case .bios: bios ?? ""
        case .chassis: chassis ?? ""
        case .assetTag: assetTag ?? ""
        case .purchasedAt: purchasedAt ?? ""
        case .warrantyUntil: warrantyUntil ?? ""
        case .supplier: supplier ?? ""
        case .cost: Self.scaled(cost, by: field.scale)
        case .powerWatts: Self.scaled(powerWatts, by: field.scale)
        case .rack: rack ?? ""
        case .rackUnit: rackUnit ?? ""
        case .ipManagement: ipManagement ?? ""
        case .comment: comment ?? ""
        }
    }

    /// Ce que la collecte avait relevé pour ce champ, avant correction manuelle.
    func detectedText(for field: IdentityField) -> String? {
        guard let raw = detected[field.rawValue], !raw.isNull else { return nil }
        if let number = raw.doubleValue, case .number = raw {
            let text: String
            if field == .cpuCount {
                text = Format.number(number, digits: 0)
            } else if field.scale == 1 {
                text = Format.number(number, digits: field.fractionDigits)
            } else {
                text = Self.scaled(number, by: field.scale)
            }
            return field.unit.isEmpty ? text : "\(text) \(field.unit)"
        }
        return raw.stringValue
    }

    private static func scaled(_ value: Double?, by scale: Double) -> String {
        guard let value, scale != 1 else { return value.map { Format.number($0, digits: 2) } ?? "" }
        return Format.number(value / scale, digits: 1)
    }
}

/// Les vingt champs techniques que `PATCH /inventory/{id}/identity` accepte.
///
/// L'ordre et les clefs sont ceux du serveur (`EDITABLE` dans inventory.py) :
/// un nom divergent ferait refuser tout le corps de requête.
enum IdentityField: String, CaseIterable, Identifiable, Sendable {
    case vendor, model, version, serial
    case cpuModel = "cpu_model"
    case cpuCount = "cpu_count"
    case memTotal = "mem_total"
    case diskTotal = "disk_total"
    case bios, chassis
    case assetTag = "asset_tag"
    case purchasedAt = "purchased_at"
    case warrantyUntil = "warranty_until"
    case supplier, cost
    case powerWatts = "power_watts"
    case rack
    case rackUnit = "rack_unit"
    case ipManagement = "ip_management"
    case comment

    var id: String { rawValue }

    var label: String {
        switch self {
        case .vendor: "Constructeur"
        case .model: "Modèle"
        case .version: "Version / OS"
        case .serial: "Numéro de série"
        case .cpuModel: "Processeur"
        case .cpuCount: "Cœurs"
        case .memTotal: "Mémoire"
        case .diskTotal: "Stockage"
        case .bios: "BIOS"
        case .chassis: "Châssis"
        case .assetTag: "N° d'inventaire"
        case .purchasedAt: "Date d'achat"
        case .warrantyUntil: "Fin de garantie"
        case .supplier: "Fournisseur"
        case .cost: "Coût"
        case .powerWatts: "Consommation nominale"
        case .rack: "Baie"
        case .rackUnit: "Unité de baie"
        case .ipManagement: "IP d'administration"
        case .comment: "Commentaire"
        }
    }

    var group: String {
        switch self {
        case .vendor, .model, .version, .serial, .cpuModel, .cpuCount, .memTotal,
             .diskTotal, .bios, .chassis:
            "Machine"
        case .assetTag, .purchasedAt, .warrantyUntil, .supplier, .cost:
            "Achat"
        case .powerWatts, .rack, .rackUnit, .ipManagement, .comment:
            "Exploitation"
        }
    }

    var unit: String {
        switch self {
        case .memTotal, .diskTotal: "Go"
        case .cost: "€"
        case .powerWatts: "W"
        default: ""
        }
    }

    /// Facteur entre l'unité affichée et l'unité stockée (octets, watts, euros).
    var scale: Double {
        switch self {
        case .memTotal, .diskTotal: 1_000_000_000
        default: 1
        }
    }

    var isNumeric: Bool {
        switch self {
        case .cpuCount, .memTotal, .diskTotal, .cost, .powerWatts: true
        default: false
        }
    }

    var fractionDigits: Int { self == .cost ? 2 : 1 }

    var keyboard: UIKeyboardKind {
        switch self {
        case .cpuCount: .number
        case .memTotal, .diskTotal, .cost, .powerWatts: .decimal
        case .ipManagement: .url
        default: .text
        }
    }

    var placeholder: String {
        switch self {
        case .purchasedAt, .warrantyUntil: "AAAA-MM-JJ"
        case .rack: "Baie A"
        case .rackUnit: "U12"
        case .ipManagement: "192.168.1.20"
        default: ""
        }
    }

    /// Convertit la saisie en valeur JSON : vide = `null` explicite, ce qui
    /// supprime la correction et rend la main au relevé automatique.
    func json(_ text: String) -> JSONValue {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return .null }
        guard isNumeric else { return .string(trimmed) }
        let normalized = trimmed
            .replacingOccurrences(of: ",", with: ".")
            .replacingOccurrences(of: " ", with: "")
        guard let number = Double(normalized) else { return .string(trimmed) }
        if self == .cpuCount { return .number((number * scale).rounded()) }
        return .number(number * scale)
    }
}

/// Clavier à proposer pour un champ (évite d'importer UIKit dans les modèles).
enum UIKeyboardKind: Sendable {
    case text, number, decimal, url
}

/// Corps de `PATCH /inventory/{id}` construit à la main.
///
/// Une clé absente laisse le champ tel quel ; une clé à `null` l'efface. Un
/// `Encodable` dont les optionnels `nil` disparaissent ne saurait donc pas
/// détacher un identifiant : on assemble le dictionnaire JSON nous-mêmes.
struct InventoryEditBody: Sendable {
    var name: String
    var address: String
    var port: String
    /// `nil` détache explicitement l'identifiant (`credential_id: null`).
    var credentialID: Int?
    var category: String
    var location: String
    var notes: String
    var tags: [String]
    var enabled: Bool

    var payload: [String: JSONValue] {
        let trimmedPort = port.trimmingCharacters(in: .whitespacesAndNewlines)
        return [
            "name": .string(name.trimmingCharacters(in: .whitespacesAndNewlines)),
            "address": .string(address.trimmingCharacters(in: .whitespacesAndNewlines)),
            "port": trimmedPort.isEmpty ? .null : (Double(trimmedPort).map { JSONValue.number($0) } ?? .null),
            "credential_id": credentialID.map { JSONValue.number(Double($0)) } ?? .null,
            "category": .string(category.trimmingCharacters(in: .whitespacesAndNewlines)),
            "location": .string(location.trimmingCharacters(in: .whitespacesAndNewlines)),
            "notes": .string(notes),
            "tags": .array(tags.map { .string($0) }),
            "enabled": .bool(enabled),
        ]
    }
}

/// Corps de `PATCH /inventory/{id}` — seuls les champs non nuls sont modifiés.
/// Conservé pour les modifications partielles (classement) où l'absence de clef
/// vaut « ne touche pas ».
struct InventoryPatch: Encodable, Sendable {
    var category: String?
    var location: String?
    var notes: String?
    var tags: [String]?
    var enabled: Bool?
}

/// Corps de `POST /inventory/bulk`.
///
/// Chaque champ laissé à `nil` n'est pas envoyé et n'est donc pas modifié ;
/// `addTags`/`removeTags` vides tombent aussi dans cette catégorie côté serveur.
struct InventoryBulkPatch: Encodable, Sendable {
    var hostIDs: [Int]
    var category: String?
    var location: String?
    var addTags: [String]
    var removeTags: [String]
    var enabled: Bool?

    init(hostIDs: [Int], category: String? = nil, location: String? = nil,
         addTags: [String] = [], removeTags: [String] = [], enabled: Bool? = nil) {
        self.hostIDs = hostIDs
        self.category = category
        self.location = location
        self.addTags = addTags
        self.removeTags = removeTags
        self.enabled = enabled
    }

    enum CodingKeys: String, CodingKey {
        case category, location, enabled
        case hostIDs = "host_ids"
        case addTags = "add_tags"
        case removeTags = "remove_tags"
    }
}

/// Corps de `POST /inventory/bulk/delete`.
struct InventoryBulkDelete: Encodable, Sendable {
    var hostIDs: [Int]

    enum CodingKeys: String, CodingKey {
        case hostIDs = "host_ids"
    }
}

private extension String {
    /// Le BIOS d'une carte mère renvoie souvent « » ou « System Serial Number » :
    /// une chaîne vide déguisée vaut mieux affichée comme absente.
    var trimmedOrNil: String? {
        let trimmed = trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : trimmed
    }
}
