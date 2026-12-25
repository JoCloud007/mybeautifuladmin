import Charts
import SwiftUI

/// Mur de capteurs du parc : températures, ventilateurs, puissances.
struct SensorsView: View {
    @Environment(SessionStore.self) private var session
    @Environment(LiveStore.self) private var live

    @State private var state: Loadable<SensorsResponse> = .idle
    @State private var kindFilter: SensorReading.Kind?
    @State private var selected: SensorProbe?

    var body: some View {
        List {
            if let response = state.value {
                summarySection(response.summary)

                let readings = filtered(response.readings)
                if readings.isEmpty {
                    Section {
                        EmptyState(title: "Aucun capteur",
                                   message: "Aucune machine ne remonte de capteur pour ce filtre.",
                                   symbol: "thermometer.medium.slash")
                            .listRowBackground(Color.clear)
                    }
                } else {
                    ForEach(grouped(readings), id: \.key) { group in
                        Section(group.key) {
                            ForEach(group.readings) { reading in
                                Button {
                                    selected = SensorProbe(reading: reading)
                                } label: {
                                    SensorRow(reading: reading,
                                              liveValue: liveValue(for: reading))
                                }
                                .buttonStyle(.plain)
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
        .navigationTitle("Capteurs")
        .navigationBarTitleDisplayMode(.inline)
        .refreshable { await load() }
        .task { await load() }
        .sheet(item: $selected) { probe in
            SensorEvolutionSheet(probe: probe)
        }
        .toolbar {
            ToolbarItem(placement: .topBarTrailing) {
                Picker("Type", selection: $kindFilter) {
                    Text("Tous").tag(SensorReading.Kind?.none)
                    Text("Températures").tag(SensorReading.Kind?.some(.temperature))
                    Text("Ventilateurs").tag(SensorReading.Kind?.some(.fan))
                    Text("Puissances").tag(SensorReading.Kind?.some(.power))
                }
                .pickerStyle(.menu)
            }
        }
    }

    /// Le relevé REST est un instantané ; le flux, lui, continue d'arriver.
    private func liveValue(for reading: SensorReading) -> Double? {
        live.metric(reading.metric, for: reading.hostID)
    }

    private func summarySection(_ summary: SensorsResponse.Summary) -> some View {
        Section {
            HStack(spacing: 10) {
                if let hottest = summary.hottest {
                    StatTile(value: Format.temperature(hottest.value),
                             label: hottest.hostName ?? "Plus chaud",
                             symbol: "thermometer.high",
                             tint: Palette.severity(hottest.value, warn: 70, critical: 85))
                }
                if summary.powerTotal > 0 {
                    StatTile(value: Format.watts(summary.powerTotal),
                             label: "Consommation", symbol: "bolt.fill", tint: .accentColor)
                }
            }
            .listRowInsets(EdgeInsets(top: 4, leading: 16, bottom: 4, trailing: 16))

            if summary.critical > 0 || summary.warning > 0 {
                HStack(spacing: 10) {
                    if summary.critical > 0 {
                        StatTile(value: "\(summary.critical)", label: "Critiques",
                                 symbol: "exclamationmark.octagon", tint: Palette.danger)
                    }
                    if summary.warning > 0 {
                        StatTile(value: "\(summary.warning)", label: "À surveiller",
                                 symbol: "exclamationmark.triangle", tint: Palette.warn)
                    }
                }
                .listRowInsets(EdgeInsets(top: 0, leading: 16, bottom: 8, trailing: 16))
            }
        }
        .listRowBackground(Color.clear)
    }

    private func filtered(_ readings: [SensorReading]) -> [SensorReading] {
        guard let kindFilter else { return readings }
        return readings.filter { $0.sensorKind == kindFilter }
    }

    private func grouped(_ readings: [SensorReading]) -> [(key: String, readings: [SensorReading])] {
        Dictionary(grouping: readings, by: { $0.hostName ?? "Machine \($0.hostID)" })
            .map { (key: $0.key, readings: $0.value) }
            .sorted { $0.key.localizedStandardCompare($1.key) == .orderedAscending }
    }

    private func load() async {
        guard let client = session.client else { return }
        state.begin()
        do {
            let response: SensorsResponse = try await client.get("/monitoring/sensors")
            state = .loaded(response)
        } catch let error as APIError {
            if error.kind == .unauthorized { session.handleUnauthorized() }
            if !error.isCancellation { state = .failed(error) }
        } catch {
            state = .failed(APIError.transport(error))
        }
    }
}

private struct SensorRow: View {
    let reading: SensorReading
    let liveValue: Double?

    private var value: Double { liveValue ?? reading.value }

    private var tint: Color {
        switch reading.sensorKind {
        case .temperature: Palette.severity(value, warn: 70, critical: 85)
        case .fan: value == 0 ? .secondary : .primary
        case .power: .accentColor
        }
    }

    var body: some View {
        HStack(spacing: 10) {
            Image(systemName: reading.symbol)
                .foregroundStyle(reading.sensorKind == .temperature ? tint : .secondary)
                .frame(width: 20)
            Text(reading.label)
                .lineLimit(1)
                .truncationMode(.middle)
            Spacer(minLength: 8)
            Text(formatted)
                .font(.callout.monospacedDigit())
                .foregroundStyle(tint)
                .contentTransition(.numericText())
        }
        .accessibilityElement(children: .combine)
        .accessibilityLabel(reading.label)
        .accessibilityValue(formatted)
    }

    private var formatted: String {
        switch reading.sensorKind {
        case .temperature: Format.temperature(value)
        case .fan: Format.rpm(value)
        case .power: Format.watts(value)
        }
    }
}

// MARK: - Sonde sélectionnée

/// La sonde dont on regarde l'évolution : identifiant d'hôte + nom de métrique.
struct SensorProbe: Identifiable, Hashable, Sendable {
    let hostID: Int
    let hostName: String?
    let metric: String
    let label: String
    let kind: SensorReading.Kind

    var id: String { "\(hostID):\(metric)" }

    init(reading: SensorReading) {
        hostID = reading.hostID
        hostName = reading.hostName
        metric = reading.metric
        label = reading.label
        kind = reading.sensorKind
    }

    func format(_ value: Double?) -> String {
        switch kind {
        case .temperature: Format.temperature(value)
        case .fan: Format.rpm(value)
        case .power: Format.watts(value)
        }
    }
}

/// Évolution d'une sonde sur les dix dernières minutes.
///
/// L'historique vient de `GET /hosts/{id}/metrics` : le serveur ne propose pas
/// de plage de 10 minutes (5 min est plus court, 15 min sert de marge), on
/// demande donc 15 min et on garde les dix dernières minutes à l'affichage.
struct SensorEvolutionSheet: View {
    let probe: SensorProbe

    @Environment(SessionStore.self) private var session
    @Environment(LiveStore.self) private var live
    @Environment(\.dismiss) private var dismiss

    @State private var history: MetricHistory?
    @State private var isLoading = false
    @State private var error: APIError?

    /// Fenêtre affichée, en secondes.
    private static let window: Double = 600

    private var points: [MetricPoint] {
        let cutoff = Date.now.addingTimeInterval(-Self.window)
        return (history?.points(probe.metric) ?? []).filter { $0.date >= cutoff }
    }

    private var liveValue: Double? { live.metric(probe.metric, for: probe.hostID) }

    private var currentValue: Double? { liveValue ?? points.last?.value }

    private var values: [Double] { points.map(\.value) }

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: Metrics.sectionSpacing) {
                    currentBox
                    chartBox
                    if points.count > 1 { statsBox }
                }
                .padding(.horizontal)
                .padding(.bottom, Metrics.sectionSpacing)
            }
            .background(Color(.systemGroupedBackground))
            .navigationTitle(probe.label)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("Fermer") { dismiss() }
                }
            }
            .refreshable { await load() }
            .task(id: probe.metric) { await load() }
        }
    }

