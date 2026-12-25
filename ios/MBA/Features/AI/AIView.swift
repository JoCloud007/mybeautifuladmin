import SwiftUI

/// IA & accélérateurs : les serveurs d'inférence du parc et les cartes qui les
/// portent.
///
/// Deux questions traversent l'écran : qu'est-ce qui est chargé en mémoire — la
/// VRAM est la ressource rare — et qu'est-ce qui reste sur le disque. Le
/// dialogue avec un modèle est accessible d'ici, ce qui fait du téléphone une
/// console d'essai autant qu'une console de supervision.
struct AIView: View {
    @Environment(SessionStore.self) private var session

    @State private var state: Loadable<AIOverview> = .idle
    @State private var search = ""
    @State private var runner = ActionRunner()
    @State private var isAdding = false
    @State private var editing: AIEndpoint?

    var body: some View {
        List {
            if let error = state.error, state.value != nil {
                InlineErrorBanner(error: error) { Task { await load() } }
                    .listRowBackground(Color.clear)
            }

            if let overview = state.value {
                if overview.endpoints.isEmpty && overview.accelerators.isEmpty {
                    Section {
                        EmptyState(
                            title: "Aucun serveur d'inférence",
                            message: "Rattache un serveur Ollama ou une API compatible OpenAI (vLLM) pour suivre ses modèles depuis MBA, en télécharger, et dialoguer avec eux.\n\nLe serveur d'inférence est testé avant d'être enregistré : une adresse injoignable est refusée tout de suite.",
                            symbol: "brain",
                            actionTitle: "Ajouter un serveur",
                            action: { isAdding = true })
                            .listRowBackground(Color.clear)
                    }
                } else {
                    summarySection(overview)
                    endpointsSection(overview)
                    acceleratorsSection(overview)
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
        .navigationTitle("IA & accélérateurs")
        .searchable(text: $search, prompt: "Serveur, modèle")
        .refreshable { await load() }
        .task { await load() }
        .toolbar {
            ToolbarItem(placement: .topBarTrailing) {
                Button("Nouveau serveur", systemImage: "plus") { isAdding = true }
            }
        }
        .sheet(isPresented: $isAdding) {
            EndpointEditorView(endpoint: nil) { await load() }
        }
        .sheet(item: $editing) { endpoint in
            EndpointEditorView(endpoint: endpoint) { await load() }
        }
        .navigationDestination(for: AIEndpoint.self) { endpoint in
            EndpointDetailView(endpoint: endpoint, onChange: { await load() })
        }
        .actionResult(runner)
    }

    // MARK: - Synthèse

    private func summarySection(_ overview: AIOverview) -> some View {
        let summary = overview.summary
        return Section {
            LazyVGrid(columns: [GridItem(.flexible(), spacing: 10),
                                GridItem(.flexible(), spacing: 10)], spacing: 10) {
                StatTile(value: "\(summary.endpointsOnline)", label: "Serveurs en ligne",
                         symbol: "server.rack",
                         tint: summary.endpointsOnline > 0 ? Palette.ok : Palette.danger,
                         trailing: "/ \(overview.endpoints.count)")
                StatTile(value: Format.integer(summary.modelsTotal), label: "Modèles",
                         symbol: "shippingbox")
                StatTile(value: Format.integer(summary.modelsLoaded), label: "En mémoire",
                         symbol: "memorychip",
                         tint: summary.modelsLoaded > 0 ? Palette.ok : Palette.idle)
                StatTile(value: Format.bytes(summary.vramLoaded), label: "VRAM occupée",
                         symbol: "gauge.with.dots.needle.bottom.50percent")
            }
            .listRowInsets(EdgeInsets(top: 8, leading: 16, bottom: 4, trailing: 16))
        }
        .listRowBackground(Color.clear)
    }

    // MARK: - Serveurs

    @ViewBuilder
    private func endpointsSection(_ overview: AIOverview) -> some View {
        let visible = overview.endpoints.filter { $0.matches(normalizedSearch) }
        if !visible.isEmpty {
            Section("Serveurs d'inférence") {
                ForEach(visible) { endpoint in
                    NavigationLink(value: endpoint) {
                        EndpointRow(endpoint: endpoint)
                    }
                    .swipeActions(edge: .trailing) {
                        Button("Supprimer", systemImage: "trash", role: .destructive) {
                            confirmDelete(endpoint)
                        }
                        Button("Modifier", systemImage: "pencil") {
                            editing = endpoint
                        }
                        .tint(Palette.warn)
                    }
                }
            }
        }
    }

    // MARK: - Accélérateurs

    @ViewBuilder
    private func acceleratorsSection(_ overview: AIOverview) -> some View {
        let visible = overview.accelerators.filter {
            normalizedSearch.isEmpty || $0.label.lowercased().contains(normalizedSearch)
        }
        if !visible.isEmpty {
            Section {
                ForEach(visible) { accelerator in
                    AcceleratorCard(accelerator: accelerator)
                }
            } header: {
                Text("Accélérateurs")
            } footer: {
                Text("La VRAM est la ressource qui décide de ce qu'on peut faire tourner : un modèle qui n'y tient pas déborde sur le processeur et devient très lent.")
            }
        }
    }

    // MARK: - Actions

    private func confirmDelete(_ endpoint: AIEndpoint) {
        let loaded = endpoint.loaded.count
        runner.confirm(
            "Supprimer « \(endpoint.name) » ?",
            message: loaded > 0
                ? "Le serveur sort de MBA avec ses modèles résidents (\(Format.plural(loaded, "modèle")) chargé\(loaded > 1 ? "s" : "")). Rien n'est arrêté sur la machine : l'inférence continue d'elle-même."
                : "Le serveur sort de MBA. Rien n'est arrêté sur la machine : l'inférence continue d'elle-même.",
            confirmLabel: "Supprimer"
        ) { [client = session.client] in
            guard let client else { return nil }
            try await client.delete("/ai/endpoints/\(endpoint.id)")
            return "Serveur supprimé."
        }
        Task {
            try? await Task.sleep(for: .seconds(2))
            await load()
        }
    }

    // MARK: - Données

    private var normalizedSearch: String {
        search.trimmingCharacters(in: .whitespaces).lowercased()
    }

    private func load() async {
        guard let client = session.client else { return }
        state.begin()
        do {
            state = .loaded(try await client.get("/ai/overview"))
        } catch let error as APIError {
            if error.kind == .unauthorized { session.handleUnauthorized() }
            if !error.isCancellation { state = .failed(error) }
        } catch {
            state = .failed(APIError.transport(error))
        }
    }
}

// MARK: - Lignes

private struct EndpointRow: View {
    let endpoint: AIEndpoint

    var body: some View {
        HStack(spacing: 10) {
            Image(systemName: "brain")
                .foregroundStyle(endpoint.isOnline ? Palette.ok : Palette.danger)
                .imageScale(.small)
                .frame(width: 22)

            VStack(alignment: .leading, spacing: 3) {
                Text(endpoint.name)
                    .font(.subheadline)
                    .lineLimit(1)
                Text(endpoint.url)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .truncationMode(.middle)

                HStack(spacing: 5) {
                    StatusBadge(text: endpoint.isOnline ? "en ligne" : "injoignable",
                                color: endpoint.isOnline ? Palette.ok : Palette.danger)
                    if !endpoint.loaded.isEmpty {
                        StatusBadge(text: "\(endpoint.loaded.count) en mémoire",
                                    color: Palette.ok, symbol: "memorychip")
                    }
                    if let version = endpoint.version, !version.isEmpty {
                        TagChip(text: "v\(version)")
                    }
                    if endpoint.kind != "ollama" {
                        TagChip(text: endpoint.kindLabel ?? endpoint.kind)
                    }
                }

                if let error = endpoint.error, !error.isEmpty {
                    Text(error)
                        .font(.caption2)
                        .foregroundStyle(Palette.danger)
                        .lineLimit(2)
                }
            }

            Spacer(minLength: 4)

            VStack(alignment: .trailing, spacing: 2) {
                Text("\(endpoint.models.count)")
                    .font(.caption.monospacedDigit())
                Text("modèles")
                    .font(.system(size: 9))
                    .foregroundStyle(.tertiary)
            }
        }
        .padding(.vertical, 2)
        .accessibilityElement(children: .combine)
    }
}

private struct AcceleratorCard: View {
    let accelerator: Accelerator

    @Environment(LiveStore.self) private var live

    var body: some View {
        let _ = live.tick
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Text(accelerator.label)
                    .font(.subheadline.weight(.medium))
                Spacer(minLength: 6)
                if accelerator.unified {
                    TagChip(text: "mémoire unifiée")
                }
            }

            HStack(spacing: 18) {
                MetricRing(value: accelerator.busy, label: "Calcul")
                MetricRing(value: accelerator.vramPercent, label: "VRAM",
                           caption: accelerator.vramTotal.map { Format.bytes($0) })
                VStack(alignment: .leading, spacing: 4) {
                    if let temp = accelerator.temp, temp > 0 {
                        Label(Format.temperature(temp), systemImage: "thermometer.medium")
                            .foregroundStyle(Palette.severity(temp, warn: 75, critical: 90))
                    }
                    if let power = accelerator.powerLabel {
                        Label(power, systemImage: "bolt.fill")
                    }
                    if let clock = accelerator.sclk, clock > 0 {
                        Label(Format.frequency(clock), systemImage: "speedometer")
                    }
                    if let memoryClock = accelerator.mclk, memoryClock > 0 {
                        // La fréquence mémoire explique une bande passante qui
                        // s'effondre alors que le calcul ne force pas.
                        Label(Format.frequency(memoryClock), systemImage: "memorychip")
                    }
                    if let fan = accelerator.fan, fan > 0 {
                        Label(Format.rpm(fan), systemImage: "fan")
                    }
                }
                .font(.caption)
                .foregroundStyle(.secondary)
            }

            // L'enveloppe de puissance : quand la carte y touche, ce n'est plus
            // le calcul qui limite, c'est le budget électrique.
            if let share = accelerator.powerShare, let label = accelerator.powerLabel {
                MetricBar(title: "Enveloppe de puissance", value: share, detail: label)
            }

            if let hostID = accelerator.hostID {
                let points = live.series("gpu.busy", for: hostID)?.points ?? []
                if points.count > 1 {
                    Sparkline(points: points, tint: Color.accentColor)
                        .frame(height: 42)
                        .accessibilityLabel("Occupation récente de la carte")
                }
            }

            // Sur mémoire unifiée, la VRAM sort de la RAM système : afficher le
            // GTT évite de croire qu'il reste de la place quand il n'y en a plus.
            if accelerator.unified, let used = accelerator.gttUsed, let total = accelerator.gttTotal,
               total > 0 {
                MetricBar(title: "Mémoire partagée (GTT)",
                          value: used / total * 100,
                          detail: "\(Format.bytes(used)) / \(Format.bytes(total))")
            }
        }
        .padding(.vertical, 4)
    }
}

// MARK: - Fiche d'un serveur

private struct EndpointDetailView: View {
    let endpoint: AIEndpoint
    let onChange: () async -> Void

