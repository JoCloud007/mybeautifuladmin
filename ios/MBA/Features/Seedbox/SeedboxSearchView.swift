import SwiftUI

/// Recherche Jackett agrégée : tous les indexers d'un coup, triés par seeders.
///
/// Le serveur fait déjà le tri et la dé-duplication par info-hash ; l'écran ne
/// fait que masquer ce qui ne se téléchargera pas et proposer l'ajout en un
/// geste.
struct SeedboxSearchView: View {
    @Environment(SessionStore.self) private var session

    @State private var state: Loadable<SeedboxSearchResponse> = .idle
    @State private var query = ""
    @State private var category: SeedboxSearchCategory = .all
    @State private var hidesSterile = true
    @State private var runner = ActionRunner()
    @State private var pendingKey: String = ""

    var body: some View {
        List {
            if let error = state.error, state.value != nil {
                InlineErrorBanner(error: error) { Task { await load() } }
                    .listRowBackground(Color.clear)
            }

            if query.trimmingCharacters(in: .whitespaces).isEmpty {
                Section {
                    EmptyState(
                        title: "Cherche un titre",
                        message: "La recherche interroge tous les indexers Jackett configurés et renvoie les résultats les mieux seedés en premier.",
                        symbol: "magnifyingglass")
                        .listRowBackground(Color.clear)
                }
            } else if let response = state.value {
                healthSection(response)

                let visible = results(from: response)
                if visible.isEmpty {
                    Section {
                        EmptyState(
                            title: "Aucun résultat",
                            message: hidesSterile && response.results.contains(where: { $0.seeders == 0 })
                                ? "Seuls des résultats sans aucun seeder ont été trouvés — décoche le filtre pour les voir."
                                : "Rien ne correspond à « \(response.query) ».",
                            symbol: "magnifyingglass")
                            .listRowBackground(Color.clear)
                    }
                } else {
                    Section {
                        ForEach(visible) { result in
                            SearchResultRow(result: result, isAdding: isAdding(result)) {
                                Task { await add(result) }
                            }
                        }
                    } header: {
                        Text("\(Format.plural(visible.count, "résultat")) · triés par seeders")
                    }
                }
            }
        }
        .listStyle(.insetGrouped)
        .overlay {
            if state.isLoading, state.value == nil {
                ProgressView().controlSize(.large)
            } else if let error = state.error, state.value == nil {
                ErrorState(error: error) { Task { await load() } }
            }
        }
        .navigationTitle("Recherche")
        .navigationBarTitleDisplayMode(.inline)
        .searchable(text: $query, prompt: "Titre, année…")
        .onSubmit(of: .search) { Task { await load() } }
        .searchScopes($category) {
            ForEach(SeedboxSearchCategory.allCases) { option in
                Text(option.label).tag(option)
            }
        }
        .toolbar {
            ToolbarItem(placement: .topBarTrailing) {
                Menu {
                    Toggle("Masquer les résultats sans seeder", isOn: $hidesSterile)
                } label: {
                    Label("Filtres", systemImage: "line.3.horizontal.decrease.circle")
                }
            }
        }
        .actionResult(runner)
        .task(id: pendingKey) {
            let trimmed = query.trimmingCharacters(in: .whitespaces)
            guard !trimmed.isEmpty else {
                state = .idle
                return
            }
            // Laisse la frappe se poser : une recherche Jackett coûte plusieurs
            // secondes et interroge tous les indexers.
            try? await Task.sleep(for: .milliseconds(400))
            guard !Task.isCancelled else { return }
            await load()
        }
        .onChange(of: query) { _, value in pendingKey = "\(value)|\(category.rawValue)" }
        .onChange(of: category) { _, value in pendingKey = "\(query)|\(value.rawValue)" }
    }

    // MARK: - Santé des indexers

    private func healthSection(_ response: SeedboxSearchResponse) -> some View {
        Section {
            VStack(alignment: .leading, spacing: 8) {
                HStack(spacing: 8) {
                    StatusBadge(text: "\(response.indexersOK) OK",
                                color: Palette.ok, symbol: "checkmark.circle.fill")
                    if response.indexersFailed > 0 {
                        StatusBadge(text: "\(response.indexersFailed) en échec",
                                    color: Palette.warn, symbol: "exclamationmark.triangle.fill")
                    }
                    Spacer(minLength: 4)
                    Text(Format.milliseconds(Double(response.elapsedMS)))
                        .font(.caption.monospacedDigit())
                        .foregroundStyle(.secondary)
                }
                let failing = response.indexers.filter { !$0.ok }
                if !failing.isEmpty {
                    DisclosureGroup("Indexers en échec") {
                        VStack(alignment: .leading, spacing: 6) {
                            ForEach(failing) { indexer in
                                VStack(alignment: .leading, spacing: 1) {
                                    Text(indexer.name.isEmpty ? indexer.id : indexer.name)
                                        .font(.caption.weight(.medium))
                                    if !indexer.error.isEmpty {
                                        Text(indexer.error)
                                            .font(.caption2)
                                            .foregroundStyle(.secondary)
                                            .lineLimit(2)
                                    }
                                }
                                .frame(maxWidth: .infinity, alignment: .leading)
                            }
                        }
                        .padding(.top, 4)
                    }
                    .font(.caption)
                }
            }
            .listRowBackground(Color.clear)
        }
    }

