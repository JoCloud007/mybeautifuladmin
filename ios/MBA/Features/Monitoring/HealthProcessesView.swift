import SwiftUI

/// Processus : les suspects relevés par la sonde de santé à chaque passage.
///
/// Deux familles de suspects — les processus en attente ininterruptible (`D`,
/// souvent un I/O bloqué) et les zombies (`Z` non récupérés par leur parent) —
/// avec les pics des 24 dernières heures et les constats associés. Les freezes
/// déjà vus restent consultables sur 30 jours.
struct HealthProcessesView: View {
    @Environment(SessionStore.self) private var session

    @State private var state: Loadable<HealthProcessesReport> = .idle
    @State private var history: [HealthFinding] = []
    @State private var mountFindings: [HealthFinding] = []
    @State private var includeHistory = false
    @State private var refreshError: APIError?

    var body: some View {
        ScrollView {
            LazyVStack(alignment: .leading, spacing: Metrics.sectionSpacing) {
                if let refreshError {
                    InlineErrorBanner(error: refreshError) { Task { await loadAll() } }
                }
                if let report = state.value {
                    summaryBand(report)
                    if report.hosts.isEmpty {
                        SectionBox {
                            EmptyState(title: "Aucun suspect processus",
                                       message: "La sonde relève les processus en D (wchan) et les zombies à chaque passage ; freezes et stalls I/O apparaissent ici dès qu'ils durent.",
                                       symbol: "cpu")
                                .frame(minHeight: 200)
                        }
                    } else {
                        ForEach(report.hosts) { host in
                            hostCard(host, findings: report.findings)
                        }
                    }
                    historySection
                } else if state.isFailed, let error = state.error {
                    ErrorState(error: error) { Task { await loadAll() } }
                        .frame(maxWidth: .infinity, minHeight: 300)
                } else {
                    ProgressView().controlSize(.large)
                        .frame(maxWidth: .infinity, minHeight: 300)
                }
            }
            .padding(.horizontal)
            .padding(.bottom, Metrics.sectionSpacing)
        }
        .refreshable { await loadAll() }
        .task { await loadAll() }
        .task(id: includeHistory) { await loadHistory() }
    }

    // MARK: - Synthèse

    private func summaryBand(_ report: HealthProcessesReport) -> some View {
        let summary = report.summary
        let correlated = mountFindings.filter { finding in
            report.hosts.contains { $0.hostID == finding.hostID }
        }
        return SectionBox("Suspects", symbol: "cpu") {
            LazyVGrid(columns: [GridItem(.flexible(), spacing: 10),
                                GridItem(.flexible(), spacing: 10)], spacing: 10) {
                StatTile(value: Format.integer(summary.dState), label: "Processus en D",
                         symbol: "pause.circle",
                         tint: summary.dState > 0 ? Palette.warn : Palette.ok,
                         trailing: Format.plural(summary.hostsWithSuspects, "machine"))
                StatTile(value: Format.integer(summary.zombies), label: "Zombies",
                         symbol: "skull",
                         tint: summary.zombies > 5 ? Palette.danger : Palette.ok)
                StatTile(value: Format.integer(summary.findings), label: "Constats process",
                         symbol: "list.bullet.rectangle",
                         tint: summary.findings > 0 ? Palette.warn : Palette.ok)
                StatTile(value: Format.integer(Set(correlated.map(\.hostID)).count),
                         label: "Corrélations montages", symbol: "link",
                         tint: correlated.isEmpty ? Palette.idle : Color.purple)
            }
        }
    }

    // MARK: - Carte d'un hôte

