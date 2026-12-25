import Charts
import SwiftUI

/// Montages & backups : vivacité des montages réseau et chaînes de sauvegarde.
///
/// Deux lectures complémentaires : `GET /monitoring/health/mounts` (état
/// OK/STALE/KO, échecs consécutifs, ratio 7 j, dernier OK et sparkline du score)
/// et `GET /monitoring/health/backups` (RPO applicable, dernier succès et
/// verdict OK / LATE / FAILED / NEVER par tâche).
struct HealthMountsView: View {
    @Environment(SessionStore.self) private var session

    @State private var mounts: Loadable<HealthMountsReport> = .idle
    @State private var backups: Loadable<HealthBackupsReport> = .idle
    @State private var mountFindings: [HealthFinding] = []
    @State private var onlyIssues = false
    @State private var refreshError: APIError?

    var body: some View {
        ScrollView {
            LazyVStack(alignment: .leading, spacing: Metrics.sectionSpacing) {
                if let refreshError {
                    InlineErrorBanner(error: refreshError) { Task { await loadAll() } }
                }
                mountsSection
                backupsSection
            }
            .padding(.horizontal)
            .padding(.bottom, Metrics.sectionSpacing)
        }
        .refreshable { await loadAll() }
        .task { await loadAll() }
    }

    private func findings(for hostID: Int) -> [HealthFinding] {
        mountFindings.filter { $0.hostID == hostID }
    }

    // MARK: - Chapôs

    private func mountsCaption(_ totals: HealthMountTotals) -> String {
        let mounts = Format.plural(totals.mounts, "montage")
        return "\(mounts) · \(totals.ko) KO · \(totals.stale) stale"
    }

    private func backupsCaption(_ totals: HealthBackupCounts) -> String {
        "\(totals.ok) OK · \(totals.late) LATE · \(totals.failed) FAILED · \(totals.unknown) NEVER"
    }

    private func countsAccessory(_ text: String) -> AnyView {
        AnyView(Text(text)
            .font(.caption2)
            .foregroundStyle(.secondary))
    }

    private var visibleHosts: [HealthMountHost] {
        let hosts = mounts.value?.hosts ?? []
        guard onlyIssues else { return hosts }
        return hosts.filter { host in
            host.summary.ko > 0 || !findings(for: host.hostID).isEmpty
        }
    }

    // MARK: - Montages

    @ViewBuilder
    private var mountsSection: some View {
        if let report = mounts.value {
            let totals = report.summary
            SectionBox("Montages réseau", symbol: "externaldrive",
                       accessory: countsAccessory(mountsCaption(totals))) {
                HStack(spacing: 8) {
                    FilterChip(title: "Uniquement les problèmes", isOn: onlyIssues) {
                        onlyIssues.toggle()
                    }
                    Spacer(minLength: 0)
                }
            }

            if visibleHosts.isEmpty {
                SectionBox {
                    EmptyState(title: onlyIssues ? "Aucun montage en défaut" : "Aucun montage réseau suivi",
                               message: "La sonde de santé teste les montages NFS/CIFS/SSHFS/9p (stat + lecture) à chaque passage et tient un score glissant sur 7 jours.",
                               symbol: "externaldrive")
                        .frame(minHeight: 200)
                }
            } else {
                ForEach(visibleHosts) { host in
                    MountHostCard(host: host, findings: findings(for: host.hostID))
                }
            }
        } else if mounts.isFailed, let error = mounts.error {
            SectionBox { InlineErrorBanner(error: error) { Task { await loadMounts() } } }
        } else {
            SectionBox { ProgressView().frame(maxWidth: .infinity, minHeight: 110) }
        }
    }

    // MARK: - Sauvegardes

