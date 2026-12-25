import Charts
import SwiftUI

/// Logs & anomalies : les constats du moteur de santé (`api/app/health.py`).
///
/// Score du parc, constats actifs filtrables (hôte, famille, sévérité, état,
/// période), top signatures, détail d'un constat avec acquittement
/// (`POST /monitoring/health/findings/{id}/ack`) et courbe « erreurs / heure »
/// sur 7 jours.
struct HealthLogsView: View {
    @Environment(SessionStore.self) private var session

    @State private var filters = HealthFindingFilters()
    @State private var page: Loadable<HealthFindingsPage> = .idle
    @State private var overview: Loadable<HealthOverview> = .idle
    @State private var hosts: [Host] = []
    @State private var errorsSeries: MultiSeries?
    @State private var selected: HealthFinding?
    @State private var runner = ActionRunner()

    var body: some View {
        ScrollView {
            LazyVStack(alignment: .leading, spacing: Metrics.sectionSpacing) {
                if let error = page.error ?? overview.error, page.value != nil {
                    InlineErrorBanner(error: error) { Task { await loadAll() } }
                }
                scoreBand
                filterBox
                findingsBox
                topSignaturesBox
                errorsChartBox
            }
            .padding(.horizontal)
            .padding(.bottom, Metrics.sectionSpacing)
        }
        .refreshable { await loadAll() }
        .task { await loadHosts() }
        .task(id: filters) { await loadFindings() }
        .task(id: filters.days) { await loadOverview() }
        .task(id: chartHostKey) { await loadErrorsSeries() }
        .sheet(item: $selected) { finding in
            HealthFindingDetailSheet(finding: finding,
                                     hostName: hostName(finding.hostID),
                                     onAck: { await acknowledge(finding) })
        }
        .actionResult(runner)
    }

    // MARK: - Score du parc

    @ViewBuilder
    private var scoreBand: some View {
        if let overview = overview.value {
            let summary = overview.summary
            SectionBox("Santé du parc", symbol: "heart.text.square") {
                VStack(alignment: .leading, spacing: Metrics.spacing) {
                    LazyVGrid(columns: [GridItem(.flexible(), spacing: 10),
                                        GridItem(.flexible(), spacing: 10)], spacing: 10) {
                        StatTile(value: summary.avgScore.map { Format.number($0, digits: 0) }
                                    ?? Format.placeholder,
                                 label: "Score moyen",
                                 symbol: "heart.text.square",
                                 tint: summary.avgScore.map { Palette.score(Int($0.rounded())) }
                                    ?? Palette.idle,
                                 trailing: summary.worstScore.map { "pire \(Format.number($0, digits: 0))" })
                        StatTile(value: Format.integer(summary.activeFindings),
                                 label: "Constats actifs",
                                 symbol: "exclamationmark.triangle",
                                 tint: summary.critical > 0 ? Palette.danger
                                    : (summary.warning > 0 ? Palette.warn : Palette.ok),
                                 trailing: "\(summary.days) j")
                        StatTile(value: Format.integer(summary.critical), label: "Critiques",
                                 symbol: "exclamationmark.octagon",
                                 tint: summary.critical > 0 ? Palette.danger : Palette.ok)
                        StatTile(value: Format.integer(summary.hostsScored), label: "Machines notées",
                                 symbol: "server.rack", tint: Palette.ok,
                                 trailing: "/ \(summary.hosts)")
                    }

                    if !overview.orderedFamilies.isEmpty {
                        VStack(spacing: 6) {
                            ForEach(overview.orderedFamilies, id: \.family) { entry in
                                HStack(spacing: 8) {
                                    Label(entry.family.label, systemImage: entry.family.symbol)
                                        .font(.caption)
                                        .foregroundStyle(.secondary)
                                    Spacer(minLength: 4)
                                    if entry.counts.critical > 0 {
                                        StatusBadge(text: Format.plural(entry.counts.critical, "critique"),
                                                    color: Palette.danger)
                                    }
                                    if entry.counts.warning > 0 {
                                        StatusBadge(text: "\(entry.counts.warning) avert.", color: Palette.warn)
                                    }
                                    if entry.counts.critical == 0, entry.counts.warning == 0 {
                                        TagChip(text: Format.plural(entry.counts.total, "constat"))
                                    }
                                }
                            }
                        }
                    }

                    if !overview.hosts.isEmpty {
                        Divider()
                        VStack(alignment: .leading, spacing: 6) {
                            Text("Score par machine")
                                .font(.caption.weight(.semibold))
                                .foregroundStyle(.secondary)
                            ForEach(overview.hosts) { entry in
                                HStack(spacing: 8) {
                                    Circle()
                                        .fill(entry.status.color)
                                        .frame(width: 7, height: 7)
                                    Text(entry.name)
                                        .font(.footnote)
                                        .lineLimit(1)
                                    Spacer(minLength: 6)
                                    Text(entry.score.map { Format.number($0, digits: 0) }
                                            ?? Format.placeholder)
                                        .font(.footnote.monospacedDigit())
                                        .foregroundStyle(entry.score.map {
                                            Palette.score(Int($0.rounded()))
                                        } ?? Palette.idle)
                                }
                            }
                        }
                    }
                }
            }
        } else if overview.isEmptyLoading, !overview.isFailed {
            SectionBox { ProgressView().frame(maxWidth: .infinity, minHeight: 90) }
        }
    }

