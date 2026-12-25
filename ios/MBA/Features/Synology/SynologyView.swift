import SwiftUI

/// Les NAS Synology déclarés dans MBA.
///
/// Les paquets et les mises à jour DSM vivent dans l'écran « Mises à jour » —
/// ici, c'est le NAS lui-même qu'on regarde : ses disques, ses partages, ce qui
/// y tourne et qui y accède.
struct SynologyView: View {
    @Environment(SessionStore.self) private var session

    @State private var state: Loadable<[SynologyHost]> = .idle

    var body: some View {
        List {
            if let error = state.error, state.value != nil {
                InlineErrorBanner(error: error) { Task { await load() } }
                    .listRowBackground(Color.clear)
            }

            if let hosts = state.value {
                if hosts.isEmpty {
                    Section {
                        EmptyState(
                            title: "Aucun NAS Synology",
                            message: "Enregistre un NAS depuis la console web, avec un compte DSM et le port 5001, pour suivre ses volumes, ses partages et ses tâches.",
                            symbol: "externaldrive.connected.to.line.below")
                            .listRowBackground(Color.clear)
                    }
                } else {
                    Section {
                        ForEach(hosts) { host in
                            NavigationLink(value: host) {
                                SynologyRow(host: host)
                            }
                        }
                    } footer: {
                        Text("Volumes, disques et température viennent du flux temps réel ; le reste est lu à la demande sur DSM.")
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
        .navigationTitle("Synology")
        .refreshable { await load() }
        .task { await load() }
        .navigationDestination(for: SynologyHost.self) { host in
            SynologyDetailView(host: host)
        }
    }

    private func load() async {
        guard let client = session.client else { return }
        state.begin()
        do {
            state = .loaded(try await client.get("/synology/hosts"))
        } catch let error as APIError {
            if error.kind == .unauthorized { session.handleUnauthorized() }
            if !error.isCancellation { state = .failed(error) }
        } catch {
            state = .failed(APIError.transport(error))
        }
    }
}

private struct SynologyRow: View {
    let host: SynologyHost

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 8) {
                Circle()
                    .fill(host.status.color)
                    .frame(width: 8, height: 8)
                Text(host.name)
                    .font(.subheadline.weight(.medium))
                Spacer(minLength: 6)
                if let model = host.info.model {
                    TagChip(text: model)
                }
            }

            if let version = host.info.dsmVersion {
                Text(version)
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }

            if let volume = host.fullestVolume {
                MetricBar(title: volume.name, value: volume.percent,
                          detail: "\(Format.bytes(volume.free)) libres")
            }

            HStack(spacing: 14) {
                Label("\(host.disks.count) disques", systemImage: "internaldrive")
                if let temperature = host.info.temperature {
                    Label(Format.temperature(temperature), systemImage: "thermometer.medium")
                        .foregroundStyle(host.info.tempWarn ? Palette.warn : .secondary)
                }
                if !host.failingDisks.isEmpty {
                    Label("\(host.failingDisks.count) en défaut",
                          systemImage: "exclamationmark.triangle.fill")
                        .foregroundStyle(Palette.danger)
                }
            }
            .font(.caption)
            .foregroundStyle(.secondary)
        }
        .padding(.vertical, 3)
        .accessibilityElement(children: .combine)
    }
}

// MARK: - Fiche

struct SynologyDetailView: View {
    let host: SynologyHost

    @Environment(SessionStore.self) private var session
    @Environment(LiveStore.self) private var live

    @State private var tab: SynoTab = .storage
    @State private var shares: Loadable<[SynoShare]> = .idle
    @State private var services: Loadable<SynoServicesResponse> = .idle
    @State private var tasks: Loadable<SynoTasksResponse> = .idle
    @State private var access: Loadable<SynoAccess> = .idle
    @State private var packages: Loadable<SynoPackagesResponse> = .idle
    @State private var dsm: Loadable<SynoDSMUpdate> = .idle
    @State private var onlyRunning = false
    @AppStorage("mba.synoPkgView") private var packageView = "list"
    @State private var search = ""
    @State private var runner = ActionRunner()

    var body: some View {
        List {
            summarySection

            switch tab {
            case .storage: storageTab
            case .packages: packagesTab
            case .shares: sharesTab
            case .system: systemTab
            case .access: accessTab
            }
        }
        .listStyle(.insetGrouped)
        .navigationTitle(host.name)
        .navigationBarTitleDisplayMode(.inline)
        .searchable(text: $search, prompt: searchPrompt)
        .refreshable { await loadTab(force: true) }
        .task(id: tab) { await loadTab() }
        .toolbar {
            ToolbarItem(placement: .topBarTrailing) {
                Menu {
                    Button("Redémarrer le NAS", systemImage: "arrow.clockwise") {
                        confirmPower("reboot")
                    }
                    Button("Éteindre le NAS", systemImage: "power", role: .destructive) {
                        confirmPower("shutdown")
                    }
                } label: {
                    Label("Alimentation", systemImage: "power")
                }
            }
        }
        .actionResult(runner)
    }

    private var searchPrompt: String {
        switch tab {
        case .shares: "Nom de partage"
        case .packages: "Paquet, identifiant"
        case .system: "Tâche, service"
        case .access: "Compte, adresse"
        case .storage: "Disque"
        }
    }

    // MARK: - Synthèse

