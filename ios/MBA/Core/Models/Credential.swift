import Foundation

/// Nature d'un secret rangé dans le coffre du serveur.
///
/// Les sept types sont ceux que `POST /credentials` accepte : le serveur chiffre
/// le secret, l'app ne le relit jamais — elle ne voit que le nom, l'utilisateur
/// et le nombre de machines qui s'en servent.
enum CredentialKind: String, Codable, CaseIterable, Sendable {
    case sshPassword = "ssh_password"
    case sshKey = "ssh_key"
    case apiToken = "api_token"
    case token
    case basic
    case ovhApi = "ovh_api"
    case unifi

    var label: String {
        switch self {
        case .sshPassword: "Mot de passe SSH"
        case .sshKey: "Clé SSH"
        case .apiToken: "Jeton d'API Proxmox / PBS"
        case .token: "Jeton d'accès"
        case .basic: "Compte HTTP (Basic)"
        case .ovhApi: "Clé d'API OVH"
        case .unifi: "Clé d'API UniFi"
        }
    }

    var symbol: String {
        switch self {
        case .sshPassword: "key.horizontal"
        case .sshKey: "key"
        case .apiToken: "ticket"
        case .token: "person.badge.key"
        case .basic: "globe.badge.chevron.backward"
        case .ovhApi: "cloud"
        case .unifi: "wifi.router"
        }
    }

    /// Un jeton ou une clé d'API se suffit à lui-même : le serveur ignore
    /// l'utilisateur pour ces deux types (`SECRET_ONLY` côté API).
    var requiresUsername: Bool { self != .token && self != .unifi }

    var secretLabel: String {
        switch self {
        case .sshKey: "Clé privée"
        case .sshPassword, .basic: "Mot de passe"
        case .apiToken, .token, .ovhApi: "Jeton"
        case .unifi: "Clé d'API"
        }
    }

    var usernameLabel: String {
        switch self {
        case .basic: "Utilisateur HTTP"
        case .ovhApi: "Application key"
        default: "Utilisateur"
        }
    }

    var hint: String {
        switch self {
        case .sshPassword: "Le mot de passe du compte Linux. Le serveur le chiffre et ne le renvoie jamais."
        case .sshKey: "La clé privée (PEM ou OpenSSH). Une phrase de passe peut la protéger."
        case .apiToken: "Format `USER@REALM!TOKENID=UUID` pour Proxmox, `USER@pbs!NAME=UUID` pour PBS."
        case .token: "Jeton d'accès longue durée — Home Assistant, Ollama, API personnalisée."
        case .basic: "Identifiant et mot de passe d'une interface web (DSM, BMC)."
        case .ovhApi: "Application key, secret et consumer key du compte OVH."
        case .unifi: "Clé d'API du contrôleur UniFi. Le serveur tente une découverte immédiate."
        }
    }

    /// Ce qu'il faut saisir pour un secret seul, sans utilisateur.
    var usesPassphrase: Bool { self == .sshKey }
}

// MARK: - Lecture

/// Une entrée de `GET /credentials`.
///
/// Le secret n'est jamais renvoyé par l'API : ce modèle ne le porte donc pas,
/// ce qui rend impossible de l'afficher par accident.
struct Credential: Codable, Identifiable, Hashable, Sendable {
    let id: Int
    var name: String
    var kind: CredentialKind
    var username: String?
    var createdAt: Date?
    /// Nombre de machines qui pointent sur cet identifiant : la suppression est
    /// refusée par la logique métier tant qu'il en reste.
    var hostsCount: Int

    enum CodingKeys: String, CodingKey {
        case id, name, kind, username
        case createdAt = "created_at"
        case hostsCount = "hosts_count"
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decode(Int.self, forKey: .id)
        name = (try? c.decode(String.self, forKey: .name)) ?? "—"
        // Un type inconnu de cette version de l'app ne doit pas faire tomber
        // toute la liste : on le range parmi les comptes simples.
        kind = (try? c.decode(CredentialKind.self, forKey: .kind)) ?? .sshPassword
        username = try c.decodeIfPresent(String.self, forKey: .username)
        createdAt = try c.decodeIfPresent(Date.self, forKey: .createdAt)
        hostsCount = (try? c.decode(Int.self, forKey: .hostsCount)) ?? 0
    }