    @Environment(SessionStore.self) private var session

    @State private var runner = ActionRunner()
    @State private var search = ""
    @State private var chatModel: String?
    @State private var isPulling = false
    @State private var isEditing = false

    var body: some View {
        List {
            Section {
                LazyVGrid(columns: [GridItem(.flexible(), spacing: 10),
                                    GridItem(.flexible(), spacing: 10)], spacing: 10) {
                    StatTile(value: endpoint.isOnline ? "En ligne" : "Injoignable",
                             label: "État", symbol: "bolt.horizontal",
                             tint: endpoint.isOnline ? Palette.ok : Palette.danger)
                    StatTile(value: "\(endpoint.models.count)", label: "Modèles",
                             symbol: "shippingbox",
                             trailing: Format.bytes(endpoint.diskUsed))
                    StatTile(value: "\(endpoint.loaded.count)", label: "En mémoire",
                             symbol: "memorychip",
                             tint: endpoint.loaded.isEmpty ? Palette.idle : Palette.ok,
                             trailing: endpoint.loaded.isEmpty
                                 ? nil : Format.bytes(endpoint.vramUsed))
                    StatTile(value: endpoint.version.map { "v\($0)" } ?? Format.placeholder,
                             label: "Version", symbol: "number")
                }
                .listRowInsets(EdgeInsets(top: 8, leading: 16, bottom: 4, trailing: 16))
            } footer: {
                Text(endpoint.url)
                    .font(.caption.monospaced())
            }
            .listRowBackground(Color.clear)

            if let hostID = endpoint.hostID {
                HostVitalsSection(hostID: hostID, name: endpoint.hostName)
            }

            if !endpoint.loaded.isEmpty {
                Section {
                    ForEach(endpoint.loaded) { model in
                        LoadedRow(model: model)
                            .swipeActions(edge: .trailing) {
                                if endpoint.can("unload") {
                                    Button("Décharger", systemImage: "eject") {
                                        confirmUnload(model)
                                    }
                                    .tint(Palette.warn)
                                }
                            }
                    }
                } header: {
                    Text("Résidents en mémoire")
                } footer: {
                    Text(endpoint.can("unload")
                         ? "Un modèle résident répond sans délai de chargement. Ollama le décharge de lui-même après quelques minutes d'inactivité."
                         : "Ce serveur garde son modèle résident tant qu'il tourne : rien à charger ni à décharger.")
                }
            }

            let visible = endpoint.models.filter { $0.matches(normalizedSearch) }
            Section("Modèles · \(visible.count)") {
                if visible.isEmpty {
                    Text(endpoint.models.isEmpty
                         ? "Aucun modèle installé sur ce serveur."
                         : "Aucun modèle ne correspond à « \(search) ».")
                        .font(.callout)
                        .foregroundStyle(.secondary)
                } else {
                    ForEach(visible) { model in
                        ModelRow(model: model, isLoaded: endpoint.isLoaded(model))
                            .contentShape(.rect)
                            .onTapGesture {
                                // Le dialogue n'existe que sur les serveurs qui
                                // l'annoncent : sur une API sans chat, toucher
                                // la ligne ne doit rien ouvrir.
                                if endpoint.can("chat") { chatModel = model.name }
                            }
                            .swipeActions(edge: .leading) {
                                if endpoint.can("chat") {
                                    Button("Discuter", systemImage: "bubble.left.and.bubble.right") {
                                        chatModel = model.name
                                    }
                                    .tint(.accentColor)
                                }
                            }
                            .swipeActions(edge: .trailing) {
                                if endpoint.can("delete") {
                                    Button("Supprimer", systemImage: "trash", role: .destructive) {
                                        confirmDelete(model)
                                    }
                                }
                            }
                    }
                }
            }
        }
        .listStyle(.insetGrouped)
        .navigationTitle(endpoint.name)
        .navigationBarTitleDisplayMode(.inline)
        .searchable(text: $search, prompt: "Modèle")
        .toolbar {
            ToolbarItem(placement: .topBarTrailing) {
                Menu {
                    Button("Modifier le serveur", systemImage: "pencil") { isEditing = true }
                    if endpoint.can("pull") {
                        Button("Télécharger un modèle", systemImage: "arrow.down.circle") {
                            isPulling = true
                        }
                    }
                    Divider()
                    Button("Supprimer le serveur", systemImage: "trash", role: .destructive) {
                        confirmDeleteEndpoint()
                    }
                } label: {
                    Label("Actions", systemImage: "ellipsis.circle")
                }
            }
        }
        .sheet(item: Binding(get: { chatModel.map(ChatTarget.init) },
                             set: { chatModel = $0?.model })) { target in
            ChatView(endpoint: endpoint, model: target.model)
        }
        .sheet(isPresented: $isEditing) {
            EndpointEditorView(endpoint: endpoint) { await onChange() }
        }
        .sheet(isPresented: $isPulling) {
            ModelPullView(endpoint: endpoint) { await onChange() }
        }
        .actionResult(runner)
    }