    private var summarySection: some View {
        Section {
            VStack(spacing: Metrics.spacing) {
                LazyVGrid(columns: [GridItem(.flexible(), spacing: 10),
                                    GridItem(.flexible(), spacing: 10)], spacing: 10) {
                    StatTile(value: Format.percent(host.cpuUsage, digits: 0), label: "Processeur",
                             symbol: "cpu",
                             tint: Palette.severity(host.cpuUsage))
                    StatTile(value: Format.percent(host.memoryPercent, digits: 0), label: "Mémoire",
                             symbol: "memorychip",
                             tint: Palette.severity(host.memoryPercent))
                    StatTile(value: Format.temperature(host.info.temperature), label: "Température",
                             symbol: "thermometer.medium",
                             tint: host.info.tempWarn ? Palette.danger : Palette.ok)
                    StatTile(value: Format.duration(host.uptime), label: "Actif depuis",
                             symbol: "clock")
                }

                liveCharts

                Picker("Vue", selection: $tab) {
                    ForEach(SynoTab.allCases) { Text($0.label).tag($0) }
                }
                .pickerStyle(.segmented)
            }
            .listRowInsets(EdgeInsets(top: 8, leading: 16, bottom: 4, trailing: 16))
        }
        .listRowBackground(Color.clear)
    }

    /// Les deux courbes qui comptent sur un NAS : ce que le processeur et la
    /// mémoire encaissent, et le débit réseau — c'est lui qui sature avant le
    /// disque quand on sauvegarde dessus.
    @ViewBuilder
    private var liveCharts: some View {
        let _ = live.tick
        let cpu = live.series("cpu.usage", for: host.id)?.points ?? []
        let memory = live.series("mem.percent", for: host.id)?.points ?? []
        let received = live.series("net.rx", for: host.id)?.points ?? []
        let sent = live.series("net.tx", for: host.id)?.points ?? []

        if cpu.count > 1 || memory.count > 1 {
            MetricChart(title: "Processeur et mémoire", unit: "%",
                        formatter: { Format.number($0, digits: 0) + " %" },
                        series: [("Processeur", cpu, Palette.ok),
                                 ("Mémoire", memory, Color.accentColor)])
        }
        if received.count > 1 || sent.count > 1 {
            MetricChart(title: "Réseau", formatter: { Format.bitrate($0) },
                        series: [("Reçu", received, Palette.ok),
                                 ("Émis", sent, Palette.warn)])
        }
    }

    // MARK: - Stockage

    @ViewBuilder
    private var storageTab: some View {
        if !host.volumes.isEmpty {
            Section("Volumes") {
                ForEach(host.volumes) { volume in
                    VolumeRow(volume: volume)
                }
            }
        }

        if !host.pools.isEmpty {
            Section("Groupes de stockage") {
                ForEach(host.pools) { pool in
                    HStack {
                        Label(pool.raid?.uppercased() ?? "RAID", systemImage: "square.stack.3d.down.right")
                            .font(.subheadline)
                        Spacer(minLength: 6)
                        Text(Format.bytes(pool.size))
                            .font(.caption.monospacedDigit())
                            .foregroundStyle(.secondary)
                        StatusBadge(text: pool.status,
                                    color: pool.isHealthy ? Palette.ok : Palette.danger)
                    }
                }
            }
        }

        let visibleDisks = host.disks.filter {
            normalizedSearch.isEmpty
                || $0.name.lowercased().contains(normalizedSearch)
                || $0.label.lowercased().contains(normalizedSearch)
        }
        if visibleDisks.isEmpty {
            Section {
                EmptyState(title: host.disks.isEmpty ? "Aucun disque remonté" : "Aucun résultat",
                           message: host.disks.isEmpty
                               ? "Le flux temps réel n'a pas encore livré l'état des disques."
                               : "Aucun disque ne correspond à « \(search) ».",
                           symbol: "internaldrive")
                    .listRowBackground(Color.clear)
            }
        } else {
            Section {
                ForEach(visibleDisks) { disk in
                    DiskRow(disk: disk)
                }
            } header: {
                Text("Disques · \(visibleDisks.count)")
            } footer: {
                Text("DSM juge séparément l'état du disque et son verdict SMART : les deux doivent être « normal ».")
            }
        }
    }

    // MARK: - Paquets

    @ViewBuilder
    private var packagesTab: some View {
        LoadableSection(state: packages, retry: { await loadPackages(force: true) }) { response in
            if let reason = response.reason {
                // DSM refuse parfois la liste sans lever d'erreur HTTP : la
                // raison dit quoi corriger (compte administrateur, API absente).
                Section {
                    EmptyState(title: "Paquets indisponibles", message: reason,
                               symbol: "shippingbox")
                        .listRowBackground(Color.clear)
                }
            } else if response.packages.isEmpty {
                Section {
                    EmptyState(title: "Aucun paquet installé",
                               message: "Le Centre de paquets de ce NAS ne remonte rien.",
                               symbol: "shippingbox")
                        .listRowBackground(Color.clear)
                }
            } else {
                packagesControls(response)
                packagesList(response)
            }
        }
    }

