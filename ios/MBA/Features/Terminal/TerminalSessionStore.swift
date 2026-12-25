import Foundation
import Observation
import SwiftUI

/// Ce qu'il faut pour ouvrir un onglet de terminal.
struct TerminalLaunch: Hashable, Identifiable, Sendable {
    var hostID: Int
    var hostName: String
    var container: String?
    var resuming: TerminalSession?

    var id: String { "\(hostID)-\(container ?? "")-\(resuming?.id ?? "new")" }
}

/// Magasin des sessions de terminal ouvertes dans l'app.
///
/// Deux gestes sont volontairement distincts : **détacher** un onglet coupe la
/// socket mais laisse le shell tourner sur le serveur (il reste reprenable, et
/// `GET /terminal/sessions` le liste encore), tandis que **terminer** envoie
/// `DELETE /terminal/sessions/{id}` et tue le processus.
@MainActor
@Observable
final class TerminalSessionStore {
    struct Tab: Identifiable {
        let id: String
        var hostID: Int
        var hostName: String
        var container: String?
        /// Identifiant de session côté serveur — connu avant nous pour une
        /// session reprise depuis `GET /terminal/sessions`.
        var serverSessionID: String?
        let connection: TerminalConnection

        var title: String {
            var parts = [hostName]
            if let container, !container.isEmpty { parts.append(container) }
            return parts.joined(separator: " · ")
        }

        /// La connexion vit sur l'acteur principal ; `Tab` étant un type
        /// imbriqué, il n'hérite pas de l'isolation du magasin.
        @MainActor var isConnected: Bool { connection.isConnected }
    }

    private(set) var tabs: [Tab] = []
    var selectedID: String?

    var selected: Tab? { tabs.first { $0.id == selectedID } }

    // MARK: - Ouverture

    /// Ouvre un onglet et s'y connecte. `resuming` rattache un shell encore
    /// vivant côté serveur (`WS /ws/terminal/{host_id}?session=…`).
    func open(profile: ServerProfile, hostID: Int, hostName: String,
              container: String? = nil, resuming: String? = nil,
              ttl: TerminalTTL = .thirtyMinutes) {
        let connection = TerminalConnection()
        let tab = Tab(id: UUID().uuidString, hostID: hostID, hostName: hostName,
                      container: container, serverSessionID: resuming,
                      connection: connection)
        tabs.append(tab)
        selectedID = tab.id
        connection.connect(profile: profile, hostID: hostID, container: container,
                           ttl: ttl, resuming: resuming)
    }

    /// Rouvre les sessions encore vivantes côté serveur.
    ///
    /// C'est ce qui rend un `apt upgrade` lancé la veille retrouvable au matin :
    /// le shell n'a jamais été tué, seule l'app s'était détachée.
    func restore(client: APIClient, profile: ServerProfile, ttl: TerminalTTL) async {
        let response: TerminalSessionsResponse? = try? await client.get("/terminal/sessions")
        guard let sessions = response?.sessions else { return }
        for item in sessions where !item.closed && item.hostID > 0 {
            guard !tabs.contains(where: { $0.serverSessionID == item.id }) else { continue }
            open(profile: profile, hostID: item.hostID,
                 hostName: item.hostName ?? item.label,
                 container: item.container, resuming: item.id, ttl: ttl)
        }
    }

    // MARK: - Détacher, fermer, terminer

    /// Détache l'onglet : la socket tombe, le shell continue côté serveur.
    func detach(_ id: String) {
        guard let index = tabs.firstIndex(where: { $0.id == id }) else { return }
        tabs[index].serverSessionID = tabs[index].connection.sessionID ?? tabs[index].serverSessionID
        tabs[index].connection.disconnect()
    }

    func detachAll() {
        for tab in tabs {
            tab.connection.disconnect()
        }
    }

    /// Retire l'onglet sans tuer le shell : la session reste listable et
    /// reprenable depuis l'écran Terminal.
    func closeTab(_ id: String) {
        guard let index = tabs.firstIndex(where: { $0.id == id }) else { return }
        let tab = tabs[index]
        tab.connection.disconnect()
        tabs.remove(at: index)
        if selectedID == id { selectedID = tabs.first?.id }
    }

    /// Termine la session côté serveur puis retire l'onglet.
    func terminate(_ id: String, client: APIClient?) async {
        guard let index = tabs.firstIndex(where: { $0.id == id }) else { return }
        let tab = tabs[index]
        let serverID = tab.connection.sessionID ?? tab.serverSessionID
        tab.connection.disconnect()
        tabs.remove(at: index)
        if selectedID == id { selectedID = tabs.first?.id }
        if let client, let serverID {
            try? await client.delete("/terminal/sessions/\(serverID)")
        }
    }

    // MARK: - Rattachement

