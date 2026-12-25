import SwiftUI

/// Tableau de bord personnalisé : le rendu suit le layout persisté
/// (`GET /dashboards/default`), pas une page figée.
///
/// Cinq types de tuiles sont rendus : statistiques (sur `GET /overview`, plus
/// le score de `GET /monitoring/health` pour la tuile « Santé » — les modèles
/// `HealthOverview`/`HealthSummary` vivent dans Core/Models/MonitoringHealth.swift
/// et sont partagés avec l'écran Monitoring), hôte
/// individuel (`HostCard`), groupe d'hôtes (tri actuel : hors ligne, dégradé,
/// puis nom), journal d'activité (alertes acquittables + évènements) et capteur
/// Home Assistant (temps réel via `LiveStore`, repli sur `GET /home`,
/// opacité 60 % et liseré rouge quand l'entité est indisponible). La tuile
/// « Santé » est réinjectée si le layout ne la contient plus — sans jamais
/// modifier le layout persisté. Tout se recharge au `.task` et au tirage vers
/// le bas — jamais de minuteur.
struct DashboardView: View {
    @Environment(SessionStore.self) private var session
    @Environment(LiveStore.self) private var live

    @State private var overviewState: Loadable<Overview> = .idle
    @State private var layout: [Tile] = DashboardDefaults.tiles
    @State private var health: HealthSummary?
    @State private var home: HomeOverview?
    @State private var actionError: APIError?
    @State private var selectedHost: Host?
    @State private var isEditingLayout = false
    @State private var showsAddHost = false

    /// Le layout tel qu'affiché : la tuile « Santé » en plus si elle manque.
    private var tiles: [Tile] { DashboardLayout.withHealthTile(layout) }

    var body: some View {
        ScrollView {
            LazyVStack(alignment: .leading, spacing: Metrics.sectionSpacing) {
                if let error = overviewState.error ?? actionError, overviewState.value != nil {
                    InlineErrorBanner(error: error) { Task { await load() } }
                }
                if let overview = overviewState.value {
                    tileGrid(overview)
                    shortcuts
                } else if overviewState.isFailed, let error = overviewState.error {
                    ErrorState(error: error) { Task { await load() } }
                        .frame(maxWidth: .infinity, minHeight: 320)
                } else {
                    ProgressView()
                        .controlSize(.large)
                        .frame(maxWidth: .infinity, minHeight: 320)
                }
            }
            .padding(.horizontal)
            .padding(.bottom, Metrics.sectionSpacing)
        }
        .background(Color(.systemGroupedBackground))
        .navigationTitle("Tableau de bord")
        .toolbar {
            ToolbarItem(placement: .topBarTrailing) { ConnectionIndicator() }
            ToolbarItem(placement: .topBarTrailing) {
                Button("Personnaliser", systemImage: "slider.horizontal.3") {
                    isEditingLayout = true
                }
            }
        }
        .refreshable { await load() }
        .task { await load() }
        // Une tuile capteur ajoutée depuis l'éditeur a besoin du repli
        // `GET /home` tant que le flux temps réel n'a rien reçu.
        .onChange(of: layout) { _, _ in
            Task {
                guard home == nil, let client = session.client,
                      tiles.contains(where: { $0.type == .hassEntity }) else { return }
                await loadHome(client)
            }
        }
        .sheet(isPresented: $isEditingLayout) {
            DashboardEditView(layout: $layout)
        }
        .sheet(isPresented: $showsAddHost) {
            HostFormView { _ in await load() }
        }
        .navigationDestination(item: $selectedHost) { host in
            HostDetailView(hostID: host.id, fallbackName: host.name)
        }
        // Déclaré une fois pour l'écran entier : accroché à une sous-vue
        // conditionnelle, le lien « Tout voir » cesserait de fonctionner dès que
        // la section qui le porte disparaît.
        .navigationDestination(for: Destination.self) { destination in
            DestinationView(destination: destination)
        }
    }

    // MARK: - Grille de tuiles

