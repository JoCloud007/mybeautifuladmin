import SwiftUI

/// Journal : les évènements du serveur, et les actions d'administration
/// exécutées sur le parc.
///
/// Deux histoires différentes, deux onglets : ce que la supervision a observé
/// d'un côté, ce que quelqu'un (ou le planificateur) a déclenché de l'autre.
struct EventsView: View {
    @State private var tab: EventsTab = .events

    var body: some View {
        Group {
            switch tab {
            case .events: EventsFeedTab()
            case .actions: ActionLogView()
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(Color(.systemGroupedBackground))
        .safeAreaInset(edge: .top, spacing: 0) {
            Picker("Section", selection: $tab) {
                ForEach(EventsTab.allCases) { Text($0.label).tag($0) }
            }
            .pickerStyle(.segmented)
            .padding(.horizontal)
            .padding(.vertical, 8)
            .background(.bar)
        }
        .navigationTitle("Journal")
    }
}

enum EventsTab: String, CaseIterable, Identifiable, Sendable {
    case events, actions

    var id: String { rawValue }

    var label: String {
        switch self {
        case .events: "Évènements"
        case .actions: "Actions"
        }
    }
}

// MARK: - Évènements

struct EventsFeedTab: View {
    @Environment(SessionStore.self) private var session
    @Environment(LiveStore.self) private var live

    @State private var state: Loadable<EventsResponse> = .idle
    @State private var search = ""
    @State private var level: EventLevel?
    @State private var source: String?
    @State private var showsLiveFeed = true
    @State private var selected: EventItem?

    var body: some View {
        List {
            filterSection

            if showsLiveFeed && !live.events.isEmpty && search.isEmpty && level == nil && source == nil {
                Section("En direct") {
                    ForEach(live.events.prefix(15)) { event in
                        Button {
                            selected = event
                        } label: {
                            EventRow(event: event)
                        }
                        .buttonStyle(.plain)
                    }
                }
            }

            if let response = state.value {
                Section(response.events.isEmpty ? "" : "Historique") {
                    if response.events.isEmpty {
                        EmptyState(title: "Aucun évènement",
                                   message: "Aucune ligne ne correspond à ces filtres.",
                                   symbol: "line.3.horizontal.decrease.circle")
                            .listRowBackground(Color.clear)
                    } else {
                        ForEach(response.events) { event in
                            Button {
                                selected = event
                            } label: {
                                EventRow(event: event)
                            }
                            .buttonStyle(.plain)
                            .listRowSeparator(.visible)
                        }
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
        .searchable(text: $search, prompt: "Rechercher dans les messages")
        .refreshable { await load() }
        .task(id: FilterKey(search: search, level: level, source: source)) {
            // Laisse la frappe se poser avant d'interroger le serveur.
            try? await Task.sleep(for: .milliseconds(search.isEmpty ? 0 : 350))
            guard !Task.isCancelled else { return }
            await load()
        }
        .toolbar {
            ToolbarItem(placement: .topBarTrailing) {
                Menu {
                    Toggle("Flux en direct", isOn: $showsLiveFeed)
                    Divider()
                    Picker("Niveau", selection: $level) {
                        Text("Tous les niveaux").tag(EventLevel?.none)
                        Text("Information").tag(EventLevel?.some(.info))
                        Text("Avertissement").tag(EventLevel?.some(.warning))
                        Text("Critique").tag(EventLevel?.some(.critical))
                    }
                } label: {
                    Label("Filtres", systemImage: "line.3.horizontal.decrease.circle")
                }
            }
        }
        .sheet(item: $selected) { event in
            EventDetailSheet(event: event)
        }
    }

    private var filterSection: some View {
        Section {
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 8) {
                    FilterChip(title: "Tout", isOn: source == nil && level == nil) {
                        source = nil
                        level = nil
                    }
                    ForEach(state.value?.sources.prefix(8) ?? []) { entry in
                        FilterChip(title: "\(entry.source) (\(entry.count))",
                                   isOn: source == entry.source) {
                            source = source == entry.source ? nil : entry.source
                        }
                    }
                }
                .padding(.vertical, 2)
            }
            .scrollClipDisabled()
            .listRowInsets(EdgeInsets(top: 8, leading: 16, bottom: 8, trailing: 16))
        }
        .listRowBackground(Color.clear)
    }

    private struct FilterKey: Equatable {
        let search: String
        let level: EventLevel?
        let source: String?
    }

    private func load() async {
        guard let client = session.client else { return }
        state.begin()
        do {
            let response: EventsResponse = try await client.get("/events", query: [
                "limit": "200",
                "level": level?.rawValue,
                "source": source,
                "search": search.isEmpty ? nil : search,
            ])
            state = .loaded(response)
        } catch let error as APIError {
            if error.kind == .unauthorized { session.handleUnauthorized() }
            if !error.isCancellation { state = .failed(error) }
        } catch {
            state = .failed(APIError.transport(error))
        }
    }
}

// MARK: - Détail d'un évènement

/// Détail d'une ligne du journal : le message entier, le JSON `data` tel que le
/// serveur l'a écrit, et un lien vers la machine concernée.
struct EventDetailSheet: View {
    let event: EventItem

    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            List {
                Section("Évènement") {
                    LabeledValue(label: "Instant", value: Format.fullDate(event.time))
                    LabeledValue(label: "Niveau", value: event.level.label)
                    LabeledValue(label: "Source", value: event.source)
                    if let host = event.hostName {
                        LabeledValue(label: "Machine", value: host)
                    }
                }

                Section("Message") {
                    Text(event.message)
                        .font(.callout)
                        .textSelection(.enabled)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }

                if let data = event.data, !data.isEmpty {
                    Section {
                        Text(Self.prettyJSON(data))
                            .font(.caption.monospaced())
                            .textSelection(.enabled)
                            .frame(maxWidth: .infinity, alignment: .leading)
                    } header: {
                        Text("Données")
                    } footer: {
                        Text("Le champ `data` de l'évènement, tel que le serveur l'a enregistré.")
                    }
                }

                if let hostID = event.hostID, hostID > 0 {
                    Section {
                        NavigationLink(value: EventHostRoute(id: hostID,
                                                             name: event.hostName ?? "Machine \(hostID)")) {
                            Label("Ouvrir la fiche de \(event.hostName ?? "la machine")",
                                  systemImage: "server.rack")
                        }
                    }
                }
            }
            .listStyle(.insetGrouped)
            .navigationTitle("Évènement")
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

    /// Le JSONB du serveur, remis en forme — illisible autrement.
    static func prettyJSON(_ data: [String: JSONValue]) -> String {
        guard let encoded = try? JSONEncoder().encode(data),
              let object = try? JSONSerialization.jsonObject(with: encoded),
              let pretty = try? JSONSerialization.data(withJSONObject: object,
                                                       options: [.prettyPrinted, .sortedKeys]),
              let text = String(data: pretty, encoding: .utf8)
        else { return Format.placeholder }
        return text
    }
}

/// Destination de navigation vers une fiche de machine, depuis le journal.
struct EventHostRoute: Hashable {
    let id: Int
    let name: String
}
