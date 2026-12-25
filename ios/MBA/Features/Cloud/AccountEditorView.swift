import SwiftUI

/// Ajout ou modification d'un compte de cloud public.
///
/// Un compte sans projet ne peut rien synchroniser : le serveur refuse. La
/// sonde est donc le premier geste du formulaire — elle dit quelles clés
/// répondent, et quels projets elles ouvrent réellement.
struct AccountEditorView: View {
    /// Le compte à modifier ; `nil` pour une création.
    let account: CloudAccount?
    let onSaved: () async -> Void

    @Environment(SessionStore.self) private var session
    @Environment(\.dismiss) private var dismiss

    @State private var name = ""
    @State private var endpoint = "ovh-eu"
    @State private var credentialID: Int?
    @State private var projectID = ""
    @State private var syncMinutes = 30
    @State private var enabled = true

    @State private var credentials: Loadable<[Credential]> = .idle
    @State private var probe: Loadable<CloudProbeResult> = .idle
    @State private var isSaving = false
    @State private var saveError: APIError?

    private var isEditing: Bool { account != nil }

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    TextField("Nom", text: $name)
                    LabeledValue(label: "Fournisseur", value: "OVH")
                } header: {
                    Text("Compte")
                }

                Section {
                    TextField("Point d'entrée", text: $endpoint)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                        .font(.callout.monospaced())
                    Picker("Clés d'API", selection: $credentialID) {
                        Text("Choisir…").tag(Int?.none)
                        ForEach(credentials.value ?? []) { credential in
                            Text("\(credential.name) — \(credential.kind.label)")
                                .tag(Int?.some(credential.id))
                        }
                    }
                } header: {
                    Text("Accès")
                } footer: {
                    Text("« ovh-eu » couvre l'Europe. Un autre point d'entrée (ovh-ca, kimsufi-eu…) doit correspondre aux clés utilisées.")
                }

                probeSection

                Section {
                    TextField("Projet Public Cloud", text: $projectID)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                        .font(.callout.monospaced())
                    Stepper("Synchronisation toutes les \(syncMinutes) min",
                            value: $syncMinutes, in: 5...1440, step: 5)
                    Toggle("Compte actif", isOn: $enabled)
                } header: {
                    Text("Périmètre")
                } footer: {
                    Text("Sans projet, la synchronisation est refusée : c'est le projet qui porte les buckets, les instances et la dépense.")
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
            .navigationTitle(isEditing ? "Compte cloud" : "Nouveau compte")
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
                await loadCredentials()
                prefill()
            }
        }
    }

    // MARK: - Sonde

    @ViewBuilder
    private var probeSection: some View {
        Section {
            Button {
                Task { await runProbe() }
            } label: {
                HStack {
                    Label("Vérifier les clés", systemImage: "key.horizontal")
                    Spacer()
                    if probe.isLoading { ProgressView().controlSize(.small) }
                }
            }
            .disabled(credentialID == nil || probe.isLoading)

            switch probe {
            case .idle, .loading:
                EmptyView()
            case .failed(let error):
                VStack(alignment: .leading, spacing: 4) {
                    Label(error.message, systemImage: "exclamationmark.triangle.fill")
                        .font(.footnote)
                        .foregroundStyle(Palette.warn)
                    if let hint = error.hint {
                        Text(hint)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                }
            case .loaded(let result):
                Text(result.report)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                if !result.projects.isEmpty {
                    ForEach(result.projects) { project in
                        Button {
                            projectID = project.projectID
                        } label: {
                            HStack {
                                Text(project.label)
                                    .font(.callout)
                                Spacer()
                                if projectID == project.projectID {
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
            Text("Sonde")
        } footer: {
            Text("La sonde interroge l'API OVH avec les clés choisies et liste les projets qu'elles ouvrent. Touche un projet pour le retenir.")
        }
    }

    // MARK: - État

    private var isValid: Bool {
        guard !name.trimmingCharacters(in: .whitespaces).isEmpty else { return false }
        guard credentialID != nil, !endpoint.trimmingCharacters(in: .whitespaces).isEmpty else { return false }
        return true
    }

    private func prefill() {
        guard let account else { return }
        name = account.name
        endpoint = account.endpoint
        credentialID = account.credentialID
        projectID = account.projectID ?? ""
        syncMinutes = account.syncMinutes
        enabled = account.enabled
    }

    // MARK: - Réseau

    private func loadCredentials() async {
        guard let client = session.client else { return }
        credentials.begin()
        do {
            let all: [Credential] = try await client.get("/credentials")
            // Les clés OVH d'abord : c'est le seul type que le fournisseur
            // accepte, mais on laisse le reste visible en fin de liste.
            let sorted = all.sorted { left, right in
                (left.kind == .ovhApi ? 0 : 1) < (right.kind == .ovhApi ? 0 : 1)
            }
            credentials = .loaded(sorted)
        } catch let error as APIError {
            if !error.isCancellation { credentials = .failed(error) }
        } catch {
            credentials = .failed(APIError.transport(error))
        }
    }

    private func runProbe() async {
        guard let client = session.client, let credentialID else { return }
        probe.begin()
        do {
            let body: [String: JSONValue] = [
                "credential_id": .number(Double(credentialID)),
                "endpoint": .string(endpoint.trimmingCharacters(in: .whitespaces)),
            ]
            let result: CloudProbeResult = try await client.post("/cloud/probe", body: body)
            probe = .loaded(result)
            // Un seul projet ouvert : le retenir évite une saisie inutile.
            if projectID.isEmpty, result.projects.count == 1, let only = result.projects.first {
                projectID = only.projectID
            }
        } catch let error as APIError {
            if !error.isCancellation { probe = .failed(error) }
        } catch {
            probe = .failed(APIError.transport(error))
        }
    }

    private func save() async {
        isSaving = true
        defer { isSaving = false }
        guard let client = session.client else { return }
        let trimmedProject = projectID.trimmingCharacters(in: .whitespaces)
        let trimmedEndpoint = endpoint.trimmingCharacters(in: .whitespaces)
        do {
            if let account {
                // Un champ vidé doit être effacé côté serveur : `null` explicite
                // plutôt qu'une absence de clé, qui laisserait l'ancienne valeur.
                var body: [String: JSONValue] = [
                    "name": .string(name.trimmingCharacters(in: .whitespaces)),
                    "endpoint": .string(trimmedEndpoint),
                    "sync_minutes": .number(Double(syncMinutes)),
                    "enabled": .bool(enabled),
                    "project_id": trimmedProject.isEmpty ? .null : .string(trimmedProject),
                ]
                if let credentialID { body["credential_id"] = .number(Double(credentialID)) }
                let _: JSONValue = try await client.patch("/cloud/accounts/\(account.id)", body: body)
            } else {
                let _: JSONValue = try await client.post(
                    "/cloud/accounts",
                    body: CloudAccountBody(
                        name: name.trimmingCharacters(in: .whitespaces),
                        provider: "ovh",
                        endpoint: trimmedEndpoint,
                        projectID: trimmedProject.isEmpty ? nil : trimmedProject,
                        credentialID: credentialID,
                        syncMinutes: syncMinutes,
                        enabled: enabled))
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
