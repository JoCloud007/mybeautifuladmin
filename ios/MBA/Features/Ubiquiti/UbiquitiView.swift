import SwiftUI

/// Ubiquiti UniFi : la vue de synthèse d'un contrôleur.
///
/// Un sélecteur de contrôleur (les hôtes de type `ubiquiti`, le premier par
/// défaut), un résumé en quatre tuiles, une carte par équipement (icône par
/// type, état connecté/déconnecté, jauges CPU/mémoire, firmware, IP) et deux
/// panneaux colorés par sévérité — erreurs du collecteur et alarmes UniFi —
/// plus la section des clients sans fil, masquée en mode cloud (l'API de
/// proxy local n'y est pas accessible).
///
/// L'écran se rafraîchit par `.task` / `.refreshable`, sans minuteur de
/// polling ; la seule mutation est le redémarrage d'un équipement
/// (`POST /ubiquiti/{id}/devices/{mac}/restart`), confirmé par un
/// `confirmationDialog` et signalé par un retour haptique.
///
/// Ordre de priorité des valeurs, comme la console web : les clefs plates
/// temps réel `ubiquiti.device.<id>.<champ>` du flux (LiveStore), puis les
/// champs `live_*` injectés par l'API, puis le snapshot du collecteur.
struct UbiquitiView: View {
    @Environment(SessionStore.self) private var session

    @State private var controllers: Loadable<[ControllerHost]> = .idle
    @State private var selectedID: Int?
    @State private var state: Loadable<UbiquitiDevicesResponse> = .idle
    @State private var alarms: [UbiquitiAlarm] = []
    @State private var clients: [UbiquitiClient] = []
    @State private var refreshError: APIError?

    @State private var restartTarget: UbiquitiDevice?
    @State private var restartError: String?
    @State private var restartCount = 0
    @State private var isRestarting = false
    @State private var isAddingKey = false

    /// Les panneaux d'anomalies se lisent en bloc : au-delà, la liste devient
    /// un défilement sans fin — même limite que la console web.
    private let rowLimit = 20

    private var current: ControllerHost? {
        guard let list = controllers.value else { return nil }
        return list.first { $0.id == selectedID } ?? list.first
    }

    var body: some View {
        ScrollView {
            LazyVStack(alignment: .leading, spacing: Metrics.sectionSpacing) {
                switch controllers {
                case .idle, .loading:
                    ProgressView()
                        .controlSize(.large)
                        .frame(maxWidth: .infinity, minHeight: 320)
                case .failed(let error):
                    ErrorState(error: error) { Task { await load() } }
                        .frame(maxWidth: .infinity, minHeight: 320)
                case .loaded(let list):
                    if list.isEmpty {
                        EmptyState(
                            title: "Aucun contrôleur UniFi",
                            message: "Un Cloud Gateway, un Dream Machine ou une console auto-hébergée se rattache avec sa clé d'API : le serveur tente une découverte immédiate, puis adopte le contrôleur trouvé.",
                            symbol: "wifi.router",
                            actionTitle: "Créer une clé d'API UniFi",
                            action: { isAddingKey = true })
                        .frame(maxWidth: .infinity, minHeight: 240)
                    } else {
                        if let refreshError {
                            InlineErrorBanner(error: refreshError) { Task { await load() } }
                        }
                        if list.count > 1 {
                            controllerPicker(list)
                        }
                        content
                    }
                }
            }
            .padding(.horizontal)
            .padding(.bottom, Metrics.sectionSpacing)
        }
        .background(Color(.systemGroupedBackground))
        .navigationTitle("UniFi")
        .refreshable { await load() }
        .task { await load() }
        .onChange(of: selectedID) { Task { await loadContent() } }
        .toolbar {
            ToolbarItem(placement: .topBarTrailing) {
                Button("Clé d'API UniFi", systemImage: "plus") { isAddingKey = true }
            }
        }
        .sheet(isPresented: $isAddingKey) {
            UnifiKeyView { await load() }
        }
        .confirmationDialog(
            "Redémarrer l'équipement ?",
            isPresented: Binding(get: { restartTarget != nil },
                                 set: { if !$0 { restartTarget = nil } }),
            titleVisibility: .visible,
            presenting: restartTarget
        ) { device in
            Button("Redémarrer « \(device.name) »", role: .destructive) {
                restartTarget = nil
                Task { await restart(device) }
            }
            Button("Annuler", role: .cancel) { restartTarget = nil }
        } message: { device in
            Text("« \(device.name) » sera momentanément déconnecté du contrôleur.")
        }
        .alert("Redémarrage impossible",
               isPresented: Binding(get: { restartError != nil },
                                    set: { if !$0 { restartError = nil } }),
               presenting: restartError) { _ in
            Button("OK", role: .cancel) { restartError = nil }
        } message: { detail in
            Text(detail)
        }
        .actionFeedback(restartCount)
    }