    private func confirmDeleteEndpoint() {
        runner.confirm(
            "Supprimer « \(endpoint.name) » ?",
            message: "Le serveur sort de MBA. Rien n'est arrêté sur la machine : un serveur d'inférence continue de tourner pour les autres clients.",
            confirmLabel: "Supprimer"
        ) { [client = session.client, id = endpoint.id] in
            guard let client else { return nil }
            try await client.delete("/ai/endpoints/\(id)")
            return "Serveur supprimé."
        }
        Task {
            try? await Task.sleep(for: .seconds(2))
            await onChange()
        }
    }

    private var normalizedSearch: String {
        search.trimmingCharacters(in: .whitespaces).lowercased()
    }

    private func confirmUnload(_ model: LoadedModel) {
        runner.confirm(
            "Décharger « \(model.name) » ?",
            message: "Le modèle libère \(Format.bytes(model.sizeVRAM)) de mémoire. La prochaine requête le rechargera, ce qui prendra quelques secondes.",
            confirmLabel: "Décharger",
            isDestructive: false
        ) { [client = session.client, id = endpoint.id] in
            guard let client else { return nil }
            try await client.perform("/ai/endpoints/\(id)/unload/\(Self.escape(model.name))")
            return "« \(model.name) » a quitté la mémoire."
        }
        Task { await reloadSoon() }
    }