    private func packagesControls(_ response: SynoPackagesResponse) -> some View {
        let visible = visiblePackages(response)
        return Section {
            VStack(alignment: .leading, spacing: 10) {
                if !response.updates.isEmpty {
                    HStack(alignment: .top, spacing: 10) {
                        Image(systemName: "arrow.up.circle.fill")
                            .foregroundStyle(.tint)
                        VStack(alignment: .leading, spacing: 2) {
                            Text("\(Format.plural(response.updates.count, "mise à jour")) proposée\(response.updates.count > 1 ? "s" : "") par le catalogue Synology")
                                .font(.footnote.weight(.medium))
                            Text(response.updates.map(\.name).joined(separator: ", "))
                                .font(.caption)
                                .foregroundStyle(.secondary)
                                .lineLimit(2)
                        }
                        Spacer(minLength: 6)
                        Button("Tout mettre à jour") { confirmUpgradeAll(response) }
                            .buttonStyle(.borderedProminent)
                            .controlSize(.small)
                    }
                    Divider()
                }

                Toggle("Démarrés seulement", isOn: $onlyRunning)
                    .font(.footnote)

                HStack(spacing: 10) {
                    Text("\(visible.count)/\(response.packages.count) paquet(s)")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .monospacedDigit()
                    Spacer(minLength: 6)
                    Picker("Présentation", selection: $packageView) {
                        Label("Liste", systemImage: "list.bullet").tag("list")
                        Label("Cartes", systemImage: "square.grid.2x2").tag("cards")
                    }
                    .pickerStyle(.segmented)
                    .labelsHidden()
                    .frame(width: 120)
                }
            }
            .listRowInsets(EdgeInsets(top: 8, leading: 16, bottom: 6, trailing: 16))
        }
        .listRowBackground(Color.clear)
    }

    @ViewBuilder
    private func packagesList(_ response: SynoPackagesResponse) -> some View {
        let visible = visiblePackages(response)
        let updates = response.updatesByID

        if visible.isEmpty {
            Section {
                EmptyState(title: "Aucun paquet ne correspond",
                           message: onlyRunning
                               ? "Aucun paquet démarré ne correspond à « \(search) »."
                               : "Aucun paquet ne correspond à « \(search) ».",
                           symbol: "shippingbox")
                    .listRowBackground(Color.clear)
            }
        } else if packageView == "cards" {
            Section("Paquets · \(visible.count)") {
                LazyVGrid(columns: [GridItem(.flexible(), spacing: 10),
                                    GridItem(.flexible(), spacing: 10)], spacing: 10) {
                    ForEach(visible) { item in
                        PackageCard(item: item,
                                    update: updates[item.id],
                                    onStart: { confirmPackage(item, "start") },
                                    onStop: { confirmPackage(item, "stop") },
                                    onUpgrade: { confirmUpgrade(item, updates[item.id]) })
                    }
                }
            }
        } else {
            Section {
                ForEach(visible) { item in
                    PackageRow(item: item, update: updates[item.id])
                        .swipeActions(edge: .trailing) {
                            Button(item.isRunning ? "Arrêter" : "Démarrer",
                                   systemImage: item.isRunning ? "stop.circle" : "play.circle") {
                                confirmPackage(item, item.isRunning ? "stop" : "start")
                            }
                            .tint(item.isRunning ? Palette.warn : Palette.ok)
                            if updates[item.id] != nil {
                                Button("Mettre à jour", systemImage: "arrow.up.circle") {
                                    confirmUpgrade(item, updates[item.id])
                                }
                                .tint(.accentColor)
                            }
                        }
                        .contextMenu {
                            packageMenu(item, updates[item.id])
                        }
                }
            } header: {
                Text("Paquets · \(visible.count)")
            } footer: {
                Text("DSM interrompt un paquet le temps de sa mise à jour. Le statut se rafraîchit quelques secondes après l'action.")
            }
        }
    }

    @ViewBuilder
    private func packageMenu(_ item: SynoPackage, _ update: SynoPackageUpdate?) -> some View {
        if item.startable {
            Button(item.isRunning ? "Arrêter" : "Démarrer",
                   systemImage: item.isRunning ? "stop.circle" : "play.circle") {
                confirmPackage(item, item.isRunning ? "stop" : "start")
            }
        }
        if let update {
            Button("Mettre à jour vers \(update.version ?? "?")",
                   systemImage: "arrow.up.circle") {
                confirmUpgrade(item, update)
            }
        }
    }

    /// Les paquets à mettre à jour remontent en tête, puis ceux qui tournent :
    /// c'est l'ordre dans lequel on lit un NAS.
    private func visiblePackages(_ response: SynoPackagesResponse) -> [SynoPackage] {
        let updates = response.updatesByID
        return response.packages
            .filter { !onlyRunning || $0.isRunning }
            .filter { $0.matches(normalizedSearch) }
            .sorted { left, right in
                let leftUpdate = updates[left.id] != nil
                let rightUpdate = updates[right.id] != nil
                if leftUpdate != rightUpdate { return leftUpdate }
                if left.isRunning != right.isRunning { return left.isRunning }
                return left.name.localizedStandardCompare(right.name) == .orderedAscending
            }
    }

    // MARK: - Partages

