import SwiftUI
import UniformTypeIdentifiers

/// Torrents de la seedbox : la liste se rafraîchit toute seule, et les actions
/// passent toujours par une sélection explicite.
///
/// Le rafraîchissement à trois secondes est ce qui rend l'écran utilisable : un
/// téléchargement se surveille, il ne se consulte pas.
struct SeedboxTorrentsView: View {
    @Environment(SessionStore.self) private var session

    @State private var state: Loadable<SeedboxTorrents> = .idle
    @State private var filter: SeedboxTorrentFilter = .all
    @State private var sort: SeedboxTorrentSort = .added
    @State private var selection: Set<Int> = []
    @State private var runner = ActionRunner()

    @State private var showsAdd = false
    @State private var addText = ""
    @State private var addError: APIError?
    @State private var isAdding = false
    @State private var isImporting = false
    @State private var removal: TorrentRemovalRequest?

    var body: some View {
        List {
            if let error = state.error, state.value != nil {
                InlineErrorBanner(error: error) { Task { await load() } }
                    .listRowBackground(Color.clear)
            }

            if let response = state.value {
                if response.torrents.isEmpty {
                    Section {
                        if response.total == 0 {
                            EmptyState(
                                title: "Aucun torrent",
                                message: "Rien en cours. Ajoute un magnet, une URL ou un fichier .torrent pour lancer un téléchargement.",
                                symbol: "arrow.down.circle",
                                actionTitle: "Ajouter un torrent",
                                action: { showsAdd = true })
                                .listRowBackground(Color.clear)
                        } else {
                            EmptyState(
                                title: "Aucun résultat",
                                message: "Aucun torrent ne correspond à ce filtre.",
                                symbol: "arrow.down.circle")
                                .listRowBackground(Color.clear)
                        }
                    }
                } else {
                    Section {
                        ForEach(response.torrents) { torrent in
                            Button {
                                toggle(torrent.id)
                            } label: {
                                TorrentRow(torrent: torrent, isSelected: selection.contains(torrent.id))
                            }
                            .buttonStyle(.plain)
                            .contextMenu {
                                Button("Démarrer", systemImage: "play.fill") {
                                    Task { await apply(.start, ids: [torrent.id]) }
                                }
                                Button("Mettre en pause", systemImage: "pause.fill") {
                                    Task { await apply(.stop, ids: [torrent.id]) }
                                }
                                Button("Vérifier", systemImage: "checkmark.seal") {
                                    Task { await apply(.verify, ids: [torrent.id]) }
                                }
                                Button("Réannoncer", systemImage: "antenna.radiowaves.left.and.right") {
                                    Task { await apply(.reannounce, ids: [torrent.id]) }
                                }
                                Divider()
                                Button("Retirer…", systemImage: "trash", role: .destructive) {
                                    removal = TorrentRemovalRequest(ids: [torrent.id])
                                }
                            }
                        }
                    } header: {
                        Text("\(response.count) affichés sur \(response.total)")
                    } footer: {
                        Text("Touche un torrent pour le sélectionner. Les actions groupées apparaissent en bas de l'écran.")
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
        .safeAreaInset(edge: .bottom, spacing: 0) { selectionBar }
        .toolbar {
            ToolbarItem(placement: .topBarTrailing) {
                Button("Ajouter", systemImage: "plus") { showsAdd = true }
            }
            ToolbarItem(placement: .topBarTrailing) {
                Menu {
                    Picker("Filtre", selection: $filter) {
                        ForEach(SeedboxTorrentFilter.allCases) { Text($0.label).tag($0) }
                    }
                    Picker("Tri", selection: $sort) {
                        ForEach(SeedboxTorrentSort.allCases) { Text($0.label).tag($0) }
                    }
                    Divider()
                    Button("Tout sélectionner", systemImage: "checkmark.circle") {
                        selection = Set(state.value?.torrents.map(\.id) ?? [])
                    }
                    Button("Vider la sélection", systemImage: "xmark.circle") {
                        selection.removeAll()
                    }
                    .disabled(selection.isEmpty)
                } label: {
                    Label("Filtres", systemImage: "line.3.horizontal.decrease.circle")
                }
            }
        }
        .sheet(isPresented: $showsAdd) { addSheet }
        .sheet(item: $removal) { request in
            TorrentRemovalSheet(count: request.ids.count) { deleteData in
                Task { await remove(request.ids, deleteData: deleteData) }
            }
        }
        .fileImporter(isPresented: $isImporting,
                      allowedContentTypes: [UTType(filenameExtension: "torrent") ?? .data],
                      allowsMultipleSelection: true) { result in
            Task { await importFiles(result) }
        }
        .actionResult(runner)
        .task(id: refreshKey) {
            // Trois secondes : la cadence reste tenable pour le serveur, et un
            // débit qui bouge se voit tout de suite.
            while !Task.isCancelled {
                await load()
                try? await Task.sleep(for: .seconds(3))
            }
        }
    }

    private var refreshKey: String { "\(filter.rawValue)|\(sort.rawValue)" }

    // MARK: - Barre de sélection

    @ViewBuilder
    private var selectionBar: some View {
        if !selection.isEmpty {
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 8) {
                    Text(Format.plural(selection.count, "sélectionné", "sélectionnés"))
                        .font(.caption.weight(.medium))
                        .foregroundStyle(.secondary)
                    ForEach([SeedboxTorrentAction.start, .stop, .verify, .reannounce]) { action in
                        Button {
                            Task { await apply(action) }
                        } label: {
                            Label(action.label, systemImage: action.symbol)
                                .font(.caption.weight(.medium))
                        }
                        .buttonStyle(.bordered)
                        .controlSize(.small)
                    }
                    Button(role: .destructive) {
                        removal = TorrentRemovalRequest(ids: Array(selection).sorted())
                    } label: {
                        Label("Retirer", systemImage: "trash")
                            .font(.caption.weight(.medium))
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                }
                .padding(.horizontal, 16)
                .padding(.vertical, 10)
            }
            .background(.bar)
            .overlay(alignment: .top) { Divider() }
        }
    }

    // MARK: - Ajout

    private var addSheet: some View {
        NavigationStack {
            Form {
                Section {
                    TextField("magnet:?xt=urn:btih:… ou https://…/fichier.torrent",
                              text: $addText, axis: .vertical)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                        .font(.callout.monospaced())
                        .lineLimit(2...5)
                } header: {
                    Text("Lien")
                } footer: {
                    Text("Un lien par ligne. Un magnet ou une URL .torrent ; pour un fichier, utilise le bouton ci-dessous.")
                }

                Section {
                    Button("Choisir un fichier .torrent…", systemImage: "doc.badge.plus") {
                        showsAdd = false
                        isImporting = true
                    }
                } footer: {
                    Text("Le fichier est envoyé au serveur en base64 — il n'est jamais déposé sur la seedbox autrement que par Transmission.")
                }

                if let addError {
                    Section {
                        VStack(alignment: .leading, spacing: 4) {
                            Text(addError.message)
                                .font(.footnote.weight(.medium))
                            if let hint = addError.hint {
                                Text(hint)
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                            }
                        }
                        .foregroundStyle(Palette.danger)
                    }
                }
            }
            .navigationTitle("Ajouter un torrent")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Annuler") { showsAdd = false }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Ajouter") { Task { await submit() } }
                        .disabled(lines.isEmpty || isAdding)
                }
            }
        }
    }

