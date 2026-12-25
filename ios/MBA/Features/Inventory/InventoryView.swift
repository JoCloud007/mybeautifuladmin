import SwiftUI

/// Inventaire du parc : la fiche matérielle de chaque machine, et le classement
/// qu'on lui donne (catégorie, lieu, étiquettes).
///
/// L'écran sert aussi de poste de travail en masse : sélection multiple, barre
/// d'actions collante, export CSV pour le tableur.
struct InventoryView: View {
    @Environment(SessionStore.self) private var session

    @State private var state: Loadable<InventoryList> = .idle
    @State private var search = ""
    @State private var grouping: InventoryGrouping = .category
    @State private var categoryFilter: String?
    @State private var tagFilter: String?
    @State private var runner = ActionRunner()

    // Sélection multiple
    @State private var isSelecting = false
    @State private var selection: Set<Int> = []
    @State private var bulkField: BulkField?
    @State private var confirmsBulkDelete = false

    // Export CSV
    @State private var exportURL: URL?
    @State private var exportError: APIError?
    @State private var isExporting = false

    var body: some View {
        List {
            if let error = state.error, state.value != nil {
                InlineErrorBanner(error: error) { Task { await load() } }
                    .listRowBackground(Color.clear)
            }

            if let list = state.value {
                summarySection(list)
                if !list.categories.isEmpty || !list.tags.isEmpty {
                    chipsSection(list)
                }

                let groups = grouped(list.hosts)
                if groups.isEmpty {
                    Section {
                        EmptyState(title: list.hosts.isEmpty ? "Parc vide" : "Aucun résultat",
                                   message: list.hosts.isEmpty
                                       ? "Aucune machine déclarée dans MBA."
                                       : "Aucune machine ne correspond à « \(search) ».",
                                   symbol: "list.clipboard")
                            .listRowBackground(Color.clear)
                    }
                } else {
                    ForEach(groups, id: \.key) { group in
                        Section("\(group.key) · \(group.items.count)") {
                            ForEach(group.items) { item in
                                row(item)
                            }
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
        .safeAreaInset(edge: .bottom) {
            if isSelecting && !selection.isEmpty {
                selectionBar
            }
        }
        .navigationTitle("Inventaire")
        .searchable(text: $search, prompt: "Nom, modèle, série, processeur, note")
        .refreshable { await load() }
        .task { await load() }
        .toolbar {
            ToolbarItem(placement: .topBarLeading) {
                if isSelecting {
                    Button("Terminer") { endSelection() }
                } else {
                    Button("Sélectionner", systemImage: "checkmark.circle") {
                        isSelecting = true
                    }
                }
            }
            ToolbarItem(placement: .topBarTrailing) {
                // Sous forme de `Picker` nu, la barre lui réserve toute la
                // largeur de son libellé et mord sur le titre.
                Menu {
                    Picker("Regrouper par", selection: $grouping) {
                        ForEach(InventoryGrouping.allCases) { Text($0.label).tag($0) }
                    }
                    Divider()
                    if let exportURL {
                        ShareLink(item: exportURL) {
                            Label("Partager l'inventaire", systemImage: "square.and.arrow.up")
                        }
                    } else {
                        Button("Exporter en CSV", systemImage: "arrow.down.doc") {
                            Task { await exportCSV() }
                        }
                    }
                } label: {
                    Label("Regrouper", systemImage: "line.3.horizontal.decrease.circle")
                }
            }
        }
        .navigationDestination(for: InventoryItem.self) { item in
            InventoryDetailView(item: item) { await load() }
        }
        .sheet(item: $bulkField) { field in
            BulkEditorView(field: field) { patch in
                // Le formulaire ne connaît pas la sélection : c'est l'écran qui
                // la porte, et le serveur exige au moins un identifiant.
                var payload = patch
                payload.hostIDs = Array(selection)
                await applyBulk(payload)
            }
        }
        .confirmationDialog(
            "Supprimer \(Format.plural(selection.count, "machine", "machines")) ?",
            isPresented: $confirmsBulkDelete,
            titleVisibility: .visible
        ) {
            Button("Supprimer", role: .destructive) { Task { await bulkDelete() } }
            Button("Annuler", role: .cancel) {}
        } message: {
            Text("Les machines sélectionnées et tout leur historique de métriques sont effacés. "
                + "Cette action est irréversible.")
        }
        .actionResult(runner)
        .onChange(of: runner.outcome?.id) { _, outcome in
            guard outcome != nil, runner.outcome?.succeeded == true else { return }
            Task { await load() }
        }
    }

    // MARK: - Synthèse

    private func summarySection(_ list: InventoryList) -> some View {
        Section {
            VStack(spacing: Metrics.spacing) {
                LazyVGrid(columns: [GridItem(.flexible(), spacing: 10),
                                    GridItem(.flexible(), spacing: 10)], spacing: 10) {
                    StatTile(value: "\(list.summary.total)", label: "Machines",
                             symbol: "server.rack")
                    StatTile(value: "\(list.summary.untagged)", label: "Sans étiquette",
                             symbol: "tag.slash",
                             tint: list.summary.untagged > 0 ? Palette.warn : Palette.ok)
                    StatTile(value: "\(list.summary.updates)", label: "Mises à jour",
                             symbol: "arrow.down.circle",
                             tint: list.summary.updates > 0 ? Palette.warn : Palette.ok)
                    StatTile(value: "\(list.summary.rebootRequired)", label: "Redémarrage requis",
                             symbol: "arrow.clockwise.circle",
                             tint: list.summary.rebootRequired > 0 ? Palette.warn : Palette.ok)
                }

                if !list.summary.byKind.isEmpty {
                    ScrollView(.horizontal, showsIndicators: false) {
                        HStack(spacing: 6) {
                            ForEach(list.summary.byKind.sorted(by: { $0.value > $1.value }),
                                    id: \.key) { kind, count in
                                TagChip(text: "\(HostKind(rawValue: kind)?.label ?? kind) \(count)",
                                        symbol: HostKind(rawValue: kind)?.symbol)
                            }
                        }
                    }
                    .scrollClipDisabled()
                }

                exportRow
            }
            .listRowInsets(EdgeInsets(top: 8, leading: 16, bottom: 8, trailing: 16))
        }
        .listRowBackground(Color.clear)
    }

    @ViewBuilder
    private var exportRow: some View {
        if let exportError {
            InlineErrorBanner(error: exportError) { Task { await exportCSV() } }
        } else if let exportURL {
            ShareLink(item: exportURL) {
                Label("Partager l'inventaire (CSV)", systemImage: "square.and.arrow.up")
                    .font(.footnote.weight(.medium))
                    .frame(maxWidth: .infinity)
            }
            .buttonStyle(.bordered)
        } else {
            Button {
                Task { await exportCSV() }
            } label: {
                HStack(spacing: 6) {
                    if isExporting {
                        ProgressView().controlSize(.small)
                    } else {
                        Image(systemName: "arrow.down.doc")
                    }
                    Text("Exporter en CSV")
                }
                .font(.footnote.weight(.medium))
                .frame(maxWidth: .infinity)
            }
            .buttonStyle(.bordered)
            .disabled(isExporting)
        }
    }

    // MARK: - Pastilles de classement

    private func chipsSection(_ list: InventoryList) -> some View {
        Section {
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 6) {
                    FilterChip(title: "Tout", isOn: categoryFilter == nil && tagFilter == nil) {
                        categoryFilter = nil
                        tagFilter = nil
                    }
                    ForEach(list.categories) { entry in
                        FilterChip(title: "\(entry.category) (\(entry.count))",
                                   symbol: "folder",
                                   isOn: categoryFilter == entry.category) {
                            categoryFilter = categoryFilter == entry.category ? nil : entry.category
                        }
                    }
                    ForEach(list.tags) { entry in
                        FilterChip(title: "\(entry.tag) (\(entry.count))",
                                   symbol: "tag",
                                   isOn: tagFilter == entry.tag) {
                            tagFilter = tagFilter == entry.tag ? nil : entry.tag
                        }
                    }
                }
                .padding(.horizontal, 2)
            }
            .scrollClipDisabled()
            .listRowInsets(EdgeInsets(top: 4, leading: 16, bottom: 4, trailing: 16))
        }
        .listRowBackground(Color.clear)
    }

    // MARK: - Lignes

    @ViewBuilder
    private func row(_ item: InventoryItem) -> some View {
        if isSelecting {
            Button {
                toggle(item.id)
            } label: {
                InventoryRow(item: item, selected: selection.contains(item.id), showsCheck: true)
            }
            .buttonStyle(.plain)
            .swipeActions(edge: .trailing) {
                Button("Supprimer", systemImage: "trash", role: .destructive) {
                    confirmDelete(item)
                }
            }
        } else {
            NavigationLink(value: item) {
                InventoryRow(item: item)
            }
            .swipeActions(edge: .trailing) {
                Button("Supprimer", systemImage: "trash", role: .destructive) {
                    confirmDelete(item)
                }
            }
            .contextMenu {
                Button("Supprimer", systemImage: "trash", role: .destructive) {
                    confirmDelete(item)
                }
            }
        }
    }

    // MARK: - Barre de sélection

    private var selectionBar: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 8) {
                Text(Format.plural(selection.count, "machine sélectionnée", "machines sélectionnées"))
                    .font(.caption.weight(.medium))
                Spacer(minLength: 4)
                Button("Tout désélectionner") { selection.removeAll() }
                    .font(.caption)
                    .buttonStyle(.plain)
                    .foregroundStyle(.tint)
            }
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 8) {
                    Button("Catégorie", systemImage: "folder") { bulkField = .category }
                    Button("Lieu", systemImage: "mappin") { bulkField = .location }
                    Button("Étiquettes", systemImage: "tag") { bulkField = .tags }
                    Button("Suspendre", systemImage: "pause.circle") {
                        Task { await applyBulk(InventoryBulkPatch(hostIDs: Array(selection),
                                                                  enabled: false)) }
                    }
                    Button("Réactiver", systemImage: "play.circle") {
                        Task { await applyBulk(InventoryBulkPatch(hostIDs: Array(selection),
                                                                  enabled: true)) }
                    }
                    Button("Supprimer", systemImage: "trash", role: .destructive) {
                        confirmsBulkDelete = true
                    }
                }
            }
            .scrollClipDisabled()
        }
        .buttonStyle(.bordered)
        .controlSize(.small)
        .padding(.horizontal, 16)
        .padding(.vertical, 12)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(.regularMaterial)
        .overlay(alignment: .top) { Divider() }
        .transition(.move(edge: .bottom).combined(with: .opacity))
    }

    private func toggle(_ id: Int) {
        if selection.contains(id) {
            selection.remove(id)
        } else {
            selection.insert(id)
        }
    }

    private func endSelection() {
        isSelecting = false
        selection.removeAll()
    }

    // MARK: - Regroupement

    private func grouped(_ items: [InventoryItem]) -> [(key: String, items: [InventoryItem])] {
        let query = search.trimmingCharacters(in: .whitespaces).lowercased()
        let visible = items.filter { item in
            guard item.matches(query) else { return false }
            if let categoryFilter, item.category != categoryFilter { return false }
            if let tagFilter, !item.tags.contains(tagFilter) { return false }
            return true
        }
        return Dictionary(grouping: visible) { item in
            switch grouping {
            case .category: item.category ?? "Aucun"
            case .kind: item.hostKind.label
            case .location: item.location ?? "Aucun"
            }
        }
        .map { (key: $0.key, items: $0.value.sorted {
            $0.name.localizedStandardCompare($1.name) == .orderedAscending }) }
        // Les « Aucun » ferment la marche : ce sont des restes, pas une catégorie.
        .sorted { first, second in
            let firstIsNone = first.key == "Aucun"
            let secondIsNone = second.key == "Aucun"
            if firstIsNone != secondIsNone { return secondIsNone }
            return first.key.localizedStandardCompare(second.key) == .orderedAscending
        }
    }

    // MARK: - Actions

    private func confirmDelete(_ item: InventoryItem) {
        guard let client = session.client else { return }
        runner.confirm(
            "Supprimer « \(item.name) »",
            message: "La machine disparaît du parc et tout son historique de métriques est effacé. "
                + "Cette action est irréversible.",
            confirmLabel: "Supprimer"
        ) {
            try await client.delete("/hosts/\(item.id)")
            return "« \(item.name) » supprimée."
        }
    }

    private func applyBulk(_ patch: InventoryBulkPatch) async {
        guard let client = session.client else { return }
        await runner.run("Classement de \(Format.plural(patch.hostIDs.count, "machine", "machines"))") {
            let _: JSONValue = try await client.post("/inventory/bulk", body: patch)
            return "\(patch.hostIDs.count) machine(s) mise(s) à jour."
        }
        await load()
    }

    private func bulkDelete() async {
        guard let client = session.client else { return }
        let ids = Array(selection)
        await runner.run("Suppression de \(Format.plural(ids.count, "machine", "machines"))") {
            let _: JSONValue = try await client.post("/inventory/bulk/delete",
                                                    body: InventoryBulkDelete(hostIDs: ids))
            return "\(ids.count) machine(s) supprimée(s)."
        }
        endSelection()
        await load()
    }

    private func exportCSV() async {
        guard let client = session.client else { return }
        isExporting = true
        exportError = nil
        defer { isExporting = false }
        do {
            let data = try await client.data("/inventory/export")
            let url = FileManager.default.temporaryDirectory
                .appendingPathComponent("inventaire-mba.csv")
            try data.write(to: url, options: .atomic)
            exportURL = url
        } catch let error as APIError {
            if error.kind == .unauthorized { session.handleUnauthorized() }
            exportError = error
            exportURL = nil
        } catch {
            exportError = APIError.transport(error)
            exportURL = nil
        }
    }

    private func load() async {
        guard let client = session.client else { return }
        state.begin()
        do {
            state = .loaded(try await client.get("/inventory"))
        } catch let error as APIError {
            if error.kind == .unauthorized { session.handleUnauthorized() }
            if !error.isCancellation { state = .failed(error) }
        } catch {
            state = .failed(APIError.transport(error))
        }
    }
}