    private func confirmDelete(_ model: AIModel) {
        runner.confirm(
            "Supprimer « \(model.name) » ?",
            message: "Le modèle est effacé du disque du serveur (\(Format.bytes(model.size))). Il faudra le retélécharger pour s'en resservir.",
            confirmLabel: "Supprimer"
        ) { [client = session.client, id = endpoint.id] in
            guard let client else { return nil }
            try await client.delete("/ai/endpoints/\(id)/models/\(Self.escape(model.name))")
            return "« \(model.name) » supprimé."
        }
        Task { await reloadSoon() }
    }

    /// Un nom de modèle contient « : » et parfois « / » : sans échappement, il
    /// casserait le chemin de l'URL.
    private static func escape(_ model: String) -> String {
        model.addingPercentEncoding(withAllowedCharacters: .alphanumerics.union(.init(charactersIn: "-._~")))
            ?? model
    }

    private func reloadSoon() async {
        try? await Task.sleep(for: .seconds(2))
        await onChange()
    }
}

/// `sheet(item:)` réclame un `Identifiable` : le nom du modèle en tient lieu.
private struct ChatTarget: Identifiable {
    let model: String
    var id: String { model }

    init(_ model: String) {
        self.model = model
    }
}

private struct LoadedRow: View {
    let model: LoadedModel