    // MARK: - Contenu

    @ViewBuilder
    private var content: some View {
        if let response = state.value {
            summaryBand(response.info)
            if response.devices.isEmpty {
                EmptyState(
                    title: "Aucun équipement",
                    message: "Aucun équipement UniFi détecté sur ce contrôleur.",
                    symbol: "wifi")
                .frame(maxWidth: .infinity, minHeight: 160)
            } else {
                devicesSection(response)
            }
            errorsPanel(response.errors)
            alarmsPanel()
            // L'API clients interroge le proxy local du contrôleur : en mode
            // cloud (api.ui.com) elle n'a pas de sens, la section disparaît.
            if !response.info.cloudMode {
                clientsSection()
            }
        } else if state.isFailed, let error = state.error {
            ErrorState(error: error) { Task { await load() } }
                .frame(maxWidth: .infinity, minHeight: 320)
        } else {
            ProgressView()
                .controlSize(.large)
                .frame(maxWidth: .infinity, minHeight: 320)
        }
    }

    // MARK: - Sélecteur de contrôleur

    private func controllerPicker(_ list: [ControllerHost]) -> some View {
        SectionBox("Contrôleur", symbol: "server.rack") {
            Picker("Contrôleur", selection: Binding(
                get: { current?.id },
                set: { selectedID = $0 }
            )) {
                ForEach(list) { controller in
                    Text(controller.name).tag(Int?.some(controller.id))
                }
            }
            .pickerStyle(.menu)
            .labelsHidden()
        }
    }

    // MARK: - Synthèse

    private func summaryBand(_ info: UbiquitiInfo) -> some View {
        SectionBox("Synthèse", symbol: "server.rack") {
            LazyVGrid(columns: [GridItem(.flexible(), spacing: 10),
                                GridItem(.flexible(), spacing: 10)], spacing: 10) {
                StatTile(value: Format.integer(info.devicesTotal), label: "Équipements",
                         symbol: "server.rack",
                         tint: info.devicesTotal > 0 ? Palette.ok : Palette.idle)
                StatTile(value: Format.integer(info.clientsTotal), label: "Clients",
                         symbol: "person.2",
                         tint: info.clientsTotal > 0 ? Palette.ok : Palette.idle)
                StatTile(value: Format.integer(info.devicesDisconnected), label: "Déconnectés",
                         symbol: "wifi.slash",
                         tint: info.devicesDisconnected > 0 ? Palette.danger : Palette.ok)
                StatTile(value: Format.integer(info.devicesUpgradable), label: "Mises à jour",
                         symbol: "arrow.triangle.2.circlepath",
                         tint: info.devicesUpgradable > 0 ? Palette.warn : Palette.idle)
            }
        }
    }

    // MARK: - Équipements

    private func devicesSection(_ response: UbiquitiDevicesResponse) -> some View {
        SectionBox("Équipements", symbol: "wifi",
                   accessory: AnyView(TagChip(text: Format.plural(response.devices.count, "équipement")))) {
            ForEach(response.devices) { device in
                UbiquitiDeviceCard(
                    controllerID: current?.id ?? 0,
                    device: device,
                    isRestarting: isRestarting,
                    onRestart: { restartTarget = device })
            }
        }
    }

    // MARK: - Panneaux d'anomalies

    private func errorsPanel(_ errors: [UbiquitiDeviceError]) -> some View {
        SectionBox("Erreurs", symbol: "exclamationmark.triangle",
                   accessory: AnyView(countBadge(errors.count))) {
            if errors.isEmpty {
                Text("Aucun problème détecté sur les équipements.")
                    .font(.footnote)
                    .foregroundStyle(.secondary)
            } else {
                ForEach(Array(errors.prefix(rowLimit).enumerated()), id: \.offset) { entry in
                    UbiquitiErrorRow(error: entry.element)
                }
                overflowNote(total: errors.count)
            }
        }
    }

