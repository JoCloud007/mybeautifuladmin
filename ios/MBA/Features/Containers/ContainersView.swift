import SwiftUI

/// Conteneurs Docker et invités Proxmox, vus ensemble.
///
/// Trois questions se posent devant une liste de conteneurs : où en est le parc
/// (les tuiles), comment le ranger (regroupement, filtres), et où ça coince
/// (les groupes qui ne tournent pas remontent en tête). Les réglages
/// d'affichage — regroupement, mode, groupes dépliés, étiquettes filtrées —
/// sont persistés : on retrouve son écran comme on l'a laissé.
struct ContainersView: View {
    @Environment(SessionStore.self) private var session

    @State private var state: Loadable<[Container]> = .idle
    @State private var projects: ProjectsResponse?
    @State private var hosts: [Host] = []
    @State private var search = ""
    @State private var onlyStopped = false
    @State private var runner = ActionRunner()
    @State private var maintenanceHost: Host?
    @State private var seeded = false

    @AppStorage("mba.ct.groupBy") private var groupingRaw = "project"
    @AppStorage("mba.ct.view") private var viewRaw = "rows"
    @AppStorage("mba.ct.tags") private var tagFilterRaw = "[]"
    @AppStorage("mba.ct.expanded") private var expandedRaw = "[]"

    var body: some View {
        ScrollView {
            LazyVStack(alignment: .leading, spacing: Metrics.sectionSpacing) {
                if let error = state.error, state.value != nil {
                    InlineErrorBanner(error: error) { Task { await load() } }
                }

                if let containers = state.value {
                    tiles(containers)
                    filterBar(containers)
                    content(containers)
                }
            }
            .padding(.horizontal)
            .padding(.bottom, Metrics.sectionSpacing)
        }
        .background(Color(.systemGroupedBackground))
        .overlay {
            if state.isEmptyLoading, !state.isFailed {
                ProgressView().controlSize(.large)
            } else if let error = state.error, state.value == nil {
                ErrorState(error: error) { Task { await load() } }
            }
        }
        .navigationTitle("Conteneurs")
        .searchable(text: $search, prompt: "Nom, image, pile, étiquette")
        .refreshable { await load() }
        .task { await load() }
        .navigationDestination(for: Container.self) { container in
            ContainerDetailView(container: container) { await load() }
        }
        .toolbar {
            ToolbarItem(placement: .topBarTrailing) {
                Menu {
                    Picker("Regrouper par", selection: groupingBinding) {
                        ForEach(ContainerGrouping.allCases) { Text($0.label).tag($0.rawValue) }
                    }
                    Picker("Affichage", selection: viewBinding) {
                        ForEach(ContainerViewMode.allCases) { Text($0.label).tag($0.rawValue) }
                    }
                    Divider()
                    Button(expanded.isEmpty ? "Tout déplier" : "Tout replier",
                           systemImage: expanded.isEmpty ? "chevron.down" : "chevron.up") {
                        setExpanded(expanded.isEmpty
                                    ? Set(groups(filtered).map(\.key))
                                    : [])
                    }
                    .disabled(grouping == .flat)
                    Toggle("Seulement ce qui ne tourne pas", isOn: $onlyStopped)
                    if !dockerHosts.isEmpty {
                        Divider()
                        Menu("Ménage Docker", systemImage: "eraser") {
                            ForEach(dockerHosts) { host in
                                Button(host.name) { maintenanceHost = host }
                            }
                        }
                    }
                } label: {
                    Label("Options", systemImage: "line.3.horizontal.decrease.circle")
                }
            }
        }
        .sheet(item: $maintenanceHost) { host in
            DockerMaintenanceView(host: host, hosts: dockerHosts) { await load() }
        }
        .actionResult(runner)
    }

    // MARK: - Tuiles

