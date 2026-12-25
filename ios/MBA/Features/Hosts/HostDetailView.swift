import Charts
import SwiftUI

struct HostDetailView: View {
    let hostID: Int
    let fallbackName: String

    @Environment(SessionStore.self) private var session
    @Environment(LiveStore.self) private var live
    @Environment(\.dismiss) private var dismiss

    @State private var state: Loadable<Host> = .idle
    @State private var history: MetricHistory?
    @State private var range: MetricRange = .oneHour
    @State private var isLoadingHistory = false
    @State private var action = ActionRunner()
    @State private var upsState: Loadable<UPSOverview> = .idle

    // Actions en cours et journal des dernières actions du serveur.
    @State private var running: [ActionLogEntry] = []
    @State private var recent: [ActionLogEntry] = []
    @State private var expandedActionID: Int?

    // Panneaux propres à un type de machine.
    @State private var bmc: BMC?
    @State private var syno: SynologyHost?

    @State private var serviceName = ""
    @State private var showsAllProcesses = false
    @State private var isEditing = false
    @State private var confirmsDelete = false
    /// Terminal de conteneur : la destination est déclarée sur la `ScrollView`,
    /// hors du `LazyVStack`, pour que la pile la voie toujours.
    @State private var terminalTarget: Container?

    private var sample: [String: JSONValue] {
        // Le flux prime : il est plus frais que la réponse REST du chargement.
        let liveSample = live.sample(for: hostID)
        return liveSample.isEmpty ? (state.value?.sample ?? [:]) : liveSample
    }

    private var status: HostStatus {
        live.statuses[hostID] ?? state.value?.status ?? .unknown
    }

    /// Une action tourne côté serveur : les commandes de la fiche restent
    /// visibles mais inactives, sinon la seconde échouerait sur le verrou.
    private var isBusy: Bool { !running.isEmpty }

