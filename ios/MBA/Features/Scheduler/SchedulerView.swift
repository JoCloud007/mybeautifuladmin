import SwiftUI

/// Planificateur : les tâches récurrentes que MBA exécute sur le parc.
///
/// L'écran répond à trois questions — qu'est-ce qui va se déclencher, qu'est-ce
/// qui a échoué la dernière fois, et qu'est-ce qui ne vise plus rien.
struct SchedulerView: View {
    @Environment(SessionStore.self) private var session

    @State private var state: Loadable<ScheduleList> = .idle
    @State private var search = ""
    @State private var runner = ActionRunner()
    @State private var editor: EditorMode?

    /// Création ou modification : les deux passent par le même formulaire.
    private enum EditorMode: Identifiable {
        case create
        case edit(Schedule)

        var id: String {
            switch self {
            case .create: "create"
            case .edit(let schedule): "edit-\(schedule.id)"
            }
        }

        var schedule: Schedule? {
            if case .edit(let schedule) = self { return schedule }
            return nil
        }
    }

    var body: some View {
        List {
            if let error = state.error, state.value != nil {
                InlineErrorBanner(error: error) { Task { await load() } }
                    .listRowBackground(Color.clear)
            }

            if let list = state.value {
                let visible = list.schedules.filter { $0.matches(normalizedSearch) }

                if !list.schedules.isEmpty {
                    summarySection(list)
                }

                if visible.isEmpty {
                    Section {
                        EmptyState(
                            title: list.schedules.isEmpty ? "Aucune planification" : "Aucun résultat",
                            message: list.schedules.isEmpty
                                ? "Programme une mise à jour nocturne, un redémarrage hebdomadaire ou une purge Docker — MBA s'en charge et journalise chaque exécution."
                                : "Aucune planification ne correspond à « \(search) ».",
                            symbol: "calendar.badge.clock",
                            actionTitle: list.schedules.isEmpty ? "Créer une planification" : nil,
                            action: list.schedules.isEmpty ? { editor = .create } : nil)
                            .listRowBackground(Color.clear)
                    }
                } else {
                    let active = visible.filter(\.enabled)
                    let paused = visible.filter { !$0.enabled }

                    if !active.isEmpty {
                        Section("Actives · \(active.count)") {
                            ForEach(active) { schedule in
                                row(schedule, timezone: list.timezone)
                            }
                        }
                    }
                    if !paused.isEmpty {
                        Section("Suspendues · \(paused.count)") {
                            ForEach(paused) { schedule in
                                row(schedule, timezone: list.timezone)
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
        .navigationTitle("Planificateur")
        .searchable(text: $search, prompt: "Nom, cible, expression")
        .refreshable { await load() }
        .task { await load() }
        .toolbar {
            ToolbarItem(placement: .topBarTrailing) {
                Button("Nouvelle planification", systemImage: "plus") { editor = .create }
            }
        }
        .sheet(item: $editor) { mode in
            ScheduleEditor(existing: mode.schedule,
                           onSave: { draft in try await save(draft, existing: mode.schedule) })
        }
        .navigationDestination(for: Schedule.self) { schedule in
            ScheduleDetailView(
                schedule: schedule,
                timezone: state.value?.timezone ?? "UTC",
                onRun: { await run(schedule) },
                onToggle: { await toggle(schedule) },
                onDelete: { await delete(schedule) },
                onEdit: { editor = .edit(schedule) })
        }
        .actionResult(runner)
    }

    private func row(_ schedule: Schedule, timezone: String) -> some View {
        NavigationLink(value: schedule) {
            ScheduleRow(schedule: schedule)
        }
        .swipeActions(edge: .trailing) {
            Button("Supprimer", systemImage: "trash", role: .destructive) {
                confirmDelete(schedule)
            }
            Button(schedule.enabled ? "Suspendre" : "Activer",
                   systemImage: schedule.enabled ? "pause" : "play") {
                Task { await toggle(schedule) }
            }
            .tint(schedule.enabled ? Palette.warn : Palette.ok)
            Button("Modifier", systemImage: "pencil") {
                editor = .edit(schedule)
            }
            .tint(.accentColor)
        }
        .swipeActions(edge: .leading) {
            Button("Exécuter", systemImage: "play.fill") {
                confirmRun(schedule)
            }
            .tint(.accentColor)
        }
    }

    // MARK: - Synthèse

    private func summarySection(_ list: ScheduleList) -> some View {
        let active = list.schedules.filter(\.enabled)
        let failing = list.schedules.filter(\.lastFailed)
        let orphans = list.schedules.filter(\.hasNoTarget)
        let next = active.compactMap(\.nextRun).min()

        return Section {
            VStack(spacing: Metrics.spacing) {
                LazyVGrid(columns: [GridItem(.flexible(), spacing: 10),
                                    GridItem(.flexible(), spacing: 10)], spacing: 10) {
                    StatTile(value: "\(active.count)", label: "Actives",
                             symbol: "calendar.badge.clock", tint: Palette.ok,
                             trailing: "/ \(list.schedules.count)")
                    StatTile(value: "\(failing.count)", label: "En échec",
                             symbol: "xmark.octagon",
                             tint: failing.isEmpty ? Palette.ok : Palette.danger)
                }

                if let next {
                    Label("Prochaine exécution \(ScheduleCountdown.label(for: next)) · \(Format.dateTime(next))",
                          systemImage: "clock")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }

                if !orphans.isEmpty {
                    // Une planification active qui ne vise plus rien ne lèvera
                    // aucune erreur : elle se contentera de ne jamais rien faire.
                    Label("\(Format.plural(orphans.count, "planification")) active\(orphans.count > 1 ? "s" : "") ne vise aucune machine.",
                          systemImage: "exclamationmark.triangle.fill")
                        .font(.caption)
                        .foregroundStyle(Palette.warn)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
            }
            .listRowInsets(EdgeInsets(top: 8, leading: 16, bottom: 8, trailing: 16))
        } footer: {
            Text("Les expressions cron sont interprétées dans le fuseau \(list.timezone).")
        }
        .listRowBackground(Color.clear)
    }

    // MARK: - Actions

    private func confirmRun(_ schedule: Schedule) {
        runner.confirm(
            "Exécuter « \(schedule.name) » ?",
            message: "\(schedule.scheduleAction.label) sur \(schedule.targetSummary), tout de suite.\n\nLa prochaine échéance planifiée est recalculée après l'exécution.",
            confirmLabel: "Exécuter",
            isDestructive: schedule.scheduleAction.isDisruptive
        ) { [client = session.client] in
            guard let client else { return nil }
            let response = try await client.perform("/schedules/\(schedule.id)/run")
            let status = response["status"]?.stringValue ?? "?"
            let output = response["output"]?.stringValue
            let verdict = switch status {
            case "success": "Exécution réussie."
            case "partial": "Exécution partielle : certaines cibles ont échoué."
            default: "Exécution en échec."
            }
            guard let output, !output.isEmpty else { return verdict }
            return "\(verdict)\n\n\(output.prefix(600))"
        }
    }

    private func confirmDelete(_ schedule: Schedule) {
        runner.confirm(
            "Supprimer « \(schedule.name) » ?",
            message: "La planification est retirée définitivement. Les exécutions déjà journalisées sont conservées.",
            confirmLabel: "Supprimer"
        ) { [client = session.client] in
            guard let client else { return nil }
            try await client.delete("/schedules/\(schedule.id)")
            return "Planification supprimée."
        }
    }

    private func run(_ schedule: Schedule) async {
        confirmRun(schedule)
    }

    private func toggle(_ schedule: Schedule) async {
        guard let client = session.client else { return }
        let enabling = !schedule.enabled
        await runner.run(enabling ? "Planification activée" : "Planification suspendue") {
            let _: Schedule = try await client.patch("/schedules/\(schedule.id)",
                                                     body: SchedulePatch(enabled: enabling))
            return enabling
                ? "« \(schedule.name) » reprendra à la prochaine échéance."
                : "« \(schedule.name) » ne se déclenchera plus tant qu'elle est suspendue."
        }
        await load()
    }

    private func delete(_ schedule: Schedule) async {
        confirmDelete(schedule)
    }

    /// Création (`POST`) ou modification (`PATCH` avec le patch complet).
    private func save(_ draft: ScheduleDraft, existing: Schedule?) async throws {
        guard let client = session.client else { return }
        if let existing {
            let _: Schedule = try await client.patch("/schedules/\(existing.id)",
                                                     body: draft.patch)
        } else {
            let _: Schedule = try await client.post("/schedules", body: draft.payload)
        }
        await load()
    }

    // MARK: - Réseau

    private var normalizedSearch: String {
        search.trimmingCharacters(in: .whitespaces).lowercased()
    }

    private func load() async {
        guard let client = session.client else { return }
        state.begin()
        do {
            state = .loaded(try await client.get("/schedules"))
        } catch let error as APIError {
            if error.kind == .unauthorized { session.handleUnauthorized() }
            if !error.isCancellation { state = .failed(error) }
        } catch {
            state = .failed(APIError.transport(error))
        }
    }
}

// MARK: - Ligne

private struct ScheduleRow: View {
    let schedule: Schedule

    var body: some View {
        HStack(spacing: 10) {
            Image(systemName: schedule.scheduleAction.symbol)
                .foregroundStyle(schedule.enabled ? Color.accentColor : Color.secondary)
                .imageScale(.small)
                .frame(width: 22)

            VStack(alignment: .leading, spacing: 3) {
                HStack(spacing: 5) {
                    Text(schedule.name)
                        .font(.subheadline)
                        .lineLimit(1)
                    if schedule.running {
                        ProgressView().controlSize(.mini)
                    }
                }
                Text(schedule.summary ?? "\(schedule.scheduleAction.label) sur \(schedule.targetSummary)")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(2)

                HStack(spacing: 5) {
                    if schedule.hasNoTarget {
                        StatusBadge(text: "aucune cible", color: Palette.warn,
                                    symbol: "exclamationmark.triangle.fill")
                    } else if let status = schedule.lastStatus {
                        StatusBadge(text: statusLabel(status),
                                    color: Palette.serviceStatus(status),
                                    symbol: schedule.lastSucceeded
                                        ? "checkmark.circle.fill" : "exclamationmark.circle.fill")
                    }
                    if schedule.enabled, let next = schedule.nextRun {
                        Text(ScheduleCountdown.label(for: next))
                            .font(.caption2)
                            .foregroundStyle(.tertiary)
                    }
                }
            }

            Spacer(minLength: 4)
        }
        .padding(.vertical, 2)
        .opacity(schedule.enabled ? 1 : 0.55)
        .accessibilityElement(children: .combine)
    }

    private func statusLabel(_ status: String) -> String {
        switch status {
        case "success": "réussie"
        case "partial": "partielle"
        case "failed": "en échec"
        default: status
        }
    }
}

// MARK: - Détail

private struct ScheduleDetailView: View {
    let schedule: Schedule
    let timezone: String
    let onRun: () async -> Void
    let onToggle: () async -> Void
    let onDelete: () async -> Void
    let onEdit: () -> Void

    var body: some View {
        ScrollView {
            LazyVStack(alignment: .leading, spacing: Metrics.sectionSpacing) {
                SectionBox {
                    VStack(alignment: .leading, spacing: 10) {
                        HStack {
                            Label(schedule.scheduleAction.label,
                                  systemImage: schedule.scheduleAction.symbol)
                                .font(.subheadline.weight(.medium))
                            Spacer(minLength: 6)
                            StatusBadge(text: schedule.enabled ? "active" : "suspendue",
                                        color: schedule.enabled ? Palette.ok : Palette.idle,
                                        symbol: schedule.enabled ? "play.fill" : "pause.fill")
                        }
                        if let summary = schedule.summary {
                            Text(summary)
                                .font(.footnote)
                                .foregroundStyle(.secondary)
                                .fixedSize(horizontal: false, vertical: true)
                        }
                    }
                }

                SectionBox("Déclenchement", symbol: "calendar.badge.clock") {
                    VStack(spacing: 10) {
                        LabeledValue(label: "Expression", value: schedule.cron, monospaced: true)
                        if let preset = CronPreset.label(for: schedule.cron) {
                            LabeledValue(label: "Soit", value: preset)
                        }
                        LabeledValue(label: "Fuseau", value: timezone)
                        LabeledValue(label: "Prochaine",
                                     value: schedule.enabled
                                         ? "\(ScheduleCountdown.label(for: schedule.nextRun)) · \(Format.fullDate(schedule.nextRun))"
                                         : "suspendue")
                        LabeledValue(label: "Dernière", value: schedule.lastRun == nil
                                     ? "jamais exécutée"
                                     : "\(Format.fullDate(schedule.lastRun)) (\(Format.ago(schedule.lastRun)))")
                    }
                }

                if !schedule.params.isEmpty {
                    SectionBox("Paramètres", symbol: "slider.horizontal.3") {
                        VStack(spacing: 10) {
                            ForEach(schedule.paramLines) { entry in
                                LabeledValue(label: entry.label, value: entry.value, monospaced: true)
                            }
                        }
                    }
                }

                SectionBox("Cibles", symbol: "server.rack") {
                    VStack(alignment: .leading, spacing: 8) {
                        LabeledValue(label: "Portée", value: schedule.targetKind.label)
                        if schedule.targetNames.isEmpty {
                            Label(schedule.targetKind == .all
                                  ? "Tout le parc, aucune machine éligible pour l'instant."
                                  : "Aucune machine ne correspond — la planification ne fera rien.",
                                  systemImage: "exclamationmark.triangle.fill")
                                .font(.caption)
                                .foregroundStyle(Palette.warn)
                        } else {
                            ScrollView(.horizontal, showsIndicators: false) {
                                HStack(spacing: 6) {
                                    ForEach(schedule.targetNames, id: \.self) { name in
                                        TagChip(text: name, symbol: "server.rack")
                                    }
                                }
                            }
                            .scrollClipDisabled()
                        }
                    }
                }

                if let output = schedule.lastOutput, !output.isEmpty {
                    SectionBox("Dernière sortie", symbol: "text.alignleft") {
                        Text(output)
                            .font(.caption.monospaced())
                            .textSelection(.enabled)
                            .frame(maxWidth: .infinity, alignment: .leading)
                    }
                }

                actions
            }
            .padding(.horizontal)
            .padding(.bottom, Metrics.sectionSpacing)
        }
        .background(Color(.systemGroupedBackground))
        .navigationTitle(schedule.name)
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .topBarTrailing) {
                Button("Modifier", systemImage: "pencil") { onEdit() }
            }
        }
    }

    private var actions: some View {
        SectionBox {
            VStack(spacing: 10) {
                Button {
                    Task { await onRun() }
                } label: {
                    Label("Exécuter maintenant", systemImage: "play.fill")
                        .frame(maxWidth: .infinity)
                }
                .buttonStyle(.borderedProminent)

                Button {
                    Task { await onToggle() }
                } label: {
                    Label(schedule.enabled ? "Suspendre" : "Activer",
                          systemImage: schedule.enabled ? "pause" : "play")
                        .frame(maxWidth: .infinity)
                }
                .buttonStyle(.bordered)

                Button(role: .destructive) {
                    Task { await onDelete() }
                } label: {
                    Label("Supprimer", systemImage: "trash")
                        .frame(maxWidth: .infinity)
                }
                .buttonStyle(.bordered)
                .tint(Palette.danger)
            }
        }
    }
}

/// Une ligne de paramètre, dans un ordre stable — un dictionnaire JSON n'en a
/// aucun, et deux exécutions du formulaire les afficheraient dans un autre ordre.
private struct ScheduleParamLine: Identifiable, Hashable {
    let id: String
    let label: String
    let value: String
}

private extension Schedule {
    /// Paramètres mis en lignes lisibles.
    var paramLines: [ScheduleParamLine] {
        var lines: [ScheduleParamLine] = []
        if let service = params.string("service") {
            lines.append(ScheduleParamLine(id: "service", label: "Service", value: service))
        }
        if let container = params.string("container") {
            lines.append(ScheduleParamLine(id: "container", label: "Conteneur", value: container))
        }
        if let mode = params.string("mode") {
            lines.append(ScheduleParamLine(id: "mode", label: "Opération",
                                           value: ScheduleOperation(rawValue: mode)?.label ?? mode))
        }
        if let targets = params["targets"]?.arrayValue {
            let names = targets.compactMap { $0.stringValue }
                .map { PruneTarget(rawValue: $0)?.label ?? $0 }
            if !names.isEmpty {
                lines.append(ScheduleParamLine(id: "targets", label: "Ressources purgées",
                                               value: names.joined(separator: ", ")))
            }
        }
        if let command = params.string("command") {
            lines.append(ScheduleParamLine(id: "command", label: "Commande", value: command))
        }
        return lines
    }
}

// MARK: - Création / édition

/// Brouillon de formulaire : ce que l'écran affiche, prêt à partir en `POST`
/// (création) comme en `PATCH` (modification).
private struct ScheduleDraft {
    var name: String
    var action: ScheduleAction
    var targetKind: TargetKind
    var targetValue: String?
    var params: [String: JSONValue]
    var cron: String
    var enabled: Bool

    var payload: SchedulePayload {
        SchedulePayload(name: name, action: action.rawValue,
                        targetKind: targetKind.rawValue, targetValue: targetValue,
                        params: params, cron: cron, enabled: enabled)
    }

    /// Patch complet : nom, action, cible, cron, paramètres et état actif.
    var patch: SchedulePatch {
        SchedulePatch(name: name, action: action.rawValue,
                      targetKind: targetKind.rawValue, targetValue: targetValue,
                      params: params, cron: cron, enabled: enabled)
    }
}

/// Formulaire de création et d'édition, avec aperçu du serveur avant enregistrement.
///
/// L'aperçu n'est pas un ornement : une expression cron et une cible se jugent
/// mal de tête, et se corrigent très mal une fois la tâche partie en production.
private struct ScheduleEditor: View {
    let existing: Schedule?
    let onSave: (ScheduleDraft) async throws -> Void

    @Environment(SessionStore.self) private var session
    @Environment(\.dismiss) private var dismiss

    @State private var name = ""
    @State private var action: ScheduleAction = .upgrade
    @State private var targetKind: TargetKind = .host
    @State private var selectedHosts: Set<Int> = []
    @State private var selectedTags: Set<String> = []
    @State private var selectedKinds: Set<String> = []
    @State private var cron = CronPreset.all[1].expression
    @State private var usesCustomCron = false
    @State private var serviceName = ""
    @State private var containerName = ""
    @State private var operation: ScheduleOperation = .restart
    @State private var pruneTargets: Set<PruneTarget> = [.containers, .buildCache]
    @State private var command = ""
    @State private var enabled = true

    @State private var hosts: [Host] = []
    @State private var preview: SchedulePreview?
    @State private var previewError: APIError?
    @State private var isSaving = false
    @State private var saveError: APIError?
    @State private var didPrepare = false

    var body: some View {
        NavigationStack {
            Form {
                taskSection
                parametersSection
                targetsSection
                scheduleSection
                previewSection

                if let saveError {
                    Section {
                        Text(saveError.message)
                            .font(.footnote)
                            .foregroundStyle(Palette.danger)
                    }
                }
            }
            .navigationTitle(existing == nil ? "Nouvelle planification" : "Modifier la planification")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Annuler") { dismiss() }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button(existing == nil ? "Créer" : "Enregistrer") { Task { await save() } }
                        .disabled(!isValid || isSaving)
                }
            }
            .task {
                await loadHosts()
                prepareIfNeeded()
            }
            .task(id: previewKey) { await loadPreview() }
        }
    }

    // MARK: - Sections

    private var taskSection: some View {
        Section {
            TextField("Nom", text: $name)
                .textInputAutocapitalization(.sentences)
            Picker("Action", selection: $action) {
                ForEach(ScheduleAction.allCases) { action in
                    Label(action.label, systemImage: action.symbol).tag(action)
                }
            }
            Toggle("Active", isOn: $enabled)
        } header: {
            Text("Tâche")
        } footer: {
            if action.isDisruptive {
                Text("Les services hébergés seront interrompus à chaque exécution.")
            } else if !enabled {
                Text("Suspendue, la planification reste enregistrée mais ne se déclenchera plus.")
            }
        }
    }

    @ViewBuilder
    private var parametersSection: some View {
        switch action {
        case .service:
            Section {
                TextField("nginx.service", text: $serviceName)
                    .font(.callout.monospaced())
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                Picker("Opération", selection: $operation) {
                    ForEach(ScheduleOperation.choices(for: .service)) { option in
                        Text(option.label).tag(option)
                    }
                }
            } header: {
                Text("Service systemd")
            } footer: {
                Text("Le nom du service est obligatoire — `nginx` et `nginx.service` désignent la même unité.")
            }

        case .container:
            Section {
                TextField("nom ou identifiant", text: $containerName)
                    .font(.callout.monospaced())
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                Picker("Opération", selection: $operation) {
                    ForEach(ScheduleOperation.choices(for: .container)) { option in
                        Text(option.label).tag(option)
                    }
                }
            } header: {
                Text("Conteneur Docker")
            } footer: {
                Text("Le conteneur est désigné par son nom ou son identifiant, tel que `docker ps` l'affiche.")
            }

        case .prune:
            Section {
                ForEach(PruneTarget.allCases) { target in
                    Button {
                        togglePrune(target)
                    } label: {
                        HStack(spacing: 10) {
                            Image(systemName: target.symbol)
                                .foregroundStyle(.secondary)
                                .imageScale(.small)
                                .frame(width: 20)
                            Text(target.label)
                                .foregroundStyle(.primary)
                            Spacer(minLength: 6)
                            Image(systemName: pruneTargets.contains(target) ? "checkmark.circle.fill" : "circle")
                                .foregroundStyle(pruneTargets.contains(target)
                                                 ? Color.accentColor : Color.secondary.opacity(0.5))
                        }
                    }
                    .buttonStyle(.plain)
                }
                HStack {
                    Button("Tout cocher") { pruneTargets = Set(PruneTarget.allCases) }
                    Spacer()
                    Button("Vider") { pruneTargets.removeAll() }
                        .disabled(pruneTargets.isEmpty)
                }
                .font(.caption)
                .buttonStyle(.borderless)
            } header: {
                Text("Ressources à purger")
            } footer: {
                Text("Une liste vide ne purgerait rien : coche au moins une ressource.")
            }

        case .command:
            Section {
                TextField("/usr/local/bin/backup.sh --quiet", text: $command, axis: .vertical)
                    .font(.callout.monospaced())
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                    .lineLimit(3...8)
            } header: {
                Text("Commande")
            } footer: {
                Text("Exécutée via SSH avec le compte associé à l'hôte. Sortie et code de retour journalisés.")
            }

        default:
            EmptyView()
        }
    }

    private var targetsSection: some View {
        Section {
            Picker("Portée", selection: $targetKind) {
                ForEach(TargetKind.allCases) { Text($0.label).tag($0) }
            }
            .pickerStyle(.segmented)

            if targetKind != .all {
                HStack {
                    Text(Format.plural(selectedCount, "cible sélectionnée", "cibles sélectionnées"))
                        .foregroundStyle(.secondary)
                    Spacer(minLength: 6)
                    Button("Tout cocher") { selectAll() }
                        .disabled(choiceCount == 0)
                    Button("Vider") { clearSelection() }
                        .disabled(selectedCount == 0)
                }
                .font(.caption)
                .buttonStyle(.borderless)
            }

            switch targetKind {
            case .host:
                ForEach(hosts) { host in
                    SelectableRow(label: host.name, detail: host.address,
                                  symbol: host.kind.symbol,
                                  isOn: selectedHosts.contains(host.id)) {
                        toggle(&selectedHosts, host.id)
                    }
                }
            case .tag:
                ForEach(availableTags, id: \.self) { tag in
                    SelectableRow(label: tag, detail: nil, symbol: "tag",
                                  isOn: selectedTags.contains(tag)) {
                        toggle(&selectedTags, tag)
                    }
                }
            case .kind:
                ForEach(availableKinds, id: \.self) { kind in
                    SelectableRow(label: HostKind(rawValue: kind)?.label ?? kind,
                                  detail: nil,
                                  symbol: HostKind(rawValue: kind)?.symbol ?? "square",
                                  isOn: selectedKinds.contains(kind)) {
                        toggle(&selectedKinds, kind)
                    }
                }
            case .all:
                Label("Toutes les machines activées, y compris celles ajoutées plus tard.",
                      systemImage: "globe")
                    .font(.footnote)
                    .foregroundStyle(.secondary)
            }
        } header: {
            Text("Cibles")
        }
    }

    private var scheduleSection: some View {
        Section {
            Picker("Fréquence", selection: $cron) {
                ForEach(CronPreset.all) { Text($0.label).tag($0.expression) }
                if usesCustomCron {
                    Text("Personnalisée").tag(cron)
                }
            }
            Toggle("Expression personnalisée", isOn: $usesCustomCron)
            if usesCustomCron {
                TextField("0 3 * * *", text: $cron)
                    .font(.callout.monospaced())
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
            }
        } header: {
            Text("Fréquence")
        } footer: {
            Text("Format cron à cinq champs : minute, heure, jour du mois, mois, jour de la semaine.")
        }
    }

    // MARK: - Aperçu

    @ViewBuilder
    private var previewSection: some View {
        Section {
            if let previewError {
                Label(previewError.message, systemImage: "exclamationmark.triangle.fill")
                    .font(.footnote)
                    .foregroundStyle(Palette.warn)
            } else if let preview {
                LabeledValue(label: "Machines visées",
                             value: preview.targets.isEmpty
                                 ? "aucune"
                                 : preview.targets.map(\.name).joined(separator: ", "))
                ForEach(Array(preview.nextRuns.prefix(3).enumerated()), id: \.offset) { index, date in
                    LabeledValue(label: index == 0 ? "Prochaine" : "Puis",
                                 value: index == 0
                                     ? "\(ScheduleCountdown.label(for: date)) · \(Format.fullDate(date))"
                                     : Format.fullDate(date))
                }
            } else if isValid {
                HStack {
                    ProgressView().controlSize(.small)
                    Text("Calcul de l'aperçu…")
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                }
            } else {
                Text("Complète le nom, la cible et la fréquence pour voir l'aperçu.")
                    .font(.footnote)
                    .foregroundStyle(.secondary)
            }
        } header: {
            Text("Aperçu")
        } footer: {
            if preview?.targets.isEmpty == true {
                Text("Aucune machine ne correspond : la planification ne ferait rien.")
                    .foregroundStyle(Palette.warn)
            }
        }
    }

    // MARK: - État

    private var availableTags: [String] {
        Array(Set(hosts.flatMap(\.tags))).sorted()
    }

    private var availableKinds: [String] {
        Array(Set(hosts.map(\.kind.rawValue))).sorted()
    }

    private var targetValue: String? {
        switch targetKind {
        case .all: nil
        case .host: selectedHosts.isEmpty ? nil : selectedHosts.sorted().map(String.init).joined(separator: ",")
        case .tag: selectedTags.isEmpty ? nil : selectedTags.sorted().joined(separator: ",")
        case .kind: selectedKinds.isEmpty ? nil : selectedKinds.sorted().joined(separator: ",")
        }
    }

    private var selectedCount: Int {
        switch targetKind {
        case .all: hosts.count
        case .host: selectedHosts.count
        case .tag: selectedTags.count
        case .kind: selectedKinds.count
        }
    }

    private var choiceCount: Int {
        switch targetKind {
        case .all: hosts.count
        case .host: hosts.count
        case .tag: availableTags.count
        case .kind: availableKinds.count
        }
    }

    private var params: [String: JSONValue] {
        switch action {
        case .service:
            var out: [String: JSONValue] = ["mode": .string(operation.rawValue)]
            let value = serviceName.trimmingCharacters(in: .whitespaces)
            if !value.isEmpty { out["service"] = .string(value) }
            return out
        case .container:
            var out: [String: JSONValue] = ["mode": .string(operation.rawValue)]
            let value = containerName.trimmingCharacters(in: .whitespaces)
            if !value.isEmpty { out["container"] = .string(value) }
            return out
        case .prune:
            let selected = PruneTarget.allCases
                .filter { pruneTargets.contains($0) }
                .map { JSONValue.string($0.rawValue) }
            return selected.isEmpty ? [:] : ["targets": .array(selected)]
        case .command:
            let value = command.trimmingCharacters(in: .whitespacesAndNewlines)
            return value.isEmpty ? [:] : ["command": .string(value)]
        case .upgrade, .reboot, .shutdown:
            return [:]
        }
    }

    private var isValid: Bool {
        guard !name.trimmingCharacters(in: .whitespaces).isEmpty else { return false }
        guard cron.split(separator: " ").count == 5 else { return false }
        guard targetKind == .all || targetValue != nil else { return false }
        switch action {
        case .service: return !serviceName.trimmingCharacters(in: .whitespaces).isEmpty
        case .container: return !containerName.trimmingCharacters(in: .whitespaces).isEmpty
        case .command: return !command.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        case .prune: return !pruneTargets.isEmpty
        case .upgrade, .reboot, .shutdown: return true
        }
    }

    private var draft: ScheduleDraft {
        ScheduleDraft(name: name.trimmingCharacters(in: .whitespaces),
                      action: action,
                      targetKind: targetKind,
                      targetValue: targetValue,
                      params: params,
                      cron: cron,
                      enabled: enabled)
    }

    private var payload: SchedulePayload { draft.payload }

    private var previewKey: String {
        "\(action.rawValue)|\(targetKind.rawValue)|\(targetValue ?? "")|\(cron)|\(isValid)|\(paramsKey)"
    }

    private var paramsKey: String {
        params.keys.sorted().map { key in
            "\(key)=\(params[key]?.stringValue ?? "[]")"
        }.joined(separator: ",")
    }

    private func toggle<T: Hashable>(_ set: inout Set<T>, _ value: T) {
        if set.contains(value) { set.remove(value) } else { set.insert(value) }
    }

    private func togglePrune(_ target: PruneTarget) {
        if pruneTargets.contains(target) {
            pruneTargets.remove(target)
        } else {
            pruneTargets.insert(target)
        }
    }

    private func selectAll() {
        switch targetKind {
        case .all: break
        case .host: selectedHosts = Set(hosts.map(\.id))
        case .tag: selectedTags = Set(availableTags)
        case .kind: selectedKinds = Set(availableKinds)
        }
    }

    private func clearSelection() {
        switch targetKind {
        case .all: break
        case .host: selectedHosts.removeAll()
        case .tag: selectedTags.removeAll()
        case .kind: selectedKinds.removeAll()
        }
    }

    // MARK: - Préparation

    /// Remplit le formulaire depuis la planification existante.
    private func prepareIfNeeded() {
        guard !didPrepare else { return }
        didPrepare = true
        guard let existing else { return }

        name = existing.name
        action = existing.scheduleAction
        targetKind = existing.targetKind
        cron = existing.cron
        usesCustomCron = CronPreset.label(for: existing.cron) == nil
        enabled = existing.enabled

        let rawTargets = existing.targetList
        switch existing.targetKind {
        case .host: selectedHosts = Set(rawTargets.compactMap { Int($0) })
        case .tag: selectedTags = Set(rawTargets)
        case .kind: selectedKinds = Set(rawTargets)
        case .all: break
        }

        serviceName = existing.params.string("service") ?? ""
        containerName = existing.params.string("container") ?? ""
        command = existing.params.string("command") ?? ""
        if let mode = existing.params.string("mode"),
           let parsed = ScheduleOperation(rawValue: mode) {
            operation = parsed
        }
        if let targets = existing.params["targets"]?.arrayValue {
            let parsed = Set(targets.compactMap { $0.stringValue }.compactMap { PruneTarget(rawValue: $0) })
            if !parsed.isEmpty { pruneTargets = parsed }
        }
    }

    // MARK: - Réseau

    private func loadHosts() async {
        guard let client = session.client else { return }
        hosts = (try? await client.get("/hosts")) ?? []
    }

    private func loadPreview() async {
        guard isValid, let client = session.client else {
            preview = nil
            previewError = nil
            return
        }
        do {
            preview = try await client.post("/schedules/preview", body: payload)
            previewError = nil
        } catch let error as APIError {
            guard !error.isCancellation else { return }
            preview = nil
            previewError = error
        } catch {
            preview = nil
            previewError = APIError.transport(error)
        }
    }

    private func save() async {
        isSaving = true
        defer { isSaving = false }
        do {
            try await onSave(draft)
            dismiss()
        } catch let error as APIError {
            saveError = error
        } catch {
            saveError = APIError.transport(error)
        }
    }
}

/// Ligne à cocher d'un formulaire — `List(selection:)` impose le mode édition,
/// trop lourd pour un choix qu'on fait en même temps que le reste du formulaire.
private struct SelectableRow: View {
    let label: String
    let detail: String?
    let symbol: String
    let isOn: Bool
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            HStack(spacing: 10) {
                Image(systemName: symbol)
                    .foregroundStyle(.secondary)
                    .imageScale(.small)
                    .frame(width: 20)
                VStack(alignment: .leading, spacing: 1) {
                    Text(label)
                        .foregroundStyle(.primary)
                    if let detail {
                        Text(detail)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                            .truncationMode(.middle)
                    }
                }
                Spacer(minLength: 6)
                Image(systemName: isOn ? "checkmark.circle.fill" : "circle")
                    .foregroundStyle(isOn ? Color.accentColor : Color.secondary.opacity(0.5))
            }
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(isOn ? [.isSelected] : [])
    }
}
