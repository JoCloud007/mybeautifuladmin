import SwiftUI

/// Téléchargement d'un modèle sur un serveur d'inférence.
///
/// Le serveur répond en `text/event-stream` : chaque fragment porte l'état
/// d'avancement du téléchargement. La barre progresse donc en direct, et le
/// nom demandé se corrige à la volée — un modèle Ollama s'appelle
/// `llama3.1:8b`, pas `llama3.1`.
struct ModelPullView: View {
    let endpoint: AIEndpoint
    let onPulled: () async -> Void

    @Environment(SessionStore.self) private var session
    @Environment(\.dismiss) private var dismiss

    @State private var model = ""
    @State private var progress: Loadable<PullProgress> = .idle
    @State private var isPulling = false
    @State private var failure: String?

    /// Les noms que le serveur connaît déjà : les reprendre évite la faute de
    /// frappe qui coûte un téléchargement de plusieurs giga-octets.
    private var suggestions: [String] {
        endpoint.models.map(\.name)
    }

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    TextField("Modèle (ex. llama3.1:8b)", text: $model)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                        .font(.callout.monospaced())
                        .disabled(isPulling)
                } header: {
                    Text("À télécharger")
                } footer: {
                    Text("Le nom doit être celui du registre : un modèle Ollama porte sa taille après deux-points (« llama3.1:8b »). Un modèle déjà présent est simplement revérifié.")
                }

                if !suggestions.isEmpty {
                    Section {
                        Text("Déjà sur ce serveur")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                        ForEach(suggestions, id: \.self) { name in
                            Text(name)
                                .font(.callout.monospaced())
                        }
                    }
                }

                progressSection

                Section {
                    Button {
                        Task { await pull() }
                    } label: {
                        HStack {
                            Label(isPulling ? "Téléchargement…" : "Télécharger",
                                  systemImage: "arrow.down.circle")
                            Spacer()
                            if isPulling { ProgressView().controlSize(.small) }
                        }
                    }
                    .disabled(!canPull || isPulling)
                } footer: {
                    if let failure {
                        Text(failure)
                            .foregroundStyle(Palette.danger)
                    }
                }
            }
            .navigationTitle("Télécharger un modèle")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Fermer") { dismiss() }
                }
            }
        }
    }

    @ViewBuilder
    private var progressSection: some View {
        switch progress {
        case .idle:
            EmptyView()
        case .loading:
            Section {
                HStack {
                    ProgressView().controlSize(.small)
                    Text("Le serveur prépare le téléchargement…")
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                }
            }
        case .failed(let error):
            Section {
                Label(error.message, systemImage: "exclamationmark.triangle.fill")
                    .font(.footnote)
                    .foregroundStyle(Palette.warn)
            }
        case .loaded(let value):
            Section {
                if let error = value.error {
                    Label(error, systemImage: "exclamationmark.triangle.fill")
                        .font(.footnote)
                        .foregroundStyle(Palette.danger)
                        .fixedSize(horizontal: false, vertical: true)
                } else {
                    if let fraction = value.fraction {
                        MetricBar(title: value.status ?? "Téléchargement",
                                  value: fraction * 100,
                                  detail: Format.percent(fraction * 100, digits: 0),
                                  warnAt: 101, criticalAt: 102)
                    } else {
                        Label(value.label, systemImage: "arrow.down.circle")
                            .font(.footnote)
                            .foregroundStyle(.secondary)
                    }
                    if value.done {
                        Label("Terminé — le modèle est sur le serveur.", systemImage: "checkmark.seal.fill")
                            .font(.footnote)
                            .foregroundStyle(Palette.ok)
                    }
                }
            } header: {
                Text("Avancement")
            }
        }
    }

    private var canPull: Bool {
        !model.trimmingCharacters(in: .whitespaces).isEmpty && endpoint.can("pull")
    }

    private func pull() async {
        guard let client = session.client else { return }
        let wanted = model.trimmingCharacters(in: .whitespaces)
        isPulling = true
        failure = nil
        progress = .loading
        defer { isPulling = false }

        var last = PullProgress(done: false)
        do {
            for try await chunk in client.stream("/ai/endpoints/\(endpoint.id)/pull",
                                                 body: ModelPullRequest(model: wanted)) {
                let step = PullProgress(chunk: chunk)
                last = step
                progress = .loaded(step)
                if step.error != nil { break }
                if step.done { break }
            }
            if let error = last.error {
                failure = error
            } else {
                await onPulled()
            }
        } catch let error as APIError {
            if error.kind == .unauthorized { session.handleUnauthorized() }
            progress = .failed(error)
            failure = error.message
        } catch {
            progress = .failed(APIError.transport(error))
            failure = error.localizedDescription
        }
    }
}
