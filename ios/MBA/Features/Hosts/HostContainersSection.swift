import SwiftUI

/// Conteneurs et invités d'une machine, embarqués sur sa fiche.
///
/// Un hôte Docker expose ses conteneurs par l'API Docker, un hyperviseur Proxmox
/// ses invités LXC/QEMU : le serveur les range dans la même table, mais on ne
/// les pilote pas par le même appel — d'où l'aiguillage sur `kind`.
struct HostContainersSection: View {
    let host: Host
    /// Ouvre le terminal sur un conteneur. Confié à l'écran appelant : la
    /// destination de navigation doit être déclarée hors des conteneurs
    /// paresseux, sinon la pile ne l'enregistre pas.
    var onOpenTerminal: ((Container) -> Void)? = nil

    @Environment(SessionStore.self) private var session

    @State private var state: Loadable<[Container]> = .idle
    @State private var runner = ActionRunner()
    @State private var logs: [String: String] = [:]
    @State private var openLogKey: String?
    @State private var loadingLogKey: String?

    init(host: Host, onOpenTerminal: ((Container) -> Void)? = nil) {
        self.host = host
        self.onOpenTerminal = onOpenTerminal
    }

    private var title: String { host.kind == .proxmox ? "Invités" : "Conteneurs" }
    private var symbol: String { host.kind == .proxmox ? "square.stack.3d.up" : "shippingbox" }

    var body: some View {
        SectionBox(title, symbol: symbol,
                   accessory: AnyView(
                    Button {
                        Task { await load() }
                    } label: {
                        Image(systemName: "arrow.clockwise").imageScale(.small)
                    }
                    .accessibilityLabel("Rafraîchir les \(title.lowercased())"))) {
            switch state {
            case .idle, .loading:
                ProgressView().controlSize(.small)
                    .frame(maxWidth: .infinity, minHeight: 60)
            case .failed(let error):
                InlineErrorBanner(error: error) { Task { await load() } }
            case .loaded(let containers):
                if containers.isEmpty {
                    Text(host.kind == .proxmox
                         ? "Aucun invité remonté par l'hyperviseur."
                         : "Aucun conteneur sur cette machine.")
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                        .frame(maxWidth: .infinity, alignment: .leading)
                } else {
                    VStack(spacing: 12) {
                        ForEach(containers) { container in
                            row(container)
                        }
                    }
                }
            }
        }
        .task(id: host.id) { await load() }
        .actionResult(runner)
    }

    // MARK: - Ligne

    @ViewBuilder
    private func row(_ container: Container) -> some View {
        let key = "\(container.hostID):\(container.extID)"
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 8) {
                Circle()
                    .fill(container.isRunning ? Palette.ok : Palette.idle)
                    .frame(width: 7, height: 7)
                VStack(alignment: .leading, spacing: 1) {
                    Text(container.name)
                        .font(.subheadline)
                        .lineLimit(1)
                        .truncationMode(.middle)
                    Text(subtitle(container))
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .truncationMode(.middle)
                }
                Spacer(minLength: 6)

                if let cpu = container.cpu, container.isRunning {
                    Text(Format.percent(cpu, digits: 0))
                        .font(.caption.monospacedDigit())
                        .foregroundStyle(Palette.severity(cpu))
                }
                if let memory = container.memory, container.isRunning {
                    Text(Format.bytes(memory, digits: 0))
                        .font(.caption.monospacedDigit())
                        .foregroundStyle(.secondary)
                }

                Menu {
                    ForEach(actions(for: container)) { action in
                        // Le rôle destructeur ne se passe qu'en littéral : deux
                        // branches plutôt qu'un `role` optionnel.
                        if action.isDestructive {
                            Button(action.label, systemImage: action.symbol, role: .destructive) {
                                perform(action, on: container)
                            }
                        } else {
                            Button(action.label, systemImage: action.symbol) {
                                perform(action, on: container)
                            }
                        }
                    }
                    if container.isDocker {
                        Divider()
                        Button("Journal", systemImage: "text.alignleft") {
                            Task { await toggleLogs(container) }
                        }
                        if container.isRunning, let onOpenTerminal {
                            Button("Terminal", systemImage: "terminal") {
                                onOpenTerminal(container)
                            }
                        }
                    }
                } label: {
                    Image(systemName: "ellipsis.circle")
                        .foregroundStyle(.secondary)
                }
                .accessibilityLabel("Actions pour \(container.name)")
            }