    @ViewBuilder
    private func tiles(_ containers: [Container]) -> some View {
        let total = aggregate(containers)
        let stopped = total.total - total.running
        let stacks = Set(containers.compactMap { container -> String? in
            guard let project = container.project, !project.isEmpty else { return nil }
            return "\(container.hostID):\(project)"
        })
        LazyVGrid(columns: [GridItem(.flexible(), spacing: 10),
                            GridItem(.flexible(), spacing: 10)], spacing: 10) {
            StatTile(value: "\(total.running)/\(total.total)", label: "En marche",
                     symbol: "play.circle", tint: Palette.ok)

            // « À l'arrêt » filtre la liste : le chiffre qui inquiète est aussi
            // le chemin le plus court vers ce qu'il désigne.
            Button {
                onlyStopped.toggle()
            } label: {
                StatTile(value: Format.integer(stopped), label: "À l'arrêt",
                         symbol: "stop.circle",
                         tint: stopped > 0 ? Palette.warn : .secondary,
                         trailing: onlyStopped ? "filtré" : nil)
            }
            .buttonStyle(.plain)
            .disabled(stopped == 0)

            let orphans = projects?.summary.orphans ?? 0
            StatTile(value: Format.integer(stacks.count), label: "Piles compose",
                     symbol: "square.stack.3d.up", tint: .accentColor,
                     trailing: orphans > 0 ? "\(orphans) hors pile" : nil)

            StatTile(value: Format.bytes(total.memory), label: "RAM cumulée",
                     symbol: "memorychip")

            StatTile(value: Format.integer(total.floating), label: "Images :latest",
                     symbol: "arrow.up.circle",
                     tint: total.floating > 0 ? Palette.warn : .secondary,
                     trailing: total.floating > 0 ? "à tirer" : nil)

            StatTile(value: Format.integer(total.ports), label: "Ports publiés",
                     symbol: "arrow.left.arrow.right")
        }
    }

    // MARK: - Filtres