    // MARK: - Valeur courante

    private var currentBox: some View {
        SectionBox("Maintenant", symbol: probe.kind == .temperature
                   ? "thermometer.medium" : (probe.kind == .fan ? "fan" : "bolt")) {
            VStack(alignment: .leading, spacing: 6) {
                Text(probe.format(currentValue))
                    .font(.system(.largeTitle, design: .rounded, weight: .semibold))
                    .monospacedDigit()
                    .contentTransition(.numericText())
                    .foregroundStyle(probe.kind == .temperature
                                     ? Palette.severity(currentValue, warn: 70, critical: 85)
                                     : .primary)
                Text([probe.hostName ?? "Machine \(probe.hostID)", probe.metric]
                    .joined(separator: " · "))
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .truncationMode(.middle)
            }
        }
    }

    // MARK: - Courbe

    private var chartBox: some View {
        SectionBox("Évolution — 10 dernières minutes", symbol: "waveform.path.ecg") {
            if isLoading, history == nil {
                ProgressView().frame(maxWidth: .infinity, minHeight: 160)
            } else if let error {
                InlineErrorBanner(error: error) { Task { await load() } }
            } else if points.count > 1 {
                Chart(points) { point in
                    AreaMark(x: .value("Instant", point.date),
                             y: .value(probe.label, point.value))
                        .foregroundStyle(.linearGradient(
                            colors: [tint.opacity(0.3), tint.opacity(0.02)],
                            startPoint: .top, endPoint: .bottom))
                        .interpolationMethod(.monotone)
                    LineMark(x: .value("Instant", point.date),
                             y: .value(probe.label, point.value))
                        .foregroundStyle(tint)
                        .interpolationMethod(.monotone)
                }
                .chartYAxis {
                    AxisMarks(position: .leading) { value in
                        AxisGridLine()
                        AxisValueLabel {
                            if let number = value.as(Double.self) {
                                Text(probe.format(number)).font(.caption2)
                            }
                        }
                    }
                }
                .chartXAxis {
                    AxisMarks(preset: .aligned) { _ in
                        AxisGridLine()
                        AxisValueLabel(format: .dateTime.minute().second())
                    }
                }
                .frame(height: 190)
            } else {
                Text("Pas encore assez de points sur les dix dernières minutes : la sonde de l'hôte remonte ce capteur à chaque passage.")
                    .font(.footnote)
                    .foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, minHeight: 140)
                    .multilineTextAlignment(.center)
            }
        }
    }

    private var tint: Color {
        switch probe.kind {
        case .temperature: Palette.severity(currentValue, warn: 70, critical: 85)
        case .fan: .accentColor
        case .power: .accentColor
        }
    }

    // MARK: - Statistiques de la fenêtre

    private var statsBox: some View {
        let sorted = values.sorted()
        return SectionBox("Sur la fenêtre", symbol: "chart.bar.xaxis") {
            LazyVGrid(columns: [GridItem(.flexible(), spacing: 10),
                                GridItem(.flexible(), spacing: 10)], spacing: 10) {
                StatTile(value: probe.format(sorted.first), label: "Minimum",
                         symbol: "arrow.down.to.line", tint: Palette.ok)
                StatTile(value: probe.format(sorted.last), label: "Maximum",
                         symbol: "arrow.up.to.line",
                         tint: probe.kind == .temperature
                            ? Palette.severity(sorted.last, warn: 70, critical: 85) : Palette.warn)
                StatTile(value: probe.format(average), label: "Moyenne",
                         symbol: "equal.circle", tint: .primary)
                StatTile(value: Format.integer(points.count), label: "Points",
                         symbol: "chart.dots.scatter", tint: .secondary)
            }
        }
    }

    private var average: Double? {
        let numbers = values
        guard !numbers.isEmpty else { return nil }
        return numbers.reduce(0, +) / Double(numbers.count)
    }

    // MARK: - Chargement

    private func load() async {
        guard let client = session.client else { return }
        isLoading = true
        defer { isLoading = false }
        do {
            history = try await client.get(
                "/hosts/\(probe.hostID)/metrics",
                query: ["metrics": probe.metric, "range": "15m", "points": "150"])
            error = nil
        } catch let apiError as APIError {
            if apiError.kind == .unauthorized { session.handleUnauthorized() }
            if !apiError.isCancellation { error = apiError }
        } catch {
            self.error = APIError.transport(error)
        }
    }
}