    /// Rattache un onglet détaché — retour au premier plan, ou réouverture.
    func reconnect(_ id: String, profile: ServerProfile, ttl: TerminalTTL) {
        guard let index = tabs.firstIndex(where: { $0.id == id }) else { return }
        guard !tabs[index].connection.isConnected else { return }
        let serverID = tabs[index].connection.sessionID ?? tabs[index].serverSessionID
        tabs[index].serverSessionID = serverID
        tabs[index].connection.connect(profile: profile, hostID: tabs[index].hostID,
                                       container: tabs[index].container, ttl: ttl,
                                       resuming: serverID)
    }

    func reconnectAll(profile: ServerProfile, ttl: TerminalTTL) {
        for tab in tabs {
            reconnect(tab.id, profile: profile, ttl: ttl)
        }
    }

    func select(_ id: String, profile: ServerProfile, ttl: TerminalTTL) {
        selectedID = id
        reconnect(id, profile: profile, ttl: ttl)
    }
}

// MARK: - Espace de travail

/// Plusieurs shells dans un seul écran : une barre d'onglets, et la session
/// active en dessous.
struct TerminalWorkspaceView: View {
    let launch: TerminalLaunch

    @Environment(SessionStore.self) private var session
    @Environment(\.scenePhase) private var scenePhase

    @State private var store = TerminalSessionStore()
    @State private var runner = ActionRunner()
    @State private var didStart = false
    @State private var showsPicker = false
    @State private var showsPrefs = false

    private var prefs: TerminalPrefs { TerminalPrefsStore.shared.prefs }

    var body: some View {
        VStack(spacing: 0) {
            tabBar
            content
        }
        .background(Color.terminalBackground)
        .navigationBarTitleDisplayMode(.inline)
        .toolbar { toolbarContent }
        .sheet(isPresented: $showsPicker) {
            TerminalHostPicker { host in
                openTab(host)
            }
        }
        .sheet(isPresented: $showsPrefs) { TerminalPrefsView() }
        .actionResult(runner)
        .task { await start() }
        .onChange(of: scenePhase) { _, phase in
            switch phase {
            case .background:
                // Détacher en arrière-plan : le shell survit, la socket non.
                store.detachAll()
            case .active:
                if let profile = session.activeProfile {
                    store.reconnectAll(profile: profile, ttl: prefs.ttl)
                }
            default:
                break
            }
        }
    }

    // MARK: - Onglets

    private var tabBar: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 6) {
                ForEach(store.tabs) { tab in
                    TerminalTabChip(title: tab.title,
                                    isSelected: tab.id == store.selectedID,
                                    isConnected: tab.isConnected,
                                    onSelect: {
                                        guard let profile = session.activeProfile else { return }
                                        store.select(tab.id, profile: profile, ttl: prefs.ttl)
                                    },
                                    onDetach: { store.detach(tab.id) },
                                    onClose: { store.closeTab(tab.id) },
                                    onTerminate: { confirmTerminate(tab) })
                }
                Button {
                    showsPicker = true
                } label: {
                    Image(systemName: "plus")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(Color.terminalForeground)
                        .frame(minWidth: 30, minHeight: 30)
                        .background(Color.white.opacity(0.08), in: RoundedRectangle(cornerRadius: 8))
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Nouvel onglet")
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 6)
        }
        .background(Color(.sRGB, red: 0.09, green: 0.11, blue: 0.14, opacity: 1))
    }

    @ViewBuilder
    private var content: some View {
        if let tab = store.selected {
            TerminalScreen(hostID: tab.hostID,
                           hostName: tab.hostName,
                           container: tab.container,
                           injected: tab.connection)
                .id(tab.id)
        } else {
            EmptyState(title: "Aucune session",
                       message: "Ouvre un shell sur une machine Linux ou Docker : le processus survivra à la fermeture de l'app.",
                       symbol: "terminal",
                       actionTitle: "Ouvrir un shell",
                       action: { showsPicker = true })
        }
    }

    @ToolbarContentBuilder
    private var toolbarContent: some ToolbarContent {
        ToolbarItem(placement: .topBarTrailing) {
            Button("Réglages du terminal", systemImage: "textformat.size") { showsPrefs = true }
        }
    }

    // MARK: - Actions

    private func openTab(_ host: Host) {
        guard let profile = session.activeProfile else { return }
        store.open(profile: profile, hostID: host.id, hostName: host.name, ttl: prefs.ttl)
    }

    private func confirmTerminate(_ tab: TerminalSessionStore.Tab) {
        guard let client = session.client else { return }
        let id = tab.id
        let title = tab.title
        let sessions = store
        runner.confirm(
            "Fermer définitivement « \(title) » ?",
            message: "Le shell est tué sur le serveur : son tampon de sortie est perdu et la session ne pourra plus être reprise.",
            confirmLabel: "Fermer définitivement"
        ) {
            // `DELETE /terminal/sessions/{id}` : le seul geste qui tue le shell.
            await sessions.terminate(id, client: client)
            return "Session terminée sur le serveur."
        }
    }

    // MARK: - Démarrage

    private func start() async {
        guard !didStart else { return }
        didStart = true
        guard let profile = session.activeProfile else { return }

        // Les sessions encore vivantes d'abord : elles ont la priorité sur une
        // nouvelle ouverture, l'utilisateur vient souvent les reprendre.
        if prefs.autoReopen, let client = session.client {
            await store.restore(client: client, profile: profile, ttl: prefs.ttl)
        }

        if let resuming = launch.resuming {
            guard !store.tabs.contains(where: { $0.serverSessionID == resuming.id }) else {
                if let existing = store.tabs.first(where: { $0.serverSessionID == resuming.id }) {
                    store.select(existing.id, profile: profile, ttl: prefs.ttl)
                }
                return
            }
            store.open(profile: profile, hostID: launch.hostID, hostName: launch.hostName,
                       container: launch.container, resuming: resuming.id, ttl: prefs.ttl)
        } else {
            store.open(profile: profile, hostID: launch.hostID, hostName: launch.hostName,
                       container: launch.container, ttl: prefs.ttl)
        }
    }
}