    private var lines: [String] {
        addText
            .split(whereSeparator: \.isNewline)
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty }
    }

    private func submit() async {
        guard let client = session.client else { return }
        isAdding = true
        addError = nil
        defer { isAdding = false }

        var added = 0
        var duplicates = 0
        for line in lines {
            do {
                let response: SeedboxTorrentAdded = try await client.post(
                    "/seedbox/torrents",
                    body: SeedboxTorrentAddPayload(magnet: line, url: nil, metainfo: nil, paused: false))
                if response.duplicate { duplicates += 1 } else { added += 1 }
            } catch let error as APIError {
                if error.kind == .unauthorized { session.handleUnauthorized() }
                addError = error
                break
            } catch {
                addError = APIError.transport(error)
                break
            }
        }

        guard addError == nil else { return }
        showsAdd = false
        addText = ""
        var detail = "\(Format.plural(added, "torrent")) ajouté\(added > 1 ? "s" : "")."
        if duplicates > 0 {
            detail += " \(Format.plural(duplicates, "doublon")) ignoré\(duplicates > 1 ? "s" : "") : déjà présent\(duplicates > 1 ? "s" : "") dans Transmission."
        }
        runner.outcome = ActionRunner.Outcome(title: "Ajout", succeeded: true, detail: detail)
        await load()
    }

    private func importFiles(_ result: Result<[URL], Error>) async {
        guard let client = session.client else { return }
        switch result {
        case .failure(let error):
            runner.outcome = ActionRunner.Outcome(title: "Import", succeeded: false,
                                                 detail: error.localizedDescription)
        case .success(let urls):
            var added = 0
            var duplicates = 0
            var failure: String?
            for url in urls {
                let scoped = url.startAccessingSecurityScopedResource()
                defer { if scoped { url.stopAccessingSecurityScopedResource() } }
                guard let data = try? Data(contentsOf: url) else {
                    failure = "Lecture impossible de « \(url.lastPathComponent) »."
                    continue
                }
                do {
                    let response: SeedboxTorrentAdded = try await client.post(
                        "/seedbox/torrents",
                        body: SeedboxTorrentAddPayload(magnet: nil, url: nil,
                                                       metainfo: data.base64EncodedString(),
                                                       paused: false))
                    if response.duplicate { duplicates += 1 } else { added += 1 }
                } catch let error as APIError {
                    failure = "\(url.lastPathComponent) : \(error.message)"
                } catch {
                    failure = "\(url.lastPathComponent) : \(error.localizedDescription)"
                }
            }
            let detail = "\(Format.plural(added, "fichier")) ajouté\(added > 1 ? "s" : "")."
                + (duplicates > 0 ? " \(duplicates) déjà présent\(duplicates > 1 ? "s" : "")." : "")
                + (failure.map { "\n\n\($0)" } ?? "")
            runner.outcome = ActionRunner.Outcome(title: "Import de fichiers",
                                                  succeeded: failure == nil, detail: detail)
            await load()
        }
    }

    // MARK: - Actions

    private func toggle(_ id: Int) {
        if selection.contains(id) {
            selection.remove(id)
        } else {
            selection.insert(id)
        }
    }

    private func apply(_ action: SeedboxTorrentAction) async {
        await apply(action, ids: Array(selection).sorted())
    }

    private func apply(_ action: SeedboxTorrentAction, ids: [Int]) async {
        guard let client = session.client, !ids.isEmpty else { return }
        await runner.run("\(action.label) · \(Format.plural(ids.count, "torrent"))") {
            let _: JSONValue = try await client.post(
                "/seedbox/torrents/action",
                body: SeedboxTorrentActionPayload(ids: ids, action: action.rawValue))
            return "\(Format.plural(ids.count, "torrent")) → \(action.label.lowercased())."
        }
        await load()
    }

    private func remove(_ ids: [Int], deleteData: Bool) async {
        guard let client = session.client, !ids.isEmpty else { return }
        await runner.run(deleteData ? "Suppression des fichiers" : "Retrait des torrents") {
            let _: JSONValue = try await client.post(
                "/seedbox/torrents/remove",
                body: SeedboxTorrentRemovePayload(ids: ids, delete_data: deleteData))
            return deleteData
                ? "\(Format.plural(ids.count, "torrent")) retiré\(ids.count > 1 ? "s" : "") avec leurs fichiers."
                : "\(Format.plural(ids.count, "torrent")) retiré\(ids.count > 1 ? "s" : "") de Transmission. Les fichiers restent sur la seedbox."
        }
        selection.subtract(ids)
        await load()
    }

    // MARK: - Réseau

    private func load() async {
        guard let client = session.client else { return }
        state.begin()
        do {
            let response: SeedboxTorrents = try await client.get(
                "/seedbox/torrents",
                query: ["filter": filter.rawValue, "sort": sort.rawValue])
            state = .loaded(response)
            // Une sélection ne doit pas survivre à la disparition de son torrent.
            let alive = Set(response.torrents.map(\.id))
            if !selection.isSubset(of: alive) { selection.formIntersection(alive) }
        } catch let error as APIError {
            if error.kind == .unauthorized { session.handleUnauthorized() }
            if !error.isCancellation { state = .failed(error) }
        } catch {
            state = .failed(APIError.transport(error))
        }
    }
}

