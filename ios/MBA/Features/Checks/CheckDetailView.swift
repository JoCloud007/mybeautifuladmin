import SwiftUI

/// La fiche d'un check : son historique 24 h en bandes colorées par cible, et
/// ses six derniers résultats.
///
/// L'historique arrive de `GET /checks/{id}/history?range=24h` et se recharge
/// au `.task` et au tirage vers le bas — pas de minuteur.
struct CheckDetailView: View {
    let check: Check
    var onRun: () async -> Void = {}
    var onAck: () async -> Void = {}
    var onEdit: (() -> Void)? = nil

    @Environment(SessionStore.self) private var session

    @State private var history: Loadable<CheckHistoryResponse> = .idle
    /// Fin de fenêtre figée au chargement : les bandes ne glissent pas à chaque
    /// rendu, seulement à chaque rafraîchissement.
    @State private var windowEnd: Date = .now

    private var windowStart: Date { windowEnd.addingTimeInterval(-86_400) }

    var body: some View {
        ScrollView {
            LazyVStack(alignment: .leading, spacing: Metrics.sectionSpacing) {
                summary
                command
                historySection
                resultsSection
                actions
            }
            .padding(.horizontal)
            .padding(.bottom, Metrics.sectionSpacing)
        }
        .background(Color(.systemGroupedBackground))
        .navigationTitle(check.name)
        .navigationBarTitleDisplayMode(.inline)
        .refreshable { await load() }
        .task { await load() }
    }

    // MARK: - Synthèse

    private var summary: some View {
        SectionBox {
            VStack(alignment: .leading, spacing: 10) {
                HStack(spacing: 6) {
                    StatusBadge(text: check.state.shortLabel, color: check.state.color)
                    TagChip(text: CheckFamily.label(check.family))
                    TagChip(text: check.isBuiltin ? "intégré" : "perso",
                            symbol: check.isBuiltin ? "checkmark.shield" : "pencil")
                    if !check.enabled {
                        StatusBadge(text: "désactivé", color: Palette.idle, symbol: "pause.fill")
                    }
                    Spacer(minLength: 0)
                }

                Divider()

                LabeledValue(label: "Cibles", value: check.targetsSummary)
                LabeledValue(label: "Intervalle", value: check.intervalText)
                LabeledValue(label: "Timeout",
                             value: "\(Format.integer(check.timeoutS)) s")
                LabeledValue(label: "Notifications",
                             value: check.notify ? "sur transition d'état" : "jamais")
                if let created = check.createdAt {
                    LabeledValue(label: "Créé le", value: Format.fullDate(created))
                }
                LabeledValue(label: "Regex → WARN",
                             value: check.warnPattern, monospaced: true)
                LabeledValue(label: "Regex → CRIT",
                             value: check.critPattern, monospaced: true)
            }
        }
    }

    @ViewBuilder
    private var command: some View {
        // Un intégré porte des paramètres JSON, pas une commande SSH : on ne
        // montre la ligne qu'aux checks personnalisés, comme le web.
        if !check.isBuiltin {
            SectionBox("Commande SSH", symbol: "terminal") {
                Text(check.command ?? Format.placeholder)
                    .font(.caption.monospaced())
                    .foregroundStyle(.secondary)
                    .textSelection(.enabled)
                    .fixedSize(horizontal: false, vertical: true)
                    .frame(maxWidth: .infinity, alignment: .leading)
                Text("Code de sortie : 0 = OK · 1 = avertissement · 2 = critique.")
                    .font(.caption2)
                    .foregroundStyle(.tertiary)
            }
        }
    }

    // MARK: - Historique 24 h

    @ViewBuilder
    private var historySection: some View {
        SectionBox("Historique · 24 h", symbol: "chart.bar") {
            switch history {
            case .idle, .loading:
                ProgressView()
                    .frame(maxWidth: .infinity, minHeight: 60)
            case .failed(let error):
                Text(error.message)
                    .font(.caption)
                    .foregroundStyle(.secondary)
            case .loaded(let response):
                let bands = makeBands(from: response)
                if bands.isEmpty {
                    Text("Pas encore d'historique sur 24 h.")
                        .font(.callout)
                        .foregroundStyle(.secondary)
                } else {
                    VStack(alignment: .leading, spacing: 10) {
                        ForEach(bands) { band in
                            HistoryBand(label: band.label, points: band.points,
                                        start: windowStart, end: windowEnd)
                        }

                        Divider()

                        HStack(spacing: 6) {
                            ForEach([CheckState.ok, .warning, .critical, .unknown], id: \.self) { state in
                                StatusBadge(text: state.shortLabel, color: state.color)
                            }
                            Spacer(minLength: 0)
                        }

                        HStack {
                            Text("il y a 24 h")
                            Spacer()
                            Text("maintenant")
                        }
                        .font(.caption2)
                        .foregroundStyle(.tertiary)
                    }
                }
            }
        }
    }

    /// Bandes par `result_key`, dans l'ordre d'apparition, huit au plus —
    /// comme la console web.
    private func makeBands(from response: CheckHistoryResponse) -> [Band] {
        var order: [String] = []
        var byKey: [String: [CheckHistoryResponse.Point]] = [:]
        for point in response.history {
            if byKey[point.resultKey] == nil { order.append(point.resultKey) }
            byKey[point.resultKey, default: []].append(point)
        }
        return order.prefix(8).map { key in
            Band(key: key, label: label(for: key), points: byKey[key] ?? [])
        }
    }

