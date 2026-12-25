import SwiftUI

/// Les sondes HTTP du parc : ce que MBA interroge, et ce qui répond.
///
/// L'écran permet tout le cycle de vie d'une sonde — création, modification,
/// suppression — sans renvoyer vers la console web : c'est le seul endroit où
/// l'on voit *et* où l'on règle ce qui est surveillé.
struct ServicesView: View {
    @Environment(SessionStore.self) private var session
    @Environment(LiveStore.self) private var live
    @Environment(\.openURL) private var openURL

    @State private var state: Loadable<[WebService]> = .idle
    @State private var hosts: [Host] = []
    @State private var search = ""
    @State private var runner = ActionRunner()
    @State private var target: EditorTarget?

    var body: some View {
        List {
            if let error = state.error, state.value != nil {
                InlineErrorBanner(error: error) { Task { await load() } }
                    .listRowBackground(Color.clear)
            }

            if let services = state.value {
                if !services.isEmpty { summarySection(services) }

                let visible = filtered(services)
                if visible.isEmpty {
                    Section {
                        EmptyState(
                            title: services.isEmpty ? "Aucune sonde" : "Aucun résultat",
                            message: services.isEmpty
                                ? "Une sonde interroge une URL à intervalle régulier et prévient dès qu'elle ne répond plus. Ajoute la première : nom, adresse, code attendu."
                                : "Aucun service ne correspond à « \(search) ».",
                            symbol: "globe",
                            actionTitle: services.isEmpty ? "Ajouter une sonde" : nil,
                            action: services.isEmpty ? addAction : nil)
                            .listRowBackground(Color.clear)
                    }
                } else {
                    ForEach(grouped(visible), id: \.key) { group in
                        Section {
                            ForEach(group.services) { service in
                                row(service)
                            }
                        } header: {
                            groupHeader(group)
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
        .navigationTitle("Services web")
        .searchable(text: $search, prompt: "Nom, adresse, groupe")
        .refreshable { await load() }
        .task { await load() }
        .toolbar {
            ToolbarItem(placement: .topBarTrailing) {
                Button("Ajouter une sonde", systemImage: "plus") {
                    target = EditorTarget(service: nil)
                }
            }
        }
        .sheet(item: $target) { target in
            ServiceEditor(service: target.service, hosts: hosts) { draft in
                guard let client = session.client else { return }
                if let service = target.service {
                    let _: JSONValue = try await client.patch("/services/\(service.id)",
                                                              body: draft.payload)
                } else {
                    let _: JSONValue = try await client.post("/services", body: draft.payload)
                }
                await load()
            }
        }
        .navigationDestination(for: WebService.self) { service in
            ServiceDetailView(service: service, onChanged: { await load() })
        }
        .actionResult(runner)
    }

    /// Ouvre l'éditeur sur une sonde vierge — depuis l'état vide comme depuis le
    /// bouton « + » de la barre d'outils.
    private var addAction: () -> Void {
        { target = EditorTarget(service: nil) }
    }

    // MARK: - Lignes

    /// Le lien « Ouvrir » ne peut pas vivre *dans* le `NavigationLink` : dans une
    /// liste, la ligne entière appartient déjà à la navigation, et le bouton
    /// n'aurait jamais le geste. Il est donc posé à côté.
    private func row(_ service: WebService) -> some View {
        HStack(spacing: 6) {
            NavigationLink(value: service) {
                ServiceRow(service: service, liveStatus: liveStatus(service))
            }
            Button {
                if let url = URL(string: service.url) { openURL(url) }
            } label: {
                VStack(spacing: 2) {
                    Image(systemName: "arrow.up.right.square")
                    Text("Ouvrir").font(.caption2)
                }
                .frame(minWidth: 40, minHeight: 32)
            }
            .buttonStyle(.borderless)
            .foregroundStyle(.tint)
            .disabled(URL(string: service.url) == nil)
            .accessibilityLabel("Ouvrir \(service.name) dans le navigateur")
        }
        .swipeActions(edge: .trailing) {
            Button("Supprimer", systemImage: "trash", role: .destructive) {
                confirmDelete(service)
            }
            Button("Modifier", systemImage: "pencil") {
                target = EditorTarget(service: service)
            }
            .tint(Palette.warn)
        }
        .swipeActions(edge: .leading) {
            Button("Vérifier", systemImage: "arrow.clockwise") {
                Task { await check(service) }
            }
            .tint(.accentColor)
        }
        .contextMenu {
            Button("Vérifier maintenant", systemImage: "arrow.clockwise") {
                Task { await check(service) }
            }
            Button("Modifier", systemImage: "pencil") {
                target = EditorTarget(service: service)
            }
            if let url = URL(string: service.url) {
                Button("Ouvrir dans le navigateur", systemImage: "arrow.up.right.square") {
                    openURL(url)
                }
            }
            Divider()
            Button("Supprimer", systemImage: "trash", role: .destructive) {
                confirmDelete(service)
            }
        }
    }

    private func groupHeader(_ group: (key: String, services: [WebService])) -> some View {
        let down = group.services.filter { (liveStatus($0) ?? $0.status) == "down" }.count
        return HStack(spacing: 6) {
            Text(group.key)
            Spacer(minLength: 6)
            // Le compteur par groupe : c'est lui qui dit si une famille de
            // sondes est entière, sans avoir à compter les lignes.
            Text(Format.integer(group.services.count))
                .foregroundStyle(.tertiary)
                .monospacedDigit()
            if down > 0 {
                Text("· \(down) en panne")
                    .foregroundStyle(Palette.danger)
            }
        }
    }

    /// Le flux pousse `{"topic":"service", …}` à chaque contrôle : un service qui
    /// tombe change de couleur sans attendre le rafraîchissement de la liste.
    private func liveStatus(_ service: WebService) -> String? {
        live.services[service.id]?["status"]?.stringValue
    }

    private func summarySection(_ services: [WebService]) -> some View {
        let down = services.filter { (liveStatus($0) ?? $0.status) == "down" }
        let expiring = services.filter(\.certificateNeedsAttention)
        return Section {
            HStack(spacing: 10) {
                StatTile(value: "\(services.count - down.count)",
                         label: "Disponibles", symbol: "checkmark.circle",
                         tint: down.isEmpty ? Palette.ok : Palette.warn,
                         trailing: "/ \(services.count)")
                if !down.isEmpty {
                    StatTile(value: "\(down.count)", label: "En panne",
                             symbol: "xmark.octagon", tint: Palette.danger)
                }
                if !expiring.isEmpty {
                    StatTile(value: "\(expiring.count)", label: "Certificats",
                             symbol: "lock.trianglebadge.exclamationmark", tint: Palette.warn)
                }
            }
            .listRowInsets(EdgeInsets(top: 4, leading: 16, bottom: 8, trailing: 16))
        }
        .listRowBackground(Color.clear)
    }

    private func filtered(_ services: [WebService]) -> [WebService] {
        let query = search.trimmingCharacters(in: .whitespaces).lowercased()
        guard !query.isEmpty else { return services }
        return services.filter {
            $0.name.lowercased().contains(query)
                || $0.url.lowercased().contains(query)
                || ($0.groupName?.lowercased().contains(query) ?? false)
        }
    }

    private func grouped(_ services: [WebService]) -> [(key: String, services: [WebService])] {
        Dictionary(grouping: services, by: { $0.groupName ?? "Sans groupe" })
            .map { (key: $0.key, services: $0.value.sorted {
                $0.name.localizedStandardCompare($1.name) == .orderedAscending }) }
            .sorted { first, second in
                if (first.key == "Sans groupe") != (second.key == "Sans groupe") {
                    return second.key == "Sans groupe"
                }
                return first.key.localizedStandardCompare(second.key) == .orderedAscending
            }
    }

    // MARK: - Actions

    private func confirmDelete(_ service: WebService) {
        guard let client = session.client else { return }
        runner.confirm(
            "Supprimer la sonde « \(service.name) » ?",
            message: "\(service.url)\n\nL'historique de ses contrôles part avec elle. Les alertes déjà levées sur ce service ne seront plus évaluées.",
            confirmLabel: "Supprimer"
        ) {
            try await client.delete("/services/\(service.id)")
            return "Sonde supprimée."
        }
        Task { await load() }
    }

    private func check(_ service: WebService) async {
        guard let client = session.client else { return }
        await runner.run("Contrôle de \(service.name)") {
            let response = try await client.perform("/services/\(service.id)/check")
            let status = response["status"]?.stringValue ?? "?"
            let latency = response["last_latency_ms"]?.doubleValue
            return status == "up"
                ? "Disponible en \(Format.milliseconds(latency))."
                : "Indisponible (\(status))."
        }
        await load()
    }

    private func load() async {
        guard let client = session.client else { return }
        state.begin()
        do {
            async let serviceList: [WebService] = client.get("/services")
            async let hostList: [Host] = client.get("/hosts")
            let (services, loadedHosts) = try await (serviceList, hostList)
            hosts = loadedHosts
            state = .loaded(services)
        } catch let error as APIError {
            if error.kind == .unauthorized { session.handleUnauthorized() }
            if !error.isCancellation { state = .failed(error) }
        } catch {
            state = .failed(APIError.transport(error))
        }
    }
}

/// Ce que l'éditeur a en main : une sonde à modifier, ou rien pour une création.
private struct EditorTarget: Identifiable {
    var service: WebService?

    var id: String { service.map { "service-\($0.id)" } ?? "nouvelle" }
}

struct ServiceRow: View {
    let service: WebService
    var liveStatus: String?

    private var status: String { liveStatus ?? service.status }

    var body: some View {
        HStack(spacing: 10) {
            Circle()
                .fill(Palette.serviceStatus(status))
                .frame(width: 8, height: 8)

            VStack(alignment: .leading, spacing: 2) {
                Text(service.name)
                    .lineLimit(1)
                Text(service.host)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }

            Spacer(minLength: 6)

            VStack(alignment: .trailing, spacing: 1) {
                Text(Format.milliseconds(service.lastLatencyMilliseconds))
                    .font(.caption.monospacedDigit())
                    .foregroundStyle(status == "up" ? .primary : Palette.danger)
                if service.uptime24h > 0 {
                    Text("\(Format.number(service.uptime24h, digits: 1)) % / 24 h")
                        .font(.caption2.monospacedDigit())
                        .foregroundStyle(service.uptime24h >= 99.5 ? .secondary : Palette.warn)
                }
            }

            if service.certificateNeedsAttention {
                Image(systemName: "lock.trianglebadge.exclamationmark")
                    .font(.caption)
                    .foregroundStyle(Palette.warn)
            }
        }
        .accessibilityElement(children: .combine)
    }
}

// MARK: - Détail

struct ServiceDetailView: View {
    let service: WebService
    /// Prévient la liste qu'une sonde a été modifiée ou supprimée.
    var onChanged: () async -> Void = {}

    @Environment(SessionStore.self) private var session

    @State private var current: WebService
    @State private var history: ServiceHistory?
    @State private var range: ServiceRange = .day
    @State private var isLoading = false
    @State private var runner = ActionRunner()
    @State private var target: EditorTarget?
    @State private var hosts: [Host] = []

    init(service: WebService, onChanged: @escaping () async -> Void = {}) {
        self.service = service
        self.onChanged = onChanged
        _current = State(initialValue: service)
    }

    var body: some View {
        ScrollView {
            LazyVStack(alignment: .leading, spacing: Metrics.sectionSpacing) {
                summary
                chartSection
                if let certificate = certificateSection { certificate }
                configuration
                if let incidents = history?.incidents, !incidents.isEmpty {
                    incidentsSection(incidents)
                }
            }
            .padding(.horizontal)
            .padding(.bottom, Metrics.sectionSpacing)
        }
        .background(Color(.systemGroupedBackground))
        .navigationTitle(current.name)
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .topBarTrailing) {
                Menu {
                    Button("Vérifier maintenant", systemImage: "arrow.clockwise") {
                        Task { await check() }
                    }
                    // La suppression reste dans la liste : ici, la confirmation
                    // s'afficherait sur un écran déjà dépilé.
                    Button("Modifier la sonde", systemImage: "pencil") {
                        target = EditorTarget(service: current)
                    }
                } label: {
                    Image(systemName: "ellipsis.circle")
                }
            }
        }
        .task(id: range) { await loadHistory() }
        .task { await loadHosts() }
        .sheet(item: $target) { target in
            ServiceEditor(service: target.service, hosts: hosts) { draft in
                guard let client = session.client else { return }
                let updated: WebService = try await client.patch("/services/\(current.id)",
                                                                 body: draft.payload)
                current = updated
                await onChanged()
            }
        }
        .actionResult(runner)
    }

    private var summary: some View {
        SectionBox {
            VStack(alignment: .leading, spacing: 12) {
                HStack {
                    StatusBadge(text: current.isUp ? "Disponible" : "En panne",
                                color: Palette.serviceStatus(current.status),
                                symbol: current.isUp ? "checkmark.circle.fill" : "xmark.octagon.fill")
                    Spacer()
                    Text(Format.ago(current.lastChecked))
                        .font(.caption2)
                        .foregroundStyle(.tertiary)
                }
                Link(destination: URL(string: current.url) ?? URL(string: "https://example.invalid")!) {
                    HStack(spacing: 4) {
                        Text(current.url)
                            .font(.footnote)
                            .lineLimit(2)
                            .multilineTextAlignment(.leading)
                        Image(systemName: "arrow.up.right.square")
                            .font(.caption2)
                    }
                }
                HStack(spacing: 16) {
                    LabeledValue(label: "Latence",
                                 value: Format.milliseconds(current.lastLatencyMilliseconds))
                    LabeledValue(label: "24 h",
                                 value: "\(Format.number(current.uptime24h, digits: 2)) %")
                }
            }
        }
    }

    private var chartSection: some View {
        SectionBox("Historique", symbol: "chart.xyaxis.line") {
            VStack(alignment: .leading, spacing: 12) {
                Picker("Fenêtre", selection: $range) {
                    ForEach(ServiceRange.allCases) { Text($0.label).tag($0) }
                }
                .pickerStyle(.segmented)

                if isLoading, history == nil {
                    ProgressView().frame(maxWidth: .infinity, minHeight: 140)
                } else if let history, !history.points.isEmpty {
                    MetricChart(title: "Latence", unit: "ms",
                                formatter: { Format.milliseconds($0) },
                                series: [("Latence", history.latencyPoints, .accentColor)])
                    MetricChart(title: "Disponibilité", unit: "%",
                                series: [("Disponibilité", history.uptimePoints, Palette.ok)])
                } else {
                    Text("Aucun contrôle sur cette période.")
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                        .frame(maxWidth: .infinity, minHeight: 70)
                }
            }
        }
    }

    private var certificateSection: AnyView? {
        guard let expires = current.sslExpiresAt else { return nil }
        let days = current.certificateDaysRemaining ?? 0
        return AnyView(
            SectionBox("Certificat TLS", symbol: "lock.shield") {
                VStack(spacing: 10) {
                    LabeledValue(label: "Expire le", value: Format.fullDate(expires))
                    LabeledValue(label: "Reste",
                                 value: days < 0 ? "expiré" : Format.plural(days, "jour"))
                    if let issuer = current.sslIssuer {
                        LabeledValue(label: "Émetteur", value: issuer)
                    }
                    if current.certificateNeedsAttention {
                        Label(days < 0
                              ? "Le certificat est expiré."
                              : "Renouvellement à surveiller — un échec silencieux de Let's Encrypt se voit d'abord ici.",
                              systemImage: "exclamationmark.triangle.fill")
                            .font(.caption)
                            .foregroundStyle(Palette.warn)
                            .frame(maxWidth: .infinity, alignment: .leading)
                    }
                }
            })
    }

    private var configuration: some View {
        SectionBox("Sonde", symbol: "slider.horizontal.3",
                   accessory: AnyView(
                    Button("Modifier") { target = EditorTarget(service: current) }
                        .font(.caption.weight(.medium)))) {
            VStack(spacing: 10) {
                if let group = current.groupName, !group.isEmpty {
                    LabeledValue(label: "Groupe", value: group)
                }
                LabeledValue(label: "Méthode", value: current.method)
                LabeledValue(label: "Code attendu", value: String(current.expectStatus))
                if let body = current.expectBody, !body.isEmpty {
                    LabeledValue(label: "Contenu attendu", value: body, monospaced: true)
                }
                LabeledValue(label: "Intervalle",
                             value: Format.duration(Double(current.intervalSeconds)))
                if let host = current.hostName {
                    LabeledValue(label: "Machine", value: host)
                }
                LabeledValue(label: "Sonde", value: current.enabled ? "Active" : "Suspendue")
            }
        }
    }

    private func incidentsSection(_ incidents: [ServiceHistory.Incident]) -> some View {
        SectionBox("Incidents", symbol: "exclamationmark.bubble") {
            VStack(spacing: 0) {
                ForEach(incidents.prefix(20)) { incident in
                    HStack(alignment: .top, spacing: 10) {
                        Text(Format.dateTime(incident.time))
                            .font(.caption.monospacedDigit())
                            .foregroundStyle(.secondary)
                            .frame(width: 96, alignment: .leading)
                        VStack(alignment: .leading, spacing: 1) {
                            if let code = incident.statusCode, code > 0 {
                                Text("HTTP \(code)")
                                    .font(.caption.weight(.medium))
                                    .foregroundStyle(Palette.danger)
                            }
                            if let error = incident.error {
                                Text(error)
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                                    .lineLimit(3)
                            }
                        }
                        Spacer(minLength: 0)
                    }
                    .padding(.vertical, 5)
                    if incident.id != incidents.prefix(20).last?.id { Divider() }
                }
            }
        }
    }

    // MARK: - Actions

    private func loadHistory() async {
        guard let client = session.client else { return }
        isLoading = true
        defer { isLoading = false }
        do {
            history = try await client.get("/services/\(current.id)/history",
                                           query: ["range": range.rawValue])
        } catch {
            history = nil
        }
    }

    private func loadHosts() async {
        guard let client = session.client else { return }
        hosts = (try? await client.get("/hosts")) ?? []
    }

    private func check() async {
        guard let client = session.client else { return }
        await runner.run("Contrôle immédiat") {
            let response = try await client.perform("/services/\(current.id)/check")
            let status = response["status"]?.stringValue ?? "?"
            let latency = response["last_latency_ms"]?.doubleValue
            return status == "up"
                ? "Disponible en \(Format.milliseconds(latency))."
                : "Indisponible (\(status))."
        }
        await loadHistory()
        await onChanged()
    }
}