enum InventoryGrouping: String, CaseIterable, Identifiable {
    case category, kind, location

    var id: String { rawValue }

    var label: String {
        switch self {
        case .category: "Catégorie"
        case .kind: "Type"
        case .location: "Lieu"
        }
    }
}

/// Champ que la barre de sélection sait modifier en masse.
enum BulkField: String, Identifiable, Sendable {
    case category, location, tags

    var id: String { rawValue }

    var title: String {
        switch self {
        case .category: "Catégorie"
        case .location: "Lieu"
        case .tags: "Étiquettes"
        }
    }
}

// MARK: - Ligne

private struct InventoryRow: View {
    let item: InventoryItem
    var selected: Bool = false
    var showsCheck: Bool = false

    var body: some View {
        HStack(spacing: 10) {
            if showsCheck {
                Image(systemName: selected ? "checkmark.circle.fill" : "circle")
                    .foregroundStyle(selected ? Color.accentColor : Color.secondary)
                    .imageScale(.large)
            }
            Image(systemName: item.hostKind.symbol)
                .foregroundStyle(item.hostStatus.color)
                .imageScale(.small)
                .frame(width: 22)

            VStack(alignment: .leading, spacing: 3) {
                HStack(spacing: 5) {
                    Text(item.name)
                        .font(.subheadline)
                        .lineLimit(1)
                    if !item.enabled {
                        TagChip(text: "désactivée", symbol: "pause.circle")
                    }
                    if item.isMissingCredential {
                        // Sans identifiant, la collecte échoue en silence : la
                        // pastille évite de chercher pourquoi la fiche est vide.
                        TagChip(text: "sans identifiant", symbol: "key.slash")
                    }
                }
                Text([item.identity.model, item.identity.cpuModel, item.address]
                    .compactMap { $0 }.first ?? item.address)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .truncationMode(.middle)
                if !item.tags.isEmpty || item.location != nil {
                    HStack(spacing: 4) {
                        if let location = item.location {
                            TagChip(text: location, symbol: "mappin")
                        }
                        ForEach(item.tags.prefix(3), id: \.self) { TagChip(text: $0) }
                    }
                }
            }

            Spacer(minLength: 6)

            VStack(alignment: .trailing, spacing: 2) {
                if let memory = item.identity.memTotal {
                    Text(Format.bytes(memory))
                        .font(.caption.monospacedDigit())
                        .foregroundStyle(.secondary)
                }
                if let cores = item.identity.cpuCount, cores > 0 {
                    Text(Format.plural(cores, "cœur"))
                        .font(.caption2)
                        .foregroundStyle(.tertiary)
                }
                if let updates = item.identity.updates, updates > 0 {
                    TagChip(text: "\(updates)", symbol: "arrow.down.circle")
                }
            }
        }
        .padding(.vertical, 2)
        .accessibilityElement(children: .combine)
    }
}

