import Charts
import SwiftUI

/// Monitoring : le mur temps réel, la comparaison entre machines, les
/// capteurs et la santé du parc (journal, montages, sauvegardes, processus).
///
/// Un seul écran, six onglets — comme la console web — et deux entrées vers
/// les écrans voisins qui gardent leur place : « Contrôles » et « Alertes ».
struct MonitoringView: View {
    @State private var tab: MonitoringTab = .live

    var body: some View {
        VStack(spacing: 0) {
            tabStrip
            switch tab {
            case .live: LiveWallView()
            case .compare: MonitoringCompareView()
            case .sensors: SensorsView()
            case .logs: HealthLogsView()
            case .mounts: HealthMountsView()
            case .processes: HealthProcessesView()
            }
        }
        .background(Color(.systemGroupedBackground))
        .navigationTitle("Monitoring")
        .navigationBarTitleDisplayMode(.inline)
    }

    // MARK: - Onglets

    /// Les onglets défilent horizontalement : à sept entrées, un sélecteur
    /// segmenté tronquerait les libellés sur iPhone.
    private var tabStrip: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 8) {
                ForEach(MonitoringTab.allCases) { entry in
                    FilterChip(title: entry.title, symbol: entry.symbol, isOn: tab == entry) {
                        tab = entry
                    }
                }
                Divider()
                    .frame(height: 22)
                    .padding(.horizontal, 2)
                NavigationLink {
                    ChecksView()
                } label: {
                    linkChip("Contrôles", symbol: "checklist")
                }
                .buttonStyle(.plain)
                NavigationLink {
                    AlertsView()
                } label: {
                    linkChip("Alertes", symbol: "bell")
                }
                .buttonStyle(.plain)
            }
            .padding(.horizontal)
            .padding(.vertical, 8)
        }
        .scrollClipDisabled()
        .background(.bar)
    }

    private func linkChip(_ title: String, symbol: String) -> some View {
        HStack(spacing: 5) {
            Image(systemName: symbol).imageScale(.small)
            Text(title)
            Image(systemName: "chevron.right").font(.caption2.weight(.semibold))
        }
        .font(.subheadline)
        .padding(.horizontal, 12)
        .padding(.vertical, 7)
        .background(.background.secondary, in: Capsule())
        .foregroundStyle(.primary)
    }
}

/// Les six onglets de l'écran Monitoring, dans l'ordre de la console web.
enum MonitoringTab: String, CaseIterable, Identifiable, Sendable {
    case live, compare, sensors, logs, mounts, processes

    var id: String { rawValue }

    var title: String {
        switch self {
        case .live: "Temps réel"
        case .compare: "Comparer"
        case .sensors: "Capteurs"
        case .logs: "Logs & anomalies"
        case .mounts: "Montages & backups"
        case .processes: "Processus"
        }
    }

    var symbol: String {
        switch self {
        case .live: "dot.radiowaves.left.and.right"
        case .compare: "chart.xyaxis.line"
        case .sensors: "thermometer.medium"
        case .logs: "text.alignleft"
        case .mounts: "externaldrive"
        case .processes: "cpu"
        }
    }
}

// MARK: - Comparer

/// Comparaison de métriques entre machines.
///
/// C'est l'écran qui répond à « lequel de mes serveurs sature ? » : une métrique,
/// plusieurs hôtes superposés sur la même échelle. Sans sélection explicite,
/// toutes les machines du catalogue sont comparées ; les étiquettes permettent
/// de comparer « toute la prod » d'un seul geste.
struct MonitoringCompareView: View {
    @Environment(SessionStore.self) private var session
    @Environment(LiveStore.self) private var live

    @State private var catalog: Loadable<MonitoringCatalog> = .idle
    @State private var series: MultiSeries?
    @State private var isLoadingSeries = false
    @State private var seriesError: APIError?

    /// Vide = toutes les machines (comme la console web).
    @State private var selectedHosts: Set<Int> = []
    @State private var selectedMetrics: [String] = ["cpu.usage"]
    @State private var range: MetricRange = .oneHour
    @State private var showsPicker = false