    @ViewBuilder
    private func filterBar(_ containers: [Container]) -> some View {
        let tags = tagCounts(containers)
        VStack(alignment: .leading, spacing: 8) {
            if !tags.isEmpty {
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 6) {
                        ForEach(tags) { entry in
                            let isOn = tagFilter.contains(entry.tag)
                            Button {
                                toggleTag(entry.tag)
                            } label: {
                                HStack(spacing: 4) {
                                    Image(systemName: "tag").imageScale(.small)
                                    Text(entry.tag)
                                    Text("\(entry.count)").foregroundStyle(.tertiary)
                                }
                                .font(.caption.weight(.medium))
                                .padding(.horizontal, 9)
                                .padding(.vertical, 5)
                                .background(isOn ? Color.accentColor.opacity(0.18) : Color(.secondarySystemGroupedBackground),
                                            in: Capsule())
                                .foregroundStyle(isOn ? Color.accentColor : .secondary)
                            }
                            .buttonStyle(.plain)
                        }
                        if !tagFilter.isEmpty {
                            Button("Effacer") { tagFilterRaw = "[]" }
                                .font(.caption.weight(.medium))
                                .buttonStyle(.plain)
                                .foregroundStyle(.tint)
                        }
                    }
                    .padding(.vertical, 2)
                }
                .scrollClipDisabled()
            }
            if activeFilterCount > 0 {
                Text(activeFilterCount == 1
                     ? "1 filtre actif"
                     : "\(activeFilterCount) filtres actifs")
                    .font(.caption2)
                    .foregroundStyle(.tertiary)
            }
        }
    }

    // MARK: - Contenu

    @ViewBuilder
    private func content(_ containers: [Container]) -> some View {
        let visible = filtered
        if visible.isEmpty {
            EmptyState(title: isFiltering ? "Aucun résultat" : "Aucun conteneur détecté",
                       message: isFiltering
                           ? "Aucun conteneur ne correspond aux filtres actifs."
                           : "Les conteneurs sont découverts automatiquement sur les hôtes Linux disposant de Docker, et sur les hyperviseurs Proxmox.",
                       symbol: "shippingbox")
        } else if viewMode == .summary, grouping != .flat {
            summaryTable(groups(visible))
        } else {
            VStack(spacing: Metrics.spacing) {
                ForEach(groups(visible)) { group in
                    groupCard(group)
                }
            }
        }
    }

    /// Une ligne par groupe : l'état du parc conteneurisé sans le détail.
    private func summaryTable(_ groups: [Group]) -> some View {
        VStack(spacing: 0) {
            ForEach(groups) { group in
                let stats = aggregate(group.items)
                Button {
                    // Depuis la synthèse, on bascule en détail sur ce seul
                    // groupe : les autres restent repliés.
                    viewRaw = ContainerViewMode.rows.rawValue
                    setExpanded([group.key])
                } label: {
                    HStack(spacing: 10) {
                        Image(systemName: grouping.symbol)
                            .imageScale(.small)
                            .foregroundStyle(.secondary)
                            .frame(width: 18)
                        VStack(alignment: .leading, spacing: 2) {
                            Text(group.title)
                                .font(.subheadline.weight(.medium))
                                .lineLimit(1)
                            if let subtitle = group.subtitle {
                                Text(subtitle)
                                    .font(.caption2)
                                    .foregroundStyle(.tertiary)
                            }
                        }
                        Spacer(minLength: 6)
                        VStack(alignment: .trailing, spacing: 2) {
                            StatusBadge(text: "\(stats.running)/\(stats.total)",
                                        color: stats.allRunning ? Palette.ok
                                            : (stats.running > 0 ? Palette.warn : Palette.danger))
                            Text("\(Format.percent(stats.cpu, digits: 0)) · \(Format.bytes(stats.memory, digits: 0))")
                                .font(.caption2.monospacedDigit())
                                .foregroundStyle(.secondary)
                            if stats.ports > 0 || stats.floating > 0 {
                                Text([stats.ports > 0 ? "\(stats.ports) ports" : nil,
                                      stats.floating > 0 ? "\(stats.floating) × latest" : nil]
                                        .compactMap { $0 }.joined(separator: " · "))
                                    .font(.caption2)
                                    .foregroundStyle(stats.floating > 0 ? Palette.warn : .secondary)
                            }
                        }
                        Image(systemName: "chevron.right")
                            .font(.caption2.weight(.semibold))
                            .foregroundStyle(.tertiary)
                    }
                    .padding(.vertical, 10)
                }
                .buttonStyle(.plain)
                if group.id != groups.last?.id { Divider() }
            }
        }
        .padding(.horizontal, 14)
        .background(.background.secondary, in: RoundedRectangle(cornerRadius: Metrics.cardRadius))
    }

    private func groupCard(_ group: Group) -> some View {
        let stats = aggregate(group.items)
        let collapsed = isCollapsed(group)
        let items = sorted(group.items)
        return VStack(spacing: 0) {
            header(group, stats: stats, collapsed: collapsed)
            if !collapsed {
                Divider()
                if viewMode == .cards {
                    LazyVGrid(columns: [GridItem(.adaptive(minimum: 260), spacing: 10)], spacing: 10) {
                        ForEach(items) { container in
                            NavigationLink(value: container) {
                                ContainerCard(container: container,
                                              showsProject: grouping != .project)
                            }
                            .buttonStyle(.plain)
                        }
                    }
                    .padding(12)
                } else {
                    VStack(spacing: 0) {
                        ForEach(items) { container in
                            NavigationLink(value: container) {
                                ContainerRow(container: container,
                                             showsHost: grouping != .host && grouping != .project)
                            }
                            .buttonStyle(.plain)
                            .padding(.horizontal, 14)
                            .padding(.vertical, 9)
                            if container.id != items.last?.id { Divider() }
                        }
                    }
                }
            }
        }
        .background(.background.secondary, in: RoundedRectangle(cornerRadius: Metrics.cardRadius))
    }

    private func header(_ group: Group, stats: Aggregate, collapsed: Bool) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            Button {
                toggle(group.key)
            } label: {
                HStack(spacing: 8) {
                    Image(systemName: collapsed ? "chevron.right" : "chevron.down")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(.secondary)
                        .frame(width: 14)
                    Image(systemName: grouping.symbol)
                        .imageScale(.small)
                        .foregroundStyle(.secondary)
                    VStack(alignment: .leading, spacing: 1) {
                        Text(group.title)
                            .font(.subheadline.weight(.semibold))
                            .lineLimit(1)
                        if let subtitle = group.subtitle {
                            Text(subtitle)
                                .font(.caption2)
                                .foregroundStyle(.tertiary)
                                .lineLimit(1)
                        }
                    }
                    Spacer(minLength: 6)
                    StatusBadge(text: "\(stats.running)/\(stats.total)",
                                color: stats.allRunning ? Palette.ok
                                    : (stats.running > 0 ? Palette.warn : Palette.danger))
                }
            }
            .buttonStyle(.plain)
            .disabled(grouping == .flat)

            // Les compteurs du groupe restent visibles replié : c'est ce qui
            // permet de parcourir une longue liste sans rien déplier.
            HStack(spacing: 10) {
                counter("cpu", Format.percent(stats.cpu, digits: 1))
                counter("memorychip", Format.bytes(stats.memory, digits: 0))
                if stats.ports > 0 { counter("arrow.left.arrow.right", "\(stats.ports)") }
                if stats.floating > 0 {
                    counter("arrow.up.circle", "\(stats.floating) × latest", tint: Palette.warn)
                }
                Spacer(minLength: 0)
                if let hostID = group.hostID, grouping != .tag {
                    stackMenu(group, hostID: hostID)
                }
            }
            .font(.caption2.monospacedDigit())

            if grouping != .tag, !group.tags.isEmpty {
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 5) {
                        ForEach(group.tags, id: \.self) { tag in
                            Button {
                                toggleTag(tag)
                            } label: {
                                TagChip(text: tag, symbol: "tag")
                            }
                            .buttonStyle(.plain)
                        }
                    }
                }
                .scrollClipDisabled()
            }
        }
        .padding(14)
    }

    private func counter(_ symbol: String, _ text: String, tint: Color = .secondary) -> some View {
        HStack(spacing: 3) {
            Image(systemName: symbol).imageScale(.small)
            Text(text)
        }
        .foregroundStyle(tint)
    }

    /// Les actions de pile ne concernent que Docker : sur un hôte Proxmox, les
    /// « conteneurs » sont des invités pilotés par l'API Proxmox.
    @ViewBuilder
    private func stackMenu(_ group: Group, hostID: Int) -> some View {
        if grouping == .project, let project = group.project, !group.isProxmox {
            Menu {
                Button("Démarrer la pile", systemImage: "play") {
                    confirmProject(project, host: hostID, action: "start")
                }
                Button("Redémarrer la pile", systemImage: "arrow.clockwise") {
                    confirmProject(project, host: hostID, action: "restart")
                }
                Button("Arrêter la pile", systemImage: "stop") {
                    confirmProject(project, host: hostID, action: "stop")
                }
                Divider()
                Button("Mettre à jour (pull + up)", systemImage: "arrow.down.circle") {
                    confirmProjectUpdate(project, host: hostID)
                }
            } label: {
                Image(systemName: "ellipsis.circle")
                    .imageScale(.medium)
                    .foregroundStyle(.secondary)
            }
        }
    }

    // MARK: - Regroupement

    private struct Group: Identifiable {
        let key: String
        let title: String
        let subtitle: String?
        let items: [Container]
        let hostID: Int?
        let project: String?
        let isProxmox: Bool
        let tags: [String]

        var id: String { key }
    }

    /// Somme des ressources d'un groupe — la base de la vue synthétique.
    private struct Aggregate {
        var total = 0
        var running = 0
        var cpu: Double = 0
        var memory: Double = 0
        var ports = 0
        var floating = 0

        var allRunning: Bool { running == total && total > 0 }
    }

    private func aggregate(_ items: [Container]) -> Aggregate {
        let running = items.filter(\.isRunning)
        var result = Aggregate()
        result.total = items.count
        result.running = running.count
        result.cpu = running.reduce(0) { $0 + ($1.cpu ?? 0) }
        result.memory = running.reduce(0) { $0 + ($1.memory ?? 0) }
        result.ports = items.reduce(0) { $0 + $1.publishedPorts.count }
        result.floating = items.filter(\.usesFloatingTag).count
        return result
    }

    private func groups(_ containers: [Container]) -> [Group] {
        switch grouping {
        case .flat:
            return [Group(key: "all", title: Format.plural(containers.count, "conteneur"),
                          subtitle: nil, items: containers, hostID: nil, project: nil,
                          isProxmox: false, tags: [])]
        case .host:
            return Dictionary(grouping: containers, by: \.hostID)
                .map { hostID, items in
                    Group(key: "h\(hostID)",
                          title: items.first?.hostName ?? "Machine \(hostID)",
                          subtitle: nil, items: sorted(items), hostID: hostID, project: nil,
                          isProxmox: isProxmox(items), tags: tags(of: items))
                }
                .sorted { $0.title.localizedStandardCompare($1.title) == .orderedAscending }
        case .project:
            return Dictionary(grouping: containers, by: { "\($0.hostID):\($0.project ?? "~")" })
                .map { key, items in
                    Group(key: key,
                          title: items.first?.project ?? "Hors pile",
                          subtitle: items.first?.hostName,
                          items: sorted(items),
                          hostID: items.first?.hostID,
                          project: items.first?.project,
                          isProxmox: isProxmox(items),
                          tags: tags(of: items))
                }
                .sorted { first, second in
                    // Ce qui ne tourne pas remonte : c'est ce qu'on vient voir.
                    let firstKO = aggregate(first.items).allRunning == false
                    let secondKO = aggregate(second.items).allRunning == false
                    if firstKO != secondKO { return firstKO }
                    // Les conteneurs hors pile passent en dernier : ce sont les restes.
                    if (first.project == nil) != (second.project == nil) { return first.project != nil }
                    if first.title != second.title {
                        return first.title.localizedStandardCompare(second.title) == .orderedAscending
                    }
                    return (first.subtitle ?? "").localizedStandardCompare(second.subtitle ?? "")
                        == .orderedAscending
                }
        case .tag:
            // Un conteneur dont l'hôte porte deux étiquettes apparaît sous
            // chacune : c'est ce qu'on attend d'une vue par étiquette.
            var byTag: [String: [Container]] = [:]
            for container in containers {
                let keys = container.hostTags.isEmpty ? ["~"] : container.hostTags
                for tag in keys { byTag[tag, default: []].append(container) }
            }
            return byTag.map { tag, items in
                Group(key: "t:\(tag)",
                      title: tag == "~" ? "Sans étiquette" : tag,
                      subtitle: nil, items: sorted(items), hostID: nil, project: nil,
                      isProxmox: isProxmox(items), tags: [])
            }
            .sorted { first, second in
                let firstKO = aggregate(first.items).allRunning == false
                let secondKO = aggregate(second.items).allRunning == false
                if firstKO != secondKO { return firstKO }
                if (first.key == "t:~") != (second.key == "t:~") { return second.key == "t:~" }
                return first.title.localizedStandardCompare(second.title) == .orderedAscending
            }
        }
    }

    private func isProxmox(_ items: [Container]) -> Bool {
        items.contains { $0.hostKind == "proxmox" || $0.isGuest }
    }

    private func tags(of items: [Container]) -> [String] {
        var seen = Set<String>()
        var result: [String] = []
        for container in items {
            for tag in container.hostTags where seen.insert(tag).inserted { result.append(tag) }
        }
        return result.sorted()
    }

    private func sorted(_ items: [Container]) -> [Container] {
        items.sorted { first, second in
            if first.isRunning != second.isRunning { return first.isRunning }
            return first.name.localizedStandardCompare(second.name) == .orderedAscending
        }
    }

    private func isCollapsed(_ group: Group) -> Bool {
        // Une recherche a déjà réduit la liste : replier le résultat le
        // cacherait au moment précis où on le cherche.
        guard grouping != .flat, search.isEmpty, !onlyStopped, tagFilter.isEmpty else { return false }
        return !expanded.contains(group.key)
    }

    // MARK: - Filtres (état)

    private var grouping: ContainerGrouping {
        ContainerGrouping(rawValue: groupingRaw) ?? .project
    }

    private var viewMode: ContainerViewMode {
        // Sans regroupement, la synthèse n'a rien à résumer.
        let stored = ContainerViewMode(rawValue: viewRaw) ?? .rows
        return grouping == .flat && stored == .summary ? .rows : stored
    }

    private var groupingBinding: Binding<String> {
        Binding(get: { groupingRaw }, set: { groupingRaw = $0 })
    }

    private var viewBinding: Binding<String> {
        Binding(get: { viewMode.rawValue }, set: { viewRaw = $0 })
    }

    private var expanded: Set<String> { Set(decodeList(expandedRaw)) }

    private var tagFilter: Set<String> { Set(decodeList(tagFilterRaw)) }

    private var isFiltering: Bool {
        !search.trimmingCharacters(in: .whitespaces).isEmpty || onlyStopped || !tagFilter.isEmpty
    }

    private var activeFilterCount: Int {
        tagFilter.count + (onlyStopped ? 1 : 0)
            + (search.trimmingCharacters(in: .whitespaces).isEmpty ? 0 : 1)
    }

    private func setExpanded(_ keys: Set<String>) {
        expandedRaw = encodeList(Array(keys))
    }

    private func toggle(_ key: String) {
        var keys = expanded
        if keys.contains(key) { keys.remove(key) } else { keys.insert(key) }
        setExpanded(keys)
    }

    private func toggleTag(_ tag: String) {
        var tags = tagFilter
        if tags.contains(tag) { tags.remove(tag) } else { tags.insert(tag) }
        tagFilterRaw = encodeList(Array(tags))
    }

    private func tagCounts(_ containers: [Container]) -> [TagCount] {
        var counts: [String: Int] = [:]
        for container in containers {
            for tag in container.hostTags { counts[tag, default: 0] += 1 }
        }
        return counts.map { TagCount(tag: $0.key, count: $0.value) }
            .sorted { first, second in
                first.count != second.count ? first.count > second.count : first.tag < second.tag
            }
    }

    private struct TagCount: Identifiable {
        let tag: String
        let count: Int

        var id: String { tag }
    }

    private func decodeList(_ raw: String) -> [String] {
        guard let data = raw.data(using: .utf8),
              let values = try? JSONDecoder().decode([String].self, from: data) else { return [] }
        return values
    }

    private func encodeList(_ values: [String]) -> String {
        guard let data = try? JSONEncoder().encode(values.sorted()),
              let text = String(data: data, encoding: .utf8) else { return "[]" }
        return text
    }

    private var dockerHosts: [Host] {
        hosts.filter { $0.kind == .docker || $0.kind == .linux }
    }

    private var filtered: [Container] {
        var containers = state.value ?? []
        if onlyStopped { containers = containers.filter { !$0.isRunning } }
        let tags = tagFilter
        if !tags.isEmpty {
            containers = containers.filter { container in
                tags.contains { container.hostTags.contains($0) }
            }
        }
        let query = search.trimmingCharacters(in: .whitespaces).lowercased()
        if !query.isEmpty {
            containers = containers.filter { container in
                container.name.lowercased().contains(query)
                    || container.service?.lowercased().contains(query) == true
                    || container.image?.lowercased().contains(query) == true
                    || container.project?.lowercased().contains(query) == true
                    || container.hostName?.lowercased().contains(query) == true
                    || container.hostTags.contains { $0.lowercased().contains(query) }
            }
        }
        return containers
    }

    // MARK: - Actions de pile

    private func confirmProject(_ project: String, host: Int, action: String) {
        guard let client = session.client else { return }
        let labels = ["start": "Démarrer", "stop": "Arrêter", "restart": "Redémarrer"]
        runner.confirm(
            "\(labels[action] ?? action) « \(project) »",
            message: action == "start"
                ? "Tous les conteneurs de la pile seront démarrés."
                : "Tous les conteneurs de la pile sont concernés : les services qu'ils rendent seront interrompus.",
            confirmLabel: labels[action] ?? action,
            isDestructive: action != "start"
        ) {
            let response = try await client.perform("/hosts/\(host)/projects/\(project)/\(action)")
            let done = response["done"]?.arrayValue?.count ?? 0
            let errors = response["errors"]?.arrayValue ?? []
            if errors.isEmpty { return "\(done) conteneur(s) traité(s)." }
            let details = errors.compactMap { $0["error"]?.stringValue }.joined(separator: "\n")
            return "\(done) traité(s), \(errors.count) en échec :\n\(details)"
        }
        Task { await load() }
    }

    private func confirmProjectUpdate(_ project: String, host: Int) {
        guard let client = session.client else { return }
        runner.confirm(
            "Mettre à jour « \(project) »",
            message: "Exécute « compose pull » puis « up -d ». Les conteneurs sont recréés et le service est interrompu le temps du redéploiement.",
            confirmLabel: "Mettre à jour"
        ) {
            let response = try await client.perform("/hosts/\(host)/projects/\(project)/update")
            let output = response["output"]?.stringValue ?? ""
            return output.isEmpty ? "Pile mise à jour." : String(output.suffix(800))
        }
        Task { await load() }
    }

    // MARK: - Chargement

    private func load() async {
        guard let client = session.client else { return }
        state.begin()
        do {
            async let containerList: [Container] = client.get("/containers")
            async let projectList: ProjectsResponse = client.get("/containers/projects")
            async let hostList: [Host] = client.get("/hosts")
            let (containers, projectResponse, loadedHosts) =
                try await (containerList, projectList, hostList)
            projects = projectResponse
            hosts = loadedHosts
            state = .loaded(containers)
            seedExpansionIfNeeded(containers)
        } catch let error as APIError {
            if error.kind == .unauthorized { session.handleUnauthorized() }
            if !error.isCancellation { state = .failed(error) }
        } catch {
            state = .failed(APIError.transport(error))
        }
    }

    /// Peu de groupes : on les ouvre d'emblée, la page reste lisible d'un coup
    /// d'œil. Au-delà, on laisse replié — c'est le réglage persisté qui décide.
    private func seedExpansionIfNeeded(_ containers: [Container]) {
        guard !seeded else { return }
        seeded = true
        guard expanded.isEmpty else { return }
        let keys = groups(containers).map(\.key)
        if keys.count <= 6 { setExpanded(Set(keys)) }
    }
}

