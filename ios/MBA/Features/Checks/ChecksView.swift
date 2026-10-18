import SwiftUI

/// Écran « Contrôles » : les checks façon Nagios, du pire état au meilleur.
///
/// La liste reprend le découpage de la console web : un bandeau de comptes
/// (OK / WARN / CRIT / UNKN / total), les chips de famille, puis chaque check
/// avec son état, ses tags, ses cibles et la sortie de sa dernière exécution.
/// Tout se recharge au `.task` et au tirage vers le bas — jamais de minuteur.
struct ChecksView: View {
    @Environment(SessionStore.self) private var session

    @State private var state: Loadable<CheckListResponse> = .idle
    @State private var family: String?
    @State private var hosts: [Host] = []
    @State private var runner = ActionRunner()
    @State private var isCreating = false
    @State private var editing: Check?

    var body: some View {
        List {
            if let error = state.error, state.value != nil {
                InlineErrorBanner(error: error) { Task { await load() } }
                    .listRowBackground(Color.clear)
            }

            if let list = state.value {
                summarySection(list)
                familyChips(list)

                let visible = visibleChecks(in: list)
                if visible.isEmpty {
                    emptySection
                } else {
                    Section {
                        ForEach(visible) { check in checkRow(check) }
                    } header: {
                        Text("Checks · \(visible.count)")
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
        .navigationTitle("Contrôles")
        .refreshable {
            await load()
            await loadHosts()
        }
        .task {
            await load()
            await loadHosts()
        }
        .toolbar {
            ToolbarItem(placement: .topBarTrailing) {
                Button("Nouveau check", systemImage: "plus") { isCreating = true }
            }
        }
        .sheet(isPresented: $isCreating) {
            CheckEditor(hosts: hosts) { draft in
                guard let client = session.client else { return }
                let _: JSONValue = try await client.post("/checks", body: draft)
                await load()
            }
        }
        .sheet(item: $editing) { check in
            CheckEditor(check: check, hosts: hosts) { draft in
                guard let client = session.client else { return }
                let _: JSONValue = try await client.patch("/checks/\(check.id)", body: draft)
                await load()
            }
        }
        .navigationDestination(for: Check.self) { check in
            CheckDetailView(
                check: check,
                onRun: { await run(check) },
                onAck: { await ack(check) },
                onEdit: check.isBuiltin ? nil : { editing = check })
        }
        .actionResult(runner)
    }

    // MARK: - Synthèse

    private func summarySection(_ list: CheckListResponse) -> some View {
        let builtins = list.checks.filter(\.isBuiltin).count
        return Section {
            LazyVGrid(columns: [GridItem(.flexible(), spacing: 10),
                                GridItem(.flexible(), spacing: 10)], spacing: 10) {
                StatTile(value: "\(list.summary.ok)", label: "OK",
                         symbol: "checkmark.circle.fill", tint: Palette.ok)
                StatTile(value: "\(list.summary.warning)", label: "WARN",
                         symbol: "exclamationmark.triangle.fill",
                         tint: list.summary.warning > 0 ? Palette.warn : Palette.idle)
                StatTile(value: "\(list.summary.critical)", label: "CRIT",
                         symbol: "xmark.octagon.fill",
                         tint: list.summary.critical > 0 ? Palette.danger : Palette.idle)
                StatTile(value: "\(list.summary.unknown)", label: "UNKN",
                         symbol: "questionmark.circle", tint: Palette.idle)
                StatTile(value: "\(list.checks.count)", label: "Total",
                         symbol: "list.bullet.rectangle.portrait", tint: .accentColor)
            }

            Text("\(builtins) intégrés · \(list.checks.count - builtins) personnalisés")
                .font(.caption)
                .foregroundStyle(.secondary)
                .frame(maxWidth: .infinity, alignment: .leading)
        }
        .listRowBackground(Color.clear)
    }

    private func familyChips(_ list: CheckListResponse) -> some View {
        let counts = Dictionary(grouping: list.checks, by: \.family).mapValues(\.count)
        let known = CheckFamily.ordered.filter { counts[$0.key] != nil }
        let extras = counts.keys
            .filter { key in !CheckFamily.ordered.contains { $0.key == key } }
            .sorted()
            .map { CheckFamily.Entry(key: $0, label: $0) }

        return Section {
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 6) {
                    FamilyChip(text: "Toutes", count: list.checks.count, isSelected: family == nil) {
                        family = nil
                    }
                    ForEach(known + extras) { entry in
                        FamilyChip(text: entry.label, count: counts[entry.key] ?? 0,
                                   isSelected: family == entry.key) {
                            family = family == entry.key ? nil : entry.key
                        }
                    }
                }
                .padding(.vertical, 2)
            }
        }
        .listRowInsets(EdgeInsets(top: 2, leading: 12, bottom: 2, trailing: 12))
        .listRowBackground(Color.clear)
    }

    private var emptySection: some View {
        Section {
            EmptyState(
                title: family == nil ? "Aucun check" : "Aucun check dans cette famille",
                message: family == nil
                    ? "Les checks intégrés (montages, processus, sauvegardes, journal…) sont créés au démarrage de l'API. Tu peux aussi créer les tiens : une commande SSH, un intervalle, des seuils."
                    : "Aucun check ne porte la famille « \(CheckFamily.label(family ?? "")) » pour l'instant.",
                symbol: "stethoscope",
                actionTitle: family == nil ? "Créer un check" : nil,
                action: family == nil ? { isCreating = true } : nil)
                .listRowBackground(Color.clear)
        }
    }

    // MARK: - Lignes

    private func checkRow(_ check: Check) -> some View {
        NavigationLink(value: check) {
            CheckRow(check: check)
        }
        .swipeActions(edge: .leading) {
            Button("Exécuter", systemImage: "play.fill") {
                Task { await run(check) }
            }
            .tint(.accentColor)
            if check.state == .warning || check.state == .critical {
                Button("Acquitter", systemImage: "bell.slash") {
                    Task { await ack(check) }
                }
                .tint(Palette.warn)
            }
        }
        .swipeActions(edge: .trailing) {
            if !check.isBuiltin {
                Button("Supprimer", systemImage: "trash", role: .destructive) {
                    confirmDelete(check)
                }
                Button("Modifier", systemImage: "pencil") {
                    editing = check
                }
                .tint(.accentColor)
            }
            Button(check.enabled ? "Désactiver" : "Activer",
                   systemImage: check.enabled ? "pause" : "power") {
                Task { await toggle(check) }
            }
            .tint(check.enabled ? Palette.warn : Palette.ok)
        }
        .contextMenu {
            Button("Exécuter", systemImage: "play.fill") { Task { await run(check) } }
            if check.state == .warning || check.state == .critical {
                Button("Acquitter", systemImage: "bell.slash") { Task { await ack(check) } }
            }
            if !check.isBuiltin {
                Button("Modifier", systemImage: "pencil") { editing = check }
                Button("Supprimer", systemImage: "trash", role: .destructive) { confirmDelete(check) }
            }
            Button(check.enabled ? "Désactiver" : "Activer",
                   systemImage: check.enabled ? "pause" : "power") {
                Task { await toggle(check) }
            }
        }
    }

    // MARK: - Actions

    private func run(_ check: Check) async {
        await runner.run("Check exécuté") { [client = session.client] in
            guard let client else { return nil }
            let response: CheckRunResponse = try await client.post("/checks/\(check.id)/run")
            guard let worst = response.results.first else { return "Aucun résultat." }
            return "\(worst.state.shortLabel) · \(worst.output.prefix(200))"
        }
        await load()
    }

    private func ack(_ check: Check) async {
        await runner.run("Check acquitté") { [client = session.client] in
            guard let client else { return nil }
            let response: CheckAckResponse = try await client.post("/checks/\(check.id)/ack")
            return "Silence de \(Format.duration(response.hours * 3600)) sur « \(response.acked) »."
        }
        await load()
    }

    private func toggle(_ check: Check) async {
        let enabling = !check.enabled
        await runner.run(enabling ? "Check activé" : "Check désactivé") { [client = session.client] in
            guard let client else { return nil }
            let _: JSONValue = try await client.patch("/checks/\(check.id)",
                                                      body: CheckDraft(enabled: enabling))
            return enabling
                ? "« \(check.name) » repartira à son prochain intervalle."
                : "« \(check.name) » n'est plus exécuté tant qu'il est désactivé."
        }
        await load()
    }

    private func confirmDelete(_ check: Check) {
        runner.confirm(
            "Supprimer « \(check.name) » ?",
            message: "Le check personnalisé et son historique de résultats sont retirés définitivement.",
            confirmLabel: "Supprimer"
        ) { [client = session.client] in
            guard let client else { return nil }
            try await client.delete("/checks/\(check.id)")
            return "Check supprimé."
        }
        Task { await load() }
    }

    // MARK: - Données

    private func visibleChecks(in list: CheckListResponse) -> [Check] {
        let checks = family == nil ? list.checks : list.checks.filter { $0.family == family }
        // Pire état d'abord, comme le tri serveur — refait côté client pour que
        // le filtre de famille ne le défasse pas.
        return checks.sorted {
            if $0.state.severityOrder != $1.state.severityOrder {
                return $0.state.severityOrder < $1.state.severityOrder
            }
            return $0.name.lowercased() < $1.name.lowercased()
        }
    }

    private func load() async {
        guard let client = session.client else { return }
        state.begin()
        do {
            state = .loaded(try await client.get("/checks"))
        } catch let error as APIError {
            if error.kind == .unauthorized { session.handleUnauthorized() }
            if !error.isCancellation { state = .failed(error) }
        } catch {
            state = .failed(APIError.transport(error))
        }
    }

    private func loadHosts() async {
        guard let client = session.client else { return }
        hosts = (try? await client.get("/hosts")) ?? []
    }
}

// MARK: - Vocabulaire des checks

extension CheckState {
    /// Code court façon Nagios, identique à la console web : OK / WARN / CRIT / UNKN.
    var shortLabel: String {
        switch self {
        case .ok: "OK"
        case .warning: "WARN"
        case .critical: "CRIT"
        case .unknown: "UNKN"
        }
    }
}

/// Familles d'affichage et leurs libellés français, dans l'ordre de la console web.
enum CheckFamily {
    struct Entry: Identifiable, Hashable {
        let key: String
        let label: String
        var id: String { key }
    }

    static let ordered: [Entry] = [
        Entry(key: "mount", label: "Montages"), Entry(key: "process", label: "Processus"),
        Entry(key: "backup", label: "Sauvegardes"), Entry(key: "log", label: "Journal"),
        Entry(key: "service", label: "Services"), Entry(key: "disk", label: "Disques"),
        Entry(key: "network", label: "Réseau"), Entry(key: "material", label: "Matériel"),
        Entry(key: "ups", label: "Onduleurs"), Entry(key: "custom", label: "Perso"),
    ]

    static func label(_ key: String) -> String {
        ordered.first { $0.key == key }?.label ?? key
    }
}

extension Check {
    /// Cibles visibles : « tout le parc » pour un check personnalisé global,
    /// sinon les noms d'hôtes des résultats — comme la colonne « Hôte(s) » du web.
    var targetsSummary: String {
        if !isBuiltin && hostMode == "all" { return "tout le parc" }
        let names = results.map { $0.hostName ?? Format.placeholder }
        return names.isEmpty ? hostModeLabel : names.joined(separator: ", ")
    }
}

// MARK: - Ligne de check

private struct CheckRow: View {
    let check: Check

    var body: some View {
        HStack(spacing: 10) {
            LeadingAccent(color: check.state.color)

            VStack(alignment: .leading, spacing: 4) {
                HStack(spacing: 6) {
                    StatusBadge(text: check.state.shortLabel, color: check.state.color)
                    Text(check.name)
                        .font(.subheadline.weight(.medium))
                        .lineLimit(1)
                }

                HStack(spacing: 5) {
                    TagChip(text: CheckFamily.label(check.family))
                    TagChip(text: check.isBuiltin ? "intégré" : "perso",
                            symbol: check.isBuiltin ? "checkmark.shield" : "pencil")
                    TagChip(text: "toutes les \(check.intervalText)", symbol: "clock")
                }

                Text(check.targetsSummary)
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .truncationMode(.middle)

                Text(outputText)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .truncationMode(.tail)

                HStack(spacing: 4) {
                    Text(Format.ago(worst?.time))
                    if worst?.durationMS != nil {
                        Text("· \(Format.milliseconds(worst?.durationMS))")
                    }
                }
                .font(.caption2)
                .foregroundStyle(.tertiary)
            }
        }
        .padding(.vertical, 2)
        .opacity(check.enabled ? 1 : 0.5)
        .accessibilityElement(children: .combine)
    }

    /// Pire résultat : la liste API est déjà triée du pire au meilleur.
    private var worst: CheckResult? { check.results.first }

    private var outputText: String {
        guard let output = worst?.output, !output.isEmpty else { return "pas encore exécuté" }
        return output
    }
}

// MARK: - Chip de famille

private struct FamilyChip: View {
    let text: String
    let count: Int
    let isSelected: Bool
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            HStack(spacing: 4) {
                Text(text)
                Text("\(count)")
                    .foregroundStyle(isSelected ? Color.accentColor.opacity(0.7) : Color.secondary)
            }
            .font(.caption2.weight(.medium))
            .foregroundStyle(isSelected ? Color.accentColor : Color.secondary)
            .padding(.horizontal, 10)
            .padding(.vertical, 5)
            .background(isSelected ? Color.accentColor.opacity(0.14) : Color.secondary.opacity(0.12),
                        in: Capsule())
        }
        .buttonStyle(.plain)
        .accessibilityLabel("\(text) : \(count)")
    }
}