    var body: some View {
        ScrollView {
            LazyVStack(alignment: .leading, spacing: Metrics.sectionSpacing) {
                if let catalog = catalog.value {
                    controls(catalog)
                    if activeHosts(catalog).isEmpty {
                        EmptyState(title: "Aucune machine supervisée",
                                   message: "Ajoute une machine et laisse passer une sonde pour voir ses métriques ici.",
                                   symbol: "chart.xyaxis.line")
                            .frame(minHeight: 240)
                    } else {
                        liveRow(catalog)
                        chartsSection(catalog)
                    }
                } else if catalog.isFailed, let error = catalog.error {
                    ErrorState(error: error) { Task { await loadCatalog() } }
                        .frame(maxWidth: .infinity, minHeight: 320)
                } else {
                    ProgressView().controlSize(.large).frame(maxWidth: .infinity, minHeight: 320)
                }
            }
            .padding(.horizontal)
            .padding(.bottom, Metrics.sectionSpacing)
        }
        .refreshable {
            await loadCatalog()
            await loadSeries()
        }
        .task { await loadCatalog() }
        .task(id: seriesKey) { await loadSeries() }
        .sheet(isPresented: $showsPicker) {
            if let catalog = catalog.value {
                MonitoringPicker(catalog: catalog,
                                 selectedHosts: $selectedHosts,
                                 selectedMetrics: $selectedMetrics)
            }
        }
    }

    private var seriesKey: String {
        "\(selectedHosts.sorted().map(String.init).joined(separator: ","))|\(selectedMetrics.joined(separator: ","))|\(range.rawValue)"
    }

    // MARK: - Contrôles

