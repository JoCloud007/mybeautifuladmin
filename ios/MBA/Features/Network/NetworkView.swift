import SwiftUI

/// Cartographie du réseau : ce que MBA supervise, et ce qu'il a seulement
/// aperçu — avec, dans un second onglet, ce qui a bougé sur la période.
///
/// L'intérêt de l'écran tient dans l'écart entre les deux inventaires : une
/// adresse qui répond sur le port 5432 sans être déclarée mérite qu'on s'y
/// arrête, et l'onglet Historique dit depuis quand.
struct NetworkView: View {
    @Environment(SessionStore.self) private var session

    @State private var state: Loadable<NetworkOverview> = .idle
    @State private var grouping: NetworkGrouping = .subnet
    @State private var search = ""
    @State private var showsUnmanagedOnly = false
    @State private var tab: NetworkTab = .assets
    @State private var collapsed: Set<String> = []
    @State private var showsDiscovery = false

    @State private var history: Loadable<NetworkHistory> = .idle
    @State private var days: NetworkHistoryWindow = .month

    var body: some View {
        Group {
            if tab == .assets { assetsList } else { historyList }
        }
        .navigationTitle("Réseau")
        .navigationDestination(for: Int.self) { hostID in
            HostDetailView(hostID: hostID,
                           fallbackName: state.value?.assets
                               .first { $0.hostID == hostID }?.name ?? "Machine")
        }
        // L'adoption se fait dans la Découverte : c'est elle qui connaît la
        // ligne d'inventaire à créer, l'écran réseau ne fait que la pointer.
        .navigationDestination(isPresented: $showsDiscovery) { DiscoveryView() }
    }

    // MARK: - Inventaire