    // MARK: - Filtres

    private var filterBox: some View {
        SectionBox("Filtres", symbol: "line.3.horizontal.decrease.circle") {
            VStack(alignment: .leading, spacing: 10) {
                chipRow("Hôte") {
                    FilterChip(title: "Tous", isOn: filters.host == nil) {
                        filters.host = nil
                    }
                    ForEach(hosts) { host in
                        FilterChip(title: host.name, symbol: host.kind.symbol,
                                   isOn: filters.host == host.id) {
                            filters.host = filters.host == host.id ? nil : host.id
                        }
                    }
                }
                chipRow("Famille") {
                    FilterChip(title: "Toutes", isOn: filters.family == nil) {
                        filters.family = nil
                    }
                    ForEach(HealthFamily.allCases) { family in
                        FilterChip(title: family.label, symbol: family.symbol,
                                   isOn: filters.family == family) {
                            filters.family = filters.family == family ? nil : family
                        }
                    }
                }
                chipRow("Sévérité") {
                    FilterChip(title: "Toutes", isOn: filters.severity == nil) {
                        filters.severity = nil
                    }
                    ForEach(HealthSeverity.allCases) { severity in
                        FilterChip(title: severity.label, symbol: severity.symbol,
                                   isOn: filters.severity == severity) {
                            filters.severity = filters.severity == severity ? nil : severity
                        }
                    }
                }
                chipRow("État et période") {
                    FilterChip(title: "Actifs", isOn: filters.active) {
                        filters.active = true
                    }
                    FilterChip(title: "Historique résolu", isOn: !filters.active) {
                        filters.active = false
                    }
                    ForEach(HealthFindingFilters.periods, id: \.self) { days in
                        FilterChip(title: "\(days) j", isOn: filters.days == days) {
                            filters.days = days
                        }
                    }
                }
                HStack(spacing: 6) {
                    if page.isLoading { ProgressView().controlSize(.small) }
                    Text(Format.plural(page.value?.total ?? 0, "constat"))
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    Spacer(minLength: 0)
                }
            }
        }
    }