    private func controls(_ catalog: MonitoringCatalog) -> some View {
        VStack(spacing: Metrics.spacing) {
            Picker("Fenêtre", selection: $range) {
                ForEach(MetricRange.allCases) { Text($0.label).tag($0) }
            }
            .pickerStyle(.segmented)

            // Comparer un groupe plutôt que machine par machine : re-cliquer sur
            // l'étiquette remet la sélection à zéro (= tout comparer).
            if !tagCounts(catalog).isEmpty {
                VStack(alignment: .leading, spacing: 6) {
                    Text("Sélectionner par étiquette")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    ScrollView(.horizontal, showsIndicators: false) {
                        HStack(spacing: 8) {
                            ForEach(tagCounts(catalog), id: \.tag) { entry in
                                FilterChip(title: "\(entry.tag) \(entry.count)",
                                           isOn: isSelected(tag: entry.tag, in: catalog)) {
                                    selectByTag(entry.tag, in: catalog)
                                }
                            }
                        }
                        .padding(.vertical, 2)
                    }
                    .scrollClipDisabled()
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            }

            Button {
                showsPicker = true
            } label: {
                HStack {
                    VStack(alignment: .leading, spacing: 2) {
                        Text(hostsSummary(catalog))
                            .font(.subheadline)
                            .foregroundStyle(.primary)
                            .lineLimit(1)
                        Text(metricsSummary(catalog))
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                    }
                    Spacer()
                    Image(systemName: "slider.horizontal.3")
                        .foregroundStyle(.tint)
                }
                .padding(Metrics.cardPadding)
                .background(.background.secondary,
                            in: RoundedRectangle(cornerRadius: Metrics.cardRadius))
            }
            .buttonStyle(.plain)
        }
    }

    /// Étiquettes réellement portées par des machines du catalogue, les plus
    /// fréquentes d'abord.
    private func tagCounts(_ catalog: MonitoringCatalog) -> [(tag: String, count: Int)] {
        var counts: [String: Int] = [:]
        for host in catalog.hosts {
            for tag in host.tags { counts[tag, default: 0] += 1 }
        }
        return counts
            .map { (tag: $0.key, count: $0.value) }
            .sorted { $0.count != $1.count ? $0.count > $1.count : $0.tag < $1.tag }
    }

    private func hostsFor(tag: String, in catalog: MonitoringCatalog) -> Set<Int> {
        Set(catalog.hosts.filter { $0.tags.contains(tag) }.map(\.id))
    }

    private func isSelected(tag: String, in catalog: MonitoringCatalog) -> Bool {
        let ids = hostsFor(tag: tag, in: catalog)
        return !ids.isEmpty && ids == selectedHosts
    }

    private func selectByTag(_ tag: String, in catalog: MonitoringCatalog) {
        let ids = hostsFor(tag: tag, in: catalog)
        selectedHosts = ids == selectedHosts ? [] : ids
    }

    /// Sélection effective : vide = tout le catalogue, comme la console web.
    private func activeHosts(_ catalog: MonitoringCatalog) -> [MonitoringCatalog.CatalogHost] {
        selectedHosts.isEmpty
            ? catalog.hosts
            : catalog.hosts.filter { selectedHosts.contains($0.id) }
    }

    private func hostsSummary(_ catalog: MonitoringCatalog) -> String {
        let names = activeHosts(catalog).map(\.name)
        if names.isEmpty { return "Aucune machine" }
        if selectedHosts.isEmpty { return "Toutes les machines (\(names.count))" }
        if names.count <= 2 { return names.joined(separator: ", ") }
        return "\(names[0]), \(names[1]) et \(names.count - 2) autre\(names.count - 2 > 1 ? "s" : "")"
    }

    private func metricsSummary(_ catalog: MonitoringCatalog) -> String {
        let labels = selectedMetrics.map {
            MonitoringCatalog.descriptor(for: $0, in: catalog.catalog).label
        }
        return labels.isEmpty ? "Aucune métrique" : labels.joined(separator: " · ")
    }

    // MARK: - Valeurs instantanées

    /// Ligne de valeurs temps réel, alimentée par le flux et non par l'historique :
    /// c'est ce qui permet de voir bouger un pic pendant qu'on regarde l'écran.
    private func liveRow(_ catalog: MonitoringCatalog) -> some View {
        SectionBox("En direct", symbol: "dot.radiowaves.left.and.right") {
            let descriptor = MonitoringCatalog.descriptor(
                for: selectedMetrics.first ?? "cpu.usage", in: catalog.catalog)
            LazyVGrid(columns: [GridItem(.adaptive(minimum: 130), spacing: 10)], spacing: 10) {
                ForEach(activeHosts(catalog)) { host in
                    let value = live.metric(descriptor.metric, for: host.id)
                    VStack(alignment: .leading, spacing: 3) {
                        Text(host.name)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                        Text(descriptor.format(value))
                            .font(.system(.callout, design: .rounded, weight: .semibold))
                            .monospacedDigit()
                            .contentTransition(.numericText())
                            .foregroundStyle(descriptor.isPercentage
                                             ? Palette.severity(value) : .primary)
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.vertical, 8)
                    .padding(.horizontal, 10)
                    .background(Color(.secondarySystemGroupedBackground),
                                in: RoundedRectangle(cornerRadius: 10))
                }
            }
        }
    }

    // MARK: - Graphiques

    private func chartsSection(_ catalog: MonitoringCatalog) -> some View {
        VStack(spacing: Metrics.spacing) {
            if isLoadingSeries, series == nil {
                SectionBox {
                    ProgressView().frame(maxWidth: .infinity, minHeight: 160)
                }
            } else if let error = seriesError {
                SectionBox { InlineErrorBanner(error: error) { Task { await loadSeries() } } }
            } else if let series, !series.isEmpty {
                ForEach(selectedMetrics, id: \.self) { metric in
                    let descriptor = MonitoringCatalog.descriptor(for: metric, in: catalog.catalog)
                    SectionBox(descriptor.label, symbol: "chart.xyaxis.line") {
                        ComparisonChart(descriptor: descriptor,
                                        hosts: activeHosts(catalog),
                                        series: series)
                    }
                }
            } else {
                SectionBox {
                    Text("Aucun point sur cette période pour cette sélection.")
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                        .frame(maxWidth: .infinity, minHeight: 80)
                }
            }
        }
    }

    // MARK: - Chargement

    private func loadCatalog() async {
        guard let client = session.client else { return }
        catalog.begin()
        do {
            let response: MonitoringCatalog = try await client.get("/monitoring/catalog")
            catalog = .loaded(response)
        } catch let error as APIError {
            if error.kind == .unauthorized { session.handleUnauthorized() }
            if !error.isCancellation { catalog = .failed(error) }
        } catch {
            catalog = .failed(APIError.transport(error))
        }
    }

    private func loadSeries() async {
        guard let client = session.client,
              let catalog = catalog.value,
              !selectedMetrics.isEmpty
        else {
            series = nil
            return
        }
        let hostIDs = activeHosts(catalog).map(\.id)
        guard !hostIDs.isEmpty else {
            series = nil
            return
        }
        isLoadingSeries = true
        seriesError = nil
        defer { isLoadingSeries = false }
        do {
            series = try await client.get("/monitoring/series", query: [
                "hosts": hostIDs.sorted().map(String.init).joined(separator: ","),
                "metrics": selectedMetrics.joined(separator: ","),
                "range": range.rawValue,
                "points": "400",
            ])
        } catch let error as APIError {
            if !error.isCancellation { seriesError = error }
        } catch {
            seriesError = APIError.transport(error)
        }
    }
}

/// Une métrique, plusieurs machines superposées.
private struct ComparisonChart: View {
    let descriptor: MonitoringCatalog.MetricDescriptor
    let hosts: [MonitoringCatalog.CatalogHost]
    let series: MultiSeries