    @ViewBuilder
    private var sharesTab: some View {
        LoadableSection(state: shares, retry: { await loadShares(force: true) }) { list in
            let visible = list.filter { $0.matches(normalizedSearch) }
            if visible.isEmpty {
                Section {
                    EmptyState(title: list.isEmpty ? "Aucun partage" : "Aucun résultat",
                               message: list.isEmpty
                                   ? "Ce NAS n'expose aucun dossier partagé."
                                   : "Aucun partage ne correspond à « \(search) ».",
                               symbol: "folder")
                        .listRowBackground(Color.clear)
                }
            } else {
                Section("Dossiers partagés · \(visible.count)") {
                    ForEach(visible) { share in
                        HStack(spacing: 10) {
                            Image(systemName: share.isUSBShare ? "externaldrive.badge.plus" : "folder.fill")
                                .foregroundStyle(.secondary)
                                .imageScale(.small)
                                .frame(width: 20)
                            VStack(alignment: .leading, spacing: 2) {
                                Text(share.name)
                                    .font(.subheadline)
                                if share.encryption || share.enableRecycleBin {
                                    // Deux propriétés qui changent ce qu'on
                                    // peut récupérer d'un partage vidé par
                                    // erreur : elles se voient sans ouvrir.
                                    HStack(spacing: 5) {
                                        if share.encryption {
                                            TagChip(text: "chiffré", symbol: "lock.fill")
                                        }
                                        if share.enableRecycleBin {
                                            TagChip(text: "corbeille", symbol: "trash")
                                        }
                                    }
                                }
                                if let desc = share.desc, !desc.isEmpty {
                                    Text(desc)
                                        .font(.caption)
                                        .foregroundStyle(.secondary)
                                        .lineLimit(2)
                                }
                            }
                            Spacer(minLength: 6)
                            if let path = share.volPath {
                                Text(path)
                                    .font(.caption2.monospaced())
                                    .foregroundStyle(.tertiary)
                            }
                        }
                        .padding(.vertical, 2)
                        .accessibilityElement(children: .combine)
                    }
                }
            }
        }
    }

    // MARK: - Système

    @ViewBuilder
    private var systemTab: some View {
        LoadableSection(state: dsm, retry: { await loadDSM(force: true) }) { update in
            dsmSection(update)
        }

        LoadableSection(state: services, retry: { await loadServices(force: true) }) { response in
            if let reason = response.reason {
                Section {
                    // DSM refuse parfois la liste selon sa version : mieux vaut
                    // dire pourquoi que d'afficher une section vide.
                    Label(reason, systemImage: "info.circle")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                } header: {
                    Text("Services DSM")
                }
            } else {
                let visible = response.services.filter {
                    normalizedSearch.isEmpty || $0.label.lowercased().contains(normalizedSearch)
                }
                if !visible.isEmpty {
                    Section("Services DSM · \(visible.count)") {
                        ForEach(visible) { service in
                            HStack {
                                Circle()
                                    .fill(service.enabled ? Palette.ok : Palette.idle)
                                    .frame(width: 8, height: 8)
                                Text(service.label)
                                    .font(.subheadline)
                                Spacer(minLength: 6)
                                Text(service.enabled ? "actif" : "inactif")
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                            }
                        }
                    }
                }
            }
        }

        LoadableSection(state: tasks, retry: { await loadTasks(force: true) }) { response in
            let visible = response.tasks.filter { $0.matches(normalizedSearch) }
            if visible.isEmpty {
                Section {
                    EmptyState(title: response.tasks.isEmpty ? "Aucune tâche planifiée" : "Aucun résultat",
                               message: response.reason
                                   ?? (response.tasks.isEmpty
                                       ? "Le planificateur de DSM ne contient aucune tâche."
                                       : "Aucune tâche ne correspond à « \(search) »."),
                               symbol: "calendar.badge.clock")
                        .listRowBackground(Color.clear)
                }
            } else {
                Section {
                    ForEach(visible) { task in
                        SynoTaskRow(task: task)
                            .swipeActions(edge: .trailing) {
                                Button(task.enabled ? "Suspendre" : "Activer",
                                       systemImage: task.enabled ? "pause" : "play") {
                                    confirmTask(task, task.enabled ? "disable" : "enable")
                                }
                                .tint(task.enabled ? Palette.warn : Palette.ok)
                                if task.canRun {
                                    Button("Exécuter", systemImage: "play.fill") {
                                        confirmTask(task, "run")
                                    }
                                    .tint(.accentColor)
                                }
                            }
                    }
                } header: {
                    Text("Planificateur DSM · \(visible.count)")
                } footer: {
                    Text("Ces tâches vivent dans DSM, pas dans le planificateur de MBA.")
                }
            }
        }
    }

    // MARK: - Mise à jour DSM