    @ViewBuilder
    private func chipRow<Content: View>(_ title: String,
                                        @ViewBuilder content: () -> Content) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(title)
                .font(.caption2)
                .foregroundStyle(.secondary)
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 8) {
                    content()
                }
                .padding(.vertical, 2)
            }
            .scrollClipDisabled()
        }
    }

    // MARK: - Liste des constats

    @ViewBuilder
    private var findingsBox: some View {
        if let page = page.value {
            if page.findings.isEmpty {
                SectionBox {
                    EmptyState(title: "Aucun constat sur cette sélection",
                               message: "Le moteur de santé alimente cette liste à chaque sonde : journal en erreur, montages, processus bloqués, sauvegardes.",
                               symbol: "checkmark.shield")
                        .frame(minHeight: 180)
                }
            } else {
                SectionBox("Constats", symbol: "list.bullet.rectangle",
                           accessory: AnyView(Text("\(Format.integer(page.total))")
                                .font(.caption)
                                .foregroundStyle(.secondary))) {
                    VStack(spacing: 0) {
                        ForEach(page.findings) { finding in
                            Button {
                                selected = finding
                            } label: {
                                HealthFindingRow(finding: finding,
                                                 hostName: hostName(finding.hostID))
                            }
                            .buttonStyle(.plain)
                            if finding.id != page.findings.last?.id {
                                Divider().padding(.vertical, 8)
                            }
                        }
                    }
                }
            }
        } else if page.isFailed, let error = page.error {
            SectionBox { InlineErrorBanner(error: error) { Task { await loadFindings() } } }
        } else {
            SectionBox { ProgressView().frame(maxWidth: .infinity, minHeight: 120) }
        }
    }

    // MARK: - Top signatures

    @ViewBuilder
    private var topSignaturesBox: some View {
        let signatures = Array((overview.value?.topSignatures ?? []).prefix(5))
        SectionBox("Top signatures (\(filters.days) j)", symbol: "chart.bar.xaxis") {
            if signatures.isEmpty {
                Text("Aucune signature sur la période.")
                    .font(.footnote)
                    .foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, minHeight: 60)
            } else {
                VStack(alignment: .leading, spacing: 10) {
                    ForEach(signatures) { entry in
                        Button {
                            filters.family = nil
                        } label: {
                            VStack(alignment: .leading, spacing: 3) {
                                HStack(spacing: 6) {
                                    Image(systemName: entry.severity.symbol)
                                        .font(.caption)
                                        .foregroundStyle(entry.severity.color)
                                    Text(entry.signature)
                                        .font(.caption.monospaced())
                                        .lineLimit(1)
                                        .truncationMode(.middle)
                                    Spacer(minLength: 4)
                                    Text("×\(Format.integer(entry.occurrences))")
                                        .font(.caption.weight(.semibold).monospacedDigit())
                                        .foregroundStyle(entry.severity.color)
                                }
                                Text("\(HealthFamily.label(for: entry.family)) · dernière occurrence \(Format.ago(entry.lastSeen))")
                                    .font(.caption2)
                                    .foregroundStyle(.secondary)
                            }
                        }
                        .buttonStyle(.plain)
                    }
                }
            }
        }
    }

    // MARK: - Erreurs par heure

    @ViewBuilder
    private var errorsChartBox: some View {
        let points = errorPoints
        SectionBox("Erreurs / heure", symbol: "exclamationmark.triangle",
                   accessory: AnyView(Text("7 jours").font(.caption).foregroundStyle(.secondary))) {
            if points.count > 1 {
                Chart {
                    ForEach(points.indices, id: \.self) { index in
                        let point = points[index]
                        AreaMark(x: .value("Instant", point.date),
                                 y: .value("Erreurs", point.value))
                            .foregroundStyle(.linearGradient(
                                colors: [Palette.warn.opacity(0.3), Palette.warn.opacity(0.02)],
                                startPoint: .top, endPoint: .bottom))
                            .interpolationMethod(.monotone)
                        LineMark(x: .value("Instant", point.date),
                                 y: .value("Erreurs", point.value))
                            .foregroundStyle(Palette.warn)
                            .interpolationMethod(.monotone)
                    }
                }
                .chartYAxis {
                    AxisMarks(position: .leading) { value in
                        AxisGridLine()
                        AxisValueLabel {
                            if let number = value.as(Double.self) {
                                Text("\(Int(number))/h").font(.caption2)
                            }
                        }
                    }
                }
                .chartXAxis {
                    AxisMarks(preset: .aligned) { _ in
                        AxisGridLine()
                        AxisValueLabel(format: .dateTime.day().month(.abbreviated))
                    }
                }
                .frame(height: 150)
            } else {
                Text("Pas encore d'historique : la sonde de santé publie ce compteur à chaque passage.")
                    .font(.footnote)
                    .foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, minHeight: 90)
                    .multilineTextAlignment(.center)
            }
        }
    }

    /// Somme des compteurs `health.log_error_count` de tous les hôtes concernés,
    /// heure par heure — c'est le volume d'erreurs du parc, pas celui d'une
    /// machine isolée.
    private var errorPoints: [(date: Date, value: Double)] {
        guard let errorsSeries else { return [] }
        var sums: [Double: Double] = [:]
        for (key, pairs) in errorsSeries.series where key.hasSuffix(":health.log_error_count") {
            for pair in pairs where pair.count == 2 {
                sums[pair[0], default: 0] += pair[1]
            }
        }
        return sums
            .map { (date: Date(timeIntervalSince1970: $0.key), value: $0.value) }
            .sorted { $0.date < $1.date }
    }

    /// Hôtes réellement concernés par les constats affichés : ce sont eux qui
    /// alimentent la courbe.
    private var chartHostKey: String {
        var ids: Set<Int> = []
        for finding in page.value?.findings ?? [] {
            if let hostID = finding.hostID { ids.insert(hostID) }
        }
        return ids.sorted().map(String.init).joined(separator: ",")
    }

    // MARK: - Aides

    private func hostName(_ hostID: Int?) -> String? {
        guard let hostID else { return nil }
        if let host = hosts.first(where: { $0.id == hostID }) { return host.name }
        if let known = page.value?.findings.first(where: { $0.hostID == hostID })?.hostName {
            return known
        }
        return "Machine \(hostID)"
    }

    // MARK: - Chargement

    private func loadAll() async {
        await loadHosts()
        await loadFindings()
        await loadOverview()
        await loadErrorsSeries()
    }

    private func loadHosts() async {
        guard let client = session.client else { return }
        do {
            hosts = try await client.get("/hosts")
        } catch {
            // La liste d'hôtes n'est qu'une aide au filtrage : sans elle, les
            // constats restent lisibles avec le nom renvoyé par l'API.
        }
    }

    private func loadFindings() async {
        guard let client = session.client else { return }
        page.begin()
        do {
            page = .loaded(try await client.get("/monitoring/health/findings",
                                                query: filters.query))
        } catch let error as APIError {
            if error.kind == .unauthorized { session.handleUnauthorized() }
            if !error.isCancellation { page = .failed(error) }
        } catch {
            page = .failed(APIError.transport(error))
        }
    }

    private func loadOverview() async {
        guard let client = session.client else { return }
        overview.begin()
        do {
            overview = .loaded(try await client.get("/monitoring/health",
                                                    query: ["days": String(filters.days)]))
        } catch let error as APIError {
            if error.kind == .unauthorized { session.handleUnauthorized() }
            if !error.isCancellation, overview.value == nil { overview = .failed(error) }
        } catch {
            if overview.value == nil { overview = .failed(APIError.transport(error)) }
        }
    }

    private func loadErrorsSeries() async {
        guard let client = session.client, !chartHostKey.isEmpty else {
            errorsSeries = nil
            return
        }
        do {
            errorsSeries = try await client.get("/monitoring/series", query: [
                "hosts": chartHostKey,
                "metrics": "health.log_error_count",
                "range": "7d",
                "points": "168",
            ])
        } catch {
            // La courbe est un complément : son absence ne masque pas la liste.
            errorsSeries = nil
        }
    }

    /// Acquitte un constat : le moteur cesse de notifier tant qu'il reste
    /// ouvert. Rien n'est supprimé — l'action est réversible côté serveur.
    private func acknowledge(_ finding: HealthFinding) async {
        guard let client = session.client else { return }
        await runner.run("Acquittement du constat") {
            try await client.perform("/monitoring/health/findings/\(finding.id)/ack")
            return "Le moteur de santé ne notifiera plus ce constat tant qu'il restera ouvert."
        }
        await loadFindings()
        await loadOverview()
    }
}