// MARK: - Fiche

private struct InventoryDetailView: View {
    let item: InventoryItem
    /// Prévient la liste qu'elle doit se relire.
    let onChanged: () async -> Void

    @Environment(SessionStore.self) private var session
    @Environment(\.dismiss) private var dismiss

    @State private var current: InventoryItem
    @State private var runner = ActionRunner()
    @State private var isEditing = false
    @State private var isEditingIdentity = false
    @State private var confirmsDelete = false

    init(item: InventoryItem, onChanged: @escaping () async -> Void) {
        self.item = item
        self.onChanged = onChanged
        _current = State(initialValue: item)
    }

    var body: some View {
        ScrollView {
            LazyVStack(alignment: .leading, spacing: Metrics.sectionSpacing) {
                identityCard
                classification
                hardwareCard
                if !current.identity.macs.isEmpty { interfaces }
                if let notes = current.notes, !notes.isEmpty {
                    SectionBox("Notes", symbol: "note.text") {
                        Text(notes)
                            .font(.subheadline)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
            }
            .padding(.horizontal)
            .padding(.bottom, Metrics.sectionSpacing)
        }
        .background(Color(.systemGroupedBackground))
        .navigationTitle(current.name)
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .topBarTrailing) {
                Menu {
                    Button("Modifier la machine", systemImage: "square.and.pencil") {
                        isEditing = true
                    }
                    Button("Fiche technique", systemImage: "list.bullet.rectangle") {
                        isEditingIdentity = true
                    }
                    Button("Relancer le relevé", systemImage: "arrow.clockwise") {
                        Task { await refreshHardware() }
                    }
                    Divider()
                    Button("Supprimer", systemImage: "trash", role: .destructive) {
                        confirmsDelete = true
                    }
                } label: {
                    Label("Actions", systemImage: "ellipsis.circle")
                }
            }
        }
        .sheet(isPresented: $isEditing) {
            HostFormView(subject: HostFormSubject(item: current)) { _ in
                await refresh()
            }
        }
        .sheet(isPresented: $isEditingIdentity) {
            IdentityEditorView(item: current) {
                await refresh()
            }
        }
        .confirmationDialog("Supprimer « \(current.name) » ?",
                            isPresented: $confirmsDelete,
                            titleVisibility: .visible) {
            Button("Supprimer", role: .destructive) { Task { await deleteHost() } }
            Button("Annuler", role: .cancel) {}
        } message: {
            Text("La machine disparaît du parc et tout son historique de métriques est effacé. "
                + "Cette action est irréversible.")
        }
        .actionResult(runner)
    }