    var displayUsername: String {
        guard let username, !username.isEmpty else { return kind.requiresUsername ? "—" : "sans objet" }
        return username
    }

    var subtitle: String {
        [kind.label, displayUsername].joined(separator: " · ")
    }

    func matches(_ query: String) -> Bool {
        guard !query.isEmpty else { return true }
        return [name, kind.label, username]
            .compactMap { $0?.lowercased() }
            .contains { $0.contains(query) }
    }
}

// MARK: - Écriture

/// Corps de `POST /credentials`.
struct CredentialCreate: Encodable, Sendable {
    var name: String
    var kind: CredentialKind
    var username: String?
    var secret: String
    var passphrase: String?
    /// Adresse optionnelle du contrôleur UniFi à cibler (vide = découverte).
    var address: String?

    init(name: String, kind: CredentialKind, username: String? = nil, secret: String,
         passphrase: String? = nil, address: String? = nil) {
        self.name = name
        self.kind = kind
        self.username = username
        self.secret = secret
        self.passphrase = passphrase
        self.address = address
    }
}

/// Corps de `PATCH /credentials/{id}`.
///
/// Un secret à `nil` n'est pas envoyé : le serveur conserve celui du coffre.
/// Un champ vide côté formulaire ne doit donc jamais devenir une chaîne vide
/// dans ce corps — c'est la vue qui s'en charge.
struct CredentialPatch: Encodable, Sendable {
    var name: String?
    var kind: CredentialKind?
    var username: String?
    var secret: String?
    var passphrase: String?

    init(name: String? = nil, kind: CredentialKind? = nil, username: String? = nil,
         secret: String? = nil, passphrase: String? = nil) {
        self.name = name
        self.kind = kind
        self.username = username
        self.secret = secret
        self.passphrase = passphrase
    }
}

/// Réponse de `POST /credentials`, augmentée du rapport de découverte UniFi.
struct CredentialReport: Decodable, Sendable {
    var id: Int
    var name: String?
    var kind: CredentialKind?
    var username: String?
    var updated: Bool
    var discovered: UnifiDiscovery?
}

/// Ce que le serveur a trouvé en enregistrant une clé UniFi.
struct UnifiDiscovery: Decodable, Hashable, Sendable {
    var found: Bool
    var address: String?
    var port: Int?
    var adopted: Bool
    var hostID: Int?
    var reason: String?

    enum CodingKeys: String, CodingKey {
        case found, address, port, adopted, reason
        case hostID = "host_id"
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        found = (try? c.decode(Bool.self, forKey: .found)) ?? false
        address = try c.decodeIfPresent(String.self, forKey: .address)
        port = try c.decodeIfPresent(Int.self, forKey: .port)
        adopted = (try? c.decode(Bool.self, forKey: .adopted)) ?? false
        hostID = try c.decodeIfPresent(Int.self, forKey: .hostID)
        reason = try c.decodeIfPresent(String.self, forKey: .reason)
    }

    var endpoint: String? {
        guard let address else { return nil }
        guard let port else { return address }
        return "\(address):\(port)"
    }

    /// Le compte rendu affiché après l'enregistrement de la clé.
    var message: String {
        if adopted, let hostID {
            return "Contrôleur UniFi trouvé sur \(endpoint ?? "le réseau") — adopté comme machine n° \(hostID)."
        }
        if found {
            return "Contrôleur UniFi déjà présent sur \(endpoint ?? "le réseau") : aucun doublon créé."
        }
        if reason == "already_exists" {
            return "Un contrôleur UniFi est déjà enregistré : rien à ajouter."
        }
        return "Aucun contrôleur UniFi trouvé. Vérifie que le serveur peut joindre le réseau local, ou ajoute la machine à la main."
    }

    var isSuccess: Bool { found || adopted }
}