    private var plotted: [(host: MonitoringCatalog.CatalogHost, points: [MetricPoint], color: Color)] {
        hosts.enumerated().compactMap { index, host in
            let points = series.points(host: host.id, metric: descriptor.metric)
            guard points.count > 1 else { return nil }
            return (host, points, Self.palette[index % Self.palette.count])
        }
    }

    private static let palette: [Color] = [
        .accentColor, .blue, .orange, .purple, .pink, .teal, .indigo, .brown,
    ]

    var body: some View {
        if plotted.isEmpty {
            Text("Aucune machine sélectionnée ne remonte cette métrique.")
                .font(.footnote)
                .foregroundStyle(.secondary)
                .frame(maxWidth: .infinity, minHeight: 60)
        } else {
            VStack(alignment: .leading, spacing: 8) {
                Chart {
                    ForEach(plotted, id: \.host.id) { entry in
                        ForEach(entry.points) { point in
                            LineMark(x: .value("Instant", point.date),
                                     y: .value(descriptor.label, point.value))
                                .foregroundStyle(entry.color)
                                .interpolationMethod(.monotone)
                        }
                        .foregroundStyle(by: .value("Machine", entry.host.name))
                    }
                }
                .chartForegroundStyleScale(domain: plotted.map(\.host.name),
                                           range: plotted.map(\.color))
                .chartLegend(.hidden)
                .chartYScale(domain: descriptor.isPercentage ? .automatic(includesZero: true) : .automatic)
                .chartYAxis {
                    AxisMarks(position: .leading) { value in
                        AxisGridLine()
                        AxisValueLabel {
                            if let number = value.as(Double.self) {
                                Text(compact(number)).font(.caption2)
                            }
                        }
                    }
                }
                .chartXAxis {
                    AxisMarks { _ in
                        AxisGridLine()
                        AxisValueLabel(format: .dateTime.hour().minute())
                    }
                }
                .frame(height: 190)

                // Légende avec la dernière valeur : elle sert autant à identifier
                // les courbes qu'à les classer.
                LazyVGrid(columns: [GridItem(.adaptive(minimum: 120), spacing: 8)], spacing: 6) {
                    ForEach(plotted.sorted { ($0.points.last?.value ?? 0) > ($1.points.last?.value ?? 0) },
                            id: \.host.id) { entry in
                        HStack(spacing: 5) {
                            Circle().fill(entry.color).frame(width: 7, height: 7)
                            Text(entry.host.name)
                                .font(.caption2)
                                .lineLimit(1)
                            Spacer(minLength: 2)
                            Text(descriptor.format(entry.points.last?.value))
                                .font(.caption2.monospacedDigit())
                                .foregroundStyle(.secondary)
                        }
                    }
                }
            }
        }
    }

