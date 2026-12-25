import SwiftUI

/// Onduleurs (NUT) : la vue de synthèse de `GET /ups/overview`.
///
/// Une SectionBox par serveur NUT (avec le badge de fraîcheur de sa collecte
/// et son erreur éventuelle), une carte par onduleur : état, jauges
/// charge/autonomie/utilisation, mesures électriques et historique.
///
/// L'écran est strictement lecture seule — l'API `/ups/overview` ne mutte
/// rien et aucun bouton d'action n'existe ici — et se rafraîchit par
/// `.task` / `.refreshable`, sans minuteur de polling.
///
/// Ordre de priorité des valeurs, comme `pickValues()` de la console web : les
/// clefs plates temps réel `ups.<device>.<champ>` du flux (LiveStore), puis
/// celles de l'overview, puis les champs détaillés du device.
struct UPSView: View {
    @Environment(SessionStore.self) private var session

    @State private var state: Loadable<UPSOverview> = .idle
    @State private var refreshError: APIError?

    var body: some View {
        ScrollView {
            LazyVStack(alignment: .leading, spacing: Metrics.sectionSpacing) {
                if let overview = state.value {
                    if let refreshError {
                        InlineErrorBanner(error: refreshError) { Task { await load() } }
                    }
                    summaryBand(overview.summary)
                    if overview.ups.isEmpty {
                        EmptyState(
                            title: "Aucun serveur NUT",
                            message: "Un serveur NUT (upsd, port 3493) expose l'état des onduleurs en lecture seule. Ajoute un hôte de type « onduleur » depuis la console web pour le suivre ici.",
                            symbol: "bolt")
                        .frame(maxWidth: .infinity, minHeight: 240)
                    } else {
                        ForEach(overview.ups) { entry in
                            hostSection(entry)
                        }
                    }
                } else if state.isFailed, let error = state.error {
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
        .navigationTitle("Onduleurs")
        .refreshable { await load() }
        .task { await load() }
    }

    // MARK: - Synthèse

    private func summaryBand(_ summary: UPSSummary) -> some View {
        SectionBox("Synthèse", symbol: "bolt.fill") {
            LazyVGrid(columns: [GridItem(.flexible(), spacing: 10),
                                GridItem(.flexible(), spacing: 10)], spacing: 10) {
                StatTile(value: Format.integer(summary.devices), label: "Onduleurs",
                         symbol: "bolt.fill",
                         tint: summary.devices > 0 ? Palette.ok : Palette.idle)
                StatTile(value: Format.integer(summary.hostsOnline), label: "Serveurs en ligne",
                         symbol: "server.rack",
                         tint: summary.hostsOnline > 0 ? Palette.ok : Palette.danger,
                         trailing: "/ \(summary.hostsTotal)")
                StatTile(value: summary.worstState.displayState, label: "Pire état",
                         symbol: "exclamationmark.triangle",
                         tint: summary.worstState.color)
                    .gridCellColumns(2)
                StatTile(value: Format.percent(summary.chargeAvg, digits: 0),
                         label: "Charge moyenne", symbol: "battery.75",
                         tint: batteryTint(summary.chargeAvg))
                StatTile(value: Format.percent(summary.loadAvg, digits: 0),
                         label: "Utilisation moyenne", symbol: "speedometer",
                         tint: Palette.severity(summary.loadAvg))
            }

            // Sous-compteur des serveurs NUT muets : une synthèse qui n'affiche
            // que les machines en ligne laisse croire que le parc est complet.
            HStack(spacing: 6) {
                StatusBadge(text: "\(Format.integer(summary.hostsOffline)) hors ligne",
                            color: summary.hostsOffline > 0 ? Palette.danger : Palette.idle,
                            symbol: summary.hostsOffline > 0 ? "wifi.slash" : "checkmark.circle")
                if summary.hostsTotal > 0 {
                    TagChip(text: Format.plural(summary.hostsTotal, "serveur NUT"))
                }
                Spacer(minLength: 0)
            }
        }
    }

    /// Charge de la batterie : la sévérité est inversée par rapport aux
    /// jauges d'occupation — même règle que `UPSDevice.chargeColor`
    /// (≤ 20 % danger, ≤ 50 % warn, sinon ok).
    private func batteryTint(_ value: Double?) -> Color {
        guard let value, value.isFinite else { return Palette.idle }
        if value <= 20 { return Palette.danger }
        if value <= 50 { return Palette.warn }
        return Palette.ok
    }

    // MARK: - Serveurs NUT

    private func hostSection(_ entry: UPSHost) -> some View {
        let collect = entry.collect
        let info = entry.info
        return SectionBox(entry.name, symbol: "server.rack",
                          accessory: AnyView(freshnessBadge(collect))) {
            VStack(alignment: .leading, spacing: Metrics.spacing) {
                HStack(spacing: 8) {
                    StatusBadge(text: collect.status.label, color: collect.status.color)
                    StatusBadge(text: info.status.displayState, color: info.status.color)
                    if info.deviceCount > 0 {
                        TagChip(text: Format.plural(info.deviceCount, "onduleur"), symbol: "bolt")
                    }
                    Spacer(minLength: 0)
                }

                VStack(alignment: .leading, spacing: 3) {
                    Text(entry.host.displayAddress)
                        .font(.caption.monospaced())
                        .foregroundStyle(.secondary)
                        .textSelection(.enabled)
                    if let server = info.server, !server.isEmpty {
                        Text("Serveur NUT \(server)")
                            .font(.caption2)
                            .foregroundStyle(.tertiary)
                    }
                    Text("Dernière mesure \(Format.ago(collect.lastSeen))")
                        .font(.caption2)
                        .foregroundStyle(.tertiary)
                }

                if let error = collect.lastError ?? entry.host.lastError, !error.isEmpty {
                    Label(error, systemImage: "exclamationmark.triangle.fill")
                        .font(.caption)
                        .foregroundStyle(Palette.danger)
                        .fixedSize(horizontal: false, vertical: true)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }

                if entry.devices.isEmpty {
                    Text("Aucun onduleur lu sur ce serveur NUT.")
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                        .frame(maxWidth: .infinity, alignment: .leading)
                } else {
                    ForEach(entry.devices) { device in
                        UPSDeviceCard(hostID: entry.id, device: device, overviewLive: entry.live)
                    }
                }
            }
        }
    }

    /// Badge de fraîcheur des mesures : `collect.fresh`, l'âge de la dernière
    /// mesure (`sample_age_s`) et le cycle de collecte (`poll_interval`) — un
    /// relevé de 40 s est frais si le cycle est de 60 s, et en retard s'il est
    /// de 15 s.
    private func freshnessBadge(_ collect: UPSCollectState) -> StatusBadge {
        let interval = "\(Format.number(collect.pollInterval, digits: 0)) s"
        guard let age = collect.sampleAgeS else {
            return StatusBadge(text: "Mesure inconnue · cycle \(interval)",
                               color: Palette.idle, symbol: "questionmark.circle")
        }
        // Âge du dernier échantillon rapporté au cycle de collecte : c'est le
        // seul moyen de dire si « 40 s » est normal ou en retard.
        let text = "il y a \(Format.number(age, digits: 0)) s / cycle \(interval)"
        return collect.fresh
            ? StatusBadge(text: text, color: Palette.ok, symbol: "checkmark.circle")
            : StatusBadge(text: text, color: Palette.warn,
                          symbol: "clock.badge.exclamationmark")
    }

    // MARK: - Chargement

    private func load() async {
        guard let client = session.client else { return }
        state.begin()
        do {
            state = .loaded(try await client.get("/ups/overview"))
            refreshError = nil
        } catch let error as APIError {
            if error.kind == .unauthorized { session.handleUnauthorized() }
            if !error.isCancellation {
                // Un rafraîchissement qui échoue ne doit pas vider l'écran :
                // la donnée précédente reste affichable, on signale juste
                // l'échec en tête de liste.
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

// MARK: - Carte onduleur

/// Une carte par onduleur : état, jauges charge/autonomie/utilisation,
/// mesures électriques et historique. Lecture seule.
struct UPSDeviceCard: View {
    let hostID: Int
    let device: UPSDevice
    let overviewLive: [String: Double]

    @Environment(LiveStore.self) private var live

    /// Ordre de priorité : flux temps réel, puis l'overview, puis les champs
    /// détaillés du device — les clefs sont toujours `ups.<device>.<champ>`.
    private func reading(_ champ: String, fallback: Double?) -> Double? {
        let key = UPSDevice.liveKey(champ, device: device.name)
        return device.live(champ, in: live.sample(for: hostID)) ?? overviewLive[key] ?? fallback
    }

    private var charge: Double? { reading("charge", fallback: device.charge) }
    private var load: Double? { reading("load", fallback: device.load) }
    private var runtime: Double? { reading("runtime", fallback: device.runtime) }
    private var inputVoltage: Double? { reading("input_voltage", fallback: device.inputVoltage) }
    private var outputVoltage: Double? { reading("output_voltage", fallback: device.outputVoltage) }
    private var power: Double? { reading("power", fallback: device.power) }
    private var temperature: Double? { reading("temperature", fallback: device.temperature) }

    private var identity: String {
        [device.mfr, device.model, device.serial.map { "n° \($0)" }]
            .compactMap { $0 }
            .joined(separator: " · ")
    }

    var body: some View {
        HStack(alignment: .top, spacing: 10) {
            LeadingAccent(color: device.stateColor)
                .frame(width: 3, height: 34)
            VStack(alignment: .leading, spacing: Metrics.spacing) {
                header
                gauges
                Divider()
                measurements
                Divider()
                UPSHistoryBlock(hostID: hostID, deviceName: device.name)
            }
        }
        .padding(12)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(.quaternary.opacity(0.35), in: RoundedRectangle(cornerRadius: 12))
    }

    // MARK: En-tête

    private var header: some View {
        HStack(alignment: .top, spacing: 8) {
            VStack(alignment: .leading, spacing: 3) {
                Text(device.name)
                    .font(.subheadline.weight(.semibold))
                    .lineLimit(1)
                    .truncationMode(.middle)
                if !identity.isEmpty {
                    Text(identity)
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .truncationMode(.middle)
                }
                if let status = device.status, !status.isEmpty {
                    // La chaîne brute de NUT (« OL CHRG », « OB LB »…) reste
                    // lisible sous le libellé résolu.
                    Text(status)
                        .font(.caption2.monospaced())
                        .foregroundStyle(.tertiary)
                }
            }
            Spacer(minLength: 6)
            StatusBadge(text: device.displayState, color: device.stateColor)
        }
    }

    // MARK: Jauges

    /// Charge de la batterie, autonomie restante, charge électrique
    /// (« Utilisation »).
    ///
    /// `MetricRing` colorie via `Palette.severity`, qui raisonne « haut =
    /// mauvais » : la charge d'une batterie est l'inverse
    /// (`UPSDevice.chargeColor`), tout comme l'autonomie — ces deux anneaux
    /// restent neutres (seuils hors échelle), la sévérité étant portée par le
    /// badge d'état. L'anneau d'utilisation reprend les seuils de
    /// `UPSDevice.loadColor` (75 / 90).
    private var gauges: some View {
        HStack(alignment: .top, spacing: 14) {
            MetricRing(value: charge, label: "Charge",
                       caption: device.chargeLow.map { "seuil \(Format.number($0, digits: 0)) %" },
                       warnAt: 101, criticalAt: 102)
            // L'arc de l'autonomie est plein à 100 min ; le chiffre est donc en
            // minutes, la durée lisible reste formatée en dessous.
            MetricRing(value: runtime.map { $0 / 60 }, label: "Autonomie",
                       caption: runtime.map { Format.duration($0) },
                       warnAt: 101, criticalAt: 102)
            MetricRing(value: load, label: "Utilisation",
                       warnAt: 75, criticalAt: 90)
            Spacer(minLength: 0)
        }
    }

    // MARK: Mesures

    private var measurements: some View {
        VStack(spacing: 8) {
            LabeledValue(label: "Tension entrée", value: volts(inputVoltage), symbol: "bolt")
            LabeledValue(label: "Tension sortie", value: volts(outputVoltage), symbol: "bolt")
            LabeledValue(label: "Puissance", value: Format.watts(power), symbol: "bolt.fill")
            LabeledValue(label: "Température", value: Format.temperature(temperature),
                         symbol: "thermometer.medium")
            // Les deux seuils que NUT publie avec l'appareil : à partir de quel
            // niveau de charge la batterie est dite basse, et quelle autonomie
            // reste considérée comme minimale (`battery.charge.low`,
            // `battery.runtime.low`).
            LabeledValue(label: "Seuil batterie basse", value: threshold, symbol: "battery.25")
            LabeledValue(label: "Autonomie minimale", value: minimumRuntime, symbol: "timer")
        }
    }

    /// `battery.charge.low`, en pourcentage.
    private var threshold: String? {
        guard let chargeLow = device.chargeLow, chargeLow.isFinite else { return nil }
        return "\(Format.number(chargeLow, digits: 0)) %"
    }

    /// `battery.runtime.low`, en durée lisible.
    private var minimumRuntime: String? {
        guard let runtimeLow = device.runtimeLow, runtimeLow.isFinite, runtimeLow > 0
        else { return nil }
        return Format.duration(runtimeLow)
    }

    private func volts(_ value: Double?) -> String? {
        guard let value, value.isFinite else { return nil }
        return "\(Format.number(value, digits: 1)) V"
    }
}

// MARK: - Historique

/// Historique par onduleur : fenêtre 1 h / 6 h / 24 h / 7 j (défaut 6 h) et
/// deux séries — utilisation (charge électrique) et batterie — lues via
/// `MetricHistory` sur `GET /hosts/{id}/metrics`.
private struct UPSHistoryBlock: View {
    let hostID: Int
    let deviceName: String

    @Environment(SessionStore.self) private var session

    @State private var range: MetricRange = .sixHours
    @State private var history: MetricHistory?
    @State private var isLoadingHistory = false

    private let ranges: [MetricRange] = [.oneHour, .sixHours, .day, .week]

    private var loadMetric: String { UPSDevice.liveKey("load", device: deviceName) }
    private var chargeMetric: String { UPSDevice.liveKey("charge", device: deviceName) }

    private var loadPoints: [MetricPoint] { history?.points(loadMetric) ?? [] }
    private var chargePoints: [MetricPoint] { history?.points(chargeMetric) ?? [] }
    private var hasData: Bool { loadPoints.count > 1 || chargePoints.count > 1 }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("Historique")
                .font(.caption.weight(.semibold))
                .foregroundStyle(.secondary)

            Picker("Fenêtre", selection: $range) {
                ForEach(ranges) { Text($0.label).tag($0) }
            }
            .pickerStyle(.segmented)

            if isLoadingHistory && history == nil {
                ProgressView()
                    .frame(maxWidth: .infinity, minHeight: 120)
            } else if hasData {
                MetricChart(title: "Utilisation & batterie", unit: "%",
                            series: [("Utilisation", loadPoints, Color.accentColor),
                                     ("Batterie", chargePoints, Color.green)])
            } else {
                Text("Aucun point sur cette période.")
                    .font(.footnote)
                    .foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, minHeight: 60)
            }
        }
        .task(id: range) { await loadHistory() }
    }

    private func loadHistory() async {
        guard let client = session.client else { return }
        isLoadingHistory = true
        defer { isLoadingHistory = false }
        do {
            history = try await client.get(
                "/hosts/\(hostID)/metrics",
                query: ["metrics": "\(loadMetric),\(chargeMetric)",
                        "range": range.rawValue,
                        "points": "300"])
        } catch {
            // L'historique est un complément : son absence ne doit pas masquer
            // les valeurs temps réel déjà affichées.
            history = nil
        }
    }
}
