import SwiftUI

/// Réglages d'affichage du serveur (`GET/PUT /settings/ui`).
///
/// Un seul réglage pour l'instant : la présence de l'hôte « Docker local ».
/// C'est le serveur qui crée ou retire la machine — l'app ne fait qu'envoyer
/// l'intention.
struct DisplaySettingsView: View {
    @Environment(SessionStore.self) private var session

    @State private var state: Loadable<UISettingsPayload> = .idle
    @State private var showLocalDocker = true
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
                Toggle("Machine « Docker local »", isOn: $showLocalDocker)
                    .disabled(isSaving)
            } header: {
                Text("Affichage")
            } footer: {
                Text("Ajoute (ou retire) l'hôte Docker du serveur lui-même : ses conteneurs apparaissent alors dans la liste des machines, sans configuration SSH. Le changement s'applique immédiatement côté serveur.")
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
        }
        .navigationTitle("Affichage")
        .navigationBarTitleDisplayMode(.inline)
        .refreshable { await load() }
        .task {
            await load()
            prepareIfNeeded()
        }
        .onChange(of: showLocalDocker) { previous, current in
            // Pas d'envoi au premier chargement : `prepareIfNeeded` vient de
            // poser la valeur lue sur le serveur.
            guard didPrepare, previous != current else { return }
            Task { await save(current) }
        }
    }

    private func prepareIfNeeded() {
        guard !didPrepare, let payload = state.value else { return }
        didPrepare = true
        showLocalDocker = payload.showLocalDocker
    }

    private func load() async {
        guard let client = session.client else { return }
        state.begin()
        do {
            state = .loaded(try await client.get("/settings/ui"))
            prepareIfNeeded()
        } catch let error as APIError {
            if error.kind == .unauthorized { session.handleUnauthorized() }
            if !error.isCancellation { state = .failed(error) }
        } catch {
            state = .failed(APIError.transport(error))
        }
    }

    private func save(_ value: Bool) async {
        guard let client = session.client else { return }
        isSaving = true
        error = nil
        defer { isSaving = false }
        do {
            let response: UISettingsPayload = try await client.put(
                "/settings/ui", body: UISettingsPayload(showLocalDocker: value))
            state = .loaded(response)
        } catch let apiError as APIError {
            if apiError.kind == .unauthorized { session.handleUnauthorized() }
            error = apiError
        } catch {
            self.error = APIError.transport(error)
        }
    }
}

/// Réponse de `GET /settings/ui`.
struct UISettingsPayload: Codable, Sendable {
    var showLocalDocker: Bool

    enum CodingKeys: String, CodingKey {
        case showLocalDocker = "show_local_docker"
    }

    init(showLocalDocker: Bool) {
        self.showLocalDocker = showLocalDocker
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        showLocalDocker = (try? c.decode(Bool.self, forKey: .showLocalDocker)) ?? true
    }
}