    // MARK: - Résultats

    private func results(from response: SeedboxSearchResponse) -> [SeedboxSearchResult] {
        let base = hidesSterile ? response.results.filter { $0.seeders > 0 } : response.results
        // Le serveur trie déjà, mais un filtre local peut casser cet ordre : on
        // retrie pour que « triés par seeders » reste vrai à l'écran.
        return base.sorted { left, right in
            if left.seeders != right.seeders { return left.seeders > right.seeders }
            return left.title.localizedStandardCompare(right.title) == .orderedAscending
        }
    }

    private func isAdding(_ result: SeedboxSearchResult) -> Bool {
        runner.runningTitle != nil && runner.runningTitle?.contains(result.id) == true
    }

    private func add(_ result: SeedboxSearchResult) async {
        guard let client = session.client else { return }
        let source = result.addSource
        guard source.magnet != nil || source.url != nil else { return }
        await runner.run("Ajout · \(result.title.prefix(40))") {
            let response: SeedboxTorrentAdded = try await client.post(
                "/seedbox/torrents",
                body: SeedboxTorrentAddPayload(magnet: source.magnet, url: source.url,
                                               metainfo: nil, paused: false))
            if response.duplicate {
                return "« \(response.name.isEmpty ? result.title : response.name) » est déjà présent dans Transmission."
            }
            return "« \(response.name.isEmpty ? result.title : response.name) » envoyé à Transmission."
        }
    }

    // MARK: - Réseau

    private func load() async {
        guard let client = session.client else { return }
        let trimmed = query.trimmingCharacters(in: .whitespaces)
        guard !trimmed.isEmpty else { return }
        state.begin()
        do {
            let response: SeedboxSearchResponse = try await client.get(
                "/seedbox/search",
                query: ["q": trimmed, "category": category.rawValue])
            state = .loaded(response)
        } catch let error as APIError {
            if error.kind == .unauthorized { session.handleUnauthorized() }
            if !error.isCancellation { state = .failed(error) }
        } catch {
            state = .failed(APIError.transport(error))
        }
    }
}

// MARK: - Ligne

private struct SearchResultRow: View {
    let result: SeedboxSearchResult
    let isAdding: Bool
    let onAdd: () -> Void

    var body: some View {
        HStack(alignment: .top, spacing: 10) {
            VStack(alignment: .leading, spacing: 3) {
                Text(result.title)
                    .font(.subheadline)
                    .lineLimit(2)
                HStack(spacing: 6) {
                    Text(Format.bytes(result.size))
                        .monospacedDigit()
                    if !result.indexer.isEmpty {
                        Text("·")
                        Text(result.indexer)
                    }
                    if let date = result.publishDate {
                        Text("·")
                        Text(Format.dateTime(date))
                    }
                }
                .font(.caption2)
                .foregroundStyle(.secondary)
                .lineLimit(1)

                HStack(spacing: 6) {
                    StatusBadge(text: "\(result.seeders) seeders",
                                color: result.seeders > 0 ? Palette.ok : Palette.danger,
                                symbol: "arrow.up.circle.fill")
                    if result.peers > 0 {
                        TagChip(text: "\(result.peers) pairs", symbol: "person.2")
                    }
                    if !result.categoryDesc.isEmpty {
                        TagChip(text: result.categoryDesc)
                    }
                }
            }

            Spacer(minLength: 4)

            Button {
                onAdd()
            } label: {
                if isAdding {
                    ProgressView().controlSize(.small)
                } else {
                    Label("Ajouter", systemImage: "plus.circle")
                        .labelStyle(.iconOnly)
                        .imageScale(.large)
                }
            }
            .buttonStyle(.plain)
            .foregroundStyle(result.canAdd ? Color.accentColor : Color.secondary)
            .disabled(!result.canAdd || isAdding)
            .accessibilityLabel("Ajouter \(result.title)")
        }
        .padding(.vertical, 2)
    }
}