    private func label(for resultKey: String) -> String {
        if resultKey == "all" { return "Toutes les cibles" }
        return check.results.first { $0.resultKey == resultKey }?.hostName ?? resultKey
    }

    // MARK: - Derniers résultats

    @ViewBuilder
    private var resultsSection: some View {
        SectionBox("Derniers résultats", symbol: "list.bullet.rectangle") {
            let results = check.results
                .sorted { ($0.time ?? .distantPast) > ($1.time ?? .distantPast) }
                .prefix(6)
            if results.isEmpty {
                Text("Ce check ne s'est pas encore exécuté.")
                    .font(.callout)
                    .foregroundStyle(.secondary)
            } else {
                VStack(alignment: .leading, spacing: 12) {
                    ForEach(results) { result in
                        CheckResultRow(result: result)
                        if result.id != results.last?.id { Divider() }
                    }
                }
            }
        }
    }

    // MARK: - Commandes

    @ViewBuilder
    private var actions: some View {
        SectionBox {
            VStack(spacing: 10) {
                Button {
                    Task {
                        await onRun()
                        await load()
                    }
                } label: {
                    Label("Exécuter maintenant", systemImage: "play.fill")
                        .frame(maxWidth: .infinity)
                }
                .buttonStyle(.borderedProminent)

                if check.state == .warning || check.state == .critical {
                    Button {
                        Task {
                            await onAck()
                            await load()
                        }
                    } label: {
                        Label("Acquitter", systemImage: "bell.slash")
                            .frame(maxWidth: .infinity)
                    }
                    .buttonStyle(.bordered)
                    .tint(Palette.warn)
                }

                if let onEdit {
                    Button {
                        onEdit()
                    } label: {
                        Label("Modifier", systemImage: "pencil")
                            .frame(maxWidth: .infinity)
                    }
                    .buttonStyle(.bordered)
                }
            }
        }
    }

    // MARK: - Données

    private func load() async {
        guard let client = session.client else { return }
        history.begin()
        windowEnd = .now
        do {
            history = .loaded(try await client.get("/checks/\(check.id)/history",
                                                   query: ["range": "24h"]))
        } catch let error as APIError {
            if error.kind == .unauthorized { session.handleUnauthorized() }
            if !error.isCancellation { history = .failed(error) }
        } catch {
            history = .failed(APIError.transport(error))
        }
    }
}

// MARK: - Bande d'historique

/// Une bande de l'historique : les points d'une même cible (`result_key`).
private struct Band: Identifiable {
    let key: String
    let label: String
    let points: [CheckHistoryResponse.Point]

    var id: String { key }
}

/// Une bande par cible : chaque créneau de la fenêtre prend la couleur du pire
/// état observé, sans données il reste neutre.
private struct HistoryBand: View {
    let label: String
    let points: [CheckHistoryResponse.Point]
    let start: Date
    let end: Date

    private static let cellCount = 60

    private var cells: [CheckState?] {
        var cells: [CheckState?] = Array(repeating: nil, count: Self.cellCount)
        let span = max(end.timeIntervalSince(start), 1)
        let startEpoch = start.timeIntervalSince1970
        for point in points {
            let ratio = (point.t - startEpoch) / span
            let index = min(max(Int(ratio * Double(Self.cellCount)), 0), Self.cellCount - 1)
            if let current = cells[index] {
                // severityOrder croissant : le plus petit reste (critique d'abord).
                cells[index] = current.severityOrder <= point.state.severityOrder
                    ? current : point.state
            } else {
                cells[index] = point.state
            }
        }
        return cells
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(label)
                .font(.caption2)
                .foregroundStyle(.secondary)
                .lineLimit(1)

            HStack(spacing: 1) {
                ForEach(Array(cells.enumerated()), id: \.offset) { _, state in
                    Rectangle()
                        .fill(state?.color ?? Color.secondary.opacity(0.15))
                        .frame(maxWidth: .infinity)
                }
            }
            .frame(height: 14)
            .clipShape(RoundedRectangle(cornerRadius: 4))
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("\(label) : historique sur 24 heures")
    }
}

// MARK: - Résultat

private struct CheckResultRow: View {
    let result: CheckResult

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 6) {
                StatusBadge(text: result.state.shortLabel, color: result.state.color)
                Text(result.hostName ?? "Toutes les cibles")
                    .font(.caption.weight(.medium))
                    .lineLimit(1)
                Spacer(minLength: 4)
                Text(Format.ago(result.time))
                    .font(.caption2)
                    .foregroundStyle(.tertiary)
            }

            Text(result.output.isEmpty ? Format.placeholder : result.output)
                .font(.caption.monospaced())
                .foregroundStyle(.secondary)
                .lineLimit(2)
                .textSelection(.enabled)
                .fixedSize(horizontal: false, vertical: true)

            HStack(spacing: 4) {
                Text("durée \(Format.milliseconds(result.durationMS))")
                Text("· \(Format.dateTime(result.time))")
            }
            .font(.caption2)
            .foregroundStyle(.tertiary)
        }
    }
}