// MARK: - Ligne

private struct TorrentRow: View {
    let torrent: SeedboxTorrent
    let isSelected: Bool

    var body: some View {
        HStack(alignment: .top, spacing: 10) {
            Image(systemName: isSelected ? "checkmark.circle.fill" : "circle")
                .foregroundStyle(isSelected ? Color.accentColor : Color.secondary.opacity(0.5))
                .imageScale(.medium)
                .frame(width: 22)

            VStack(alignment: .leading, spacing: 4) {
                Text(torrent.name)
                    .font(.subheadline)
                    .foregroundStyle(.primary)
                    .lineLimit(2)

                ProgressView(value: torrent.progress)
                    .tint(torrent.hasError ? Palette.danger : Color.accentColor)

                HStack(spacing: 6) {
                    Text(torrent.hasError ? torrent.errorString : torrent.statusLabel)
                        .foregroundStyle(torrent.hasError ? Palette.danger : .secondary)
                        .lineLimit(1)
                    Text("·")
                    Text(Format.percent(torrent.percent, digits: 0))
                        .monospacedDigit()
                    if let eta = torrent.etaLabel {
                        Text("·")
                        Text(eta)
                    }
                }
                .font(.caption2)
                .foregroundStyle(.secondary)

                HStack(spacing: 8) {
                    Label(Format.bitrate(torrent.rateDownload), systemImage: "arrow.down")
                    Label(Format.bitrate(torrent.rateUpload), systemImage: "arrow.up")
                    Label(Format.number(torrent.uploadRatio, digits: 2), systemImage: "scalemass")
                    Label(Format.bytes(torrent.totalSize), systemImage: "internaldrive")
                }
                .font(.caption2)
                .foregroundStyle(.tertiary)
                .lineLimit(1)
            }
        }
        .padding(.vertical, 2)
        .contentShape(Rectangle())
        .accessibilityElement(children: .combine)
    }
}