    var body: some View {
        ScrollView {
            LazyVStack(alignment: .leading, spacing: Metrics.sectionSpacing) {
                content
            }
            .padding(.horizontal)
            .padding(.bottom, Metrics.sectionSpacing)
        }
        .background(Color(.systemGroupedBackground))
        .navigationTitle(state.value?.name ?? fallbackName)
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .topBarTrailing) {
                if let host = state.value {
                    HostActionsMenu(host: host, runner: action, isBlocked: isBusy,
                                    onEdit: { isEditing = true },
                                    onDelete: { confirmsDelete = true }) {
                        await load()
                        await loadActions()
                    }
                }
            }
        }
        .refreshable {
            await load()
            await loadHistory()
            await loadActions()
        }
        .task { await load() }
        .task(id: range) { await loadHistory() }
        // Le bandeau d'action en cours se rafraîchit tant que la fiche est
        // ouverte : un `apt upgrade` dure plusieurs minutes.
        .task {
            while !Task.isCancelled {
                await loadRunning()
                try? await Task.sleep(for: .seconds(5))
            }
        }
        .navigationDestination(item: $terminalTarget) { container in
            TerminalScreen(hostID: container.hostID,
                           hostName: container.hostName ?? state.value?.name ?? fallbackName,
                           container: container.extID)
        }
        .sheet(isPresented: $isEditing) {
            if let host = state.value {
                HostFormView(subject: HostFormSubject(host: host)) { _ in
                    await load()
                }
            }
        }
        .confirmationDialog(deleteTitle, isPresented: $confirmsDelete, titleVisibility: .visible) {
            Button("Supprimer", role: .destructive) {
                Task { await deleteHost() }
            }
            Button("Annuler", role: .cancel) {}
        } message: {
            Text("La machine disparaît du parc et tout son historique de métriques est effacé. "
                + "Les alertes et les planifications qui la visaient tombent avec elle. "
                + "Cette action est irréversible.")
        }
        .actionResult(action)
    }

    private var deleteTitle: String {
        "Supprimer « \(state.value?.name ?? fallbackName) » ?"
    }

    // MARK: - Contenu

    @ViewBuilder
    private var content: some View {
        if let host = state.value {
            hostContent(host)
        } else if state.isFailed, let error = state.error {
            ErrorState(error: error) { Task { await load() } }
                .frame(maxWidth: .infinity, minHeight: 320)
        } else {
            ProgressView().controlSize(.large).frame(maxWidth: .infinity, minHeight: 320)
        }
    }

    @ViewBuilder
    private func hostContent(_ host: Host) -> some View {
        header(host)
        if isBusy { runningBanner }
        if host.kind == .ipmi { bmcSection(host) }
        if host.kind == .synology { synologySection }
        if host.kind.hasSystemMetrics && status == .online {
            gauges
            chartSection(host)
            if !sample.cpuCores.isEmpty { coresSection }
            if !sample.filesystems.isEmpty { filesystemsSection }
            if !sample.networkInterfaces.isEmpty { networkSection }
            if !sample.gpus.isEmpty { gpuSection }
            if !sample.temperatures.isEmpty || !sample.fans.isEmpty { sensorsSection }
            if !sample.processes.isEmpty { processesSection }
        } else if host.kind == .ups, status == .online {
            upsSection
        } else if status != .online, host.kind != .ipmi, host.kind != .synology {
            unreachableSection(host)
        }
        if host.kind == .docker || host.kind == .linux || host.kind == .proxmox {
            HostContainersSection(host: host) { container in
                terminalTarget = container
            }
        }
        if host.kind == .linux || host.kind == .docker {
            servicesSection(host)
        }
        if !recent.isEmpty { actionsJournalSection }
        detailsSection(host)
    }

    // MARK: - En-tête

    private func header(_ host: Host) -> some View {
        SectionBox {
            VStack(alignment: .leading, spacing: 12) {
                HStack(spacing: 12) {
                    Image(systemName: host.kind.symbol)
                        .font(.title)
                        .foregroundStyle(status.color)
                        .frame(width: 34)
                    VStack(alignment: .leading, spacing: 3) {
                        Text(host.kind.label)
                            .font(.subheadline.weight(.medium))
                        Text(host.displayAddress)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .textSelection(.enabled)
                    }
                    Spacer(minLength: 6)
                    StatusBadge(text: status.label, color: status.color)
                }

                if !host.tags.isEmpty {
                    ScrollView(.horizontal, showsIndicators: false) {
                        HStack(spacing: 6) {
                            ForEach(host.tags, id: \.self) { TagChip(text: $0, symbol: "tag") }
                        }
                    }
                    .scrollClipDisabled()
                }

                HStack(spacing: 16) {
                    if let uptime = sample.double("uptime") {
                        LabeledValue(label: "Actif depuis", value: Format.duration(uptime),
                                     symbol: "clock")
                    }
                }
                if let updates = host.pendingUpdates, updates > 0 {
                    Label(Format.plural(updates, "mise à jour en attente", "mises à jour en attente"),
                          systemImage: "arrow.down.circle")
                        .font(.caption)
                        .foregroundStyle(Palette.warn)
                }
            }
        }
    }

    // MARK: - Action en cours

    private var runningBanner: some View {
        SectionBox {
            VStack(alignment: .leading, spacing: 10) {
                HStack(spacing: 8) {
                    ProgressView().controlSize(.small)
                    Text(running.count == 1
                         ? "Une action est en cours sur cette machine"
                         : "\(running.count) actions sont en cours sur cette machine")
                        .font(.subheadline.weight(.medium))
                    Spacer(minLength: 4)
                    Button("Rafraîchir") { Task { await loadRunning() } }
                        .font(.caption.weight(.medium))
                        .buttonStyle(.plain)
                        .foregroundStyle(.tint)
                }
                ForEach(running) { entry in
                    VStack(alignment: .leading, spacing: 2) {
                        Text(entry.label)
                            .font(.caption.weight(.medium))
                        Text(entry.startedAt.map { "Depuis \(Format.ago($0))" }
                             ?? "Horodatage inconnu")
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                    }
                }
                Text("Les commandes sont désactivées tant que l'action n'est pas terminée.")
                    .font(.caption2)
                    .foregroundStyle(.tertiary)
            }
        }
    }

    // MARK: - Jauges

    private var gauges: some View {
        SectionBox("Charge", symbol: "speedometer") {
            VStack(spacing: 14) {
                HStack(spacing: 16) {
                    MetricRing(value: sample.double("cpu.usage"), label: "CPU",
                               caption: sample.double("cpu.count").map { "\(Int($0)) cœurs" })
                    MetricRing(value: sample.double("mem.percent"), label: "RAM",
                               caption: memoryCaption)
                    if let swap = sample.double("swap.percent"), (sample.double("swap.total") ?? 0) > 0 {
                        MetricRing(value: swap, label: "Swap", warnAt: 40, criticalAt: 70)
                    }
                    if let disk = sample.double("disk.percent") {
                        MetricRing(value: disk, label: "Disque", warnAt: 80, criticalAt: 92)
                    }
                    Spacer(minLength: 0)
                }

                Divider()

                HStack(spacing: 0) {
                    ForEach(loadValues, id: \.0) { item in
                        VStack(spacing: 2) {
                            Text(Format.number(item.1, digits: 2))
                                .font(.subheadline.monospacedDigit())
                            Text(item.0)
                                .font(.caption2)
                                .foregroundStyle(.secondary)
                        }
                        .frame(maxWidth: .infinity)
                    }
                    if let temperature = sample.double("temp.cpu") {
                        VStack(spacing: 2) {
                            Text(Format.temperature(temperature))
                                .font(.subheadline.monospacedDigit())
                                .foregroundStyle(Palette.severity(temperature, warn: 75, critical: 88))
                            Text("Température")
                                .font(.caption2)
                                .foregroundStyle(.secondary)
                        }
                        .frame(maxWidth: .infinity)
                    }
                }
            }
        }
    }

    private var loadValues: [(String, Double)] {
        [("Charge 1 min", sample.double("load.1")),
         ("5 min", sample.double("load.5")),
         ("15 min", sample.double("load.15"))]
            .compactMap { label, value in value.map { (label, $0) } }
    }

    private var memoryCaption: String? {
        guard let used = sample.double("mem.used"), let total = sample.double("mem.total"), total > 0
        else { return nil }
        return "\(Format.bytes(used, digits: 0)) / \(Format.bytes(total, digits: 0))"
    }

    // MARK: - Historique

    private func chartSection(_ host: Host) -> some View {
        SectionBox("Historique", symbol: "chart.xyaxis.line") {
            VStack(alignment: .leading, spacing: 12) {
                Picker("Fenêtre", selection: $range) {
                    ForEach(MetricRange.allCases) { Text($0.label).tag($0) }
                }
                .pickerStyle(.segmented)

                if isLoadingHistory && history == nil {
                    ProgressView().frame(maxWidth: .infinity, minHeight: 150)
                } else if let history, !history.isEmpty {
                    MetricChart(title: "Processeur",
                                unit: "%",
                                series: [("CPU", history.points("cpu.usage"), Color.accentColor)])
                    MetricChart(title: "Mémoire",
                                unit: "%",
                                series: [("RAM", history.points("mem.percent"), Color.purple),
                                         ("Swap", history.points("swap.percent"), Color.orange)])
                    MetricChart(title: "Réseau",
                                unit: "o/s",
                                formatter: { Format.bytes($0, digits: 0) },
                                series: [("Reçu", history.points("net.rx"), Color.teal),
                                         ("Émis", history.points("net.tx"), Color.pink)])
                    MetricChart(title: "Disque",
                                unit: "%",
                                series: [("Racine", history.points("disk.percent"), Color.mint)])
                    MetricChart(title: "Température",
                                unit: "°C",
                                formatter: { Format.temperature($0) },
                                series: [("CPU", history.points("temp.cpu"), Palette.warn)])
                    MetricChart(title: "Charge",
                                unit: "",
                                formatter: { Format.number($0, digits: 2) },
                                series: [("1 min", history.points("load.1"), Color.indigo)])
                } else {
                    Text("Aucun point sur cette période.")
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                        .frame(maxWidth: .infinity, minHeight: 80)
                }
            }
        }
    }

    // MARK: - Cœurs

    private var coresSection: some View {
        SectionBox("Cœurs", symbol: "cpu") {
            let cores = sample.cpuCores
            LazyVGrid(columns: Array(repeating: GridItem(.flexible(), spacing: 6),
                                     count: cores.count > 16 ? 8 : 4),
                      spacing: 8) {
                ForEach(Array(cores.enumerated()), id: \.offset) { index, value in
                    VStack(spacing: 3) {
                        RoundedRectangle(cornerRadius: 3)
                            .fill(.quaternary)
                            .frame(height: 26)
                            .overlay(alignment: .bottom) {
                                RoundedRectangle(cornerRadius: 3)
                                    .fill(Palette.severity(value))
                                    .frame(height: max(2, 26 * min(value / 100, 1)))
                            }
                        Text("\(index)")
                            .font(.system(size: 9))
                            .foregroundStyle(.tertiary)
                    }
                    .accessibilityElement(children: .ignore)
                    .accessibilityLabel("Cœur \(index)")
                    .accessibilityValue(Format.percent(value, digits: 0))
                }
            }
        }
    }

    // MARK: - Stockage

    private var filesystemsSection: some View {
        SectionBox("Systèmes de fichiers", symbol: "internaldrive") {
            VStack(spacing: 14) {
                ForEach(sample.filesystems) { filesystem in
                    MetricBar(title: filesystem.mount,
                              value: filesystem.percent,
                              detail: "\(Format.bytes(filesystem.used, digits: 0)) / \(Format.bytes(filesystem.total, digits: 0))",
                              warnAt: 80, criticalAt: 92)
                }
            }
        }
    }

    // MARK: - Réseau

    private var networkSection: some View {
        SectionBox("Réseau", symbol: "network") {
            VStack(spacing: 10) {
                ForEach(sample.networkInterfaces, id: \.name) { interface in
                    HStack {
                        Text(interface.name)
                            .font(.subheadline)
                        Spacer()
                        Label(Format.bitrate(interface.rx), systemImage: "arrow.down")
                            .font(.caption.monospacedDigit())
                            .foregroundStyle(.teal)
                        Label(Format.bitrate(interface.tx), systemImage: "arrow.up")
                            .font(.caption.monospacedDigit())
                            .foregroundStyle(.pink)
                    }
                }
            }
        }
    }

    // MARK: - GPU

    private var gpuSection: some View {
        SectionBox("Accélérateurs", symbol: "cpu.fill") {
            VStack(spacing: 16) {
                ForEach(sample.gpus) { gpu in
                    VStack(alignment: .leading, spacing: 8) {
                        HStack {
                            Text(gpu.name)
                                .font(.subheadline.weight(.medium))
                            Spacer()
                            if let temperature = gpu.temperature {
                                Text(Format.temperature(temperature))
                                    .font(.caption.monospacedDigit())
                                    .foregroundStyle(Palette.severity(temperature, warn: 80, critical: 92))
                            }
                            if let power = gpu.power {
                                Text(Format.watts(power))
                                    .font(.caption.monospacedDigit())
                                    .foregroundStyle(.secondary)
                            }
                        }
                        if let busy = gpu.busy {
                            MetricBar(title: "Occupation", value: busy)
                        }
                        if let vram = gpu.vramPercent {
                            MetricBar(title: gpu.hasUnifiedMemory ? "VRAM dédiée" : "VRAM",
                                      value: vram,
                                      detail: vramDetail(gpu))
                        }
                        if gpu.hasUnifiedMemory, let used = gpu.gttUsed, let total = gpu.gttTotal, total > 0 {
                            MetricBar(title: "GTT partagée",
                                      value: used / total * 100,
                                      detail: "\(Format.bytes(used, digits: 0)) / \(Format.bytes(total, digits: 0))")
                        }
                    }
                }
            }
        }
    }

    private func vramDetail(_ gpu: GPUEntry) -> String? {
        guard let used = gpu.vramUsed, let total = gpu.vramTotal, total > 0 else { return nil }
        return "\(Format.bytes(used, digits: 0)) / \(Format.bytes(total, digits: 0))"
    }

    // MARK: - Capteurs

    private var sensorsSection: some View {
        SectionBox("Capteurs", symbol: "thermometer.medium") {
            VStack(spacing: 8) {
                ForEach(sample.temperatures, id: \.name) { sensor in
                    HStack {
                        Text(sensor.name)
                            .font(.caption)
                            .lineLimit(1)
                            .truncationMode(.middle)
                        Spacer(minLength: 8)
                        Text(Format.temperature(sensor.value))
                            .font(.caption.monospacedDigit())
                            .foregroundStyle(Palette.severity(sensor.value, warn: 75, critical: 88))
                    }
                }
                if !sample.fans.isEmpty {
                    Divider()
                    ForEach(sample.fans, id: \.name) { fan in
                        HStack {
                            Label(fan.name, systemImage: "fan")
                                .font(.caption)
                                .lineLimit(1)
                                .truncationMode(.middle)
                            Spacer(minLength: 8)
                            Text(Format.rpm(fan.value))
                                .font(.caption.monospacedDigit())
                                .foregroundStyle(fan.value == 0 ? .secondary : .primary)
                        }
                    }
                }
                if !sample.powerSensors.isEmpty {
                    Divider()
                    ForEach(sample.powerSensors, id: \.name) { sensor in
                        HStack {
                            Label(sensor.name, systemImage: "bolt")
                                .font(.caption)
                                .lineLimit(1)
                            Spacer(minLength: 8)
                            Text(Format.watts(sensor.value))
                                .font(.caption.monospacedDigit())
                        }
                    }
                }
            }
        }
    }

    // MARK: - Processus

    private var processesSection: some View {
        let processes = sample.processes
        let visible = showsAllProcesses ? processes : Array(processes.prefix(8))
        return SectionBox("Processus les plus gourmands", symbol: "list.number",
                          accessory: processes.count > 8
                            ? AnyView(Button(showsAllProcesses ? "Réduire" : "Tout voir") {
                                showsAllProcesses.toggle()
                            }
                                .font(.caption.weight(.semibold)))
                            : nil) {
            VStack(spacing: 8) {
                ForEach(visible) { process in
                    HStack(spacing: 10) {
                        VStack(alignment: .leading, spacing: 1) {
                            Text(process.name)
                                .font(.caption)
                                .lineLimit(1)
                                .truncationMode(.middle)
                            Text("\(process.user) · \(process.pid)")
                                .font(.caption2)
                                .foregroundStyle(.tertiary)
                        }
                        Spacer(minLength: 6)
                        Text(Format.percent(process.cpu, digits: 1))
                            .font(.caption.monospacedDigit())
                            .foregroundStyle(Palette.severity(process.cpu))
                            .frame(width: 54, alignment: .trailing)
                        Text(Format.bytes(process.rss, digits: 0))
                            .font(.caption.monospacedDigit())
                            .foregroundStyle(.secondary)
                            .frame(width: 64, alignment: .trailing)
                    }
                }
                if showsAllProcesses && processes.count > 8 {
                    Text("\(Format.plural(processes.count, "processus")) remontés par le dernier relevé.")
                        .font(.caption2)
                        .foregroundStyle(.tertiary)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
            }
        }
    }

    // MARK: - Services

    private func servicesSection(_ host: Host) -> some View {
        SectionBox("Services systemd", symbol: "gearshape.2") {
            VStack(alignment: .leading, spacing: 10) {
                TextField("Nom du service (ex. nginx)", text: $serviceName)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                    .textFieldStyle(.roundedBorder)
                HStack(spacing: 10) {
                    Button("Redémarrer", systemImage: "arrow.clockwise") {
                        confirmService("restart", host, label: "Redémarrer")
                    }
                    Button("Arrêter", systemImage: "stop") {
                        confirmService("stop", host, label: "Arrêter")
                    }
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
                .disabled(cleanedService.isEmpty || isBusy)
                Text(isBusy
                     ? "Une action est déjà en cours sur cette machine."
                     : "L'ordre part par SSH et passe par systemctl. Le journal de l'action est conservé côté serveur.")
                    .font(.caption2)
                    .foregroundStyle(.tertiary)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
    }

    private var cleanedService: String {
        serviceName.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private func confirmService(_ verb: String, _ host: Host, label: String) {
        guard let client = session.client else { return }
        let service = cleanedService
        guard !service.isEmpty else { return }
        let id = host.id
        let name = host.name
        action.confirm("\(label) « \(service) »",
                       message: "Le service « \(service) » va être \(verb == "restart" ? "redémarré" : "arrêté") sur \(name).",
                       confirmLabel: label) {
            let response = try await client.perform(
                "/hosts/\(id)/service",
                body: ServiceActionBody(service: service, action: verb))
            return response["output"]?.stringValue.map { String($0.suffix(600)) }
                ?? response["detail"]?.stringValue
                ?? "Ordre transmis."
        }
    }

    // MARK: - Journal des actions

    private var actionsJournalSection: some View {
        SectionBox("Dernières actions", symbol: "list.bullet.rectangle") {
            VStack(alignment: .leading, spacing: 12) {
                ForEach(recent) { entry in
                    VStack(alignment: .leading, spacing: 6) {
                        Button {
                            expandedActionID = expandedActionID == entry.id ? nil : entry.id
                        } label: {
                            HStack(spacing: 8) {
                                Image(systemName: entry.symbol)
                                    .foregroundStyle(Palette.serviceStatus(entry.status))
                                    .imageScale(.small)
                                VStack(alignment: .leading, spacing: 1) {
                                    Text(entry.label)
                                        .font(.caption.weight(.medium))
                                        .lineLimit(1)
                                        .truncationMode(.middle)
                                    Text(journalSubtitle(entry))
                                        .font(.caption2)
                                        .foregroundStyle(.secondary)
                                        .lineLimit(1)
                                }
                                Spacer(minLength: 4)
                                Image(systemName: expandedActionID == entry.id
                                      ? "chevron.up" : "chevron.down")
                                    .font(.caption2)
                                    .foregroundStyle(.tertiary)
                            }
                        }
                        .buttonStyle(.plain)

                        // La sortie complète : un `apt upgrade` échoué ne se
                        // diagnostique qu'en lisant la fin du journal.
                        if expandedActionID == entry.id, let output = entry.fullOutput {
                            ScrollView([.horizontal, .vertical]) {
                                Text(output)
                                    .font(.system(size: 11, design: .monospaced))
                                    .textSelection(.enabled)
                                    .frame(maxWidth: .infinity, alignment: .leading)
                            }
                            .frame(maxHeight: 260)
                            .padding(8)
                            .background(Color(.secondarySystemGroupedBackground),
                                        in: RoundedRectangle(cornerRadius: 8))
                        }
                    }
                    if entry.id != recent.last?.id { Divider() }
                }
                Button("Rafraîchir le journal") { Task { await loadActions() } }
                    .font(.caption.weight(.medium))
                    .buttonStyle(.plain)
                    .foregroundStyle(.tint)
            }
        }
    }

    private func journalSubtitle(_ entry: ActionLogEntry) -> String {
        var parts = [entry.statusLabel]
        if let host = entry.hostName, !host.isEmpty { parts.append(host) }
        if let author = entry.author { parts.append("par \(author)") }
        if let started = entry.startedAt { parts.append(Format.ago(started)) }
        if let duration = entry.duration { parts.append(Format.duration(duration)) }
        return parts.joined(separator: " · ")
    }

    // MARK: - Panneau BMC

    @ViewBuilder
    private func bmcSection(_ host: Host) -> some View {
        if let bmc {
            SectionBox("Contrôleur hors-bande", symbol: "cpu") {
                VStack(spacing: 10) {
                    HStack(spacing: 12) {
                        StatusBadge(text: bmc.info.powerLabel,
                                    color: bmc.info.isPoweredOn ? Palette.ok : Palette.idle,
                                    symbol: "power")
                        if let health = bmc.info.healthWarning {
                            StatusBadge(text: health, color: Palette.warn,
                                        symbol: "exclamationmark.triangle")
                        }
                        Spacer(minLength: 0)
                        Text(bmc.modeLabel)
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                    }
                    LabeledValue(label: "Adresse de gestion", value: bmc.address, monospaced: true)
                    if let model = bmc.info.displayModel {
                        LabeledValue(label: "Modèle", value: model)
                    }
                    if let firmware = bmc.info.bmcFirmware {
                        LabeledValue(label: "Micrologiciel BMC", value: firmware)
                    }
                    if let watts = bmc.info.powerWatts {
                        LabeledValue(label: "Consommation", value: Format.watts(watts))
                    }
                    if let hottest = bmc.hottest {
                        HStack {
                            Text("Capteur le plus chaud")
                                .foregroundStyle(.secondary)
                                .font(.callout)
                            Spacer(minLength: 12)
                            Text("\(hottest.name) · \(Format.temperature(hottest.value))")
                                .font(.callout.monospacedDigit())
                                .foregroundStyle(Palette.severity(hottest.value, warn: 75, critical: 88))
                        }
                    }
                    if let fastest = bmc.fastestFan {
                        LabeledValue(label: "Ventilateur le plus rapide", value: Format.rpm(fastest))
                    }
                    if !bmc.info.psus.isEmpty {
                        Divider()
                        ForEach(bmc.info.psus) { psu in
                            HStack {
                                Text(psu.name ?? psu.model ?? "Alimentation")
                                    .font(.caption)
                                    .lineLimit(1)
                                Spacer(minLength: 8)
                                Text(psu.isAbsent ? "Absente" : (psu.status ?? Format.placeholder))
                                    .font(.caption.monospacedDigit())
                                    .foregroundStyle(psu.isAbsent
                                                     ? Color.secondary
                                                     : (psu.isHealthy ? Palette.ok : Palette.warn))
                            }
                        }
                    }
                    if !bmc.temps.isEmpty || !bmc.fans.isEmpty {
                        Divider()
                        ForEach(bmc.temps.sorted { $0.key < $1.key }, id: \.key) { name, value in
                            HStack {
                                Text(name).font(.caption).lineLimit(1)
                                Spacer(minLength: 8)
                                Text(Format.temperature(value))
                                    .font(.caption.monospacedDigit())
                                    .foregroundStyle(Palette.severity(value, warn: 75, critical: 88))
                            }
                        }
                    }
                    Text("Les ordres d'alimentation de ce contrôleur sont dans le menu Actions.")
                        .font(.caption2)
                        .foregroundStyle(.tertiary)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
            }
        } else if status != .online {
            unreachableSection(host)
        }
    }

    // MARK: - Panneau Synology

    @ViewBuilder
    private var synologySection: some View {
        if let syno {
            SectionBox("NAS Synology", symbol: "externaldrive.connected.to.line.below") {
                VStack(alignment: .leading, spacing: 12) {
                    LabeledValue(label: "Modèle", value: syno.info.model)
                    LabeledValue(label: "DSM", value: syno.info.dsmVersion)
                    LabeledValue(label: "Numéro de série", value: syno.info.serial)
                    if let temperature = syno.info.temperature {
                        LabeledValue(label: "Température du NAS",
                                     value: Format.temperature(temperature))
                    }
                    if !syno.volumes.isEmpty {
                        Divider()
                        ForEach(syno.volumes) { volume in
                            MetricBar(title: volume.name,
                                      value: volume.percent,
                                      detail: "\(Format.bytes(volume.used, digits: 0)) / \(Format.bytes(volume.total, digits: 0))",
                                      warnAt: 80, criticalAt: 92)
                        }
                    }
                    let failing = syno.failingDisks
                    if !failing.isEmpty {
                        Label(Format.plural(failing.count, "disque en anomalie", "disques en anomalie"),
                              systemImage: "exclamationmark.triangle.fill")
                            .font(.caption.weight(.medium))
                            .foregroundStyle(Palette.danger)
                    }
                    if !syno.disks.isEmpty {
                        Divider()
                        ForEach(syno.disks) { disk in
                            HStack(spacing: 8) {
                                Text(disk.name)
                                    .font(.caption)
                                    .lineLimit(1)
                                Text(disk.label.isEmpty ? "—" : disk.label)
                                    .font(.caption2)
                                    .foregroundStyle(.secondary)
                                    .lineLimit(1)
                                Spacer(minLength: 6)
                                if let temperature = disk.temp {
                                    Text(Format.temperature(temperature))
                                        .font(.caption.monospacedDigit())
                                        .foregroundStyle(Palette.severity(temperature, warn: 45, critical: 55))
                                }
                                StatusBadge(text: disk.isHealthy ? "OK" : (disk.smart ?? disk.status),
                                            color: disk.isHealthy ? Palette.ok : Palette.warn)
                            }
                        }
                    }
                }
            }
        }
    }

    // MARK: - Hors ligne / détails

    private func unreachableSection(_ host: Host) -> some View {
        SectionBox {
            VStack(alignment: .leading, spacing: 8) {
                Label(status == .offline ? "Machine injoignable" : "Aucune donnée",
                      systemImage: "bolt.horizontal.circle")
                    .font(.subheadline.weight(.medium))
                    .foregroundStyle(status.color)
                if let error = host.lastError {
                    Text(error)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .textSelection(.enabled)
                }
                if let lastSeen = host.lastSeen {
                    Text("Dernier contact \(Format.ago(lastSeen))")
                        .font(.caption)
                        .foregroundStyle(.tertiary)
                }
            }
        }
    }

    private func detailsSection(_ host: Host) -> some View {
        SectionBox("Fiche", symbol: "info.circle") {
            VStack(spacing: 10) {
                LabeledValue(label: "Adresse", value: host.address, monospaced: true)
                LabeledValue(label: "Port", value: host.port.map(String.init))
                LabeledValue(label: "Type", value: host.kind.label)
                if let category = host.category {
                    LabeledValue(label: "Catégorie", value: category)
                }
                if let location = host.location {
                    LabeledValue(label: "Emplacement", value: location)
                }
                LabeledValue(label: "Dernier contact", value: Format.dateTime(host.lastSeen))
                LabeledValue(label: "Collecte", value: host.enabled ? "Active" : "Suspendue")
                if let notes = host.notes, !notes.isEmpty {
                    Divider()
                    Text(notes)
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
                Divider()
                Button("Modifier la machine", systemImage: "square.and.pencil") {
                    isEditing = true
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
            }
        }
    }

    // MARK: - Onduleurs (kind = ups)

    /// Un hôte NUT n'a ni CPU, ni disque : sa fiche montre les onduleurs du
    /// collecteur NUT, les mêmes cartes que l'écran Onduleurs.
    private var upsSection: some View {
        Group {
            switch upsState {
            case .idle, .loading:
                ProgressView().controlSize(.large)
                    .frame(maxWidth: .infinity, minHeight: 160)
            case .failed(let error):
                InlineErrorBanner(error: error) { Task { await loadUps() } }
            case .loaded(let overview):
                if let row = overview.ups.first(where: { $0.id == hostID }), !row.devices.isEmpty {
                    ForEach(row.devices, id: \.name) { device in
                        UPSDeviceCard(hostID: hostID, device: device, overviewLive: row.live)
                    }
                } else {
                    EmptyState(title: "Aucun onduleur détecté sur ce serveur",
                               message: "Le serveur NUT n'a renvoyé aucun onduleur pour l'instant.",
                               symbol: "battery.100.bolt")
                }
            }
        }
    }

    private func loadUps() async {
        guard let client = session.client else { return }
        upsState.begin()
        do {
            upsState = .loaded(try await client.get("/ups/overview"))
        } catch let error as APIError {
            if error.kind == .unauthorized { session.handleUnauthorized() }
            if !error.isCancellation { upsState = .failed(error) }
        } catch {
            upsState = .failed(APIError.transport(error))
        }
    }

    // MARK: - Chargement

    private func load() async {
        guard let client = session.client else { return }
        state.begin()
        do {
            let host: Host = try await client.get("/hosts/\(hostID)")
            state = .loaded(host)
            if host.kind == .ups { await loadUps() }
            if host.kind == .ipmi { await loadBMC() }
            if host.kind == .synology { await loadSynology() }
            await loadActions()
        } catch let error as APIError {
            if error.kind == .unauthorized { session.handleUnauthorized() }
            if !error.isCancellation { state = .failed(error) }
        } catch {
            state = .failed(APIError.transport(error))
        }
    }

    private func loadHistory() async {
        guard let client = session.client else { return }
        isLoadingHistory = true
        defer { isLoadingHistory = false }
        do {
            history = try await client.get(
                "/hosts/\(hostID)/metrics",
                query: ["metrics": "cpu.usage,mem.percent,swap.percent,net.rx,net.tx,disk.percent,temp.cpu,load.1",
                        "range": range.rawValue,
                        "points": "180"])
        } catch {
            // L'historique est un complément : son absence ne doit pas masquer
            // les valeurs temps réel déjà affichées.
            history = nil
        }
    }

    /// Actions en cours sur cette machine — le bandeau qui les montre est
    /// rafraîchi en boucle, son absence n'est jamais une erreur visible.
    private func loadRunning() async {
        guard let client = session.client else { return }
        do {
            let entries: [ActionLogEntry] = try await client.get(
                "/hosts/\(hostID)/actions",
                query: ["status": "running", "limit": "10"])
            running = entries
        } catch {
            // Silencieux : un bandeau manquant ne casse pas la fiche.
        }
    }

    /// Dernières actions, avec leur sortie complète (`GET /actions?limit=5`).
    private func loadActions() async {
        guard let client = session.client else { return }
        do {
            recent = try await client.get("/actions", query: ["limit": "5"])
        } catch {
            recent = []
        }
        await loadRunning()
    }

    private func loadBMC() async {
        guard let client = session.client else { return }
        do {
            let list: BMCList = try await client.get("/ipmi")
            bmc = list.bmcs.first { $0.id == hostID }
        } catch {
            bmc = nil
        }
    }

    private func loadSynology() async {
        guard let client = session.client else { return }
        do {
            let hosts: [SynologyHost] = try await client.get("/synology/hosts")
            syno = hosts.first { $0.id == hostID }
        } catch {
            syno = nil
        }
    }

    private func deleteHost() async {
        guard let client = session.client else { return }
        do {
            try await client.delete("/hosts/\(hostID)")
            // La liste des machines se relit au retour : dépiler suffit, elle
            // recharge au `task` de son propre écran.
            dismiss()
        } catch let apiError as APIError {
            if apiError.kind == .unauthorized { session.handleUnauthorized() }
            action.outcome = ActionRunner.Outcome(title: "Suppression impossible",
                                                  succeeded: false, detail: apiError.message)
        } catch {
            action.outcome = ActionRunner.Outcome(title: "Suppression impossible",
                                                  succeeded: false,
                                                  detail: error.localizedDescription)
        }
    }
}

// MARK: - Graphique

/// Graphique multi-séries avec axes, échelle et légende.
struct MetricChart: View {
    let title: String
    var unit: String = ""
    var formatter: ((Double) -> String)?
    let series: [(name: String, points: [MetricPoint], color: Color)]

    private var plotted: [(name: String, points: [MetricPoint], color: Color)] {
        series.filter { $0.points.count > 1 }
    }

    var body: some View {
        if plotted.isEmpty {
            EmptyView()
        } else {
            VStack(alignment: .leading, spacing: 6) {
                HStack {
                    Text(title)
                        .font(.caption.weight(.medium))
                        .foregroundStyle(.secondary)
                    Spacer()
                    ForEach(plotted, id: \.name) { entry in
                        HStack(spacing: 3) {
                            Circle().fill(entry.color).frame(width: 6, height: 6)
                            Text(entry.name).font(.caption2).foregroundStyle(.secondary)
                        }
                    }
                }

                Chart {
                    ForEach(plotted, id: \.name) { entry in
                        ForEach(entry.points) { point in
                            LineMark(x: .value("Instant", point.date),
                                     y: .value(unit, point.value))
                                .foregroundStyle(entry.color)
                                .interpolationMethod(.monotone)
                        }
                        .foregroundStyle(by: .value("Série", entry.name))
                    }
                }
                .chartForegroundStyleScale(domain: plotted.map(\.name),
                                           range: plotted.map(\.color))
                .chartLegend(.hidden)
                .chartYAxis {
                    AxisMarks(position: .leading) { value in
                        AxisGridLine()
                        AxisValueLabel {
                            if let number = value.as(Double.self) {
                                Text(formatter?(number) ?? "\(Int(number))\(unit)")
                                    .font(.caption2)
                            }
                        }
                    }
                }
                .chartXAxis {
                    AxisMarks(preset: .aligned) { _ in
                        AxisGridLine()
                        AxisValueLabel(format: .dateTime.hour().minute())
                    }
                }
                .frame(height: 130)
            }
        }
    }
}
