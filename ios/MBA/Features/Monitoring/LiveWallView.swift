import Charts
import SwiftUI

/// Mur temps réel : une carte par machine, une ligne par métrique.
///
/// La source est le flux (`LiveStore`) et non l'historique : c'est ce qui fait
/// bouger les courbes pendant qu'on regarde l'écran. La liste des machines, ses
/// étiquettes et son état viennent de `GET /hosts`, rechargé au `.task` et au
/// tirage vers le bas — aucun minuteur de polling.
struct LiveWallView: View {
    @Environment(SessionStore.self) private var session
    @Environment(LiveStore.self) private var live

    @State private var state: Loadable<[Host]> = .idle
    @State private var refreshError: APIError?
    /// Même clé que la console web : la densité survit à la fermeture de l'app.
    @AppStorage("mba.monDensity") private var density = "compact"
    @State private var selectedTags: Set<String> = []

    var body: some View {
        // Le corps lit `live.sample(for:)` et `live.series(_:for:)` : Observation
        // réinscrit la vue à chaque salve du flux, sans minuteur de polling.
        ScrollView {
            LazyVStack(alignment: .leading, spacing: Metrics.spacing) {
                if let hosts = state.value {
                    if let refreshError {
                        InlineErrorBanner(error: refreshError) { Task { await load() } }
                    }
                    controls(hosts)
                    if hosts.isEmpty {
                        EmptyState(title: "Aucun hôte supervisé",
                                   message: "Déclare une machine ou lance une découverte réseau pour voir ses métriques en direct.",
                                   symbol: "dot.radiowaves.left.and.right")
                            .frame(maxWidth: .infinity, minHeight: 220)
                    } else {
                        let visible = filtered(hosts)
                        if visible.isEmpty {
                            EmptyState(title: "Aucune machine pour ces étiquettes",
                                       message: "Retire un filtre pour revoir le reste du parc.",
                                       symbol: "tag.slash")
                                .frame(maxWidth: .infinity, minHeight: 200)
                        } else {
                            ForEach(visible) { host in
                                hostCard(host)
                            }
                        }
                    }
                } else if state.isFailed, let error = state.error {
                    ErrorState(error: error) { Task { await load() } }
                        .frame(maxWidth: .infinity, minHeight: 320)
                } else {
                    ProgressView().controlSize(.large)
                        .frame(maxWidth: .infinity, minHeight: 320)
                }
            }
            .padding(.horizontal)
            .padding(.bottom, Metrics.sectionSpacing)
        }
        .refreshable { await load() }
        .task { await load() }
    }

    private var isDetailed: Bool { density == "detailed" }

    // MARK: - Contrôles