    private func alarmsPanel() -> some View {
        SectionBox("Alertes", symbol: "bell",
                   accessory: AnyView(countBadge(alarms.count))) {
            if alarms.isEmpty {
                Text("Aucune alerte active sur le contrôleur.")
                    .font(.footnote)
                    .foregroundStyle(.secondary)
            } else {
                ForEach(alarms.prefix(rowLimit)) { alarm in
                    UbiquitiAlarmRow(alarm: alarm)
                }
                overflowNote(total: alarms.count)
            }
        }
    }

    private func countBadge(_ count: Int) -> StatusBadge {
        StatusBadge(text: Format.integer(count),
                    color: count > 0 ? Palette.danger : Palette.idle)
    }

    @ViewBuilder
    private func overflowNote(total: Int) -> some View {
        if total > rowLimit {
            Text("… et \(total - rowLimit) de plus")
                .font(.caption2)
                .foregroundStyle(.secondary)
        }
    }

    // MARK: - Clients

    private func clientsSection() -> some View {
        SectionBox("Clients", symbol: "person.2",
                   accessory: AnyView(TagChip(text: Format.plural(clients.count, "client")))) {
            if clients.isEmpty {
                Text("Aucun client sans fil connecté.")
                    .font(.footnote)
                    .foregroundStyle(.secondary)
            } else {
                ForEach(clients) { client in
                    UbiquitiClientRow(client: client)
                }
            }
        }
    }

    // MARK: - Chargement

    private func load() async {
        await loadControllers()
        await loadContent()
    }

    private func loadControllers() async {
        guard let client = session.client else { return }
        controllers.begin()
        do {
            // L'API renvoie tous les hôtes : `kind` sert de filtre côté client,
            // comme dans la console web — un hôte inconnu ne peut pas passer.
            let all: [ControllerHost] = try await client.get("/hosts", query: ["kind": "ubiquiti"])
            controllers = .loaded(all.filter { $0.kind == "ubiquiti" })
        } catch let error as APIError {
            if error.kind == .unauthorized { session.handleUnauthorized() }
            if !error.isCancellation {
                if controllers.value != nil {
                    refreshError = error
                } else {
                    controllers = .failed(error)
                }
            }
        } catch {
            if controllers.value != nil {
                refreshError = APIError.transport(error)
            } else {
                controllers = .failed(APIError.transport(error))
            }
        }
    }

    private func loadContent() async {
        guard let client = session.client, let host = current else { return }
        state.begin()
        do {
            let response: UbiquitiDevicesResponse = try await client.get("/ubiquiti/\(host.id)/devices")
            state = .loaded(response)
            refreshError = nil
            // Alarmes et clients sont des compléments : leur absence ne doit
            // pas masquer les équipements déjà affichés.
            let alarmsResponse: UbiquitiAlarmsResponse? = try? await client.get("/ubiquiti/\(host.id)/alarms")
            alarms = alarmsResponse?.alarms ?? []
            if response.info.cloudMode {
                clients = []
            } else {
                let clientsResponse: UbiquitiClientsResponse? = try? await client.get("/ubiquiti/\(host.id)/clients")
                clients = clientsResponse?.clients ?? []
            }
        } catch let error as APIError {
            if error.kind == .unauthorized { session.handleUnauthorized() }
            if !error.isCancellation {
                if state.value != nil {
                    refreshError = error
                } else {
                    state = .failed(error)
                }
            }
        } catch {
            if state.value != nil {
                refreshError = APIError.transport(error)
            } else {
                state = .failed(APIError.transport(error))
            }
        }
    }

    // MARK: - Redémarrage

    private func restart(_ device: UbiquitiDevice) async {
        guard let client = session.client, let host = current, let mac = device.mac, !mac.isEmpty else { return }
        isRestarting = true
        defer { isRestarting = false }
        do {
            let _: UbiquitiRestartResponse =
                try await client.post("/ubiquiti/\(host.id)/devices/\(mac)/restart")
            restartCount += 1
            await loadContent()
        } catch let error as APIError {
            if error.kind == .unauthorized { session.handleUnauthorized() }
            if !error.isCancellation {
                restartError = [error.message, error.hint]
                    .compactMap { $0 }
                    .joined(separator: "\n\n")
            }
        } catch {
            restartError = error.localizedDescription
        }
    }
}