    @ViewBuilder
    private func dsmSection(_ update: SynoDSMUpdate) -> some View {
        Section {
            VStack(alignment: .leading, spacing: 10) {
                HStack(spacing: 8) {
                    Image(systemName: update.available
                          ? "arrow.up.circle.fill" : "checkmark.seal.fill")
                        .foregroundStyle(update.available ? Palette.warn : Palette.ok)
                    VStack(alignment: .leading, spacing: 2) {
                        if update.available {
                            Text("DSM \(update.version ?? "") disponible")
                                .font(.subheadline.weight(.medium))
                            Text([update.current.map { "installé : \($0)" },
                                  update.typeLabel,
                                  update.requiresReboot ? "redémarrage requis" : nil]
                                .compactMap { $0 }
                                .joined(separator: " · "))
                                .font(.caption)
                                .foregroundStyle(.secondary)
                                .fixedSize(horizontal: false, vertical: true)
                        } else {
                            Text("DSM est à jour")
                                .font(.subheadline.weight(.medium))
                            Text(update.current.map { "version \($0)" } ?? "version inconnue")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                    }
                    Spacer(minLength: 6)
                }

                if let reason = update.reason {
                    Label(reason, systemImage: "info.circle")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }

                if update.available {
                    if let download = update.download {
                        MetricBar(title: "Téléchargement \(download.status ?? "")",
                                  value: download.percent ?? (download.finished ? 100 : 0),
                                  detail: download.finished
                                      ? "terminé"
                                      : Format.percent(download.percent, digits: 0),
                                  warnAt: 101, criticalAt: 102)
                    }

                    HStack(spacing: 10) {
                        Button {
                            confirmDSMStep(.download, update)
                        } label: {
                            Label("Télécharger", systemImage: "arrow.down.circle")
                                .frame(maxWidth: .infinity)
                        }
                        .buttonStyle(.bordered)
                        .disabled(!update.canDownload || update.isDownloaded)

                        Button {
                            confirmDSMStep(.install, update)
                        } label: {
                            Label("Installer", systemImage: "arrow.up.circle")
                                .frame(maxWidth: .infinity)
                        }
                        .buttonStyle(.bordered)
                        .tint(Palette.danger)
                        .disabled(!update.canInstall)
                    }

                    Text("Le téléchargement seul n'interrompt rien : on peut préparer la mise à jour maintenant et l'installer plus tard. L'installation redémarre le NAS.")
                        .font(.caption2)
                        .foregroundStyle(.tertiary)
                        .fixedSize(horizontal: false, vertical: true)
                }

                if let auto = update.autoUpdate {
                    Text("Mise à jour automatique DSM : \(auto ? "activée" : "désactivée") (réglage géré depuis DSM)")
                        .font(.caption2)
                        .foregroundStyle(.tertiary)
                }
            }
        } header: {
            Text("Mise à jour DSM")
        }
        .listRowBackground(Color.clear)
    }

    // MARK: - Accès

    @ViewBuilder
    private var accessTab: some View {
        LoadableSection(state: access, retry: { await loadAccess(force: true) }) { response in
            let connections = response.connections.filter {
                normalizedSearch.isEmpty
                    || $0.user.lowercased().contains(normalizedSearch)
                    || $0.from.lowercased().contains(normalizedSearch)
            }
            if connections.isEmpty, let reason = response.connectionsReason {
                Section("Sessions ouvertes") {
                    Label(reason, systemImage: "info.circle")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            } else if !connections.isEmpty {
                Section("Sessions ouvertes · \(connections.count)") {
                    ForEach(connections) { connection in
                        HStack(spacing: 10) {
                            Image(systemName: "person.wave.2")
                                .foregroundStyle(.secondary)
                                .imageScale(.small)
                                .frame(width: 20)
                            VStack(alignment: .leading, spacing: 2) {
                                Text(connection.user)
                                    .font(.subheadline)
                                Text([connection.from, connection.detail]
                                    .compactMap { $0 }.joined(separator: " · "))
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                                    .lineLimit(1)
                            }
                            Spacer(minLength: 6)
                            VStack(alignment: .trailing, spacing: 2) {
                                TagChip(text: connection.type)
                                if let time = connection.time {
                                    Text(time)
                                        .font(.caption2.monospacedDigit())
                                        .foregroundStyle(.tertiary)
                                }
                            }
                        }
                        .padding(.vertical, 2)
                        .accessibilityElement(children: .combine)
                    }
                }
            }

            let users = response.users.filter {
                normalizedSearch.isEmpty || $0.name.lowercased().contains(normalizedSearch)
            }
            if !users.isEmpty {
                Section {
                    ForEach(users) { user in
                        HStack(spacing: 10) {
                            Image(systemName: user.admin ? "person.badge.key.fill" : "person")
                                .foregroundStyle(user.admin ? Palette.warn : .secondary)
                                .imageScale(.small)
                                .frame(width: 20)
                            VStack(alignment: .leading, spacing: 2) {
                                Text(user.name)
                                    .font(.subheadline)
                                if let description = user.description, !description.isEmpty {
                                    Text(description)
                                        .font(.caption)
                                        .foregroundStyle(.secondary)
                                        .lineLimit(1)
                                }
                            }
                            Spacer(minLength: 6)
                            if user.isDisabled {
                                TagChip(text: "désactivé", symbol: "nosign")
                            } else if user.admin {
                                StatusBadge(text: "administrateur", color: Palette.warn)
                            }
                        }
                        .padding(.vertical, 2)
                        .accessibilityElement(children: .combine)
                    }
                } header: {
                    Text("Comptes DSM · \(users.count)")
                } footer: {
                    Text("\(Format.plural(response.admins.count, "compte")) avec les droits d'administration.")
                }
            }
        }
    }

    // MARK: - Actions

    private func confirmTask(_ task: SynoTask, _ action: String) {
        let titles = ["run": "Exécuter", "enable": "Activer", "disable": "Suspendre"]
        let title = titles[action] ?? action
        runner.confirm(
            "\(title) « \(task.name) » ?",
            message: action == "run"
                ? "La tâche part tout de suite sur \(host.name), en plus de sa planification habituelle."
                : "La planification DSM de cette tâche est modifiée sur \(host.name).",
            confirmLabel: title,
            isDestructive: action == "disable"
        ) { [client = session.client, hostID = host.id] in
            guard let client else { return nil }
            try await client.perform("/synology/\(hostID)/tasks",
                                     body: SynoTaskPayload(taskID: task.id, action: action))
            return "\(title) demandé sur « \(task.name) »."
        }
        Task {
            try? await Task.sleep(for: .seconds(2))
            await loadTasks(force: true)
        }
    }

    // MARK: - Paquets

    private func confirmPackage(_ item: SynoPackage, _ action: String) {
        let stopping = action == "stop"
        let title = stopping ? "Arrêter « \(item.name) » ?" : "Démarrer « \(item.name) » ?"
        runner.confirm(
            title,
            message: stopping
                ? "Le paquet s'arrête sur \(host.name) : ce qu'il sert devient indisponible jusqu'à son redémarrage."
                : "Le paquet démarre sur \(host.name).",
            confirmLabel: stopping ? "Arrêter" : "Démarrer",
            isDestructive: stopping
        ) { [client = session.client, hostID = host.id, packageID = item.id, name = item.name] in
            guard let client else { return nil }
            try await client.perform(
                "/synology/\(hostID)/package",
                body: SynoPackageActionPayload(packageID: packageID, action: action))
            return "« \(name) » \(stopping ? "arrêté" : "démarré")."
        }
        Task {
            try? await Task.sleep(for: .seconds(2))
            await loadPackages(force: true)
        }
    }

    private func confirmUpgrade(_ item: SynoPackage, _ update: SynoPackageUpdate?) {
        let target = update?.version ?? "la dernière version"
        runner.confirm(
            "Mettre à jour « \(item.name) » ?",
            message: "Le paquet passe de \(item.version ?? "?") à \(target) sur \(host.name). DSM l'interrompt le temps de l'installation.",
            confirmLabel: "Mettre à jour",
            isDestructive: false
        ) { [client = session.client, hostID = host.id, packageID = item.id, name = item.name] in
            guard let client else { return nil }
            let response = try await client.perform(
                "/synology/\(hostID)/package/upgrade",
                body: SynoPackageUpgradePayload(packageID: packageID))
            let detail = response["detail"]?.stringValue
            return detail ?? "Mise à jour de « \(name) » lancée."
        }
        Task {
            try? await Task.sleep(for: .seconds(5))
            await loadPackages(force: true)
        }
    }

    private func confirmUpgradeAll(_ response: SynoPackagesResponse) {
        let names = response.updates.map(\.name).joined(separator: ", ")
        runner.confirm(
            "Mettre à jour tous les paquets ?",
            message: "\(Format.plural(response.updates.count, "paquet")) seront mis à jour sur \(host.name) : \(names).\n\nDSM interrompt chaque paquet le temps de son installation. Un refus sur l'un n'empêche pas les autres.",
            confirmLabel: "Tout mettre à jour",
            isDestructive: false
        ) { [client = session.client, hostID = host.id] in
            guard let client else { return nil }
            let result: SynoUpgradeAllResult = try await client.post(
                "/synology/\(hostID)/packages/upgrade-all",
                body: SynoUpgradeAllPayload(packageIDs: nil))
            return result.report
        }
        Task {
            try? await Task.sleep(for: .seconds(5))
            await loadPackages(force: true)
        }
    }

    // MARK: - DSM et alimentation

    private func confirmDSMStep(_ step: SynoDSMStep, _ update: SynoDSMUpdate) {
        let installing = step == .install
        runner.confirm(
            installing ? "Installer la mise à jour DSM ?" : "Télécharger la mise à jour DSM ?",
            message: installing
                ? "\(host.name) installera DSM \(update.version ?? "?") puis redémarrera. Partages, paquets et machines virtuelles hébergés seront interrompus plusieurs minutes."
                : "Le paquet de mise à jour DSM \(update.version ?? "") est téléchargé sur \(host.name). Rien n'est interrompu à ce stade.",
            confirmLabel: installing ? "Installer et redémarrer" : "Télécharger",
            isDestructive: installing
        ) { [client = session.client, hostID = host.id] in
            guard let client else { return nil }
            let _: SynoDSMStepResult = try await client.post("/synology/\(hostID)/dsm-update/\(step.rawValue)")
            return installing
                ? "Installation lancée — le NAS va redémarrer."
                : "Téléchargement lancé sur le NAS."
        }
        Task {
            try? await Task.sleep(for: .seconds(4))
            await loadDSM(force: true)
        }
    }

    private func confirmPower(_ action: String) {
        let rebooting = action == "reboot"
        runner.confirm(
            rebooting ? "Redémarrer \(host.name) ?" : "Éteindre \(host.name) ?",
            message: rebooting
                ? "Le NAS redémarre : partages, paquets et machines virtuelles deviennent injoignables le temps du cycle."
                : "Le NAS s'éteint. Sans accès physique pour le rallumer, il faudra passer par l'interface de sa box ou son bouton d'alimentation.",
            confirmLabel: rebooting ? "Redémarrer" : "Éteindre",
            isDestructive: true
        ) { [client = session.client, hostID = host.id] in
            guard let client else { return nil }
            try await client.perform("/hosts/\(hostID)/power/\(action)")
            return rebooting
                ? "Redémarrage demandé — le NAS revient en quelques minutes."
                : "Extinction demandée."
        }
    }

    // MARK: - Réseau

    private var normalizedSearch: String {
        search.trimmingCharacters(in: .whitespaces).lowercased()
    }

    /// Chaque onglet a sa requête : ouvrir la fiche ne doit pas réveiller DSM
    /// quatre fois pour des données qu'on ne regardera peut-être pas.
    private func loadTab(force: Bool = false) async {
        switch tab {
        case .storage: break
        case .packages: await loadPackages(force: force)
        case .shares: await loadShares(force: force)
        case .system:
            await loadDSM(force: force)
            await loadServices(force: force)
            await loadTasks(force: force)
        case .access: await loadAccess(force: force)
        }
    }

    private func loadPackages(force: Bool) async {
        guard force || packages.value == nil, let client = session.client else { return }
        packages.begin()
        do {
            packages = .loaded(try await client.get("/synology/\(host.id)/packages"))
        } catch let error as APIError {
            if !error.isCancellation { packages = .failed(error) }
        } catch {
            packages = .failed(APIError.transport(error))
        }
    }

    private func loadDSM(force: Bool) async {
        guard force || dsm.value == nil, let client = session.client else { return }
        dsm.begin()
        do {
            dsm = .loaded(try await client.get("/synology/\(host.id)/dsm-update"))
        } catch let error as APIError {
            if !error.isCancellation { dsm = .failed(error) }
        } catch {
            dsm = .failed(APIError.transport(error))
        }
    }

    private func loadShares(force: Bool) async {
        guard force || shares.value == nil, let client = session.client else { return }
        shares.begin()
        do {
            shares = .loaded(try await client.get("/synology/\(host.id)/shares"))
        } catch let error as APIError {
            if !error.isCancellation { shares = .failed(error) }
        } catch {
            shares = .failed(APIError.transport(error))
        }
    }

    private func loadServices(force: Bool) async {
        guard force || services.value == nil, let client = session.client else { return }
        services.begin()
        do {
            services = .loaded(try await client.get("/synology/\(host.id)/services"))
        } catch let error as APIError {
            if !error.isCancellation { services = .failed(error) }
        } catch {
            services = .failed(APIError.transport(error))
        }
    }

    private func loadTasks(force: Bool) async {
        guard force || tasks.value == nil, let client = session.client else { return }
        tasks.begin()
        do {
            tasks = .loaded(try await client.get("/synology/\(host.id)/tasks"))
        } catch let error as APIError {
            if !error.isCancellation { tasks = .failed(error) }
        } catch {
            tasks = .failed(APIError.transport(error))
        }
    }

    private func loadAccess(force: Bool) async {
        guard force || access.value == nil, let client = session.client else { return }
        access.begin()
        do {
            access = .loaded(try await client.get("/synology/\(host.id)/access"))
        } catch let error as APIError {
            if !error.isCancellation { access = .failed(error) }
        } catch {
            access = .failed(APIError.transport(error))
        }
    }
}

enum SynoTab: String, CaseIterable, Identifiable {
    case storage, packages, shares, system, access

    var id: String { rawValue }

    var label: String {
        switch self {
        case .storage: "Stockage"
        case .packages: "Paquets"
        case .shares: "Partages"
        case .system: "Système"
        case .access: "Accès"
        }
    }
}

/// Section de liste qui porte elle-même son chargement et son erreur — les
/// onglets d'un NAS interrogent DSM séparément, chacun peut échouer seul.
private struct LoadableSection<Value: Sendable, Content: View>: View {
    let state: Loadable<Value>
    let retry: () async -> Void
    @ViewBuilder let content: (Value) -> Content

    var body: some View {
        switch state {
        case .idle, .loading:
            Section {
                HStack {
                    Spacer()
                    ProgressView()
                    Spacer()
                }
                .padding(.vertical, 20)
                .listRowBackground(Color.clear)
            }
        case .failed(let error):
            Section {
                InlineErrorBanner(error: error) { Task { await retry() } }
                    .listRowBackground(Color.clear)
            }
        case .loaded(let value):
            content(value)
        }
    }
}

// MARK: - Lignes

private struct VolumeRow: View {
    let volume: SynoVolume

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                Label(volume.name, systemImage: "externaldrive.fill")
                    .font(.subheadline)
                Spacer(minLength: 6)
                if let fs = volume.fs {
                    TagChip(text: fs)
                }
                if !volume.isHealthy {
                    StatusBadge(text: volume.status, color: Palette.danger,
                                symbol: "exclamationmark.triangle.fill")
                }
            }
            MetricBar(title: "\(Format.bytes(volume.used)) / \(Format.bytes(volume.total))",
                      value: volume.percent,
                      detail: Format.percent(volume.percent, digits: 1))
            Text("\(Format.bytes(volume.free)) libres")
                .font(.caption2)
                .foregroundStyle(.tertiary)
        }
        .padding(.vertical, 3)
    }
}