// MARK: - Modes d'affichage

private enum ContainerGrouping: String, CaseIterable, Identifiable {
    case project, host, tag, flat

    var id: String { rawValue }

    var label: String {
        switch self {
        case .project: "Pile"
        case .host: "Machine"
        case .tag: "Étiquette"
        case .flat: "À plat"
        }
    }

    var symbol: String {
        switch self {
        case .project: "square.stack.3d.up"
        case .host: "server.rack"
        case .tag: "tag"
        case .flat: "list.bullet"
        }
    }
}

private enum ContainerViewMode: String, CaseIterable, Identifiable {
    case summary, rows, cards

    var id: String { rawValue }

    var label: String {
        switch self {
        case .summary: "Synthèse"
        case .rows: "Liste"
        case .cards: "Cartes"
        }
    }

    var symbol: String {
        switch self {
        case .summary: "tablecells"
        case .rows: "list.bullet"
        case .cards: "square.grid.2x2"
        }
    }
}

// MARK: - Lignes

struct ContainerRow: View {
    let container: Container
    var showsHost = true

    var body: some View {
        HStack(spacing: 10) {
            Circle()
                .fill(Palette.serviceStatus(container.state ?? ""))
                .frame(width: 8, height: 8)

            VStack(alignment: .leading, spacing: 2) {
                Text(container.name)
                    .lineLimit(1)
                // Dépôt et tag séparés : un `:latest` se repère sans lire
                // l'image entière.
                HStack(spacing: 3) {
                    Text(container.imageRef.repo).lineLimit(1)
                    if !container.imageRef.tag.isEmpty {
                        Text(":\(container.imageRef.tag)")
                            .foregroundStyle(container.usesFloatingTag ? Palette.warn : .secondary)
                            .lineLimit(1)
                    }
                    if showsHost, let host = container.hostName {
                        Text("·")
                        Text(host).lineLimit(1)
                    }
                }
                .font(.caption)
                .foregroundStyle(.secondary)

                let ports = container.publishedPorts
                if !ports.isEmpty {
                    Text(ports.prefix(2).joined(separator: " ") + (ports.count > 2 ? " +\(ports.count - 2)" : ""))
                        .font(.caption2.monospacedDigit())
                        .foregroundStyle(.tertiary)
                        .lineLimit(1)
                }
            }

            Spacer(minLength: 6)

            if container.isRunning {
                VStack(alignment: .trailing, spacing: 1) {
                    if let cpu = container.cpu {
                        Text(Format.percent(cpu, digits: 1))
                            .font(.caption.monospacedDigit())
                            .foregroundStyle(Palette.severity(cpu))
                    }
                    if let memory = container.memory {
                        Text(Format.bytes(memory, digits: 0))
                            .font(.caption2.monospacedDigit())
                            .foregroundStyle(.secondary)
                    }
                }
            } else {
                Text(container.state ?? "arrêté")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }
        }
        .contentShape(Rectangle())
        .accessibilityElement(children: .combine)
        .accessibilityLabel("\(container.name), \(container.isRunning ? "actif" : "arrêté")")
    }
}