            if openLogKey == key {
                logView(container, key: key)
            }
        }
    }

    private func subtitle(_ container: Container) -> String {
        var parts: [String] = []
        if let state = container.state, !state.isEmpty { parts.append(state) }
        if let image = container.shortImage, container.isDocker { parts.append(image) }
        if let project = container.project, !project.isEmpty { parts.append(project) }
        if !container.isDocker, let node = container.image, !node.isEmpty { parts.append("nœud \(node)") }
        return parts.joined(separator: " · ")
    }

    /// Un invité Proxmox n'accepte que démarrer/arrêter/redémarrer ; un
    /// conteneur Docker suit ses propres états (pause, suppression).
    private func actions(for container: Container) -> [ContainerAction] {
        container.isDocker ? container.availableActions : [.start, .stop, .restart]
    }

    @ViewBuilder
    private func logView(_ container: Container, key: String) -> some View {
        if loadingLogKey == key {
            ProgressView().controlSize(.small)
                .frame(maxWidth: .infinity, minHeight: 50)
        } else if let text = logs[key], !text.isEmpty {
            ScrollView([.horizontal, .vertical]) {
                Text(text)
                    .font(.system(size: 11, design: .monospaced))
                    .textSelection(.enabled)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
            .frame(maxHeight: 220)
            .padding(8)
            .background(Color(.secondarySystemGroupedBackground),
                        in: RoundedRectangle(cornerRadius: 8))
        } else {
            Text("Journal vide.")
                .font(.caption)
                .foregroundStyle(.secondary)
        }
    }

    // MARK: - Réseau

    private func load() async {
        guard let client = session.client else { return }
        state.begin()
        do {
            let containers: [Container] = try await client.get(
                "/containers", query: ["host_id": String(host.id)])
            state = .loaded(containers)
        } catch let error as APIError {
            if error.kind == .unauthorized { session.handleUnauthorized() }
            if !error.isCancellation { state = .failed(error) }
        } catch {
            state = .failed(APIError.transport(error))
        }
    }

    private func toggleLogs(_ container: Container) async {
        let key = "\(container.hostID):\(container.extID)"
        if openLogKey == key {
            openLogKey = nil
            return
        }
        openLogKey = key
        guard let client = session.client else { return }
        loadingLogKey = key
        defer { loadingLogKey = nil }
        do {
            let response: ContainerLogs = try await client.get(
                "/hosts/\(container.hostID)/containers/\(container.extID)/logs",
                query: ["lines": "500"])
            logs[key] = response.logs
        } catch {
            logs[key] = "Journal indisponible : \(error.localizedDescription)"
        }
    }

    private func perform(_ action: ContainerAction, on container: Container) {
        guard let client = session.client else { return }
        let hostID = container.hostID
        let isDocker = container.isDocker
        let extID = container.extID
        let guest = isDocker ? nil : guestBody(container, action)
        let name = container.name
        let label = action.label

        let operation: @Sendable () async throws -> String? = {
            if let guest {
                let response = try await client.perform("/hosts/\(hostID)/guest", body: guest)
                return response["detail"]?.stringValue ?? "\(label) transmis."
            }
            let response = try await client.perform(
                "/hosts/\(hostID)/containers/\(extID)/\(action.rawValue)")
            return response["detail"]?.stringValue ?? "\(label) effectué."
        }

        if action.isDestructive {
            runner.confirm("\(label) « \(name) »",
                           message: action.confirmationMessage.isEmpty
                               ? "L'opération interrompt le service rendu par cet invité."
                               : action.confirmationMessage,
                           confirmLabel: label,
                           operation: operation)
        } else {
            Task {
                await runner.run("\(label) « \(name) »", operation: operation)
                await load()
            }
        }
    }

    private func guestBody(_ container: Container, _ action: ContainerAction) -> GuestActionBody? {
        guard let raw = container.extID.split(separator: "/").last,
              let vmid = Int(raw) else { return nil }
        let mapped: String
        switch action {
        case .start: mapped = "start"
        case .stop: mapped = "stop"
        case .restart: mapped = "reboot"
        default: return nil
        }
        let node = container.image.flatMap { $0.isEmpty ? nil : $0 }
        return GuestActionBody(vmid: vmid, kind: container.kind, action: mapped, node: node)
    }
}

/// Réponse de `GET /hosts/{id}/containers/{ext_id}/logs`.
private struct ContainerLogs: Decodable, Sendable {
    var logs: String

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        logs = (try? c.decode(String.self, forKey: .logs)) ?? ""
    }

    enum CodingKeys: String, CodingKey { case logs }
}