    private func hostCard(_ host: HealthProcessHost, findings: [HealthFinding]) -> some View {
        let stalled = findings.contains {
            $0.hostID == host.hostID && $0.signature == "process.load_stall"
        }
        let correlated = mountFindings.first { $0.hostID == host.hostID }
        let suspects = host.suspects
        let groups = host.zombiesByParent

        return SectionBox(host.hostName, symbol: "server.rack",
                          accessory: sampledAccessory(host.sampled)) {
            VStack(alignment: .leading, spacing: Metrics.spacing) {
                HStack(spacing: 6) {
                    TagChip(text: "\(host.dStateCount) en D", symbol: "pause.circle")
                    TagChip(text: Format.plural(host.zombieCount, "zombie"), symbol: "skull")
                    Spacer(minLength: 0)
                }

                if stalled {
                    StatusBadge(text: "CPU incohérent avec le load (stall I/O)",
                                color: Palette.danger, symbol: "exclamationmark.octagon")
                }
                if host.isAtDailyPeak {
                    StatusBadge(text: "régression : pic 24 h atteint",
                                color: Palette.warn, symbol: "arrow.up.right")
                }
                if let correlated {
                    StatusBadge(text: "corrélation : \(correlated.title)",
                                color: Color.purple, symbol: "link")
                }

                // Pics des 24 h : un suspect passager et un problème installé
                // n'ont pas le même poids, et le compteur courant ne le dit pas.
                HStack(spacing: 10) {
                    peakTile("Pic 24 h en D", host.dStatePeak24h, current: host.dStateCount)
                    peakTile("Pic 24 h zombies", host.zombiePeak24h, current: host.zombieCount)
                }

                if !suspects.isEmpty {
                    VStack(alignment: .leading, spacing: 6) {
                        Text("Suspects (le plus ancien d'abord)")
                            .font(.caption2.weight(.semibold))
                            .foregroundStyle(.secondary)
                        ForEach(suspects.prefix(5)) { process in
                            suspectRow(process)
                        }
                    }
                }

                if !groups.isEmpty {
                    VStack(alignment: .leading, spacing: 6) {
                        Text("Zombies par parent")
                            .font(.caption2.weight(.semibold))
                            .foregroundStyle(.secondary)
                        ForEach(groups) { group in
                            HStack(spacing: 8) {
                                Image(systemName: "skull")
                                    .font(.caption)
                                    .foregroundStyle(Palette.warn)
                                Text("PPID \(group.ppid)")
                                    .font(.caption.monospaced())
                                Text(group.comms.joined(separator: ", "))
                                    .font(.caption2)
                                    .foregroundStyle(.secondary)
                                    .lineLimit(1)
                                Spacer(minLength: 4)
                                Text("×\(group.count)")
                                    .font(.caption.weight(.semibold).monospacedDigit())
                            }
                            .padding(.vertical, 4)
                            .padding(.horizontal, 8)
                            .background(.quaternary.opacity(0.35),
                                        in: RoundedRectangle(cornerRadius: 8))
                        }
                    }
                }

                let related = self.relatedFindings(for: host)
                if !related.isEmpty {
                    VStack(alignment: .leading, spacing: 6) {
                        Text("Constats liés")
                            .font(.caption2.weight(.semibold))
                            .foregroundStyle(.secondary)
                        ForEach(related.prefix(4)) { finding in
                            HealthFindingCompactRow(finding: finding)
                        }
                    }
                }
            }
        }
    }

    private func sampledAccessory(_ sampled: Date?) -> AnyView? {
        guard let sampled else { return nil }
        return AnyView(Text("relevé \(Format.ago(sampled))")
            .font(.caption2)
            .foregroundStyle(.secondary))
    }