// MARK: - Onglet

private struct TerminalTabChip: View {
    let title: String
    let isSelected: Bool
    let isConnected: Bool
    let onSelect: () -> Void
    let onDetach: () -> Void
    let onClose: () -> Void
    let onTerminate: () -> Void

    var body: some View {
        Button(action: onSelect) {
            HStack(spacing: 5) {
                Circle()
                    .fill(isConnected ? Palette.ok : Color.white.opacity(0.35))
                    .frame(width: 6, height: 6)
                Text(title)
                    .font(.caption.weight(isSelected ? .semibold : .regular))
                    .lineLimit(1)
                    .foregroundStyle(isSelected ? Color.terminalForeground : Color.white.opacity(0.6))
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 7)
            .background(isSelected ? Color.accentColor.opacity(0.28) : Color.white.opacity(0.08),
                        in: RoundedRectangle(cornerRadius: 8))
            .overlay {
                RoundedRectangle(cornerRadius: 8)
                    .stroke(isSelected ? Color.accentColor.opacity(0.6) : .clear, lineWidth: 1)
            }
        }
        .buttonStyle(.plain)
        .contextMenu {
            Button("Détacher", systemImage: "minus.circle") { onDetach() }
            Button("Fermer l'onglet", systemImage: "xmark.circle") { onClose() }
            Button("Fermer définitivement", systemImage: "trash", role: .destructive) { onTerminate() }
        }
        .accessibilityLabel(title)
        .accessibilityValue(isConnected ? "connectée" : "détachée")
    }
}

// MARK: - Choix d'une machine

/// Choix de la machine sur laquelle ouvrir un nouvel onglet.
private struct TerminalHostPicker: View {
    let onPick: (Host) -> Void

    @Environment(SessionStore.self) private var session
    @Environment(\.dismiss) private var dismiss

    @State private var hosts: [Host] = []
    @State private var state: Loadable<[Host]> = .idle

    var body: some View {
        NavigationStack {
            List {
                if state.isLoading, hosts.isEmpty {
                    ProgressView().frame(maxWidth: .infinity)
                } else if let error = state.error, hosts.isEmpty {
                    ErrorState(error: error) { Task { await load() } }
                        .listRowBackground(Color.clear)
                } else if connectable.isEmpty {
                    EmptyState(title: "Aucune machine Linux",
                               message: "Un shell n'est possible que sur une machine Linux ou Docker.",
                               symbol: "terminal")
                        .listRowBackground(Color.clear)
                } else {
                    ForEach(connectable) { host in
                        Button {
                            onPick(host)
                            dismiss()
                        } label: {
                            HStack {
                                HostRow(host: host)
                                Image(systemName: "chevron.right")
                                    .font(.caption)
                                    .foregroundStyle(.tertiary)
                            }
                        }
                        .buttonStyle(.plain)
                        .disabled(host.status == .offline)
                    }
                }
            }
            .listStyle(.insetGrouped)
            .navigationTitle("Nouvel onglet")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Annuler") { dismiss() }
                }
            }
            .task { await load() }
        }
    }

    private var connectable: [Host] {
        hosts.filter { $0.kind.supportsTerminal }
            .sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
    }

    private func load() async {
        guard let client = session.client else { return }
        state.begin()
        do {
            let loaded: [Host] = try await client.get("/hosts")
            hosts = loaded
            state = .loaded(loaded)
        } catch let error as APIError {
            if error.kind == .unauthorized { session.handleUnauthorized() }
            if !error.isCancellation { state = .failed(error) }
        } catch {
            state = .failed(APIError.transport(error))
        }
    }
}