    /// Grille 2 colonnes : une largeur 1 occupe une colonne, une largeur 2 ou
    /// plus occupe toute la rangée.
    private func tileGrid(_ overview: Overview) -> some View {
        let rows = chunked(tiles)
        return VStack(alignment: .leading, spacing: 10) {
            ForEach(rows.indices, id: \.self) { index in
                tileRow(rows[index], overview: overview)
            }
        }
    }

    private func tileRow(_ row: [Tile], overview: Overview) -> some View {
        HStack(alignment: .top, spacing: 10) {
            ForEach(row) { tile in
                tileView(tile, overview: overview)
                    .frame(maxWidth: .infinity)
            }
            // Une tuile de largeur 1 seule sur sa rangée garde sa demi-largeur.
            if row.count == 1, row[0].w < 2 {
                Color.clear.frame(maxWidth: .infinity)
            }
        }
    }

    // MARK: - Raccourcis

    /// Deux gestes d'entrée de parc, sous les tuiles : lancer une découverte
    /// réseau ou déclarer une machine. Ils s'ajoutent au tableau de bord — rien
    /// n'est retiré, ni la tuile « Santé » ni les tuiles personnalisées.
    private var shortcuts: some View {
        SectionBox("Raccourcis", symbol: "bolt.horizontal") {
            HStack(spacing: 10) {
                NavigationLink(value: Destination.discovery) {
                    shortcutLabel("Scanner", symbol: "dot.radiowaves.left.and.right")
                }
                .buttonStyle(.plain)
                Button {
                    showsAddHost = true
                } label: {
                    shortcutLabel("Ajouter un hôte", symbol: "plus.circle")
                }
                .buttonStyle(.plain)
            }
        }
    }

    private func shortcutLabel(_ title: String, symbol: String) -> some View {
        VStack(spacing: 5) {
            Image(systemName: symbol)
                .font(.title3)
                .foregroundStyle(.tint)
            Text(title)
                .font(.caption.weight(.medium))
                .lineLimit(1)
                .minimumScaleFactor(0.8)
        }
        .frame(maxWidth: .infinity, minHeight: Metrics.touchTarget)
        .padding(.vertical, 8)
        .background(.quaternary.opacity(0.35), in: RoundedRectangle(cornerRadius: 12))
        .contentShape(RoundedRectangle(cornerRadius: 12))
    }

    /// Regroupe les tuiles en rangées : les largeurs 1 vont par deux, les
    /// largeurs 2 et plus occupent une rangée complète.
    private func chunked(_ tiles: [Tile]) -> [[Tile]] {
        var rows: [[Tile]] = []
        var pair: [Tile] = []
        for tile in tiles {
            if tile.w >= 2 {
                if !pair.isEmpty { rows.append(pair); pair = [] }
                rows.append([tile])
            } else {
                pair.append(tile)
                if pair.count == 2 { rows.append(pair); pair = [] }
            }
        }
        if !pair.isEmpty { rows.append(pair) }
        return rows
    }

    @ViewBuilder
    private func tileView(_ tile: Tile, overview: Overview) -> some View {
        switch tile.type {
        case .stat:
            statTile(tile, summary: overview.summary)
        case .host:
            hostTile(tile, hosts: overview.hosts)
        case .hostsGroup:
            hostsGroupTile(tile, hosts: overview.hosts)
        case .events:
            eventsTile(tile, overview: overview)
        case .hassEntity:
            HassEntityTile(tile: tile, home: home)
        case .unknown:
            EmptyView()
        }
    }

    // MARK: - Tuiles statistiques