    // MARK: - Cartes

    private var identityCard: some View {
        SectionBox {
            VStack(alignment: .leading, spacing: 10) {
                HStack {
                    Label(current.hostKind.label, systemImage: current.hostKind.symbol)
                        .font(.subheadline.weight(.medium))
                    Spacer(minLength: 6)
                    StatusBadge(text: current.hostStatus.rawValue,
                                color: current.hostStatus.color)
                }
                LabeledValue(label: "Adresse", value: current.address, monospaced: true)
                if let port = current.port {
                    LabeledValue(label: "Port", value: "\(port)")
                }
                LabeledValue(label: "Identifiant", value: current.credentialName)
                LabeledValue(label: "Vue", value: Format.ago(current.lastSeen))
                if current.containers > 0 {
                    LabeledValue(label: "Conteneurs", value: "\(current.containers)")
                }
                if current.isMissingCredential {
                    Label("Aucun identifiant rattaché : la collecte ne peut pas aboutir.",
                          systemImage: "key.slash")
                        .font(.caption)
                        .foregroundStyle(Palette.warn)
                }
            }
        }
    }

    private var classification: some View {
        SectionBox("Classement", symbol: "tag",
                   accessory: AnyView(
                    Button("Modifier") { isEditing = true }
                        .font(.caption.weight(.semibold)))) {
            VStack(alignment: .leading, spacing: 10) {
                LabeledValue(label: "Catégorie", value: current.category)
                LabeledValue(label: "Lieu", value: current.location)
                if current.tags.isEmpty {
                    LabeledValue(label: "Étiquettes", value: nil)
                } else {
                    HStack(spacing: 4) {
                        Text("Étiquettes")
                            .foregroundStyle(.secondary)
                            .font(.callout)
                        Spacer(minLength: 12)
                        ScrollView(.horizontal, showsIndicators: false) {
                            HStack(spacing: 4) {
                                ForEach(current.tags, id: \.self) { TagChip(text: $0) }
                            }
                        }
                        .scrollClipDisabled()
                    }
                }
                LabeledValue(label: "Collecte", value: current.enabled ? "Active" : "Suspendue")
            }
        }
    }

