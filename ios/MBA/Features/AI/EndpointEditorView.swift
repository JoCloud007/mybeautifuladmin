import SwiftUI

/// Ajout ou modification d'un serveur d'inférence.
///
/// La clé d'API obéit à une règle à trois temps, côté serveur : absente, la clé
/// en place est conservée ; à `null`, elle est retirée ; renseignée, elle est
/// remplacée. L'écran ne relit donc jamais le secret — il se contente de dire
/// s'il y en a un, et n'envoie que ce qui change.
struct EndpointEditorView: View {
    /// L'endpoint à modifier ; `nil` pour une création.
    let endpoint: AIEndpoint?
    let onSaved: () async -> Void

    @Environment(SessionStore.self) private var session
    @Environment(\.dismiss) private var dismiss

    @State private var name = ""
    @State private var url = ""
    @State private var kind = "ollama"
    @State private var hostID: Int?
    @State private var enabled = true
    @State private var apiKey = ""
    @State private var removeKey = false

    @State private var kinds: [AIKind] = []
    @State private var hosts: [Host] = []
    @State private var isSaving = false
    @State private var saveError: APIError?

    private var isEditing: Bool { endpoint != nil }

    /// Le serveur ne dit jamais si une clé existe dans `GET /ai/overview` :
    /// quand on modifie, on part donc du principe qu'il y en a une à conserver.
    private var hasExistingKey: Bool { isEditing }

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    TextField("Nom", text: $name)
                    TextField("URL", text: $url)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                        .keyboardType(.URL)
                        .font(.callout.monospaced())
                } header: {
                    Text("Serveur")
                } footer: {
                    Text("Ollama : http://machine:11434. vLLM : http://machine:8000/v1. Le serveur teste l'URL avant d'enregistrer — un endpoint muet n'est pas créé.")
                }

                Section {
                    Picker("Type", selection: $kind) {
                        ForEach(kinds) { entry in
                            Text(entry.label).tag(entry.kind)
                        }
                    }
                    Picker("Machine supervisée", selection: $hostID) {
                        Text("Aucune").tag(Int?.none)
                        ForEach(hosts) { host in
                            Text("\(host.name) (\(host.kind.label))").tag(Int?.some(host.id))
                        }
                    }
                } header: {
                    Text("Dialecte")
                } footer: {
                    if let spec = kinds.first(where: { $0.kind == kind }) {
                        Text(spec.summary + " Relier une machine supervisée ajoute ses métriques système à la fiche : l'inférence est autant limitée par le CPU, la RAM et le disque que par la carte.")
                    }
                }

                keySection

                Section {
                    Toggle("Serveur actif", isOn: $enabled)
                } footer: {
                    Text("Un serveur désactivé reste dans la liste mais n'est plus interrogé.")
                }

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
            .navigationTitle(isEditing ? "Serveur d'inférence" : "Nouveau serveur")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Annuler") { dismiss() }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button(isEditing ? "Enregistrer" : "Ajouter") { Task { await save() } }
                        .disabled(!isValid || isSaving)
                }
            }
            .task {
                await loadKinds()
                await loadHosts()
                prefill()
            }
        }
    }

    // MARK: - Clé d'API

    @ViewBuilder
    private var keySection: some View {
        Section {
            SecureField(hasExistingKey ? "Nouvelle clé (vide = inchangée)" : "Clé d'API (facultatif)",
                        text: $apiKey)
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()
                .disabled(removeKey)

            if hasExistingKey {
                Toggle("Retirer la clé", isOn: $removeKey)
            }
        } header: {
            Text("Authentification")
        } footer: {
            Text(hasExistingKey
                 ? "Le serveur ne renvoie jamais la clé en place. Laisse le champ vide pour la conserver, coche « Retirer la clé » pour l'effacer."
                 : "Beaucoup de serveurs locaux n'en demandent pas. La clé est chiffrée côté serveur et ne sera jamais relue.")
        }
    }

    // MARK: - État

    private var isValid: Bool {
        !name.trimmingCharacters(in: .whitespaces).isEmpty
            && url.trimmingCharacters(in: .whitespaces).contains("://")
    }

    private func prefill() {
        guard let endpoint else {
            if kind.isEmpty { kind = kinds.first?.kind ?? "ollama" }
            return
        }
        name = endpoint.name
        url = endpoint.url
        kind = endpoint.kind
        hostID = endpoint.hostID
        enabled = endpoint.enabled
    }

    // MARK: - Réseau

    private func loadKinds() async {
        guard let client = session.client else { return }
        if let list: [AIKind] = try? await client.get("/ai/kinds"), !list.isEmpty {
            kinds = list
        } else {
            // Le catalogue est un confort : sans lui, on garde les deux
            // dialectes connus plutôt que de bloquer le formulaire.
            kinds = [
                AIKind(kind: "ollama", label: "Ollama", capabilities: [], needsKey: false),
                AIKind(kind: "openai", label: "vLLM / API OpenAI", capabilities: [], needsKey: false),
            ]
        }
        if kind.isEmpty { kind = kinds.first?.kind ?? "ollama" }
    }

    private func loadHosts() async {
        guard let client = session.client else { return }
        hosts = (try? await client.get("/hosts")) ?? []
    }

    private func save() async {
        isSaving = true
        defer { isSaving = false }
        guard let client = session.client else { return }
        let trimmedName = name.trimmingCharacters(in: .whitespaces)
        let trimmedURL = url.trimmingCharacters(in: .whitespaces)
        let trimmedKey = apiKey.trimmingCharacters(in: .whitespacesAndNewlines)
        do {
            if let endpoint {
                // Trois temps de la clé : absente (on ne touche à rien),
                // `null` (on la retire), renseignée (on la remplace).
                var body: [String: JSONValue] = [
                    "name": .string(trimmedName),
                    "url": .string(trimmedURL),
                    "kind": .string(kind),
                    "enabled": .bool(enabled),
                    "host_id": hostID.map { .number(Double($0)) } ?? .null,
                ]
                if removeKey {
                    body["api_key"] = .null
                } else if !trimmedKey.isEmpty {
                    body["api_key"] = .string(trimmedKey)
                }
                let _: JSONValue = try await client.patch("/ai/endpoints/\(endpoint.id)", body: body)
            } else {
                let _: JSONValue = try await client.post(
                    "/ai/endpoints",
                    body: AIEndpointBody(
                        name: trimmedName, url: trimmedURL, hostID: hostID,
                        kind: kind, enabled: enabled,
                        apiKey: trimmedKey.isEmpty ? nil : trimmedKey))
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
