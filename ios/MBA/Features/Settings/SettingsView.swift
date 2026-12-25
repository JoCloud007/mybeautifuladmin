import SwiftUI

struct SettingsView: View {
    @Environment(SessionStore.self) private var session
    @Environment(LiveStore.self) private var live

    @State private var isAddingServer = false
    @State private var isChangingPassword = false
    @State private var confirmsLogout = false

    var body: some View {
        List {
            if let profile = session.activeProfile {
                Section("Serveur") {
                    LabeledContent("Nom", value: profile.name)
                    LabeledContent("Adresse", value: profile.displayHost)
                    LabeledContent("Compte", value: session.currentUser?.username ?? profile.username)
                    if let role = session.currentUser?.role {
                        LabeledContent("Rôle", value: role)
                    }
                    LabeledContent("Flux temps réel") {
                        StatusBadge(text: live.isConnected ? "Connecté" : "Interrompu",
                                    color: live.isConnected ? Palette.ok : Palette.warn)
                    }
                    if let error = live.lastConnectionError, !live.isConnected {
                        Text(error)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                }
            }

            if session.profiles.count > 1 {
                Section("Autres serveurs") {
                    ForEach(session.profiles.filter { $0.id != session.activeProfile?.id }) { profile in
                        Button {
                            Task { await session.select(profile) }
                        } label: {
                            HStack {
                                VStack(alignment: .leading, spacing: 2) {
                                    Text(profile.name).foregroundStyle(.primary)
                                    Text("\(profile.username) · \(profile.displayHost)")
                                        .font(.caption)
                                        .foregroundStyle(.secondary)
                                }
                                Spacer()
                                Image(systemName: "arrow.right.circle")
                                    .foregroundStyle(.tint)
                            }
                        }
                    }
                }
            }

            Section {
                Button("Ajouter un serveur", systemImage: "plus.circle") {
                    isAddingServer = true
                }
                Button("Changer le mot de passe", systemImage: "key") {
                    isChangingPassword = true
                }
            }

            Section("Réglages du serveur") {
                NavigationLink {
                    NotificationsView()
                } label: {
                    Label("Notifications", systemImage: "bell.badge")
                }
                NavigationLink {
                    DisplaySettingsView()
                } label: {
                    Label("Affichage", systemImage: "textformat.size")
                }
                NavigationLink {
                    CredentialsView()
                } label: {
                    Label("Identifiants", systemImage: "key")
                }
            }

            Section {
                NavigationLink {
                    AboutView()
                } label: {
                    Label("À propos", systemImage: "info.circle")
                }
            }

            Section {
                Button("Se déconnecter", systemImage: "rectangle.portrait.and.arrow.right",
                       role: .destructive) {
                    confirmsLogout = true
                }
            } footer: {
                Text("La déconnexion efface le jeton et le mot de passe enregistrés sur cet appareil. Le serveur n'est pas modifié.")
            }
        }
        .navigationTitle("Réglages")
        .sheet(isPresented: $isAddingServer) {
            OnboardingView(isAdditional: true)
        }
        .sheet(isPresented: $isChangingPassword) {
            ChangePasswordView()
        }
        .confirmationDialog("Se déconnecter ?", isPresented: $confirmsLogout, titleVisibility: .visible) {
            Button("Se déconnecter", role: .destructive) {
                live.reset()
                session.logout()
            }
            Button("Annuler", role: .cancel) {}
        }
    }
}

private struct ChangePasswordView: View {
    @Environment(SessionStore.self) private var session
    @Environment(\.dismiss) private var dismiss

    @State private var current = ""
    @State private var updated = ""
    @State private var confirmation = ""
    @State private var isWorking = false
    @State private var error: String?