// MARK: - Ligne de constat

private struct HealthFindingRow: View {
    let finding: HealthFinding
    let hostName: String?

    var body: some View {
        HStack(alignment: .top, spacing: 10) {
            Image(systemName: finding.severity.symbol)
                .font(.caption)
                .foregroundStyle(finding.severity.color)
                .frame(width: 16)
            VStack(alignment: .leading, spacing: 3) {
                Text(finding.title)
                    .font(.subheadline)
                    .foregroundStyle(.primary)
                    .lineLimit(2)
                    .multilineTextAlignment(.leading)
                HStack(spacing: 6) {
                    TagChip(text: finding.familyLabel)
                    if let hostName {
                        Text(hostName)
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                    }
                    Spacer(minLength: 4)
                    Text("×\(finding.count) · \(Format.ago(finding.lastSeen))")
                        .font(.caption2.monospacedDigit())
                        .foregroundStyle(.secondary)
                }
                Text(finding.signature)
                    .font(.caption2.monospaced())
                    .foregroundStyle(.tertiary)
                    .lineLimit(1)
                    .truncationMode(.middle)
            }
            if finding.isAcknowledged {
                Image(systemName: "bell.slash")
                    .font(.caption2)
                    .foregroundStyle(.tertiary)
            }
        }
        .opacity(finding.isAcknowledged ? 0.6 : 1)
        .accessibilityElement(children: .combine)
    }
}