private struct DiskRow: View {
    let disk: SynoDisk

    var body: some View {
        HStack(spacing: 10) {
            Image(systemName: disk.isHealthy ? "internaldrive" : "internaldrive.badge.xmark")
                .foregroundStyle(disk.isHealthy ? .secondary : Palette.danger)
                .imageScale(.small)
                .frame(width: 20)

            VStack(alignment: .leading, spacing: 2) {
                Text(disk.name)
                    .font(.subheadline)
                Text(disk.label)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }

            Spacer(minLength: 6)

            VStack(alignment: .trailing, spacing: 3) {
                Text(Format.bytes(disk.size))
                    .font(.caption.monospacedDigit())
                    .foregroundStyle(.secondary)
                HStack(spacing: 5) {
                    if let temperature = disk.temp {
                        // 45 °C est le seuil au-delà duquel l'espérance de vie
                        // d'un disque mécanique commence à se dégrader.
                        Text(Format.temperature(temperature))
                            .font(.caption2.monospacedDigit())
                            .foregroundStyle(temperature >= 45 ? Palette.warn : Color.secondary)
                    }
                    if !disk.isHealthy {
                        StatusBadge(text: disk.smart ?? disk.status, color: Palette.danger)
                    }
                }
            }
        }
        .padding(.vertical, 2)
        .accessibilityElement(children: .combine)
    }
}