    private var assetsList: some View {
        List {
            tabSection

            if let error = state.error, state.value != nil {
                InlineErrorBanner(error: error) { Task { await load() } }
                    .listRowBackground(Color.clear)
            }

            if let overview = state.value {
                summarySection(overview.summary)

                let groups = filteredGroups(overview)
                if groups.isEmpty {
                    Section {
                        EmptyState(
                            title: overview.assets.isEmpty ? "Réseau vide" : "Aucun résultat",
                            message: overview.assets.isEmpty
                                ? "Aucune machine déclarée ni adresse découverte. Lance un balayage pour peupler cet inventaire."
                                : showsUnmanagedOnly
                                    ? "Tout ce qui répond sur le réseau est déjà supervisé."
                                    : "Rien ne correspond à « \(search) ».",
                            symbol: showsUnmanagedOnly ? "checkmark.shield" : "network",
                            actionTitle: overview.assets.isEmpty ? "Scanner le réseau" : nil,
                            action: overview.assets.isEmpty ? scanAction : nil)
                            .listRowBackground(Color.clear)
                    }
                } else {
                    ForEach(groups) { group in
                        Section {
                            if !collapsed.contains(group.key) {
                                ForEach(group.assets) { asset in
                                    assetRow(asset)
                                }
                            }
                        } header: {
                            GroupHeader(group: group, collapsed: collapsed.contains(group.key)) {
                                toggle(group.key)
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
        .searchable(text: $search, prompt: "Nom, adresse, port, rôle")
        .refreshable { await load() }
        .task(id: grouping) { await load() }
        .toolbar {
            ToolbarItem(placement: .topBarTrailing) {
                Menu {
                    Picker("Regrouper par", selection: $grouping) {
                        ForEach(NetworkGrouping.allCases) { Text($0.label).tag($0) }
                    }
                    Divider()
                    Toggle("Non supervisés seulement", isOn: $showsUnmanagedOnly)
                    Button("Tout déplier", systemImage: "chevron.down") { collapsed.removeAll() }
                        .disabled(collapsed.isEmpty)
                    Button("Tout replier", systemImage: "chevron.up") {
                        collapsed = Set(state.value?.groups.map(\.key) ?? [])
                    }
                    Divider()
                    Button("Scanner le réseau", systemImage: "dot.radiowaves.left.and.right") {
                        showsDiscovery = true
                    }
                } label: {
                    Label("Affichage", systemImage: "line.3.horizontal.decrease.circle")
                }
            }
        }
    }

    /// Poussée vers la Découverte depuis l'état vide : la référence est nommée
    /// plutôt qu'écrite dans le `EmptyState`, où un littéral de closure se
    /// retrouverait dans un ternaire.
    private var scanAction: () -> Void {
        { showsDiscovery = true }
    }

    private var tabSection: some View {
        Section {
            Picker("Vue", selection: $tab) {
                ForEach(NetworkTab.allCases) { Text($0.label).tag($0) }
            }
            .pickerStyle(.segmented)
            .listRowInsets(EdgeInsets(top: 2, leading: 16, bottom: 2, trailing: 16))
        }
        .listRowBackground(Color.clear)
    }

    @ViewBuilder
    private func assetRow(_ asset: NetworkAsset) -> some View {
        if let hostID = asset.hostID, !asset.isDiscovered {
            NavigationLink(value: hostID) { AssetRow(asset: asset) }
        } else {
            // Hors parc : la seule action qui a du sens est de l'adopter.
            AssetRow(asset: asset, onAdopt: { showsDiscovery = true })
        }
    }

    private func summarySection(_ summary: NetworkOverview.Summary) -> some View {
        Section {
            LazyVGrid(columns: [GridItem(.flexible(), spacing: 10),
                                GridItem(.flexible(), spacing: 10)], spacing: 10) {
                StatTile(value: "\(summary.supervised)", label: "Supervisés",
                         symbol: "checkmark.shield", tint: Palette.ok,
                         trailing: "/ \(summary.total)")
                StatTile(value: "\(summary.unmanaged)", label: "Non supervisés",
                         symbol: "questionmark.circle",
                         tint: summary.unmanaged > 0 ? Palette.warn : Palette.ok)
                StatTile(value: "\(summary.online)", label: "En ligne",
                         symbol: "bolt.horizontal.circle", tint: Palette.ok)
                StatTile(value: "\(summary.subnets)", label: "Sous-réseaux",
                         symbol: "rectangle.3.group")
                StatTile(value: "\(summary.tailscale)", label: "Via Tailscale",
                         symbol: "point.3.filled.connected.trianglepath.dotted")
            }
            .listRowInsets(EdgeInsets(top: 8, leading: 16, bottom: 8, trailing: 16))
        } footer: {
            Text(showsUnmanagedOnly
                 ? "Seuls les équipements repérés sur le réseau mais absents du parc sont listés."
                 : "Regroupé par \(grouping.label.lowercased()). Les équipements non supervisés viennent de la découverte réseau.")
        }
        .listRowBackground(Color.clear)
    }

    private func filteredGroups(_ overview: NetworkOverview) -> [NetworkGroup] {
        let query = search.trimmingCharacters(in: .whitespaces).lowercased()
        return overview.groups.compactMap { group in
            let assets = group.assets.filter {
                $0.matches(query) && (!showsUnmanagedOnly || !$0.supervised)
            }
            guard !assets.isEmpty else { return nil }
            var copy = group
            copy.assets = assets.sorted { first, second in
                if first.supervised != second.supervised { return second.supervised }
                return first.name.localizedStandardCompare(second.name) == .orderedAscending
            }
            return copy
        }
    }

    private func toggle(_ key: String) {
        if collapsed.contains(key) { collapsed.remove(key) } else { collapsed.insert(key) }
    }

    // MARK: - Historique

    private var historyList: some View {
        List {
            tabSection

            Section {
                Picker("Fenêtre", selection: $days) {
                    ForEach(NetworkHistoryWindow.allCases) { Text($0.label).tag($0) }
                }
                .pickerStyle(.segmented)
                .listRowInsets(EdgeInsets(top: 2, leading: 16, bottom: 2, trailing: 16))
            }
            .listRowBackground(Color.clear)

            if let error = history.error, history.value != nil {
                InlineErrorBanner(error: error) { Task { await loadHistory() } }
                    .listRowBackground(Color.clear)
            }

            if let data = history.value {
                appearedSection(data)
                detectionSection(data)
                continuitySection(data)
                eventsSection(data)
            }
        }
        .listStyle(.insetGrouped)
        .overlay {
            if history.isEmptyLoading, !history.isFailed {
                ProgressView().controlSize(.large)
            } else if let error = history.error, history.value == nil {
                ErrorState(error: error) { Task { await loadHistory() } }
            }
        }
        .refreshable { await loadHistory() }
        .task(id: days) { await loadHistory() }
    }

    private func appearedSection(_ data: NetworkHistory) -> some View {
        Section {
            if data.appeared.isEmpty {
                Text("Aucun ajout sur la période.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            } else {
                ForEach(data.appeared) { entry in
                    HStack(spacing: 10) {
                        Image(systemName: "plus.circle.fill")
                            .foregroundStyle(.tint)
                            .imageScale(.small)
                            .frame(width: 20)
                        VStack(alignment: .leading, spacing: 1) {
                            Text(entry.name)
                                .font(.subheadline)
                                .lineLimit(1)
                            Text(entry.address)
                                .font(.caption.monospaced())
                                .foregroundStyle(.secondary)
                                .lineLimit(1)
                        }
                        Spacer(minLength: 6)
                        Text(Format.ago(entry.createdAt))
                            .font(.caption2)
                            .foregroundStyle(.tertiary)
                    }
                }
            }
        } header: {
            HStack {
                Text("Équipements ajoutés")
                Spacer()
                Text("\(data.appeared.count)")
                    .foregroundStyle(.tertiary)
                    .monospacedDigit()
            }
        }
    }

    private func detectionSection(_ data: NetworkHistory) -> some View {
        Section {
            if data.detected.isEmpty {
                Text("Aucune détection sur la période.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            } else {
                ForEach(data.detected) { entry in
                    HStack(spacing: 10) {
                        Image(systemName: entry.adopted ? "checkmark.seal.fill" : "dot.radiowaves.left.and.right")
                            .foregroundStyle(entry.adopted ? Palette.ok : .secondary)
                            .imageScale(.small)
                            .frame(width: 20)
                        VStack(alignment: .leading, spacing: 1) {
                            Text(entry.label)
                                .font(.subheadline)
                                .lineLimit(1)
                            Text(entry.address)
                                .font(.caption.monospaced())
                                .foregroundStyle(.secondary)
                                .lineLimit(1)
                        }
                        Spacer(minLength: 4)
                        if entry.isTailscale {
                            StatusBadge(text: "Tailscale", color: .accentColor,
                                        symbol: "point.3.filled.connected.trianglepath.dotted")
                        }
                        if entry.adopted {
                            StatusBadge(text: "adopté", color: Palette.ok, symbol: "checkmark.circle.fill")
                        }
                        Text(Format.ago(entry.seenAt))
                            .font(.caption2)
                            .foregroundStyle(.tertiary)
                    }
                }
            }
        } header: {
            HStack {
                Text("Détections réseau")
                Spacer()
                Text("\(data.detected.count)")
                    .foregroundStyle(.tertiary)
                    .monospacedDigit()
            }
        } footer: {
            Text("Les adresses repérées par la découverte, adoptées ou non. « Tailscale » signale une détection venue du tailnet plutôt que du balayage local.")
        }
    }

    private func continuitySection(_ data: NetworkHistory) -> some View {
        Section {
            if data.continuity.isEmpty {
                Text("Pas encore d'historique de collecte.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            } else {
                ForEach(data.continuity) { entry in
                    VStack(alignment: .leading, spacing: 2) {
                        HStack {
                            Text(entry.name)
                                .font(.subheadline)
                                .lineLimit(1)
                            Spacer(minLength: 6)
                            Text(Format.plural(entry.points, "point"))
                                .font(.caption.monospacedDigit())
                                .foregroundStyle(.secondary)
                        }
                        Text("du \(Format.dateTime(entry.firstPoint)) au \(Format.dateTime(entry.lastPoint))")
                            .font(.caption2)
                            .foregroundStyle(.tertiary)
                            .lineLimit(1)
                    }
                }
            }
        } header: {
            Text("Continuité de la collecte")
        } footer: {
            Text("Nombre de points relevés par machine sur la période — un écart révèle une coupure.")
        }
    }

    private func eventsSection(_ data: NetworkHistory) -> some View {
        Section {
            if data.events.isEmpty {
                EmptyState(title: "Aucun évènement réseau",
                           message: "Rien n'a été journalisé par la collecte, l'inventaire ou l'IPMI sur la période.",
                           symbol: "clock")
            } else {
                ForEach(data.events.prefix(80)) { event in
                    HStack(alignment: .top, spacing: 10) {
                        Circle()
                            .fill(eventColor(event.level))
                            .frame(width: 7, height: 7)
                            .padding(.top, 5)
                        VStack(alignment: .leading, spacing: 2) {
                            Text(event.message)
                                .font(.footnote)
                                .lineLimit(4)
                            Text([Format.dateTime(event.time), event.source, event.address]
                                .compactMap { $0 }
                                .joined(separator: " · "))
                                .font(.caption2)
                                .foregroundStyle(.tertiary)
                                .lineLimit(1)
                        }
                        Spacer(minLength: 0)
                    }
                }
            }
        } header: {
            Text("Évènements réseau")
        } footer: {
            if data.events.count > 80 {
                Text("Les 80 évènements les plus récents sur \(Format.plural(data.events.count, "évènement")) collecté\(data.events.count > 1 ? "s" : "").")
            }
        }
    }

    private func eventColor(_ level: String) -> Color {
        switch level {
        case "critical", "error": Palette.danger
        case "warning": Palette.warn
        default: Color.secondary
        }
    }

    // MARK: - Chargement

    private func load() async {
        guard let client = session.client else { return }
        state.begin()
        do {
            state = .loaded(try await client.get("/network",
                                                 query: ["group_by": grouping.rawValue]))
        } catch let error as APIError {
            if error.kind == .unauthorized { session.handleUnauthorized() }
            if !error.isCancellation { state = .failed(error) }
        } catch {
            state = .failed(APIError.transport(error))
        }
    }

    private func loadHistory() async {
        guard let client = session.client else { return }
        history.begin()
        do {
            history = .loaded(try await client.get("/network/history",
                                                   query: ["days": String(days.rawValue)]))
        } catch let error as APIError {
            if error.kind == .unauthorized { session.handleUnauthorized() }
            if !error.isCancellation { history = .failed(error) }
        } catch {
            history = .failed(APIError.transport(error))
        }
    }
}

private enum NetworkTab: String, CaseIterable, Identifiable {
    case assets, history

    var id: String { rawValue }

    var label: String {
        switch self {
        case .assets: "Inventaire réseau"
        case .history: "Historique"
        }
    }
}

private struct GroupHeader: View {
    let group: NetworkGroup
    let collapsed: Bool
    let toggle: () -> Void

    var body: some View {
        Button(action: toggle) {
            HStack(spacing: 6) {
                Image(systemName: collapsed ? "chevron.right" : "chevron.down")
                    .font(.caption2.weight(.semibold))
                    .foregroundStyle(.secondary)
                Text(group.key)
                Text("· \(group.count)")
                    .foregroundStyle(.tertiary)
                Spacer(minLength: 6)
                if group.unmanaged > 0 {
                    Text("\(group.unmanaged) hors parc")
                        .font(.caption2)
                        .foregroundStyle(Palette.warn)
                        .textCase(nil)
                }
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .textCase(nil)
    }
}

private struct AssetRow: View {
    let asset: NetworkAsset
    /// Fourni pour un équipement hors parc : le seul geste utile est de l'adopter.
    var onAdopt: (() -> Void)? = nil

    var body: some View {
        HStack(spacing: 10) {
            Image(systemName: asset.isDiscovered ? "questionmark.circle" : asset.kindIcon.symbol)
                .foregroundStyle(asset.isDiscovered ? Palette.warn : asset.hostStatus.color)
                .imageScale(.small)
                .frame(width: 22)

            VStack(alignment: .leading, spacing: 3) {
                HStack(spacing: 5) {
                    Text(asset.name)
                        .font(.subheadline)
                        .lineLimit(1)
                    if asset.tailscale {
                        Image(systemName: "point.3.filled.connected.trianglepath.dotted")
                            .font(.caption2)
                            .foregroundStyle(.tertiary)
                            .accessibilityLabel("Joint via Tailscale")
                    }
                }
                // L'adresse garde sa ligne : tronquée en son milieu au sein
                // d'une chaîne composée, elle avalait le séparateur et les deux
                // valeurs se retrouvaient collées.
                Text(asset.address)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .truncationMode(.middle)

                // Le type vient du genre d'équipement : c'est ce qui distingue
                // un NAS d'un hyperviseur sans ouvrir la fiche.
                HStack(spacing: 4) {
                    TagChip(text: asset.kindIcon.label, symbol: asset.kindIcon.symbol)
                    if asset.isDiscovered {
                        StatusBadge(text: "hors parc", color: Palette.warn,
                                    symbol: "exclamationmark.circle.fill")
                    }
                    ForEach(asset.roles.prefix(2), id: \.self) { role in
                        TagChip(text: role)
                    }
                    ForEach(asset.tags.prefix(2), id: \.self) { tag in
                        TagChip(text: tag, symbol: "tag")
                    }
                }
                .lineLimit(1)

                if let system = asset.os ?? asset.model {
                    Text(system)
                        .font(.caption2)
                        .foregroundStyle(.tertiary)
                        .lineLimit(1)
                }
            }

            Spacer(minLength: 6)

            VStack(alignment: .trailing, spacing: 3) {
                if !asset.ports.isEmpty {
                    Text(Format.plural(asset.ports.count, "port"))
                        .font(.caption2.monospacedDigit())
                        .foregroundStyle(.tertiary)
                }
                if let seen = asset.lastSeen {
                    Text(Format.ago(seen))
                        .font(.caption2)
                        .foregroundStyle(.tertiary)
                }
            }
        }
        .padding(.vertical, 2)
        .accessibilityElement(children: .combine)
        .swipeActions(edge: .trailing) {
            if let onAdopt, !asset.supervised {
                Button("Adopter", systemImage: "plus.circle", action: onAdopt)
                    .tint(.accentColor)
            }
        }
        .contextMenu {
            if let onAdopt, !asset.supervised {
                Button("Adopter cet équipement", systemImage: "plus.circle", action: onAdopt)
            }
        }
    }
}