// MARK: - Confirmation de retrait

/// Demande de retrait, retenue jusqu'à confirmation.
struct TorrentRemovalRequest: Identifiable, Hashable {
    let id = UUID()
    let ids: [Int]
}

/// Confirmation de retrait, avec le drapeau destructif **décoché par défaut**.
///
/// `delete_data` n'est envoyé que si l'utilisateur l'a explicitement coché : le
/// serveur envoie ensuite `delete-local-data` à Transmission, et les fichiers ne
/// reviennent pas.
private struct TorrentRemovalSheet: View {
    let count: Int
    let onConfirm: (Bool) -> Void

    @Environment(\.dismiss) private var dismiss
    @State private var deleteData = false

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    Toggle("Supprimer aussi les fichiers", isOn: $deleteData)
                        .tint(Palette.danger)
                } header: {
                    Text("\(Format.plural(count, "torrent")) à retirer")
                } footer: {
                    if deleteData {
                        Text("Les données téléchargées seront effacées du disque de la seedbox. Cette action est irréversible.")
                            .foregroundStyle(Palette.danger)
                    } else {
                        Text("Par défaut, seul le torrent est retiré de Transmission : les fichiers restent sur la seedbox.")
                    }
                }
            }
            .navigationTitle("Retirer")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Annuler") { dismiss() }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button(deleteData ? "Supprimer" : "Retirer", role: .destructive) {
                        let flag = deleteData
                        dismiss()
                        onConfirm(flag)
                    }
                }
            }
        }
        .presentationDetents([.medium])
    }
}
