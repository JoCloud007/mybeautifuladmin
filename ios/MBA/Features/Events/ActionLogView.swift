import SwiftUI

/// Journal des actions d'administration (`GET /actions?limit=100`).
///
/// C'est la trace de ce qui a été *fait* : qui a redémarré quoi, quand, et avec
/// quelle sortie. La sortie complète n'est jamais tronquée — c'est justement le
/// détail qu'on vient lire après un échec.
struct ActionLogView: View {
    @Environment(SessionStore.self) private var session

    @State private var state: Loadable<[ActionLogEntry]> = .idle
    @State private var selected: ActionLogEntry?

    var body: some View {
        List {
            if let error = state.error, state.value != nil {
                InlineErrorBanner(error: error) { Task { await load() } }
                    .listRowBackground(Color.clear)
            }

            if let entries = state.value {
                if entries.isEmpty {
                    Section {
                        EmptyState(title: "Aucune action",
                                   message: "Les redémarrages, mises à jour et commandes lancés depuis l'app apparaîtront ici, avec leur sortie.",
                                   symbol: "text.alignleft")
                            .listRowBackground(Color.clear)
                    }
                } else {
                    Section {
                        ForEach(entries) { entry in
                            Button {
                                selected = entry
                            } label: {
                                ActionLogRow(entry: entry)
                            }
                            .buttonStyle(.plain)
                        }
                    } header: {
                        Text("Actions · \(entries.count)")
                    } footer: {
                        Text("Touche une ligne pour lire la sortie complète de la commande.")
                    }
                }
            }
        }
        .listStyle(.insetGrouped)
        .overlay {
            if state.isEmptyLoading, !state.isFailed {
                ProgressView().controlSize(.large)
            } else if let error = state.error, state.value == nil {
                ErrorState(error: error) { Task { await load() } }
            }
        }
        .refreshable { await load() }
        .task { await load() }
        .sheet(item: $selected) { entry in
            ActionOutputSheet(entry: entry)
        }
    }

    private func load() async {
        guard let client = session.client else { return }
        state.begin()
        do {
            let entries: [ActionLogEntry] = try await client.get("/actions", query: ["limit": "100"])
            state = .loaded(entries)
        } catch let error as APIError {
            if error.kind == .unauthorized { session.handleUnauthorized() }
            if !error.isCancellation { state = .failed(error) }
        } catch {
            state = .failed(APIError.transport(error))
        }
    }
}

private struct ActionLogRow: View {
    let entry: ActionLogEntry

    var body: some View {
        HStack(alignment: .top, spacing: 10) {
            Image(systemName: entry.symbol)
                .foregroundStyle(Palette.serviceStatus(entry.status))
                .imageScale(.small)
                .frame(width: 20)

            VStack(alignment: .leading, spacing: 3) {
                Text(entry.action)
                    .font(.subheadline)
                    .lineLimit(1)
                if let target = entry.target, !target.isEmpty {
                    Text(target)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .truncationMode(.middle)
                }
                HStack(spacing: 6) {
                    StatusBadge(text: entry.statusLabel,
                                color: Palette.serviceStatus(entry.status))
                    if let duration = entry.duration {
                        Text(Format.duration(duration))
                            .font(.caption2.monospacedDigit())
                            .foregroundStyle(.tertiary)
                    }
                }
            }

            Spacer(minLength: 6)

            VStack(alignment: .trailing, spacing: 2) {
                if let host = entry.hostName {
                    Text(host)
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
                if let author = entry.author {
                    Text(author)
                        .font(.caption2)
                        .foregroundStyle(.tertiary)
                        .lineLimit(1)
                }
                Text(Format.ago(entry.startedAt))
                    .font(.caption2)
                    .foregroundStyle(.tertiary)
            }
        }
        .padding(.vertical, 2)
        .contentShape(Rectangle())
    }
}

// MARK: - Sortie

/// Sortie complète d'une action, sans troncature.
private struct ActionOutputSheet: View {
    let entry: ActionLogEntry

    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            List {
                Section("Action") {
                    LabeledValue(label: "Action", value: entry.action, monospaced: true)
                    LabeledValue(label: "Cible", value: entry.target)
                    LabeledValue(label: "Machine", value: entry.hostName)
                    LabeledValue(label: "Statut", value: entry.statusLabel)
                    LabeledValue(label: "Auteur", value: entry.author)
                    LabeledValue(label: "Début", value: Format.fullDate(entry.startedAt))
                    LabeledValue(label: "Fin", value: entry.endedAt == nil
                                 ? (entry.isRunning ? "en cours" : Format.placeholder)
                                 : Format.fullDate(entry.endedAt))
                    if let duration = entry.duration {
                        LabeledValue(label: "Durée", value: Format.duration(duration))
                    }
                }

                if let output = entry.fullOutput {
                    Section {
                        Text(output)
                            .font(.caption.monospaced())
                            .textSelection(.enabled)
                            .frame(maxWidth: .infinity, alignment: .leading)
                    } header: {
                        Text("Sortie")
                    }
                } else {
                    Section {
                        Text(entry.isRunning
                             ? "L'action tourne encore : la sortie arrivera à la fin."
                             : "Cette action n'a produit aucune sortie.")
                            .font(.footnote)
                            .foregroundStyle(.secondary)
                    }
                }

                if let hostID = entry.hostID, hostID > 0 {
                    Section {
                        NavigationLink(value: EventHostRoute(id: hostID,
                                                             name: entry.hostName ?? "Machine \(hostID)")) {
                            Label("Ouvrir la fiche de \(entry.hostName ?? "la machine")",
                                  systemImage: "server.rack")
                        }
                    }
                }
            }
            .listStyle(.insetGrouped)
            .navigationTitle(entry.action)
            .navigationBarTitleDisplayMode(.inline)
            .navigationDestination(for: EventHostRoute.self) { route in
                HostDetailView(hostID: route.id, fallbackName: route.name)
            }
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("Fermer") { dismiss() }
                }
            }
        }
    }
}