    private func peakTile(_ title: String, _ peak: Double?, current: Int) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(title)
                .font(.caption2)
                .foregroundStyle(.secondary)
                .lineLimit(1)
            HStack(alignment: .firstTextBaseline, spacing: 4) {
                Text(peak.map { Format.number($0, digits: 0) } ?? Format.placeholder)
                    .font(.system(.callout, design: .rounded, weight: .semibold))
                    .monospacedDigit()
                Text("courant \(current)")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.vertical, 8)
        .padding(.horizontal, 10)
        .background(.quaternary.opacity(0.35), in: RoundedRectangle(cornerRadius: 10))
    }

    private func suspectRow(_ process: HealthProcess) -> some View {
        HStack(spacing: 8) {
            Text("PID \(process.pid)")
                .font(.caption2.monospaced())
                .foregroundStyle(.secondary)
                .frame(width: 62, alignment: .leading)
            Text(process.comm)
                .font(.caption.weight(.medium))
                .lineLimit(1)
            Spacer(minLength: 4)
            if !process.wchan.isEmpty {
                Text(process.wchan)
                    .font(.caption2.monospaced())
                    .foregroundStyle(.tertiary)
                    .lineLimit(1)
            }
            Text(Format.duration(process.etimes))
                .font(.caption2.monospacedDigit())
                .foregroundStyle(waitColor(process.etimes))
            Text("← \(process.ppid)")
                .font(.caption2.monospaced())
                .foregroundStyle(.tertiary)
        }
        .padding(.vertical, 4)
        .padding(.horizontal, 8)
        .background(.quaternary.opacity(0.35), in: RoundedRectangle(cornerRadius: 8))
    }

    /// Un processus bloqué depuis dix minutes n'a pas la même urgence qu'un
    /// processus bloqué depuis deux secondes.
    private func waitColor(_ seconds: Double) -> Color {
        if seconds >= 600 { return Palette.danger }
        if seconds >= 60 { return Palette.warn }
        return .primary
    }

    private func relatedFindings(for host: HealthProcessHost) -> [HealthFinding] {
        (history + mountFindings).filter { $0.hostID == host.hostID }
    }

    // MARK: - Historique des freezes

    private var historySection: some View {
        SectionBox("Historique des freezes", symbol: "clock.arrow.circlepath",
                   accessory: AnyView(FilterChip(title: includeHistory ? "historique inclus" : "historique masqué",
                                                 isOn: includeHistory) {
                       includeHistory.toggle()
                   })) {
            if history.isEmpty {
                Text("Aucun constat processus sur 30 jours.")
                    .font(.footnote)
                    .foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, minHeight: 70)
            } else {
                VStack(alignment: .leading, spacing: 8) {
                    ForEach(history) { finding in
                        HealthFindingCompactRow(finding: finding,
                                                correlated: mountFindings.contains {
                                                    $0.hostID == finding.hostID
                                                })
                    }
                }
            }
        }
    }

    // MARK: - Chargement

    private func loadAll() async {
        await loadProcesses()
        await loadHistory()
        await loadMountFindings()
    }

    private func loadProcesses() async {
        guard let client = session.client else { return }
        state.begin()
        do {
            state = .loaded(try await client.get("/monitoring/health/processes"))
            refreshError = nil
        } catch let error as APIError {
            if error.kind == .unauthorized { session.handleUnauthorized() }
            if !error.isCancellation {
                if state.value != nil { refreshError = error } else { state = .failed(error) }
            }
        } catch {
            if state.value != nil { refreshError = APIError.transport(error) }
            else { state = .failed(APIError.transport(error)) }
        }
    }

    private func loadHistory() async {
        guard let client = session.client else { return }
        do {
            let page: HealthFindingsPage = try await client.get(
                "/monitoring/health/findings",
                query: ["family": "process",
                        "active": includeHistory ? "false" : "true",
                        "days": "30",
                        "limit": "60"])
            history = page.findings
        } catch {
            history = []
        }
    }

    /// Constats montage actifs : un processus en D sur un hôte dont un montage
    /// est KO n'est probablement pas un hasard.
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

// MARK: - Ligne compacte d'un constat

/// Ligne de constat réutilisée par les onglets Processus et Montages : sévérité,
/// titre, état, occurrences et récence.
struct HealthFindingCompactRow: View {
    let finding: HealthFinding
    var correlated: Bool = false

    var body: some View {
        HStack(spacing: 8) {
            Image(systemName: finding.severity.symbol)
                .font(.caption)
                .foregroundStyle(finding.severity.color)
            VStack(alignment: .leading, spacing: 1) {
                Text(finding.title)
                    .font(.caption)
                    .lineLimit(1)
                HStack(spacing: 6) {
                    if finding.isAcknowledged {
                        Text("acquitté")
                    }
                    if !finding.isActive {
                        Text("résolu")
                    }
                    if correlated {
                        Label("corrélation montage", systemImage: "link")
                    }
                    Text("×\(finding.count) · vu \(Format.ago(finding.lastSeen))")
                }
                .font(.caption2)
                .foregroundStyle(.secondary)
                .lineLimit(1)
            }
            Spacer(minLength: 0)
        }
        .padding(.vertical, 5)
        .padding(.horizontal, 8)
        .background(.quaternary.opacity(0.3), in: RoundedRectangle(cornerRadius: 8))
        .accessibilityElement(children: .combine)
    }
}