// MARK: - Détail d'un constat

/// Fiche d'un constat : première et dernière occurrence, nombre d'occurrences,
/// signature, source, et l'acquittement.
struct HealthFindingDetailSheet: View {
    let finding: HealthFinding
    var hostName: String?
    let onAck: () async -> Void

    @Environment(\.dismiss) private var dismiss
    @State private var isAcking = false

    var body: some View {
        NavigationStack {
            List {
                Section {
                    HStack(spacing: 6) {
                        StatusBadge(text: finding.severity.label,
                                    color: finding.severity.color,
                                    symbol: finding.severity.symbol)
                        TagChip(text: finding.familyLabel)
                        if finding.isAcknowledged {
                            StatusBadge(text: "acquitté", color: Palette.idle,
                                        symbol: "bell.slash")
                        }
                        if !finding.isActive {
                            StatusBadge(text: "résolu", color: Palette.ok,
                                        symbol: "checkmark.circle")
                        }
                        Spacer(minLength: 0)
                    }
                    Text(finding.title)
                        .font(.headline)
                    if let detail = finding.detail, !detail.isEmpty {
                        Text(detail)
                            .font(.footnote)
                            .foregroundStyle(.secondary)
                    }
                }

                Section("Détail") {
                    LabeledValue(label: "Hôte", value: hostName, symbol: "server.rack")
                    LabeledValue(label: "Première occurrence",
                                 value: Format.fullDate(finding.firstSeen), symbol: "clock")
                    LabeledValue(label: "Dernière occurrence",
                                 value: "\(Format.fullDate(finding.lastSeen)) (\(Format.ago(finding.lastSeen)))",
                                 symbol: "clock.badge.checkmark")
                    LabeledValue(label: "Occurrences",
                                 value: "×\(Format.integer(finding.count))", symbol: "repeat")
                    LabeledValue(label: "Signature", value: finding.signature, monospaced: true)
                    LabeledValue(label: "Source", value: finding.sourceRef, monospaced: true)
                    if let acknowledgedAt = finding.acknowledgedAt {
                        LabeledValue(label: "Acquitté le",
                                     value: Format.fullDate(acknowledgedAt),
                                     symbol: "bell.slash")
                    }
                }

                if let source = finding.sourceRef, source.hasPrefix("journal:") {
                    Section {
                        Text("Extrait issu du journal (journalctl -p err / dmesg), relu à chaque sonde : la ligne brute reste visible côté hôte tant qu'elle est dans la fenêtre de 24 h.")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                }

                Section {
                    Button {
                        Task {
                            isAcking = true
                            await onAck()
                            isAcking = false
                            dismiss()
                        }
                    } label: {
                        HStack {
                            Spacer()
                            if isAcking {
                                ProgressView().controlSize(.small)
                            } else {
                                Label(finding.isAcknowledged ? "Déjà acquitté" : "Acquitter",
                                      systemImage: "bell.slash")
                            }
                            Spacer()
                        }
                    }
                    .disabled(finding.isAcknowledged || isAcking)
                } footer: {
                    Text("Acquitter ne supprime pas le constat : le moteur de santé cesse simplement de le notifier tant qu'il reste ouvert.")
                }
            }
            .navigationTitle("Constat")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("Fermer") { dismiss() }
                }
            }
        }
    }
}
