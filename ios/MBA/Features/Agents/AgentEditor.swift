import SwiftUI

/// Création ou modification d'un agent.
///
/// Le formulaire suit l'ordre des décisions : qui pense (serveur et modèle), au
/// nom de quoi (rôle et invite), sur quoi (périmètre), et jusqu'où il a le
/// droit d'aller. L'aperçu, en bas, montre ce que l'agent verrait — c'est la
/// seule façon de vérifier qu'un périmètre désigne bien ce qu'on croit avant de
/// le lancer.
struct AgentEditor: View {
    let catalog: AgentCatalog
    /// L'agent à modifier ; `nil` pour une création.
    var agent: Agent?
    let onSaved: () async -> Void

    @Environment(SessionStore.self) private var session
    @Environment(\.dismiss) private var dismiss

    @State private var name = ""
    @State private var summary = ""
    @State private var systemPrompt = ""
    @State private var endpointID: Int?
    @State private var model = ""
    @State private var role = ""
    @State private var mode: AgentMode = .observe
    @State private var scopeKind: TargetKind = .all
    @State private var scopeValue = ""
    @State private var allowedActions: Set<String> = []
    @State private var maxActions = 3
    @State private var cron = ""
    @State private var enabled = true

    @State private var hosts: [Host] = []
    @State private var tags: [String] = []

    @State private var preview: AgentPreview?
    @State private var previewError: APIError?
    @State private var isSaving = false
    @State private var saveError: APIError?

    private var isEditing: Bool { agent != nil }