    private var isValid: Bool {
        !current.isEmpty && updated.count >= 8 && updated == confirmation
    }

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    SecureField("Mot de passe actuel", text: $current)
                        .textContentType(.password)
                }
                Section {
                    SecureField("Nouveau mot de passe", text: $updated)
                        .textContentType(.newPassword)
                    SecureField("Confirmation", text: $confirmation)
                        .textContentType(.newPassword)
                } footer: {
                    if let error {
                        Text(error).foregroundStyle(Palette.danger)
                    } else if !updated.isEmpty && updated.count < 8 {
                        Text("Le serveur exige au moins 8 caractères.")
                    } else if !confirmation.isEmpty && updated != confirmation {
                        Text("Les deux saisies diffèrent.")
                    }
                }
            }
            .navigationTitle("Mot de passe")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Annuler") { dismiss() }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Enregistrer") { Task { await save() } }
                        .disabled(!isValid || isWorking)
                }
            }
        }
    }

    private func save() async {
        isWorking = true
        error = nil
        defer { isWorking = false }
        do {
            try await session.changePassword(current: current, new: updated)
            dismiss()
        } catch let apiError as APIError {
            error = apiError.message
        } catch {
            self.error = error.localizedDescription
        }
    }
}

private struct AboutView: View {
    @Environment(SessionStore.self) private var session

    @State private var health: Loadable<ServerHealth> = .idle

    private var version: String {
        let bundle = Bundle.main
        let short = bundle.infoDictionary?["CFBundleShortVersionString"] as? String ?? "1.0"
        let build = bundle.infoDictionary?["CFBundleVersion"] as? String ?? "1"
        return "\(short) (\(build))"
    }

    /// La documentation interactive est servie par l'API elle-même, à côté de
    /// `/health` : le lien mène donc au serveur de l'utilisateur, pas à un site.
    private var docsURL: URL? {
        guard let base = session.activeProfile?.baseURL else { return nil }
        return URL(string: base + "/docs")
    }

    var body: some View {
        List {
            Section {
                VStack(spacing: 10) {
                    BrandMark(size: 72)
                    Text("MyBeautifulAdmin")
                        .font(.title3.weight(.semibold))
                    Text("Version \(version)")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                .frame(maxWidth: .infinity)
                .padding(.vertical, 10)
                .listRowBackground(Color.clear)
            }
            Section {
                Text("Console de supervision et d'administration pour infrastructure domestique : serveurs Linux, hyperviseurs Proxmox, NAS Synology, conteneurs Docker, contrôleurs IPMI et endpoints Ollama.")
                    .font(.footnote)
                    .foregroundStyle(.secondary)
            }

            Section {
                switch health {
                case .idle, .loading:
                    HStack(spacing: 8) {
                        ProgressView().controlSize(.small)
                        Text("Interrogation du serveur…")
                            .font(.footnote)
                            .foregroundStyle(.secondary)
                    }
                case .failed(let error):
                    InlineErrorBanner(error: error) { Task { await loadHealth() } }
                        .listRowInsets(EdgeInsets())
                        .listRowBackground(Color.clear)
                case .loaded(let value):
                    LabeledContent("État") {
                        StatusBadge(text: value.status,
                                    color: value.isHealthy ? Palette.ok : Palette.warn)
                    }
                    LabeledContent("Base de données") {
                        StatusBadge(text: value.database ? "joignable" : "injoignable",
                                    color: value.database ? Palette.ok : Palette.danger)
                    }
                    LabeledContent("Collecteurs actifs", value: "\(value.workers)")
                }
            } header: {
                Text("Serveur")
            } footer: {
                if let profile = session.activeProfile {
                    Text(profile.baseURL)
                        .font(.caption2)
                }
            }

            if let docsURL {
                Section {
                    Link(destination: docsURL) {
                        Label("Documentation de l'API (/docs)", systemImage: "book")
                    }
                } footer: {
                    Text("La documentation interactive est servie par ton serveur : elle n'est joignable que si l'app l'est aussi.")
                }
            }
        }
        .navigationTitle("À propos")
        .navigationBarTitleDisplayMode(.inline)
        .refreshable { await loadHealth() }
        .task { await loadHealth() }
    }

    private func loadHealth() async {
        guard let client = session.client else { return }
        health.begin()
        do {
            health = .loaded(try await client.get("/health"))
        } catch let error as APIError {
            if !error.isCancellation { health = .failed(error) }
        } catch {
            health = .failed(APIError.transport(error))
        }
    }
}