    private func controls(_ hosts: [Host]) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 10) {
                Picker("Densité", selection: $density) {
                    Text("Compact").tag("compact")
                    Text("Détaillé").tag("detailed")
                }
                .pickerStyle(.segmented)
                .frame(maxWidth: 210)
                Spacer(minLength: 0)
                ConnectionIndicator()
            }

            HStack(spacing: 6) {
                Text("\(Format.plural(onlineCount(hosts), "machine")) en ligne")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                if !selectedTags.isEmpty {
                    Button("Toutes") { selectedTags = [] }
                        .font(.caption.weight(.medium))
                        .buttonStyle(.plain)
                        .foregroundStyle(.tint)
                }
                Spacer(minLength: 0)
            }

            if !tagCounts(hosts).isEmpty {
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 8) {
                        ForEach(tagCounts(hosts), id: \.tag) { entry in
                            FilterChip(title: "\(entry.tag) \(entry.count)",
                                       isOn: selectedTags.contains(entry.tag)) {
                                toggle(entry.tag)
                            }
                        }
                    }
                    .padding(.vertical, 2)
                }
                .scrollClipDisabled()
            }
        }
    }

    private func onlineCount(_ hosts: [Host]) -> Int {
        hosts.filter { status(of: $0) == .online }.count
    }

    private func tagCounts(_ hosts: [Host]) -> [(tag: String, count: Int)] {
        var counts: [String: Int] = [:]
        for host in hosts {
            for tag in host.tags { counts[tag, default: 0] += 1 }
        }
        return counts
            .map { (tag: $0.key, count: $0.value) }
            .sorted { $0.count != $1.count ? $0.count > $1.count : $0.tag < $1.tag }
    }

    private func toggle(_ tag: String) {
        if selectedTags.contains(tag) {
            selectedTags.remove(tag)
        } else {
            selectedTags.insert(tag)
        }
    }

    private func filtered(_ hosts: [Host]) -> [Host] {
        guard !selectedTags.isEmpty else { return hosts }
        return hosts.filter { host in
            !selectedTags.isDisjoint(with: Set(host.tags))
        }
    }

    /// L'état du flux prime sur celui de la liste : une machine qui tombe
    /// pendant qu'on regarde l'écran doit s'éteindre tout de suite.
    private func status(of host: Host) -> HostStatus {
        live.statuses[host.id] ?? host.status
    }

    // MARK: - Carte d'une machine

    private func hostCard(_ host: Host) -> some View {
        let sample = live.sample(for: host.id)
        let hostStatus = status(of: host)
        let offline = hostStatus == .offline
        let cpu = sample.double("cpu.usage") ?? host.cpuUsage
        let ram = sample.double("mem.percent") ?? host.memoryPercent
        let temperature = sample.double("temp.cpu") ?? sample.double("temp.max")

        return VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 8) {
                Circle()
                    .fill(hostStatus.color)
                    .frame(width: 8, height: 8)
                Text(host.name)
                    .font(.subheadline.weight(.semibold))
                    .lineLimit(1)
                TagChip(text: host.kind.label, symbol: host.kind.symbol)
                Spacer(minLength: 4)
                if let temperature {
                    Text(Format.temperature(temperature))
                        .font(.caption.monospacedDigit())
                        .foregroundStyle(Palette.severity(temperature, warn: 70, critical: 85))
                }
            }

            if offline {
                Text("Hôte injoignable")
                    .font(.footnote)
                    .foregroundStyle(Palette.danger)
                    .frame(maxWidth: .infinity, alignment: .center)
                    .padding(.vertical, 10)
            } else {
                MetricBar(title: "CPU", value: cpu, detail: Format.percent(cpu, digits: 0))
                MetricBar(title: "RAM", value: ram, detail: Format.percent(ram, digits: 0))

                if isDetailed {
                    LazyVGrid(columns: [GridItem(.flexible(), spacing: 10),
                                        GridItem(.flexible(), spacing: 10)], spacing: 8) {
                        ForEach(WallMetric.all) { spec in
                            WallSpark(hostID: host.id, spec: spec, height: 56, showsLabel: true)
                        }
                    }
                } else if let spec = WallMetric.all.first {
                    WallSpark(hostID: host.id, spec: spec, height: 46, showsLabel: false)
                }
            }
        }
        .padding(Metrics.cardPadding)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(.background.secondary, in: RoundedRectangle(cornerRadius: Metrics.cardRadius))
        .opacity(offline ? 0.6 : 1)
    }

    // MARK: - Chargement

    private func load() async {
        guard let client = session.client else { return }
        state.begin()
        do {
            state = .loaded(try await client.get("/hosts"))
            refreshError = nil
        } catch let error as APIError {
            if error.kind == .unauthorized { session.handleUnauthorized() }
            if !error.isCancellation {
                if state.value != nil {
                    refreshError = error
                } else {
                    state = .failed(error)
                }
            }
        } catch {
            if state.value != nil {
                refreshError = APIError.transport(error)
            } else {
                state = .failed(APIError.transport(error))
            }
        }
    }
}

// MARK: - Métriques du mur

/// Les quatre métriques tracées sur chaque carte — les mêmes que la console
/// web (`WALL_METRICS`).
enum WallMetric: String, CaseIterable, Identifiable, Hashable, Sendable {
    case cpu = "cpu.usage"
    case memory = "mem.percent"
    case network = "net.rx"
    case disk = "disk.read"

    var id: String { rawValue }
    var metric: String { rawValue }

    /// Les quatre, dans l'ordre d'affichage du mode détaillé.
    static var all: [WallMetric] { allCases }

    var label: String {
        switch self {
        case .cpu: "Processeur"
        case .memory: "Mémoire"
        case .network: "Réseau ↓"
        case .disk: "Disque ↓"
        }
    }

    var unit: String {
        switch self {
        case .cpu, .memory: "%"
        case .network, .disk: "B/s"
        }
    }

    var color: Color {
        switch self {
        case .cpu: .accentColor
        case .memory: .purple
        case .network: .blue
        case .disk: .teal
        }
    }

    func format(_ value: Double?) -> String {
        switch unit {
        case "%": Format.percent(value, digits: 0)
        case "B/s": Format.bitrate(value)
        default: Format.number(value, digits: 1)
        }
    }
}

/// Sparkline d'une métrique d'une machine, lue dans l'historique du flux.
private struct WallSpark: View {
    let hostID: Int
    let spec: WallMetric
    let height: CGFloat
    let showsLabel: Bool

    @Environment(LiveStore.self) private var live

    private var points: [MetricPoint] {
        live.series(spec.metric, for: hostID)?.points ?? []
    }

    private var value: Double? {
        live.metric(spec.metric, for: hostID)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 2) {
            if showsLabel {
                HStack(spacing: 4) {
                    Text(spec.label)
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                    Spacer(minLength: 2)
                    Text(spec.format(value))
                        .font(.caption2.monospacedDigit())
                        .foregroundStyle(.secondary)
                }
            }
            if points.count > 1 {
                Sparkline(points: points, tint: spec.color)
                    .frame(height: height)
            } else {
                RoundedRectangle(cornerRadius: 6)
                    .fill(.quaternary.opacity(0.35))
                    .frame(height: height)
                    .overlay {
                        Text("en attente du flux")
                            .font(.caption2)
                            .foregroundStyle(.tertiary)
                    }
            }
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(spec.label)
        .accessibilityValue(spec.format(value))
    }
}