// MARK: - Sévérité des panneaux

/// Coloration des panneaux d'anomalies, comme la console web : critique →
/// danger, avertissement ou élevé → warn, information → accent, sinon neutre.
private func severityTint(_ severity: UbiquitiAlarm.Severity) -> Color {
    switch severity {
    case .critical: Palette.danger
    case .warning, .high: Palette.warn
    case .info: Color.accentColor
    case .unknown: Palette.idle
    }
}

// MARK: - Contrôleur

/// Ligne de `GET /hosts` pour le sélecteur de contrôleur. `Host.kind` retombe
/// en `.generic` sur un contrôleur UniFi (`HostKind` ne connaît pas ce type) :
/// la chaîne brute est donc gardée pour distinguer les contrôleurs.
private struct ControllerHost: Decodable, Identifiable, Hashable, Sendable {
    let id: Int
    let name: String
    let kind: String

    enum CodingKeys: String, CodingKey {
        case id, name, kind
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = (try? c.decode(Int.self, forKey: .id)) ?? 0
        name = (try? c.decode(String.self, forKey: .name)) ?? "Contrôleur"
        kind = (try? c.decode(String.self, forKey: .kind)) ?? ""
    }
}

// MARK: - Carte équipement

/// Une carte par équipement UniFi : icône par type, état connecté/déconnecté
/// (`state == 1`), jauges CPU/mémoire, firmware, IP et l'action de
/// redémarrage. Les valeurs temps réel (`ubiquiti.device.<id>.*`) priment sur
/// celles du snapshot.
private struct UbiquitiDeviceCard: View {
    let controllerID: Int
    let device: UbiquitiDevice
    let isRestarting: Bool
    let onRestart: () -> Void

    @Environment(LiveStore.self) private var live

    /// Ordre de priorité : flux temps réel, puis les champs `live_*` injectés
    /// par l'API, puis le snapshot du collecteur.
    private func reading(_ champ: String, fallback: Double?) -> Double? {
        device.live(champ, in: live.sample(for: controllerID)) ?? fallback
    }

    private var cpu: Double? { reading("cpu", fallback: device.liveCpu ?? device.cpu) }
    private var memory: Double? { reading("mem", fallback: device.liveMem ?? device.mem) }
    private var clients: Double? { reading("clients", fallback: device.liveClients ?? device.clients) }

    private var identity: String {
        [device.typeLabel, device.model]
            .compactMap { $0 }
            .filter { !$0.isEmpty }
            .joined(separator: " · ")
    }

    var body: some View {
        HStack(alignment: .top, spacing: 10) {
            LeadingAccent(color: device.isConnected ? Palette.ok : Palette.danger)
                .frame(width: 3)
            VStack(alignment: .leading, spacing: Metrics.spacing) {
                header
                gauges
                Divider()
                details
                Divider()
                restartButton
            }
        }
        .padding(12)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(.quaternary.opacity(0.35), in: RoundedRectangle(cornerRadius: 12))
    }

    // MARK: En-tête

    private var header: some View {
        HStack(alignment: .top, spacing: 8) {
            Image(systemName: device.symbol)
                .font(.title3)
                .foregroundStyle(Color.accentColor)
                .frame(width: 28)
            VStack(alignment: .leading, spacing: 3) {
                Text(device.name)
                    .font(.subheadline.weight(.semibold))
                    .lineLimit(1)
                    .truncationMode(.middle)
                if !identity.isEmpty {
                    Text(identity)
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .truncationMode(.middle)
                }
            }
            Spacer(minLength: 6)
            StatusBadge(text: device.displayState,
                        color: device.isConnected ? Palette.ok : Palette.danger)
        }
    }

    // MARK: Jauges

    /// CPU et mémoire : ≥ 80 % passe en danger, comme le tableau de la console
    /// web. `Palette.severity` raisonne « haut = mauvais », aucun seuil inversé
    /// ici.
    private var gauges: some View {
        VStack(spacing: 8) {
            MetricBar(title: "CPU", value: cpu, warnAt: 80, criticalAt: 80)
            MetricBar(title: "Mémoire", value: memory, warnAt: 80, criticalAt: 80)
        }
    }

    // MARK: Détails

    private var details: some View {
        VStack(spacing: 8) {
            LabeledValue(label: "Clients",
                         value: clients.map { Format.number($0, digits: 0) },
                         symbol: "person.2")
            firmwareRow
            LabeledValue(label: "IP", value: device.ip, symbol: "network", monospaced: true)
        }
    }