    private var endpoint: AgentEndpoint? {
        catalog.endpoints.first { $0.id == endpointID }
    }

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    TextField("Nom", text: $name)
                    TextField("Description (une phrase)", text: $summary, axis: .vertical)
                        .lineLimit(1...3)
                } header: {
                    Text("Agent")
                }

                availableModelsSection

                Section {
                    TextField("Modèle", text: $model)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                        .font(.callout.monospaced())
                        .disabled(endpointID == nil)
                } header: {
                    Text("Modèle")
                } footer: {
                    if endpoint?.models.isEmpty == true {
                        Text("Ce serveur n'a pas encore annoncé ses modèles. Saisis le nom exact tel qu'il apparaît dans la section « IA & accélérateurs ».")
                    }
                }

                Section {
                    Picker("Rôle", selection: $role) {
                        ForEach(catalog.sortedRoles, id: \.key) { entry in
                            Text(entry.role.label).tag(entry.key)
                        }
                    }
                    TextField("Invite système (facultative)", text: $systemPrompt, axis: .vertical)
                        .lineLimit(3...8)
                        .font(.callout.monospaced())
                } header: {
                    Text("Mission")
                } footer: {
                    if systemPrompt.isEmpty, let description = catalog.roles[role]?.description {
                        Text("Sans invite personnalisée, l'agent utilise celle du rôle : \(description)")
                    } else {
                        Text("L'invite système remplace celle du rôle. Elle dit au modèle ce qu'il cherche et comment il doit conclure.")
                    }
                }

                modeSection
                scopeSection
                actionsSection

                Section {
                    Stepper("Au plus \(maxActions) actions par exécution",
                            value: $maxActions, in: 1...10)
                    TextField("Cron (vide = sur commande)", text: $cron)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                        .font(.callout.monospaced())
                    cronPresets
                    Toggle("Agent actif", isOn: $enabled)
                } header: {
                    Text("Garde-fous")
                } footer: {
                    Text("Le plafond borne ce qu'une seule analyse peut déclencher, même si le modèle voit plus de problèmes. Sans cron, l'agent ne part que lorsqu'on le lui demande.")
                }

                previewSection

                if let saveError {
                    Section {
                        VStack(alignment: .leading, spacing: 4) {
                            Text(saveError.message)
                                .font(.footnote)
                                .foregroundStyle(Palette.danger)
                                .fixedSize(horizontal: false, vertical: true)
                            if let hint = saveError.hint {
                                Text(hint)
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                                    .fixedSize(horizontal: false, vertical: true)
                            }
                        }
                    }
                }
            }
            .navigationTitle(isEditing ? "Modifier l'agent" : "Agent")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Annuler") { dismiss() }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button(isEditing ? "Enregistrer" : "Créer") { Task { await save() } }
                        .disabled(!isValid || isSaving)
                }
            }
            .onAppear(perform: prefill)
            .task {
                await loadHosts()
                await loadTags()
            }
            .onChange(of: role) { oldRole, newRole in
                // Changer de rôle réaligne les actions sur celles que ce rôle
                // prévoit : c'est tout l'intérêt d'un préréglage. Le premier
                // passage (role vide → rôle de l'agent) vient du préremplissage :
                // il ne doit pas écraser les actions déjà enregistrées.
                guard !oldRole.isEmpty else { return }
                if let actions = catalog.roles[newRole]?.actions {
                    allowedActions = Set(actions)
                }
            }
            .onChange(of: endpointID) { _, _ in
                if let first = endpoint?.models.first, !(endpoint?.models.contains(model) ?? false) {
                    model = first
                }
            }
            .task(id: previewKey) { await loadPreview() }
        }
    }

    // MARK: - Modèles disponibles

    /// Ce que les serveurs du parc savent servir, en un coup d'œil : un modèle
    /// absent de cette liste ne pourra jamais répondre à l'agent.
    private var availableModelsSection: some View {
        Section {
            Picker("Serveur", selection: $endpointID) {
                Text("Choisir…").tag(Int?.none)
                ForEach(catalog.endpoints) { endpoint in
                    Text(endpoint.isOnline ? endpoint.name : "\(endpoint.name) (muet)")
                        .tag(Int?.some(endpoint.id))
                }
            }
            if let endpoint {
                if endpoint.models.isEmpty {
                    Text("Ce serveur n'annonce aucun modèle pour l'instant.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                } else {
                    ForEach(endpoint.models, id: \.self) { name in
                        Button {
                            model = name
                        } label: {
                            HStack {
                                Text(name)
                                    .font(.callout.monospaced())
                                Spacer(minLength: 4)
                                if model == name {
                                    Image(systemName: "checkmark")
                                        .foregroundStyle(.tint)
                                }
                            }
                        }
                        .buttonStyle(.plain)
                    }
                }
            }
        } header: {
            Text("Modèles disponibles")
        } footer: {
            Text("Un agent ne peut utiliser que les modèles des serveurs d'inférence enregistrés. Touche un modèle pour le retenir.")
        }
    }

    // MARK: - Sections

    private var modeSection: some View {
        Section {
            Picker("Régime", selection: $mode) {
                ForEach(AgentMode.allCases) { Text($0.label).tag($0) }
            }
            .pickerStyle(.segmented)

            if mode.actsAlone {
                Label("L'agent exécutera seul les actions réversibles autorisées. Les autres attendront quand même ta validation.",
                      systemImage: "exclamationmark.triangle.fill")
                    .font(.caption)
                    .foregroundStyle(Palette.warn)
            }
        } header: {
            Text("Liberté d'action")
        } footer: {
            if let help = catalog.modes[mode.rawValue] {
                Text(help)
            }
        }
    }

    @ViewBuilder
    private var scopeSection: some View {
        Section {
            Picker("Portée", selection: $scopeKind) {
                ForEach(TargetKind.allCases) { Text($0.label).tag($0) }
            }
            .pickerStyle(.segmented)

            switch scopeKind {
            case .all:
                Text("L'agent voit toutes les machines du parc.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            case .host:
                Picker("Machine", selection: $scopeValue) {
                    Text("Choisir…").tag("")
                    ForEach(hosts) { host in
                        Text("\(host.name) (\(host.kind.label))")
                            .tag(String(host.id))
                    }
                }
            case .tag:
                Picker("Étiquette", selection: $scopeValue) {
                    Text("Choisir…").tag("")
                    ForEach(tags, id: \.self) { Text($0).tag($0) }
                }
                if tags.isEmpty {
                    Text("Aucune étiquette dans l'inventaire.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            case .kind:
                Picker("Type de machine", selection: $scopeValue) {
                    Text("Choisir…").tag("")
                    ForEach(HostKind.allCases, id: \.rawValue) { kind in
                        Text(kind.label).tag(kind.rawValue)
                    }
                }
            }
        } header: {
            Text("Périmètre")
        } footer: {
            Text("Le périmètre est relu à chaque exécution : une machine qui entre dans l'étiquette est vue au cycle suivant.")
        }
    }

    private var actionsSection: some View {
        Section {
            ForEach(catalog.sortedActions, id: \.key) { entry in
                Toggle(isOn: Binding(
                    get: { allowedActions.contains(entry.key) },
                    set: { isOn in
                        if isOn { allowedActions.insert(entry.key) }
                        else { allowedActions.remove(entry.key) }
                    })
                ) {
                    VStack(alignment: .leading, spacing: 2) {
                        HStack(spacing: 6) {
                            Text(entry.action.label)
                            if !entry.action.auto {
                                // Une action non réversible ne sera jamais
                                // exécutée sans validation, même en automatique.
                                Image(systemName: "hand.raised.fill")
                                    .font(.caption2)
                                    .foregroundStyle(Palette.warn)
                            }
                        }
                        if let help = entry.action.help {
                            Text(help)
                                .font(.caption2)
                                .foregroundStyle(.secondary)
                        }
                    }
                }
            }
        } header: {
            Text("Actions autorisées")
        } footer: {
            Text("L'agent ne peut proposer que ces actions. Celles marquées d'une main levée exigent toujours ta validation, quel que soit le régime.")
        }
    }

    /// Quatre échéances qui couvrent l'usage courant ; le champ libre reste là
    /// pour les expressions cron particulières.
    private var cronPresets: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 6) {
                ForEach(AgentCronPreset.allCases) { preset in
                    Button(preset.label) { cron = preset.expression }
                        .font(.caption.weight(.medium))
                        .buttonStyle(.bordered)
                        .controlSize(.mini)
                        .tint(cron == preset.expression ? Color.accentColor : Color.secondary)
                }
                if !cron.isEmpty {
                    Button("Effacer") { cron = "" }
                        .font(.caption.weight(.medium))
                        .buttonStyle(.bordered)
                        .controlSize(.mini)
                }
            }
            .padding(.vertical, 2)
        }
        .scrollClipDisabled()
    }

    @ViewBuilder
    private var previewSection: some View {
        Section {
            if let previewError {
                Label(previewError.message, systemImage: "exclamationmark.triangle.fill")
                    .font(.footnote)
                    .foregroundStyle(Palette.warn)
            } else if let preview {
                LabeledValue(label: "Machines visées", value: "\(preview.hosts.count)")
                if !preview.hosts.isEmpty {
                    Text(preview.hosts.map(\.name).joined(separator: ", "))
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                LabeledValue(label: "Taille de l'invite",
                             value: "\(Format.integer(preview.estimatedChars)) caractères")
            } else if isValid {
                HStack {
                    ProgressView().controlSize(.small)
                    Text("Calcul de l'aperçu…")
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                }
            } else {
                Text("Complète le nom, le modèle et le périmètre pour voir l'aperçu.")
                    .font(.footnote)
                    .foregroundStyle(.secondary)
            }
        } header: {
            Text("Aperçu")
        } footer: {
            Text("Le contexte réellement envoyé au modèle. Une invite trop longue est la première cause d'échec sur un petit modèle.")
        }
    }

    // MARK: - État

    private func prefill() {
        if let agent {
            name = agent.name
            summary = agent.description ?? ""
            systemPrompt = agent.systemPrompt ?? ""
            endpointID = agent.endpointID
            model = agent.model
            role = agent.role
            mode = agent.mode
            scopeKind = agent.scope
            scopeValue = agent.scopeValue ?? ""
            allowedActions = Set(agent.allowedActions)
            maxActions = agent.maxActions
            cron = agent.cron ?? ""
            enabled = agent.enabled
            return
        }
        if endpointID == nil {
            // On s'ouvre sur un serveur qui répond : sinon le formulaire naît
            // condamné à échouer.
            endpointID = catalog.endpoints.first(where: \.isOnline)?.id
                ?? catalog.endpoints.first?.id
        }
        if model.isEmpty { model = endpoint?.models.first ?? "" }
        if role.isEmpty {
            role = catalog.sortedRoles.first?.key ?? "custom"
            allowedActions = Set(catalog.roles[role]?.actions ?? [])
        }
    }

    private var isValid: Bool {
        guard !name.trimmingCharacters(in: .whitespaces).isEmpty else { return false }
        guard endpointID != nil, !model.isEmpty, !role.isEmpty else { return false }
        if scopeKind != .all && scopeValue.trimmingCharacters(in: .whitespaces).isEmpty {
            return false
        }
        return true
    }

    private var payload: AgentPayload {
        let trimmedCron = cron.trimmingCharacters(in: .whitespaces)
        let trimmedSummary = summary.trimmingCharacters(in: .whitespaces)
        let trimmedPrompt = systemPrompt.trimmingCharacters(in: .whitespacesAndNewlines)
        return AgentPayload(
            name: name.trimmingCharacters(in: .whitespaces),
            description: trimmedSummary.isEmpty ? catalog.roles[role]?.description : trimmedSummary,
            role: role,
            endpointID: endpointID ?? 0,
            model: model,
            systemPrompt: trimmedPrompt.isEmpty ? nil : trimmedPrompt,
            mode: mode.rawValue,
            scopeKind: scopeKind.rawValue,
            scopeValue: scopeKind == .all ? nil : scopeValue.trimmingCharacters(in: .whitespaces),
            allowedActions: allowedActions.sorted(),
            maxActions: maxActions,
            cron: trimmedCron.isEmpty ? nil : trimmedCron,
            enabled: enabled)
    }

    /// Le corps d'un `PATCH` : tout ce que le formulaire porte, avec `null`
    /// explicite sur ce qui a été vidé — sans quoi l'ancienne valeur resterait.
    private var patchBody: [String: JSONValue] {
        let trimmedCron = cron.trimmingCharacters(in: .whitespaces)
        let trimmedSummary = summary.trimmingCharacters(in: .whitespaces)
        let trimmedPrompt = systemPrompt.trimmingCharacters(in: .whitespacesAndNewlines)
        let trimmedScope = scopeValue.trimmingCharacters(in: .whitespaces)
        return [
            "name": .string(name.trimmingCharacters(in: .whitespaces)),
            "description": trimmedSummary.isEmpty ? .null : .string(trimmedSummary),
            "system_prompt": trimmedPrompt.isEmpty ? .null : .string(trimmedPrompt),
            "role": .string(role),
            "endpoint_id": .number(Double(endpointID ?? 0)),
            "model": .string(model),
            "mode": .string(mode.rawValue),
            "scope_kind": .string(scopeKind.rawValue),
            "scope_value": scopeKind == .all || trimmedScope.isEmpty ? .null : .string(trimmedScope),
            "allowed_actions": .array(allowedActions.sorted().map { .string($0) }),
            "max_actions": .number(Double(maxActions)),
            "cron": trimmedCron.isEmpty ? .null : .string(trimmedCron),
            "enabled": .bool(enabled),
        ]
    }

    private var previewKey: String {
        "\(role)|\(scopeKind.rawValue)|\(scopeValue)|\(model)|\(endpointID ?? 0)|\(isValid)"
    }

    // MARK: - Réseau

    private func loadHosts() async {
        guard let client = session.client else { return }
        hosts = (try? await client.get("/hosts")) ?? []
    }

    private func loadTags() async {
        guard let client = session.client else { return }
        // L'inventaire renvoie les étiquettes avec leur nombre de machines :
        // seules les valeurs servent ici.
        let response: JSONValue? = try? await client.get("/inventory")
        tags = (response?["tags"]?.arrayValue ?? [])
            .compactMap { $0["tag"]?.stringValue }
    }

    private func loadPreview() async {
        guard isValid, let client = session.client else {
            preview = nil
            previewError = nil
            return
        }
        do {
            preview = try await client.post("/agents/preview", body: payload)
            previewError = nil
        } catch let error as APIError {
            guard !error.isCancellation else { return }
            preview = nil
            previewError = error
        } catch {
            preview = nil
            previewError = APIError.transport(error)
        }
    }

    private func save() async {
        isSaving = true
        defer { isSaving = false }
        guard let client = session.client else { return }
        do {
            if let agent {
                let _: JSONValue = try await client.patch("/agents/\(agent.id)",
                                                          body: patchBody)
            } else {
                let _: JSONValue = try await client.post("/agents", body: payload)
            }
            await onSaved()
            dismiss()
        } catch let error as APIError {
            if error.kind == .unauthorized { session.handleUnauthorized() }
            saveError = error
        } catch {
            saveError = APIError.transport(error)
        }
    }
}

/// Les échéances de planification qui couvrent l'usage courant.
enum AgentCronPreset: String, CaseIterable, Identifiable, Sendable {
    case quarterHourly = "*/15 * * * *"
    case hourly = "5 * * * *"
    case everySixHours = "5 */6 * * *"
    case daily = "0 6 * * *"

    var id: String { rawValue }
    var expression: String { rawValue }

    var label: String {
        switch self {
        case .quarterHourly: "toutes les 15 min"
        case .hourly: "toutes les heures"
        case .everySixHours: "toutes les 6 h"
        case .daily: "chaque matin"
        }
    }
}