    private func statTile(_ tile: Tile, summary: Overview.Summary) -> StatTile {
        let metric = tile.metric ?? "hosts"
        switch metric {
        case "hosts":
            return StatTile(value: "\(summary.hostsOnline)",
                            label: tile.title ?? DashboardDefaults.statTitle(metric),
                            symbol: "server.rack",
                            tint: summary.hostsOffline > 0 ? Palette.danger : Palette.ok,
                            trailing: "/ \(summary.hostsTotal)")
        case "cpu":
            return StatTile(value: Format.percent(summary.cpuAverage, digits: 0),
                            label: tile.title ?? DashboardDefaults.statTitle(metric),
                            symbol: "cpu",
                            tint: Palette.severity(summary.cpuAverage))
        case "ram":
            return StatTile(value: Format.percent(summary.memoryAverage, digits: 0),
                            label: tile.title ?? DashboardDefaults.statTitle(metric),
                            symbol: "memorychip",
                            tint: Palette.severity(summary.memoryAverage))
        case "containers":
            return StatTile(value: "\(summary.containersRunning)",
                            label: tile.title ?? DashboardDefaults.statTitle(metric),
                            symbol: "shippingbox",
                            tint: .accentColor,
                            trailing: "/ \(summary.containersTotal)")
        case "services":
            return StatTile(value: "\(summary.servicesUp)",
                            label: tile.title ?? DashboardDefaults.statTitle(metric),
                            symbol: "globe",
                            tint: summary.servicesDown > 0 ? Palette.warn : Palette.ok,
                            trailing: "/ \(summary.servicesTotal)")
        case "updates":
            return StatTile(value: "\(summary.updatesPending)",
                            label: tile.title ?? DashboardDefaults.statTitle(metric),
                            symbol: "arrow.down.circle",
                            tint: summary.updatesPending > 0 ? Palette.warn : Palette.ok)
        case "health":
            return healthTile(tile)
        default:
            return StatTile(value: Format.placeholder,
                            label: tile.title ?? metric,
                            symbol: "questionmark.circle",
                            tint: Palette.idle)
        }
    }

    /// Tuile « Santé » : score moyen du parc (`GET /monitoring/health`) et
    /// constats critiques actifs.
    private func healthTile(_ tile: Tile) -> StatTile {
        let score = health?.avgScore
        return StatTile(value: score.map { Format.number($0, digits: 0) } ?? Format.placeholder,
                        label: tile.title ?? DashboardDefaults.statTitle("health"),
                        symbol: "heart.text.square",
                        tint: score.map { Palette.score(Int($0.rounded())) } ?? Palette.idle,
                        trailing: healthCaption)
    }

    private var healthCaption: String {
        guard let health else { return "score indisponible" }
        if health.critical > 0 {
            return Format.plural(health.critical, "constat critique actif", "constats critiques actifs")
        }
        return "aucun constat critique"
    }

    // MARK: - Tuiles hôtes

