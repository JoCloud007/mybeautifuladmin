import SwiftUI

/// Configuration des notifications sortantes (SMTP).
///
/// Le mot de passe n'est jamais renvoyé par le serveur : `has_password` dit
/// seulement s'il existe. Un champ vide conserve celui du coffre.
struct NotificationsView: View {
    @Environment(SessionStore.self) private var session

    @State private var state: Loadable<NotificationEnvelope> = .idle
    @State private var runner = ActionRunner()

    @State private var enabled = false
    @State private var host = ""
    @State private var port = ""
    @State private var security = NotificationSecurity.starttls
    @State private var username = ""
    @State private var password = ""
    @State private var fromAddress = ""
    @State private var recipients = ""
    @State private var selectedTriggers: Set<String> = []
    @State private var cooldown = 30
    @State private var hasStoredPassword = false
    @State private var triggers: [String: String] = [:]
    @State private var didPrepare = false
    @State private var isSaving = false
    @State private var error: APIError?

    var body: some View {
        Form {
            if state.isLoading && state.value == nil {
                Section { ProgressView().frame(maxWidth: .infinity) }
            } else if let loadError = state.error, state.value == nil {
                Section {
                    ErrorState(error: loadError) { Task { await load() } }
                        .listRowBackground(Color.clear)
                }
            }

            Section {
                Toggle("Activer les notifications", isOn: $enabled)
            } footer: {
                Text("Désactivées, aucun message n'est envoyé — la configuration reste enregistrée.")
            }

            Section {
                TextField("Serveur SMTP", text: $host)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                Picker("Chiffrement", selection: $security) {
                    ForEach(NotificationSecurity.allCases, id: \.self) { mode in
                        Text(mode.label).tag(mode)
                    }
                }
                TextField("Port", text: $port)
                    .keyboardType(.numberPad)
                TextField("Utilisateur", text: $username)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                SecureField("Mot de passe", text: $password)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                if hasStoredPassword {
                    Text("Un mot de passe est déjà enregistré : laisse le champ vide pour le conserver.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            } header: {
                Text("Serveur d'envoi")
            } footer: {
                Text("Le port suit le chiffrement : 465 en SSL, 587 en STARTTLS, 25 sans chiffrement. Sur Gmail ou iCloud, il faut un mot de passe d'application.")
            }

            Section {
                TextField("Expéditeur", text: $fromAddress)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                    .keyboardType(.emailAddress)
                TextField("Destinataires (séparés par des virgules)", text: $recipients, axis: .vertical)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                    .keyboardType(.emailAddress)
                    .lineLimit(2...4)
            } header: {
                Text("Adresses")
            } footer: {
                Text("L'expéditeur vide reprend l'adresse de l'utilisateur SMTP, comme la plupart des serveurs l'exigent.")
            }

            Section {
                ForEach(triggerKeys, id: \.self) { key in
                    Toggle(isOn: binding(for: key)) {
                        VStack(alignment: .leading, spacing: 2) {
                            Text(triggers[key] ?? key)
                                .font(.subheadline)
                            Text(key)
                                .font(.caption2)
                                .foregroundStyle(.tertiary)
                        }
                    }
                }
            } header: {
                Text("Déclencheurs")
            } footer: {
                Text("Seuls les évènements cochés déclenchent un message.")
            }

            Section {
                Stepper(value: $cooldown, in: 0...1440, step: 5) {
                    LabeledContent("Silence après envoi") {
                        Text(cooldown == 0 ? "aucun" : Format.plural(cooldown, "minute"))
                            .monospacedDigit()
                    }
                }
            } header: {
                Text("Anti-répétition")
            } footer: {
                Text("Un même sujet n'est pas renvoyé avant ce délai (0 à 1440 minutes, soit 24 h).")
            }

            if let error {
                Section {
                    VStack(alignment: .leading, spacing: 4) {
                        Text(error.message)
                            .font(.footnote.weight(.medium))
                        if let hint = error.hint {
                            Text(hint)
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                    }
                    .foregroundStyle(Palette.danger)
                }
            }

            Section {
                Button("Enregistrer", systemImage: "checkmark.circle") {
                    Task { await save() }
                }
                .disabled(isSaving)

                Button("Envoyer un message de test", systemImage: "paperplane") {
                    Task { await sendTest() }
                }
                .disabled(isSaving || recipients.trimmingCharacters(in: .whitespaces).isEmpty)
            } footer: {
                Text("Le test part avec la configuration saisie à l'écran, sans l'enregistrer.")
            }
        }
        .navigationTitle("Notifications")
        .navigationBarTitleDisplayMode(.inline)
        .refreshable { await load() }
        .task {
            await load()
            prepareIfNeeded()
        }
        .onChange(of: security) { previous, current in
            // Le port suit le chiffrement : 587 en STARTTLS, 465 en SSL, 25 sans.
            let trimmed = port.trimmingCharacters(in: .whitespaces)
            if trimmed.isEmpty || trimmed == String(previous.defaultPort) {
                port = String(current.defaultPort)
            }
        }
        .actionResult(runner)
    }

    // MARK: - Lecture

    /// Ordre d'affichage : celui du serveur, du plus urgent au plus anodin. Un
    /// dictionnaire JSON n'a pas d'ordre, on le rétablit ici.
    private static let triggerOrder = [
        "host_down", "host_up", "alert_firing", "service_down", "security_critical",
        "health_finding", "backup_risk", "cloud_quota", "action_failed",
        "agent_proposal", "remediation",
    ]

    private var triggerKeys: [String] {
        let known = Self.triggerOrder.filter { triggers[$0] != nil }
        let extra = triggers.keys.filter { !Self.triggerOrder.contains($0) }.sorted()
        return known + extra
    }

    private func binding(for key: String) -> Binding<Bool> {
        Binding(
            get: { selectedTriggers.contains(key) },
            set: { isOn in
                if isOn {
                    selectedTriggers.insert(key)
                } else {
                    selectedTriggers.remove(key)
                }
            })
    }

    private var portValue: Int? {
        Int(port.trimmingCharacters(in: .whitespaces))
    }

    private var parsedRecipients: [String] {
        recipients
            .split(whereSeparator: { ",;\n ".contains($0) })
            .map { $0.trimmingCharacters(in: .whitespaces).lowercased() }
            .filter { $0.contains("@") }
    }

    private func prepareIfNeeded() {
        guard !didPrepare, let envelope = state.value else { return }
        didPrepare = true
        let config = envelope.config
        triggers = envelope.triggers
        enabled = config.enabled
        host = config.host
        port = String(config.port)
        security = NotificationSecurity(rawValue: config.security) ?? .starttls
        username = config.username
        fromAddress = config.fromAddr
        recipients = config.toAddrs.joined(separator: ", ")
        selectedTriggers = Set(config.triggers)
        cooldown = min(max(config.cooldownMinutes, 0), 1440)
        hasStoredPassword = config.hasPassword
    }

    private func load() async {
        guard let client = session.client else { return }
        state.begin()
        do {
            state = .loaded(try await client.get("/notifications"))
            prepareIfNeeded()
        } catch let error as APIError {
            if error.kind == .unauthorized { session.handleUnauthorized() }
            if !error.isCancellation { state = .failed(error) }
        } catch {
            state = .failed(APIError.transport(error))
        }
    }

    // MARK: - Écriture

    private func payload() -> NotificationPayload {
        NotificationPayload(
            enabled: enabled,
            host: host.trimmingCharacters(in: .whitespaces),
            port: portValue,
            security: security.rawValue,
            username: username.trimmingCharacters(in: .whitespaces),
            password: password.isEmpty ? nil : password,
            from_addr: fromAddress.trimmingCharacters(in: .whitespaces),
            to_addrs: parsedRecipients,
            triggers: Array(selectedTriggers),
            cooldown_minutes: cooldown)
    }

    private func save() async {
        guard let client = session.client else { return }
        isSaving = true
        error = nil
        defer { isSaving = false }
        let body = payload()
        do {
            let response: NotificationEnvelope = try await client.put("/notifications", body: body)
            state = .loaded(response)
            password = ""
            hasStoredPassword = response.config.hasPassword
            runner.outcome = ActionRunner.Outcome(title: "Notifications",
                                                  succeeded: true,
                                                  detail: "Configuration enregistrée.")
        } catch let apiError as APIError {
            if apiError.kind == .unauthorized { session.handleUnauthorized() }
            error = apiError
        } catch {
            self.error = APIError.transport(error)
        }
    }

    private func sendTest() async {
        guard let client = session.client else { return }
        isSaving = true
        error = nil
        defer { isSaving = false }
        let body = payload()
        do {
            let response: JSONValue = try await client.post("/notifications/test", body: body)
            let ok = response["ok"]?.boolValue ?? false
            let detail = response["detail"]?.stringValue
            runner.outcome = ActionRunner.Outcome(
                title: ok ? "Message envoyé" : "Envoi impossible",
                succeeded: ok,
                detail: detail ?? (ok ? "Le message de test est parti." : "Le serveur a refusé l'envoi."))
        } catch let apiError as APIError {
            if apiError.kind == .unauthorized { session.handleUnauthorized() }
            error = apiError
        } catch {
            self.error = APIError.transport(error)
        }
    }
}

// MARK: - Modèles

enum NotificationSecurity: String, CaseIterable, Sendable {
    case ssl, starttls, none

    var label: String {
        switch self {
        case .ssl: "SSL / TLS (465)"
        case .starttls: "STARTTLS (587)"
        case .none: "Aucun (25)"
        }
    }

    /// Port conventionnel associé : la plupart des serveurs n'en acceptent
    /// qu'un par mode de chiffrement.
    var defaultPort: Int {
        switch self {
        case .ssl: 465
        case .starttls: 587
        case .none: 25
        }
    }
}

/// Réponse de `GET /notifications` : la configuration et les déclencheurs connus.
struct NotificationEnvelope: Decodable, Sendable {
    var config: NotificationConfig
    var triggers: [String: String]

    enum CodingKeys: String, CodingKey {
        case config, triggers
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        config = (try? c.decode(NotificationConfig.self, forKey: .config)) ?? NotificationConfig()
        triggers = (try? c.decode([String: String].self, forKey: .triggers)) ?? [:]
    }
}

struct NotificationConfig: Decodable, Sendable {
    var enabled: Bool = false
    var host: String = ""
    var port: Int = 587
    var security: String = "starttls"
    var username: String = ""
    var hasPassword: Bool = false
    var fromAddr: String = ""
    var toAddrs: [String] = []
    var triggers: [String] = []
    var cooldownMinutes: Int = 30

    enum CodingKeys: String, CodingKey {
        case enabled, host, port, security, username, triggers
        case hasPassword = "has_password"
        case fromAddr = "from_addr"
        case toAddrs = "to_addrs"
        case cooldownMinutes = "cooldown_minutes"
    }

    init() {}

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        enabled = (try? c.decode(Bool.self, forKey: .enabled)) ?? false
        host = (try? c.decode(String.self, forKey: .host)) ?? ""
        port = (try? c.decode(Int.self, forKey: .port)) ?? 587
        security = (try? c.decode(String.self, forKey: .security)) ?? "starttls"
        username = (try? c.decode(String.self, forKey: .username)) ?? ""
        hasPassword = (try? c.decode(Bool.self, forKey: .hasPassword)) ?? false
        fromAddr = (try? c.decode(String.self, forKey: .fromAddr)) ?? ""
        toAddrs = (try? c.decode([String].self, forKey: .toAddrs)) ?? []
        triggers = (try? c.decode([String].self, forKey: .triggers)) ?? []
        cooldownMinutes = (try? c.decode(Int.self, forKey: .cooldownMinutes)) ?? 30
    }
}

/// Corps de `PUT /notifications`. `password` à `nil` n'est pas envoyé : le
/// serveur conserve celui du coffre.
struct NotificationPayload: Encodable, Sendable {
    var enabled: Bool
    var host: String
    var port: Int?
    var security: String
    var username: String
    var password: String?
    var from_addr: String
    var to_addrs: [String]
    var triggers: [String]
    var cooldown_minutes: Int
}
