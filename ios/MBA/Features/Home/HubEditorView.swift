import SwiftUI

/// Ajout d'une instance Home Assistant.
///
/// Le serveur valide l'URL et le jeton avant d'enregistrer : le formulaire ne
/// peut donc pas créer un hub muet. En cas de refus, il remonte l'URL testée
/// telle que le serveur l'a composée — c'est presque toujours là qu'est
/// l'erreur (http au lieu de https, port 8123 oublié, conteneur hors du réseau).
struct HubEditorView: View {
    let onCreated: () async -> Void

    @Environment(SessionStore.self) private var session
    @Environment(\.dismiss) private var dismiss

    @State private var name = ""
    @State private var address = ""
    @State private var portText = "8123"
    @State private var credentialID: Int?
    @State private var secure = false
    @State private var url = ""

    @State private var credentials: Loadable<[Credential]> = .idle
    @State private var isSaving = false
    @State private var saveError: APIError?

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    TextField("Nom", text: $name)
                    TextField("Adresse", text: $address)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                        .keyboardType(.URL)
                    TextField("Port", text: $portText)
                        .keyboardType(.numberPad)
                    Toggle("HTTPS", isOn: $secure)
                } header: {
                    Text("Instance")
                } footer: {
                    Text("Adresse de l'instance telle que le serveur MBA la joint : sur un réseau Docker, c'est souvent le nom du conteneur plutôt qu'une IP.")
                }

                Section {
                    Picker("Jeton d'accès", selection: $credentialID) {
                        Text("Choisir…").tag(Int?.none)
                        ForEach(credentials.value ?? []) { credential in
                            Text("\(credential.name) — \(credential.kind.label)")
                                .tag(Int?.some(credential.id))
                        }
                    }
                    TextField("URL complète (facultatif)", text: $url)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                        .keyboardType(.URL)
                } header: {
                    Text("Authentification")
                } footer: {
                    Text("Home Assistant exige un jeton d'accès longue durée, créé dans ton profil. Une URL complète est utile quand l'instance vit derrière un reverse proxy ou sur un sous-chemin.")
                }

                if let saveError {
                    Section {
                        VStack(alignment: .leading, spacing: 4) {
                            Text(saveError.message)
                                .font(.footnote)
                                .foregroundStyle(Palette.danger)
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
            .navigationTitle("Home Assistant")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Annuler") { dismiss() }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Ajouter") { Task { await save() } }
                        .disabled(!isValid || isSaving)
                }
            }
            .task { await loadCredentials() }
        }
    }

    // MARK: - État

    private var port: Int {
        let value = Int(portText.trimmingCharacters(in: .whitespaces)) ?? 8123
        return (1...65535).contains(value) ? value : 8123
    }

    private var isValid: Bool {
        credentialID != nil
            && !name.trimmingCharacters(in: .whitespaces).isEmpty
            && !address.trimmingCharacters(in: .whitespaces).isEmpty
    }

    private var body_: HomeHubBody {
        let trimmedURL = url.trimmingCharacters(in: .whitespaces)
        return HomeHubBody(
            name: name.trimmingCharacters(in: .whitespaces),
            address: address.trimmingCharacters(in: .whitespaces),
            port: port,
            credentialID: credentialID ?? 0,
            secure: secure,
            url: trimmedURL.isEmpty ? nil : trimmedURL)
    }

    // MARK: - Réseau

    private func loadCredentials() async {
        guard let client = session.client else { return }
        credentials.begin()
        do {
            let all: [Credential] = try await client.get("/credentials")
            // Le serveur n'accepte qu'un jeton pour un hub : on évite de
            // proposer un compte DSM qu'il refusera.
            let accepted = HostKind.homeassistant.acceptedCredentialKinds
            credentials = .loaded(accepted.isEmpty
                ? all
                : all.filter { accepted.contains($0.kind) })
        } catch let error as APIError {
            if !error.isCancellation { credentials = .failed(error) }
        } catch {
            credentials = .failed(APIError.transport(error))
        }
    }

    private func save() async {
        isSaving = true
        defer { isSaving = false }
        guard let client = session.client else { return }
        do {
            let _: JSONValue = try await client.post("/home", body: body_)
            await onCreated()
            dismiss()
        } catch let error as APIError {
            if error.kind == .unauthorized { session.handleUnauthorized() }
            saveError = error
        } catch {
            saveError = APIError.transport(error)
        }
    }
}