    @ViewBuilder
    private var hardwareCard: some View {
        SectionBox("Fiche technique", symbol: "cpu",
                   accessory: AnyView(
                    Button("Modifier") { isEditingIdentity = true }
                        .font(.caption.weight(.semibold)))) {
            if current.identity.isEmpty {
                VStack(alignment: .leading, spacing: 10) {
                    Text("Aucun relevé matériel pour cette machine. Le cycle lent le remplit dès qu'un accès SSH ou une API le permet.")
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                    Button("Relancer le relevé", systemImage: "arrow.clockwise") {
                        Task { await refreshHardware() }
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                }
            } else {
                VStack(spacing: 10) {
                    ForEach(IdentityField.allCases) { field in
                        identityRow(field)
                    }
                }
            }
        }
    }

    /// Un champ corrigé à la main porte une pastille : sans elle, on ne sait pas
    /// si la valeur vient de la machine ou de quelqu'un. Le relevé d'origine
    /// reste lisible en dessous.
    @ViewBuilder
    private func identityRow(_ field: IdentityField) -> some View {
        let value = current.identity.text(for: field)
        if !value.isEmpty {
            VStack(alignment: .leading, spacing: 2) {
                LabeledValue(label: current.identity.isOverridden(field.rawValue)
                             ? "\(field.label) ✎" : field.label,
                             value: field.unit.isEmpty ? value : "\(value) \(field.unit)")
                if current.identity.isOverridden(field.rawValue),
                   let detected = current.identity.detectedText(for: field) {
                    Text("Détecté : \(detected)")
                        .font(.caption2)
                        .foregroundStyle(.tertiary)
                }
            }
        }
    }

    private var interfaces: some View {
        SectionBox("Interfaces", symbol: "network") {
            VStack(spacing: 10) {
                ForEach(current.identity.macs.sorted(by: { $0.key < $1.key }), id: \.key) { name, mac in
                    LabeledValue(label: name, value: mac, monospaced: true)
                }
            }
        }
    }

    // MARK: - Actions

    /// Relit l'inventaire : la fiche affichée est une copie, elle doit suivre
    /// ce que le serveur vient d'enregistrer.
    private func refresh() async {
        guard let client = session.client else { return }
        if let list: InventoryList = try? await client.get("/inventory"),
           let updated = list.hosts.first(where: { $0.id == current.id }) {
            current = updated
        }
        await onChanged()
    }

    private func refreshHardware() async {
        guard let client = session.client else { return }
        await runner.run("Relevé matériel de \(current.name)") {
            try await client.perform("/inventory/\(current.id)/refresh")
            return "Relevé relancé. La fiche se met à jour au prochain cycle lent."
        }
        await refresh()
    }

    private func deleteHost() async {
        guard let client = session.client else { return }
        do {
            try await client.delete("/hosts/\(current.id)")
            await onChanged()
            dismiss()
        } catch let apiError as APIError {
            if apiError.kind == .unauthorized { session.handleUnauthorized() }
            runner.outcome = ActionRunner.Outcome(title: "Suppression impossible",
                                                  succeeded: false, detail: apiError.message)
        } catch {
            runner.outcome = ActionRunner.Outcome(title: "Suppression impossible",
                                                  succeeded: false,
                                                  detail: error.localizedDescription)
        }
    }
}

// MARK: - Édition en masse

/// Formulaire d'une modification appliquée à toute la sélection.
private struct BulkEditorView: View {
    let field: BulkField
    let onApply: (InventoryBulkPatch) async -> Void