private struct PackageRow: View {
    let item: SynoPackage
    let update: SynoPackageUpdate?

    var body: some View {
        HStack(alignment: .top, spacing: 10) {
            Circle()
                .fill(item.isRunning ? Palette.ok : Palette.idle)
                .frame(width: 8, height: 8)
                .padding(.top, 6)

            VStack(alignment: .leading, spacing: 3) {
                Text(item.name)
                    .font(.subheadline)
                    .lineLimit(1)
                Text([item.version.map { "v\($0)" }, item.id]
                    .compactMap { $0 }.joined(separator: " · "))
                    .font(.caption2.monospaced())
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                if let update {
                    StatusBadge(text: "→ \(update.version ?? "?")", color: Palette.warn,
                                symbol: update.security
                                    ? "exclamationmark.shield.fill" : "arrow.up.circle.fill")
                }
            }

            Spacer(minLength: 6)

            VStack(alignment: .trailing, spacing: 3) {
                StatusBadge(text: item.statusLabel,
                            color: item.isRunning ? Palette.ok : Palette.idle)
                if let description = item.description, !description.isEmpty {
                    Text(description)
                        .font(.caption2)
                        .foregroundStyle(.tertiary)
                        .lineLimit(1)
                        .frame(maxWidth: 110, alignment: .trailing)
                }
            }
        }
        .padding(.vertical, 2)
        .opacity(item.isRunning ? 1 : 0.7)
        .accessibilityElement(children: .combine)
    }
}