    @ViewBuilder
    private var backupsSection: some View {
        if let report = backups.value {
            let totals = report.summary
            if report.hosts.isEmpty {
                SectionBox("Sauvegardes", symbol: "archivebox") {
                    EmptyState(title: "Aucune chaîne de sauvegarde détectée",
                               message: "Les tâches PBS, Proxmox (vzdump), Hyper Backup (DSM) et les outils pilotés par cron (rsync, restic, borg) alimentent cette section.",
                               symbol: "archivebox")
                        .frame(minHeight: 200)
                }
            } else {
                SectionBox("Sauvegardes", symbol: "archivebox",
                           accessory: countsAccessory(backupsCaption(totals))) {
                    VStack(alignment: .leading, spacing: Metrics.spacing) {
                        ForEach(report.hosts) { host in
                            BackupHostCard(host: host)
                            if host.hostID != report.hosts.last?.hostID {
                                Divider()
                            }
                        }
                    }
                }
            }
        } else if backups.isFailed, let error = backups.error {
            SectionBox { InlineErrorBanner(error: error) { Task { await loadBackups() } } }
        } else {
            SectionBox { ProgressView().frame(maxWidth: .infinity, minHeight: 110) }
        }
    }

    // MARK: - Chargement

    private func loadAll() async {
        await loadMounts()
        await loadBackups()
        await loadMountFindings()
    }

    private func loadMounts() async {
        guard let client = session.client else { return }
        mounts.begin()
        do {
            mounts = .loaded(try await client.get("/monitoring/health/mounts"))
            refreshError = nil
        } catch let error as APIError {
            if error.kind == .unauthorized { session.handleUnauthorized() }
            if !error.isCancellation {
                if mounts.value != nil { refreshError = error } else { mounts = .failed(error) }
            }
        } catch {
            if mounts.value != nil { refreshError = APIError.transport(error) }
            else { mounts = .failed(APIError.transport(error)) }
        }
    }

    private func loadBackups() async {
        guard let client = session.client else { return }
        backups.begin()
        do {
            backups = .loaded(try await client.get("/monitoring/health/backups"))
        } catch let error as APIError {
            if error.kind == .unauthorized { session.handleUnauthorized() }
            if !error.isCancellation, backups.value == nil { backups = .failed(error) }
        } catch {
            if backups.value == nil { backups = .failed(APIError.transport(error)) }
        }
    }

    /// Constats famille « mount » encore actifs : la sonde les calcule déjà, il
    /// suffit de les relire pour les accoler au montage concerné.
    private func loadMountFindings() async {
        guard let client = session.client else { return }
        do {
            let page: HealthFindingsPage = try await client.get(
                "/monitoring/health/findings",
                query: ["family": "mount", "active": "true", "days": "7", "limit": "100"])
            mountFindings = page.findings
        } catch {
            mountFindings = []
        }
    }
}

// MARK: - Carte d'un hôte (montages)

/// Un hôte et ses montages, avec la sparkline 7 jours de leur score.
private struct MountHostCard: View {
    let host: HealthMountHost
    let findings: [HealthFinding]

    @Environment(SessionStore.self) private var session
    @State private var series: MultiSeries?

    private var scoreMetrics: [String] {
        Array(host.mounts.compactMap(\.scoreMetric).prefix(6))
    }

    private var requestMetrics: [String] { scoreMetrics + ["health.score"] }

    private var plotted: [(name: String, points: [MetricPoint], color: Color)] {
        guard let series else { return [] }
        var entries: [(name: String, points: [MetricPoint], color: Color)] = []
        for (index, mount) in host.mounts.enumerated() {
            guard let metric = mount.scoreMetric else { continue }
            let points = series.points(host: host.hostID, metric: metric)
            guard points.count > 1 else { continue }
            entries.append((mount.mount, points, Self.palette[index % Self.palette.count]))
        }
        if entries.isEmpty {
            let points = series.points(host: host.hostID, metric: "health.score")
            if points.count > 1 {
                entries.append(("Score santé", points, .accentColor))
            }
        }
        return entries
    }

    private static let palette: [Color] = [.accentColor, .blue, .orange, .purple, .pink, .teal]