    /// La version du firmware, suivie d'une astérisque warn quand une mise à
    /// jour est disponible — l'information se lit sans dépendre de la couleur.
    private var firmwareRow: some View {
        HStack(alignment: .firstTextBaseline, spacing: 10) {
            Image(systemName: "shippingbox")
                .foregroundStyle(.secondary)
                .frame(width: 18)
            Text("Firmware")
                .foregroundStyle(.secondary)
            Spacer(minLength: 12)
            Text(device.version.flatMap { $0.isEmpty ? nil : $0 } ?? Format.placeholder)
            if device.upgradable == true {
                Text("*")
                    .foregroundStyle(Palette.warn)
                    .fontWeight(.semibold)
                    .accessibilityLabel("Mise à jour disponible")
            }
        }
        .font(.callout)
    }

    // MARK: Action

    @ViewBuilder
    private var restartButton: some View {
        if device.mac != nil {
            Button(role: .destructive, action: onRestart) {
                Label("Redémarrer", systemImage: "arrow.clockwise")
                    .font(.caption.weight(.medium))
                    .frame(maxWidth: .infinity)
            }
            .buttonStyle(.bordered)
            .disabled(isRestarting)
        }
    }
}

// MARK: - Lignes de panneaux

/// Une anomalie du collecteur : liseré coloré par sévérité, message et
/// équipement concerné.
private struct UbiquitiErrorRow: View {
    let error: UbiquitiDeviceError

    private var source: String {
        [error.device, error.type]
            .compactMap { $0 }
            .filter { !$0.isEmpty }
            .joined(separator: " · ")
    }

    var body: some View {
        HStack(alignment: .top, spacing: 10) {
            LeadingAccent(color: severityTint(UbiquitiAlarm.Severity(raw: error.severity ?? "")))
                .frame(width: 3, height: 34)
            VStack(alignment: .leading, spacing: 3) {
                Text(error.message ?? "Anomalie sans détail")
                    .font(.footnote.weight(.medium))
                    .fixedSize(horizontal: false, vertical: true)
                if !source.isEmpty {
                    Text(source)
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                }
            }
            Spacer(minLength: 0)
        }
    }
}

/// Une alarme UniFi : liseré coloré par sévérité, message, équipement et ancienneté.
private struct UbiquitiAlarmRow: View {
    let alarm: UbiquitiAlarm

    private var source: String {
        [alarm.device, alarm.type]
            .compactMap { $0 }
            .filter { !$0.isEmpty }
            .joined(separator: " · ")
    }

    var body: some View {
        HStack(alignment: .top, spacing: 10) {
            LeadingAccent(color: severityTint(alarm.severity))
                .frame(width: 3, height: 34)
            VStack(alignment: .leading, spacing: 3) {
                Text(alarm.message ?? "Alerte sans détail")
                    .font(.footnote.weight(.medium))
                    .fixedSize(horizontal: false, vertical: true)
                HStack(spacing: 6) {
                    if !source.isEmpty {
                        Text(source)
                    }
                    Text(Format.ago(alarm.time))
                }
                .font(.caption2)
                .foregroundStyle(.secondary)
            }
            Spacer(minLength: 0)
        }
    }
}

/// Un client sans fil : nom, SSID, signal, IP et mention « invité ».
private struct UbiquitiClientRow: View {
    let client: UbiquitiClient

    var body: some View {
        VStack(alignment: .leading, spacing: 3) {
            HStack(spacing: 6) {
                Text(client.name)
                    .font(.subheadline.weight(.medium))
                    .lineLimit(1)
                    .truncationMode(.middle)
                if client.isGuest {
                    TagChip(text: "Invité", symbol: "person.crop.circle.badge.questionmark")
                }
                Spacer(minLength: 0)
            }
            HStack(spacing: 8) {
                if let ssid = client.ssid, !ssid.isEmpty {
                    Label(ssid, systemImage: "wifi")
                }
                if let signal = client.signal {
                    Text("\(Format.number(signal, digits: 0)) dBm")
                }
                if let ip = client.ip, !ip.isEmpty {
                    Text(ip)
                        .monospaced()
                }
            }
            .font(.caption2)
            .foregroundStyle(.secondary)
        }
    }
}