/// Carte d'un paquet : la même information que la ligne, disposée pour une
/// grille — utile quand le NAS en héberge beaucoup et qu'on cherche un nom.
private struct PackageCard: View {
    let item: SynoPackage
    let update: SynoPackageUpdate?
    let onStart: () -> Void
    let onStop: () -> Void
    let onUpgrade: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 6) {
                Circle()
                    .fill(item.isRunning ? Palette.ok : Palette.idle)
                    .frame(width: 8, height: 8)
                Text(item.name)
                    .font(.subheadline.weight(.medium))
                    .lineLimit(1)
                Spacer(minLength: 0)
            }

            Text(item.version.map { "v\($0)" } ?? Format.placeholder)
                .font(.caption2.monospaced())
                .foregroundStyle(.secondary)

            if let update {
                Text("→ \(update.version ?? "?")")
                    .font(.caption2.monospaced())
                    .foregroundStyle(Palette.warn)
            } else {
                Text("à jour")
                    .font(.caption2)
                    .foregroundStyle(.tertiary)
            }

            if item.startable {
                Button(item.isRunning ? "Arrêter" : "Démarrer",
                       systemImage: item.isRunning ? "stop.circle" : "play.circle") {
                    item.isRunning ? onStop() : onStart()
                }
                .buttonStyle(.bordered)
                .controlSize(.mini)
                .tint(item.isRunning ? Palette.warn : Palette.ok)
            }
            if update != nil {
                Button("Mettre à jour", systemImage: "arrow.up.circle", action: onUpgrade)
                    .buttonStyle(.bordered)
                    .controlSize(.mini)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(12)
        .background(.quaternary.opacity(0.35), in: RoundedRectangle(cornerRadius: 12))
    }
}

private struct SynoTaskRow: View {
    let task: SynoTask

    var body: some View {
        HStack(spacing: 10) {
            Circle()
                .fill(task.enabled ? Palette.ok : Palette.idle)
                .frame(width: 8, height: 8)

            VStack(alignment: .leading, spacing: 2) {
                Text(task.name)
                    .font(.subheadline)
                    .lineLimit(1)
                Text([task.typeLabel, task.owner].compactMap { $0 }.joined(separator: " · "))
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }

            Spacer(minLength: 6)

            VStack(alignment: .trailing, spacing: 2) {
                if let succeeded = task.lastSucceeded {
                    Image(systemName: succeeded ? "checkmark.circle.fill" : "xmark.octagon.fill")
                        .foregroundStyle(succeeded ? Palette.ok : Palette.danger)
                        .imageScale(.small)
                }
                if let next = task.nextRun, task.enabled {
                    Text(next)
                        .font(.caption2.monospacedDigit())
                        .foregroundStyle(.tertiary)
                        .lineLimit(1)
                }
            }
        }
        .padding(.vertical, 2)
        .opacity(task.enabled ? 1 : 0.55)
        .accessibilityElement(children: .combine)
    }
}