    var body: some View {
        VStack(alignment: .leading, spacing: 5) {
            HStack {
                Text(model.name)
                    .font(.subheadline)
                    .lineLimit(1)
                Spacer(minLength: 8)
                Text(Format.bytes(model.sizeVRAM))
                    .font(.caption.monospacedDigit())
                    .foregroundStyle(.secondary)
            }
            HStack(spacing: 5) {
                if model.isFullyOnGPU {
                    StatusBadge(text: "entièrement sur la carte", color: Palette.ok)
                } else if let share = model.vramShare {
                    // Un modèle à cheval entre carte et processeur explique à lui
                    // seul une génération qui traîne.
                    StatusBadge(text: "\(Format.percent(share, digits: 0)) sur la carte",
                                color: Palette.warn, symbol: "exclamationmark.triangle.fill")
                }
                if let expires = model.expiresAt {
                    TagChip(text: "expire \(Format.ago(expires))")
                }
            }
        }
        .padding(.vertical, 2)
        .accessibilityElement(children: .combine)
    }
}

// MARK: - Santé de la machine qui sert les modèles

/// L'inférence est autant limitée par le CPU, la RAM et le disque que par la
/// carte : cette section lit le flux temps réel de la machine supervisée, sans
/// requête supplémentaire.
private struct HostVitalsSection: View {
    let hostID: Int
    let name: String?

    @Environment(LiveStore.self) private var live