    var body: some View {
        SectionBox(host.hostName, symbol: "server.rack") {
            VStack(alignment: .leading, spacing: Metrics.spacing) {
                HStack(spacing: 6) {
                    StatusBadge(text: host.status.label, color: host.status.color)
                    TagChip(text: Format.plural(host.summary.mounts, "montage"))
                    if host.summary.ko > 0 {
                        StatusBadge(text: "\(host.summary.ko) KO", color: Palette.danger,
                                    symbol: "xmark.octagon")
                    }
                    Spacer(minLength: 0)
                    if let worst = host.summary.worstScore {
                        Text("pire score \(Format.number(worst, digits: 1))")
                            .font(.caption.weight(.semibold).monospacedDigit())
                            .foregroundStyle(scoreColor(worst))
                    }
                }

                if !plotted.isEmpty {
                    sparkline
                }

                ForEach(host.mounts) { mount in
                    mountRow(mount)
                }
            }
        }
        .task(id: requestMetrics.joined(separator: ",")) { await loadSeries() }
    }

    /// Le score va de 0 à 100 : l'échelle fixe rend les creux lisibles d'un
    /// hôte à l'autre.
    private var sparkline: some View {
        Chart {
            ForEach(plotted, id: \.name) { entry in
                ForEach(entry.points) { point in
                    LineMark(x: .value("Instant", point.date),
                             y: .value("Score", point.value))
                        .foregroundStyle(entry.color)
                        .interpolationMethod(.monotone)
                }
                .foregroundStyle(by: .value("Série", entry.name))
            }
        }
        .chartForegroundStyleScale(domain: plotted.map(\.name),
                                   range: plotted.map(\.color))
        .chartLegend(.hidden)
        .chartYScale(domain: 0...100)
        .chartXAxis(.hidden)
        .chartYAxis(.hidden)
        .frame(height: 54)
        .accessibilityLabel("Score des montages sur 7 jours")
    }

    private func mountRow(_ mount: HealthMount) -> some View {
        let state = mount.state
        let points = mount.scoreMetric.map {
            series?.points(host: host.hostID, metric: $0) ?? []
        } ?? []
        let related = findings.first { finding in
            guard let leaf = mount.mount.split(separator: "/").last else { return false }
            return !leaf.isEmpty && finding.signature.contains(leaf)
        }

        return HStack(alignment: .top, spacing: 10) {
            LeadingAccent(color: state.color)
                .frame(width: 3, height: 34)
            VStack(alignment: .leading, spacing: 4) {
                HStack(spacing: 6) {
                    Image(systemName: state.symbol)
                        .font(.caption)
                        .foregroundStyle(state.color)
                    Text(state.label)
                        .font(.caption.weight(.semibold).monospaced())
                        .foregroundStyle(state.color)
                    Text(mount.mount)
                        .font(.caption.monospaced())
                        .lineLimit(1)
                        .truncationMode(.middle)
                    Spacer(minLength: 4)
                    if let score = mount.score {
                        Text(Format.number(score, digits: 0))
                            .font(.caption.weight(.semibold).monospacedDigit())
                            .foregroundStyle(scoreColor(score))
                    }
                }

                Text(subtitle(mount))
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .truncationMode(.middle)

                if let error = mount.error, state != .ok, !error.isEmpty {
                    Text(error)
                        .font(.caption2)
                        .foregroundStyle(Palette.danger)
                        .lineLimit(2)
                }

                HStack(spacing: 6) {
                    Text("ratio OK 7 j : \(Format.percent(mount.okRatioPercent, digits: 0))")
                    if mount.lastOk != nil {
                        Text("· dernier OK \(Format.ago(mount.lastOk))")
                    }
                }
                .font(.caption2)
                .foregroundStyle(.secondary)

                if let related {
                    HStack(spacing: 4) {
                        Image(systemName: "exclamationmark.triangle")
                            .font(.caption2)
                        Text(related.title)
                            .font(.caption2)
                            .lineLimit(1)
                    }
                    .foregroundStyle(Palette.warn)
                }

                if points.count > 1 {
                    Sparkline(points: points, tint: state.color)
                        .frame(height: 26)
                }
            }
        }
        .padding(10)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(.quaternary.opacity(0.3), in: RoundedRectangle(cornerRadius: 12))
        .overlay {
            if state != .ok {
                RoundedRectangle(cornerRadius: 12)
                    .stroke(Palette.danger.opacity(0.3), lineWidth: 1)
            }
        }
    }