private struct ContainerCard: View {
    let container: Container
    var showsProject = true

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(alignment: .top, spacing: 8) {
                Circle()
                    .fill(Palette.serviceStatus(container.state ?? ""))
                    .frame(width: 8, height: 8)
                    .padding(.top, 4)
                VStack(alignment: .leading, spacing: 2) {
                    Text(container.name)
                        .font(.subheadline.weight(.medium))
                        .lineLimit(1)
                    Text(container.imageRef.repo
                         + (container.imageRef.tag.isEmpty ? "" : ":\(container.imageRef.tag)"))
                        .font(.caption.monospaced())
                        .foregroundStyle(container.usesFloatingTag ? Palette.warn : .secondary)
                        .lineLimit(1)
                        .truncationMode(.middle)
                }
                Spacer(minLength: 4)
                if showsProject, let project = container.project, !project.isEmpty {
                    TagChip(text: project, symbol: "square.stack.3d.up")
                }
            }

            if container.isRunning, container.cpu != nil || container.memory != nil {
                HStack(spacing: 14) {
                    if let cpu = container.cpu {
                        metric("CPU", Format.percent(cpu, digits: 1), Palette.severity(cpu))
                    }
                    if let memory = container.memory {
                        metric("RAM", Format.bytes(memory, digits: 0), .secondary)
                    }
                    Spacer(minLength: 0)
                }
            }

            let ports = container.publishedPorts
            if !ports.isEmpty {
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 4) {
                        ForEach(ports.prefix(4), id: \.self) { port in
                            TagChip(text: port, symbol: "arrow.left.arrow.right")
                        }
                    }
                }
                .scrollClipDisabled()
            }

            if let status = container.status, !status.isEmpty {
                Text(status)
                    .font(.caption2)
                    .foregroundStyle(.tertiary)
                    .lineLimit(1)
            }
        }
        .padding(12)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Color(.tertiarySystemGroupedBackground),
                    in: RoundedRectangle(cornerRadius: 12))
        .contentShape(Rectangle())
        .accessibilityElement(children: .combine)
    }

    private func metric(_ label: String, _ value: String, _ tint: Color) -> some View {
        VStack(alignment: .leading, spacing: 1) {
            Text(label)
                .font(.caption2)
                .foregroundStyle(.tertiary)
            Text(value)
                .font(.caption.monospacedDigit())
                .foregroundStyle(tint)
        }
    }
}