    var body: some View {
        let _ = live.tick
        let sample = live.sample(for: hostID)
        let meta = sample["meta"]?.objectValue ?? [:]
        let filesystems = sample["filesystems"]?.arrayValue ?? []
        let hasData = sample["cpu.usage"] != nil

        Section {
            if !hasData {
                Text("Aucune métrique système : relie cet endpoint à une machine supervisée en SSH pour suivre processeur, mémoire et disque pendant l'inférence.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            } else {
                VStack(alignment: .leading, spacing: 12) {
                    HStack(spacing: 16) {
                        MetricRing(value: sample.double("cpu.usage"), label: "Processeur",
                                   caption: meta.int("cpu_count").map { "\($0) cœurs" })
                        MetricRing(value: sample.double("mem.percent"), label: "Mémoire",
                                   caption: sample.double("mem.total").map { Format.bytes($0) })
                        MetricRing(value: sample.double("disk.percent"), label: "Stockage",
                                   caption: sample.double("disk.total").map { Format.bytes($0) })
                        if let swap = sample.double("swap.percent") {
                            MetricRing(value: swap, label: "Swap", warnAt: 40, criticalAt: 70)
                        }
                    }

                    HStack(spacing: 18) {
                        if let temperature = sample.double("temp.cpu") {
                            Label(Format.temperature(temperature), systemImage: "thermometer.medium")
                                .font(.caption)
                                .foregroundStyle(Palette.severity(temperature, warn: 70, critical: 85))
                        }
                        if let load1 = sample.double("load.1") {
                            Label("charge \(Format.number(load1, digits: 2)) / "
                                  + "\(Format.number(sample.double("load.5"), digits: 2)) / "
                                  + "\(Format.number(sample.double("load.15"), digits: 2))",
                                  systemImage: "gauge.with.dots.needle.67percent")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                        if let uptime = sample.double("uptime") {
                            Label(Format.duration(uptime), systemImage: "clock")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                    }

                    VStack(alignment: .leading, spacing: 10) {
                        MetricChart(title: "Processeur", unit: "%",
                                    formatter: { Format.number($0, digits: 0) + " %" },
                                    series: [("Utilisateur", live.series("cpu.user", for: hostID)?.points ?? [], Palette.ok),
                                             ("Système", live.series("cpu.system", for: hostID)?.points ?? [], Palette.warn)])
                        MetricChart(title: "Mémoire", unit: "%",
                                    formatter: { Format.number($0, digits: 0) + " %" },
                                    series: [("RAM", live.series("mem.percent", for: hostID)?.points ?? [], Color.accentColor)])
                        MetricChart(title: "Disque (chargement des modèles)",
                                    formatter: { Format.bitrate($0) },
                                    series: [("Lecture", live.series("disk.read", for: hostID)?.points ?? [], Palette.ok),
                                             ("Écriture", live.series("disk.write", for: hostID)?.points ?? [], Palette.danger)])
                    }

                    if !filesystems.isEmpty {
                        VStack(alignment: .leading, spacing: 8) {
                            ForEach(Array(filesystems.prefix(4).enumerated()), id: \.offset) { entry in
                                let filesystem = entry.element
                                MetricBar(title: filesystem["mount"]?.stringValue ?? "—",
                                          value: filesystem["percent"]?.doubleValue,
                                          detail: "\(Format.bytes(filesystem["available"]?.doubleValue)) libres")
                            }
                        }
                    }
                }
                .padding(.vertical, 4)
            }
        } header: {
            HStack(spacing: 6) {
                Text("Machine hôte\(name.map { " · \($0)" } ?? "")")
                Spacer(minLength: 6)
                if let os = meta.string("os") {
                    TagChip(text: os)
                }
            }
        } footer: {
            Text("Les courbes viennent du flux temps réel, comme sur la fiche de la machine : rien n'est redemandé au serveur.")
        }
    }
}

private struct ModelRow: View {
    let model: AIModel
    let isLoaded: Bool

    var body: some View {
        HStack(spacing: 10) {
            Image(systemName: isLoaded ? "memorychip.fill" : "shippingbox")
                .foregroundStyle(isLoaded ? Palette.ok : .secondary)
                .imageScale(.small)
                .frame(width: 22)

            VStack(alignment: .leading, spacing: 3) {
                Text(model.name)
                    .font(.subheadline)
                    .lineLimit(1)
                    .truncationMode(.middle)
                // Trois colonnes plutôt qu'une phrase : ce qui distingue deux
                // modèles, c'est la famille, la taille et la quantification —
                // et elles s'alignent d'une ligne à l'autre.
                HStack(spacing: 6) {
                    Text(model.family ?? "—")
                        .frame(minWidth: 58, alignment: .leading)
                    Text(model.parameters ?? "—")
                        .frame(minWidth: 34, alignment: .leading)
                    Text(model.quantization ?? "—")
                        .frame(minWidth: 56, alignment: .leading)
                }
                .font(.caption2.monospaced())
                .foregroundStyle(.secondary)
                .lineLimit(1)
            }

            Spacer(minLength: 4)

            VStack(alignment: .trailing, spacing: 2) {
                Text(Format.bytes(model.size))
                    .font(.caption.monospacedDigit())
                    .foregroundStyle(.secondary)
                if let modified = model.modified {
                    Text(Format.ago(modified))
                        .font(.caption2)
                        .foregroundStyle(.tertiary)
                }
            }
        }
        .padding(.vertical, 2)
        .accessibilityElement(children: .combine)
    }
}
