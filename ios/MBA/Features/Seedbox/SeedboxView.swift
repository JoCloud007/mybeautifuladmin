import SwiftUI

/// Seedbox : l'état de la pile (Transmission, VPN, *arr) et son pilotage.
///
/// L'écran répond à trois questions — est-ce que la pile répond, qu'est-ce
/// qu'elle télécharge, et qu'est-ce qu'on peut y ajouter. Les trois vivent sur
/// un onglet chacun, l'agrégat du serveur servant de page d'accueil.
struct SeedboxView: View {
    @Environment(SessionStore.self) private var session
    @Environment(\.openURL) private var openURL

    @State private var state: Loadable<SeedboxOverview> = .idle
    @State private var config: SeedboxConfig?
    @State private var tab: SeedboxTab = .overview
    @State private var showsConfig = false
    @State private var didStart = false

    var body: some View {
        Group {
            switch tab {
            case .overview: overviewTab
            case .torrents: SeedboxTorrentsView()
            case .search: SeedboxSearchView()
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(Color(.systemGroupedBackground))
        .safeAreaInset(edge: .top, spacing: 0) { tabPicker }
        .navigationTitle("Seedbox")
        .toolbar {
            ToolbarItem(placement: .topBarTrailing) {
                Button("Configuration", systemImage: "gearshape") { showsConfig = true }
            }
        }
        .sheet(isPresented: $showsConfig) {
            SeedboxConfigView(config: config) { saved in
                config = saved
                Task { await load() }
            }
        }
        .refreshable { await load() }
        .task {
            guard !didStart else { return }
            didStart = true
            await load()
        }
    }

    // MARK: - Onglets

    private var tabPicker: some View {
        Picker("Section", selection: $tab) {
            ForEach(SeedboxTab.allCases) { Text($0.label).tag($0) }
        }
        .pickerStyle(.segmented)
        .padding(.horizontal)
        .padding(.vertical, 8)
        .background(.bar)
    }

    // MARK: - Aperçu

    @ViewBuilder
    private var overviewTab: some View {
        if let cfg = config, !cfg.hasAnySecret {
            // Jamais configurée : inutile de montrer sept maillons en erreur,
            // c'est la configuration qui manque, pas la seedbox qui est morte.
            EmptyState(
                title: "Seedbox non configurée",
                message: "Renseigne les URL des six services et les clés d'API — ou laisse le serveur les détecter tout seul par SSH.",
                symbol: "tray.and.arrow.down",
                actionTitle: "Configurer",
                action: { showsConfig = true })
        } else {
            switch state {
            case .idle, .loading:
                ProgressView()
                    .controlSize(.large)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            case .failed(let error):
                ErrorState(error: error) { Task { await load() } }
            case .loaded(let overview):
                overviewContent(overview)
            }
        }
    }

    private func overviewContent(_ overview: SeedboxOverview) -> some View {
        ScrollView {
            LazyVStack(alignment: .leading, spacing: Metrics.sectionSpacing) {
                throughputSection(overview)
                countsSection(overview)
                vpnSection(overview)
                appsSection(overview)
            }
            .padding(.horizontal)
            .padding(.vertical, Metrics.sectionSpacing)
        }
    }

    // MARK: - Débits

    private func throughputSection(_ overview: SeedboxOverview) -> some View {
        let t = overview.transmission
        return SectionBox("Débits", symbol: "arrow.up.arrow.down") {
            LazyVGrid(columns: [GridItem(.flexible(), spacing: 10),
                                GridItem(.flexible(), spacing: 10)], spacing: 10) {
                StatTile(value: Format.bitrate(t.downloadRate),
                         label: "Réception",
                         symbol: "arrow.down.circle",
                         tint: Palette.ok,
                         trailing: t.speedLimitDown > 0 ? "≤ \(Format.bitrate(t.speedLimitDown))" : nil)
                StatTile(value: Format.bitrate(t.uploadRate),
                         label: "Émission",
                         symbol: "arrow.up.circle",
                         tint: .accentColor,
                         trailing: t.speedLimitUp > 0 ? "≤ \(Format.bitrate(t.speedLimitUp))" : nil)
            }
            if !t.online, let error = t.error {
                Label(error, systemImage: "exclamationmark.triangle.fill")
                    .font(.caption)
                    .foregroundStyle(Palette.warn)
            }
        }
    }

    // MARK: - Compteurs

    private func countsSection(_ overview: SeedboxOverview) -> some View {
        let t = overview.transmission
        return SectionBox("Torrents", symbol: "arrow.triangle.2.circlepath",
                          accessory: t.version.isEmpty
                            ? nil
                            : AnyView(Text("Transmission \(t.version)")
                                .font(.caption2)
                                .foregroundStyle(.secondary))) {
            let columns = [GridItem(.flexible(), spacing: 10),
                           GridItem(.flexible(), spacing: 10),
                           GridItem(.flexible(), spacing: 10)]
            LazyVGrid(columns: columns, spacing: 10) {
                StatTile(value: Format.integer(t.active), label: "Actifs",
                         symbol: "bolt", tint: Palette.ok)
                StatTile(value: Format.integer(t.downloading), label: "En réception ↓",
                         symbol: "arrow.down")
                StatTile(value: Format.integer(t.seeding), label: "En partage ↑",
                         symbol: "arrow.up")
                StatTile(value: Format.integer(t.paused), label: "En pause",
                         symbol: "pause")
                StatTile(value: Format.number(t.ratio, digits: 2), label: "Ratio",
                         symbol: "scalemass")
                StatTile(value: Format.bytes(t.free), label: "Espace libre",
                         symbol: "internaldrive")
            }
            if !t.freePath.isEmpty {
                LabeledValue(label: "Répertoire", value: t.freePath, monospaced: true)
            }
            if !t.downloadDir.isEmpty, t.downloadDir != t.freePath {
                LabeledValue(label: "Téléchargement", value: t.downloadDir, monospaced: true)
            }
        }
    }

    // MARK: - VPN

    private func vpnSection(_ overview: SeedboxOverview) -> some View {
        let vpn = overview.vpn
        return SectionBox("VPN", symbol: "lock.shield",
                          accessory: AnyView(StatusBadge(
                            text: vpnLabel(vpn),
                            color: Palette.serviceStatus(vpn.dot),
                            symbol: vpn.available ? "shield.lefthalf.filled" : "questionmark.circle"))) {
            VStack(spacing: 10) {
                LabeledValue(label: "Fournisseur", value: vpn.provider)
                LabeledValue(label: "Pays", value: vpn.country)
                LabeledValue(label: "Serveur", value: vpn.server)
                LabeledValue(label: "Conteneur", value: vpn.container, monospaced: true)
                if !vpn.available, !vpn.detail.isEmpty {
                    Label(vpn.detail, systemImage: "info.circle")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
            }
        }
    }

    private func vpnLabel(_ vpn: SeedboxVPN) -> String {
        guard vpn.available else { return "inconnu" }
        guard vpn.running else { return "arrêté" }
        if vpn.health == "unhealthy" { return "dégradé" }
        return "actif"
    }

    // MARK: - Applications

    private func appsSection(_ overview: SeedboxOverview) -> some View {
        SectionBox("Applications", symbol: "square.stack.3d.up") {
            VStack(spacing: 12) {
                ForEach(overview.services) { service in
                    appRow(service)
                }
            }
        }
    }

    private func appRow(_ service: SeedboxService) -> some View {
        let app = service.app
        return HStack(alignment: .top, spacing: 10) {
            Image(systemName: app.online ? "checkmark.circle.fill" : "xmark.circle.fill")
                .foregroundStyle(app.online ? Palette.ok : Palette.danger)
                .imageScale(.small)
                .frame(width: 20)

            VStack(alignment: .leading, spacing: 3) {
                HStack(spacing: 6) {
                    Text(service.label)
                        .font(.subheadline)
                    if !app.version.isEmpty {
                        Text(app.version)
                            .font(.caption2.monospacedDigit())
                            .foregroundStyle(.tertiary)
                    }
                }
                if app.online {
                    HStack(spacing: 6) {
                        if app.queue > 0 {
                            TagChip(text: "\(app.queue) en file", symbol: "tray.full")
                        }
                        if app.warnings > 0 {
                            TagChip(text: Format.plural(app.warnings, "avertissement"),
                                    symbol: "exclamationmark.triangle.fill")
                        }
                        if app.queue == 0, app.warnings == 0 {
                            Text("rien en attente")
                                .font(.caption2)
                                .foregroundStyle(.tertiary)
                        }
                    }
                    ForEach(app.healthErrors.prefix(2), id: \.self) { message in
                        Text(message)
                            .font(.caption2)
                            .foregroundStyle(Palette.warn)
                            .lineLimit(2)
                    }
                } else {
                    Text(app.error ?? (app.detail.isEmpty ? "hors service" : app.detail))
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                        .lineLimit(3)
                }
            }

            Spacer(minLength: 4)

            if !app.url.isEmpty, let url = URL(string: app.url) {
                Button("Ouvrir") { openURL(url) }
                    .font(.caption.weight(.medium))
                    .buttonStyle(.bordered)
                    .controlSize(.mini)
            }
        }
        .accessibilityElement(children: .combine)
    }

    // MARK: - Réseau

    private func load() async {
        guard let client = session.client else { return }
        state.begin()
        do {
            config = try await client.get("/seedbox/config")
        } catch let error as APIError {
            if error.kind == .unauthorized { session.handleUnauthorized() }
            if !error.isCancellation { state = .failed(error) }
            return
        } catch {
            state = .failed(APIError.transport(error))
            return
        }

        // Rien de configuré : l'agrégat interrogerait sept services pour rien.
        guard let config, config.hasAnySecret else { return }

        do {
            state = .loaded(try await client.get("/seedbox/overview"))
        } catch let error as APIError {
            if error.kind == .unauthorized { session.handleUnauthorized() }
            if !error.isCancellation { state = .failed(error) }
        } catch {
            state = .failed(APIError.transport(error))
        }
    }
}

/// Les trois volets de l'écran.
enum SeedboxTab: String, CaseIterable, Identifiable, Sendable {
    case overview, torrents, search

    var id: String { rawValue }

    var label: String {
        switch self {
        case .overview: "Aperçu"
        case .torrents: "Torrents"
        case .search: "Recherche"
        }
    }
}