    private func subtitle(_ mount: HealthMount) -> String {
        var parts: [String] = []
        let identity = [mount.fstype, mount.device].compactMap { $0 }.joined(separator: " · ")
        parts.append(identity.isEmpty ? Format.placeholder : identity)
        if mount.consecutiveKo > 0 {
            parts.append(Format.plural(mount.consecutiveKo,
                                       "échec consécutif", "échecs consécutifs"))
        }
        return parts.joined(separator: " · ")
    }

    /// Score 0–100 : 100 = sain, les seuils de la console web (80 / 50).
    private func scoreColor(_ score: Double) -> Color {
        if score >= 80 { return Palette.ok }
        if score >= 50 { return Palette.warn }
        return Palette.danger
    }

    private func loadSeries() async {
        guard let client = session.client else { return }
        do {
            series = try await client.get("/monitoring/series", query: [
                "hosts": String(host.hostID),
                "metrics": requestMetrics.joined(separator: ","),
                "range": "7d",
                "points": "336",
            ])
        } catch {
            // Sans historique, la carte garde l'état courant des montages.
            series = nil
        }
    }
}

// MARK: - Carte d'un hôte (sauvegardes)

private struct BackupHostCard: View {
    let host: HealthBackupHost

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 6) {
                Circle()
                    .fill(host.status.color)
                    .frame(width: 8, height: 8)
                Text(host.hostName)
                    .font(.subheadline.weight(.semibold))
                    .lineLimit(1)
                TagChip(text: "RPO \(Format.number(host.rpoHours, digits: 0)) h")
                Spacer(minLength: 4)
                if host.summary.failed > 0 {
                    StatusBadge(text: "\(host.summary.failed) FAILED", color: Palette.danger)
                }
                if host.summary.late > 0 {
                    StatusBadge(text: "\(host.summary.late) LATE", color: Palette.warn)
                }
                if host.summary.failed == 0, host.summary.late == 0, host.summary.ok > 0 {
                    StatusBadge(text: "à l'heure", color: Palette.ok, symbol: "checkmark.circle")
                }
            }

            ForEach(host.tasks) { task in
                taskRow(task)
            }

            if host.tasks.isEmpty {
                Text("Aucune tâche connue pour cet hôte.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }

            ForEach(host.findings.prefix(3)) { finding in
                HStack(spacing: 4) {
                    Image(systemName: "exclamationmark.triangle")
                        .font(.caption2)
                    Text("\(finding.title) · \(Format.ago(finding.lastSeen))")
                        .font(.caption2)
                        .lineLimit(1)
                }
                .foregroundStyle(Palette.warn)
            }
        }
        .padding(10)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(.quaternary.opacity(0.3), in: RoundedRectangle(cornerRadius: 12))
    }

    private func taskRow(_ task: HealthBackupTask) -> some View {
        VStack(alignment: .leading, spacing: 3) {
            HStack(spacing: 6) {
                StatusBadge(text: task.status.badge, color: task.status.color)
                Text(task.label)
                    .font(.caption.weight(.medium))
                    .lineLimit(1)
                Spacer(minLength: 4)
                Text(lastSuccessText(task))
                    .font(.caption2.monospacedDigit())
                    .foregroundStyle(.secondary)
            }
            HStack(spacing: 6) {
                if let source = task.source, !source.isEmpty {
                    Text(source)
                        .font(.caption2.monospaced())
                        .foregroundStyle(.tertiary)
                        .lineLimit(1)
                }
                if let overrun = task.rpoOverrunHours {
                    StatusBadge(text: "RPO dépassé (+\(Format.number(overrun, digits: 1)) h)",
                                color: Palette.warn)
                }
            }
        }
    }

    private func lastSuccessText(_ task: HealthBackupTask) -> String {
        guard let date = task.lastSuccessDate else { return "jamais réussie" }
        if let age = task.ageHours {
            return "\(Format.dateTime(date)) · il y a \(Format.number(age, digits: 1)) h"
        }
        return Format.dateTime(date)
    }
}