    private func hostTile(_ tile: Tile, hosts: [Host]) -> some View {
        Group {
            if let host = hosts.first(where: { $0.id == tile.hostID }) {
                Button {
                    selectedHost = host
                } label: {
                    HostCard(host: host)
                }
                .buttonStyle(.plain)
            } else {
                SectionBox {
                    VStack(alignment: .leading, spacing: 4) {
                        Text("Hôte introuvable")
                            .font(.subheadline.weight(.semibold))
                        Text("Il a peut-être été supprimé de l'inventaire.")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                }
            }
        }
    }

    private func hostsGroupTile(_ tile: Tile, hosts: [Host]) -> some View {
        let filtered: [Host]
        if let kind = tile.metric {
            filtered = hosts.filter { $0.kind.rawValue == kind }
        } else {
            filtered = hosts
        }
        return VStack(alignment: .leading, spacing: Metrics.spacing) {
            HStack {
                Text(tile.title ?? groupTitle(tile))
                    .font(.headline)
                Spacer()
                NavigationLink(value: Destination.hosts) {
                    Text("Tout voir").font(.caption)
                }
            }

            if filtered.isEmpty {
                SectionBox {
                    EmptyState(title: "Aucune machine",
                               message: "Ajoute un premier équipement depuis la console web, ou lance une découverte réseau.",
                               symbol: "server.rack")
                }
            } else {
                ForEach(sorted(filtered)) { host in
                    Button {
                        selectedHost = host
                    } label: {
                        HostCard(host: host)
                    }
                    .buttonStyle(.plain)
                }
            }
        }
    }

    private func groupTitle(_ tile: Tile) -> String {
        guard let kind = tile.metric else { return "Machines" }
        return HostKind(rawValue: kind)?.label ?? kind
    }

    /// Ce qui ne va pas remonte en tête : hors ligne, puis dégradé, puis le reste.
    private func sorted(_ hosts: [Host]) -> [Host] {
        hosts.sorted { first, second in
            let firstStatus = live.statuses[first.id] ?? first.status
            let secondStatus = live.statuses[second.id] ?? second.status
            if firstStatus != secondStatus {
                return rank(firstStatus) > rank(secondStatus)
            }
            return first.name.localizedStandardCompare(second.name) == .orderedAscending
        }
    }

    private func rank(_ status: HostStatus) -> Int {
        switch status {
        case .offline: 3
        case .warning: 2
        case .unknown: 1
        case .online: 0
        }
    }

    // MARK: - Tuile journal d'activité

    private func eventsTile(_ tile: Tile, overview: Overview) -> some View {
        VStack(alignment: .leading, spacing: Metrics.sectionSpacing) {
            if !overview.alerts.isEmpty {
                SectionBox("Alertes en cours", symbol: "bell.badge",
                           accessory: AnyView(
                            NavigationLink(value: Destination.alerts) {
                                Text("Tout voir").font(.caption)
                            })) {
                    VStack(spacing: 10) {
                        ForEach(overview.alerts.prefix(4)) { alert in
                            AlertRow(alert: alert, onAck: { ack(alert) })
                        }
                    }
                }
            }

            SectionBox(tile.title ?? "Derniers évènements", symbol: "list.bullet.rectangle",
                       accessory: AnyView(
                        NavigationLink(value: Destination.events) {
                            Text("Journal").font(.caption)
                        })) {
                VStack(spacing: 0) {
                    ForEach(overview.events.prefix(6)) { event in
                        EventRow(event: event)
                        if event.id != overview.events.prefix(6).last?.id {
                            Divider().padding(.vertical, 6)
                        }
                    }
                }
            }
        }
    }

    /// Acquitte une alerte (`POST /alerts/{id}/ack`) puis recharge l'écran.
    private func ack(_ alert: Alert) {
        Task {
            guard let client = session.client else { return }
            do {
                let _: JSONValue = try await client.post("/alerts/\(alert.id)/ack")
                await load()
            } catch let error as APIError {
                if error.kind == .unauthorized { session.handleUnauthorized() }
                if !error.isCancellation { actionError = error }
            } catch {
                actionError = APIError.transport(error)
            }
        }
    }

    // MARK: - Chargement

    private func load() async {
        guard let client = session.client else { return }
        await loadLayout(client)
        await loadOverview(client)
        await loadHealth(client)
        if tiles.contains(where: { $0.type == .hassEntity }) {
            await loadHome(client)
        }
    }

    private func loadLayout(_ client: APIClient) async {
        do {
            let response: DashboardLayout = try await client.get("/dashboards/default")
            // Un layout vide laisserait un écran vide : le défaut du serveur
            // fait foi, la personnalisation commence après le premier ajout.
            if !response.layout.isEmpty { layout = response.layout }
        } catch let error as APIError {
            if error.kind == .unauthorized { session.handleUnauthorized() }
            if !error.isCancellation { actionError = error }
        } catch {
            actionError = APIError.transport(error)
        }
    }

    private func loadOverview(_ client: APIClient) async {
        overviewState.begin()
        do {
            let overview: Overview = try await client.get("/overview")
            overviewState = .loaded(overview)
            actionError = nil
        } catch let error as APIError {
            if error.kind == .unauthorized { session.handleUnauthorized() }
            if !error.isCancellation { overviewState = .failed(error) }
        } catch {
            overviewState = .failed(APIError.transport(error))
        }
    }

    private func loadHealth(_ client: APIClient) async {
        do {
            let response: HealthOverview = try await client.get("/monitoring/health")
            health = response.summary
        } catch {
            // La tuile « Santé » affiche « score indisponible » en repli.
        }
    }

    private func loadHome(_ client: APIClient) async {
        do {
            home = try await client.get("/home")
        } catch {
            // Les capteurs basculent sur « En attente de données du hub… ».
        }
    }
}

// MARK: - Layout par défaut

/// La disposition canonique — copie conforme de `default_layout()`
/// (api/app/routers/dashboards.py). Sert de repli quand le layout n'est pas
/// encore chargé et de référence au bouton « Réinitialiser ».
enum DashboardDefaults {
    static let tiles: [Tile] = [
        Tile(id: "stat-hosts", type: .stat, metric: "hosts"),
        Tile(id: "stat-cpu", type: .stat, metric: "cpu"),
        Tile(id: "stat-ram", type: .stat, metric: "ram"),
        Tile(id: "stat-containers", type: .stat, metric: "containers"),
        Tile(id: "stat-services", type: .stat, metric: "services"),
        Tile(id: "stat-updates", type: .stat, metric: "updates"),
        Tile(id: "hosts-all", type: .hostsGroup, w: 2),
        Tile(id: "events", type: .events, w: 2),
    ]