    private func compact(_ value: Double) -> String {
        switch descriptor.unit {
        case "%": "\(Int(value))%"
        case "B/s": Format.bytes(value, digits: 0)
        case "°C": "\(Int(value))°"
        case "W": "\(Int(value))W"
        default: Format.number(value, digits: value < 10 ? 1 : 0)
        }
    }
}

/// Feuille de sélection des machines et des métriques.
private struct MonitoringPicker: View {
    let catalog: MonitoringCatalog
    @Binding var selectedHosts: Set<Int>
    @Binding var selectedMetrics: [String]

    @Environment(\.dismiss) private var dismiss

    /// Métriques réellement disponibles sur au moins une machine choisie —
    /// proposer le reste ne mènerait qu'à des graphiques vides.
    private var availableMetrics: Set<String> {
        Set(effectiveHosts.flatMap(\.metrics))
    }

    /// Vide = tout le catalogue : la feuille doit alors montrer exactement ce
    /// qui sera tracé.
    private var effectiveHosts: [MonitoringCatalog.CatalogHost] {
        selectedHosts.isEmpty
            ? catalog.hosts
            : catalog.hosts.filter { selectedHosts.contains($0.id) }
    }

    var body: some View {
        NavigationStack {
            List {
                Section {
                    ForEach(catalog.hosts) { host in
                        Button {
                            if selectedHosts.contains(host.id) {
                                selectedHosts.remove(host.id)
                            } else {
                                selectedHosts.insert(host.id)
                            }
                        } label: {
                            HStack(spacing: 10) {
                                Image(systemName: host.hostKind.symbol)
                                    .foregroundStyle(host.hostStatus.color)
                                    .frame(width: 22)
                                VStack(alignment: .leading, spacing: 1) {
                                    Text(host.name).foregroundStyle(.primary)
                                    Text(Format.plural(host.metrics.count, "métrique"))
                                        .font(.caption)
                                        .foregroundStyle(.secondary)
                                }
                                Spacer()
                                if selectedHosts.contains(host.id) {
                                    Image(systemName: "checkmark")
                                        .foregroundStyle(.tint)
                                }
                            }
                        }
                        .disabled(host.metrics.isEmpty && !selectedHosts.contains(host.id))
                    }
                    if !selectedHosts.isEmpty {
                        Button("Tout comparer") { selectedHosts = [] }
                    }
                } header: {
                    Text("Machines")
                } footer: {
                    Text(selectedHosts.isEmpty
                         ? "Aucune sélection : toutes les machines sont comparées."
                         : "Une machine sans métrique collectée dans les 30 dernières minutes n'est pas proposée.")
                }

                Section("Métriques") {
                    ForEach(catalog.catalog) { descriptor in
                        metricRow(descriptor.metric, label: descriptor.label,
                                  unit: descriptor.unit)
                    }
                }

                if !catalog.extraMetrics.isEmpty {
                    Section {
                        ForEach(catalog.extraMetrics.filter(availableMetrics.contains), id: \.self) { metric in
                            metricRow(metric, label: metric, unit: nil)
                        }
                    } header: {
                        Text("Autres métriques collectées")
                    }
                }
            }
            .navigationTitle("Sélection")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("Terminé") { dismiss() }
                }
            }
        }
    }

    private func metricRow(_ metric: String, label: String, unit: String?) -> some View {
        let isAvailable = availableMetrics.contains(metric)
        let isSelected = selectedMetrics.contains(metric)
        return Button {
            if isSelected {
                selectedMetrics.removeAll { $0 == metric }
            } else {
                selectedMetrics.append(metric)
            }
        } label: {
            HStack {
                VStack(alignment: .leading, spacing: 1) {
                    Text(label)
                        .foregroundStyle(isAvailable ? .primary : .secondary)
                    if let unit, !unit.isEmpty {
                        Text(unit).font(.caption).foregroundStyle(.secondary)
                    }
                }
                Spacer()
                if isSelected {
                    Image(systemName: "checkmark").foregroundStyle(.tint)
                } else if !isAvailable {
                    Text("indisponible").font(.caption2).foregroundStyle(.tertiary)
                }
            }
        }
        .disabled(!isAvailable && !isSelected)
    }
}