    init(field: BulkField, onApply: @escaping (InventoryBulkPatch) async -> Void) {
        self.field = field
        self.onApply = onApply
    }

    @Environment(\.dismiss) private var dismiss

    @State private var category = ""
    @State private var location = ""
    @State private var addTags = ""
    @State private var removeTags = ""
    @State private var isSaving = false

    var body: some View {
        NavigationStack {
            Form {
                switch field {
                case .category:
                    Section {
                        TextField("Catégorie", text: $category)
                    } header: {
                        Text("Catégorie")
                    } footer: {
                        Text("La même catégorie est appliquée à toutes les machines sélectionnées. Vide efface la catégorie.")
                    }
                case .location:
                    Section {
                        TextField("Lieu", text: $location)
                    } header: {
                        Text("Lieu")
                    } footer: {
                        Text("Vide efface l'emplacement.")
                    }
                case .tags:
                    Section {
                        TextField("Ajouter (séparées par des virgules)", text: $addTags)
                            .textInputAutocapitalization(.never)
                            .autocorrectionDisabled()
                        TextField("Retirer (séparées par des virgules)", text: $removeTags)
                            .textInputAutocapitalization(.never)
                            .autocorrectionDisabled()
                    } header: {
                        Text("Étiquettes")
                    } footer: {
                        Text("L'ajout ne crée pas de doublon : une étiquette déjà présente reste à sa place.")
                    }
                }
            }
            .navigationTitle(field.title)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Annuler") { dismiss() }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Appliquer") { Task { await apply() } }
                        .disabled(isSaving || !hasChange)
                }
            }
        }
    }

    private var hasChange: Bool {
        switch field {
        case .category: !category.trimmingCharacters(in: .whitespaces).isEmpty
        case .location: !location.trimmingCharacters(in: .whitespaces).isEmpty
        case .tags: !parsed(addTags).isEmpty || !parsed(removeTags).isEmpty
        }
    }

    private func parsed(_ text: String) -> [String] {
        text.split(separator: ",")
            .map { $0.trimmingCharacters(in: .whitespaces).lowercased() }
            .filter { !$0.isEmpty }
    }

    private func apply() async {
        isSaving = true
        defer { isSaving = false }
        // Les identifiants de machines sont ajoutés par l'appelant : ici on ne
        // construit que la consigne.
        let patch: InventoryBulkPatch
        switch field {
        case .category:
            patch = InventoryBulkPatch(hostIDs: [],
                                       category: category.trimmingCharacters(in: .whitespaces))
        case .location:
            patch = InventoryBulkPatch(hostIDs: [],
                                       location: location.trimmingCharacters(in: .whitespaces))
        case .tags:
            let add = parsed(addTags)
            let remove = parsed(removeTags).filter { !add.contains($0) }
            patch = InventoryBulkPatch(hostIDs: [], addTags: add, removeTags: remove)
        }
        await onApply(patch)
        dismiss()
    }
}