    /// Libellé d'une métrique `stat` — le wording de l'écran d'origine.
    static func statTitle(_ metric: String) -> String {
        switch metric {
        case "hosts": "Machines en ligne"
        case "cpu": "CPU moyen"
        case "ram": "Mémoire moyenne"
        case "containers": "Conteneurs actifs"
        case "services": "Services OK"
        case "updates": "Mises à jour"
        case "health": "Santé"
        default: metric
        }
    }

    static func symbol(for tile: Tile) -> String {
        symbol(type: tile.type, metric: tile.metric)
    }

    static func symbol(type: TileType, metric: String? = nil) -> String {
        switch type {
        case .stat:
            switch metric {
            case "hosts": return "server.rack"
            case "cpu": return "cpu"
            case "ram": return "memorychip"
            case "containers": return "shippingbox"
            case "services": return "globe"
            case "updates": return "arrow.down.circle"
            case "health": return "heart.text.square"
            default: return "chart.bar"
            }
        case .hassEntity:
            return "house"
        case .hostsGroup:
            return "square.grid.2x2"
        case .events:
            return "list.bullet.rectangle"
        case .host:
            return "server.rack"
        case .unknown:
            return "questionmark.square"
        }
    }
}

// MARK: - Tuile capteur Home Assistant

/// État live d'une entité Home Assistant, lu dans l'échantillon du hub
/// (`LiveStore.sample(for:)`), avec repli sur `GET /home`. Indisponible →
/// opacité 60 % et liseré rouge, comme la console web.
private struct HassEntityTile: View {
    let tile: Tile
    var home: HomeOverview?
    @Environment(LiveStore.self) private var live

    private var entity: HomeEntity? {
        liveEntity()
            ?? home?.hubs.first(where: { $0.id == tile.hostID })?
                .entities.first(where: { $0.entityID == tile.entityID })
    }

    /// L'entité lue du flux temps réel du hub, sinon nil.
    private func liveEntity() -> HomeEntity? {
        guard let hostID = tile.hostID,
              let entities = live.sample(for: hostID)["entities"]?.arrayValue,
              let raw = entities.first(where: { $0["entity_id"]?.stringValue == tile.entityID }),
              let data = try? APIClient.encoder.encode(raw)
        else { return nil }
        return try? APIClient.decoder.decode(HomeEntity.self, from: data)
    }

    var body: some View {
        HStack(alignment: .top, spacing: 10) {
            if let entity {
                Circle()
                    .fill(entity.available ? Palette.ok : Palette.danger)
                    .frame(width: 7, height: 7)
                    .padding(.top, 6)
                VStack(alignment: .leading, spacing: 2) {
                    Text(tile.title ?? entity.name)
                        .font(.subheadline.weight(.medium))
                        .lineLimit(1)
                    Text(entity.displayState)
                        .font(.title3.weight(.semibold))
                        .foregroundStyle(entity.available ? Color.primary : Palette.danger)
                        .lineLimit(1)
                    Text(entity.changed.map { Format.ago($0) } ?? tile.entityID ?? Format.placeholder)
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
                Spacer(minLength: 4)
                Image(systemName: entity.symbol)
                    .foregroundStyle(.secondary)
            } else {
                VStack(alignment: .leading, spacing: 2) {
                    Text("Capteur Home Assistant")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    Text(tile.entityID ?? Format.placeholder)
                        .font(.caption.monospaced())
                        .foregroundStyle(.primary)
                        .lineLimit(2)
                    Text("En attente de données du hub…")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                }
            }
        }
        .padding(Metrics.cardPadding)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(.background.secondary, in: RoundedRectangle(cornerRadius: Metrics.cardRadius))
        .opacity(entity?.available == false ? 0.6 : 1)
        .overlay {
            if entity?.available == false {
                RoundedRectangle(cornerRadius: Metrics.cardRadius)
                    .stroke(Palette.danger.opacity(0.35), lineWidth: 1)
            }
        }
        .accessibilityElement(children: .combine)
    }
}

// MARK: - Lignes partagées

/// Témoin de connexion au flux temps réel, dans la barre de navigation.
struct ConnectionIndicator: View {
    @Environment(LiveStore.self) private var live

    var body: some View {
        HStack(spacing: 5) {
            Circle()
                .fill(live.isConnected ? Palette.ok : Palette.warn)
                .frame(width: 7, height: 7)
            Text(live.isConnected ? "Direct" : "Reconnexion…")
                .font(.caption2)
                .foregroundStyle(.secondary)
        }
        .animation(.smooth, value: live.isConnected)
        .accessibilityLabel(live.isConnected ? "Flux temps réel connecté" : "Flux temps réel interrompu")
    }
}

struct AlertRow: View {
    let alert: Alert
    var onAck: (() -> Void)?

    var body: some View {
        HStack(spacing: 10) {
            Image(systemName: alert.severity.symbol)
                .foregroundStyle(alert.severity.color)
            VStack(alignment: .leading, spacing: 2) {
                Text(alert.message)
                    .font(.subheadline)
                    .lineLimit(2)
                HStack(spacing: 6) {
                    if let host = alert.hostName {
                        Text(host)
                    }
                    if let started = alert.startedAt {
                        Text("·")
                        Text(Format.ago(started))
                    }
                }
                .font(.caption2)
                .foregroundStyle(.secondary)
            }
            Spacer(minLength: 4)
            if let value = alert.value {
                Text(Format.number(value, digits: 1))
                    .font(.caption.monospacedDigit())
                    .foregroundStyle(alert.severity.color)
            }
            if let onAck {
                Button(action: onAck) {
                    Image(systemName: "checkmark.shield")
                        .imageScale(.small)
                }
                .buttonStyle(.plain)
                .foregroundStyle(.tint)
                .accessibilityLabel("Acquitter l'alerte")
            }
        }
        .accessibilityElement(children: .combine)
    }
}

struct EventRow: View {
    let event: EventItem

    var body: some View {
        HStack(alignment: .top, spacing: 10) {
            Image(systemName: event.level.symbol)
                .font(.caption)
                .foregroundStyle(event.level.color)
                .frame(width: 16)
            VStack(alignment: .leading, spacing: 2) {
                Text(event.message)
                    .font(.footnote)
                    .lineLimit(3)
                HStack(spacing: 6) {
                    Text(event.source)
                    if let host = event.hostName {
                        Text("·")
                        Text(host)
                    }
                    Spacer(minLength: 4)
                    Text(Format.ago(event.time))
                }
                .font(.caption2)
                .foregroundStyle(.secondary)
            }
        }
        .accessibilityElement(children: .combine)
    }
}
