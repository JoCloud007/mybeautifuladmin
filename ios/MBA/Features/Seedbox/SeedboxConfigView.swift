import SwiftUI

/// Configuration de la seedbox : les six URL, les identifiants, et la détection
/// automatique par SSH.
///
/// Aucun secret n'est jamais relu depuis le serveur : `has_*` dit seulement
/// qu'il existe. Un champ laissé vide part donc en « inchangé », jamais en
/// « effacé ».
struct SeedboxConfigView: View {
    let config: SeedboxConfig?
    let onSaved: (SeedboxConfig) -> Void

    @Environment(SessionStore.self) private var session
    @Environment(\.dismiss) private var dismiss

    @State private var loaded: SeedboxConfig?
    @State private var prepareDone = false

    @State private var transmissionURL = ""
    @State private var transmissionUser = ""
    @State private var transmissionPassword = ""
    @State private var jackettURL = ""
    @State private var jackettKey = ""
    @State private var sonarrURL = ""
    @State private var sonarrKey = ""
    @State private var radarrURL = ""
    @State private var radarrKey = ""
    @State private var bazarrURL = ""
    @State private var flaresolverrURL = ""
    @State private var downloadDir = ""

    @State private var hosts: [Host] = []
    @State private var selectedHostID: Int?
    @State private var isDetecting = false
    @State private var report: SeedboxAutodetectReport?
    @State private var detectError: APIError?
    @State private var isSaving = false
    @State private var saveError: APIError?

    var body: some View {
        NavigationStack {
            Form {
                if !prepareDone, config == nil {
                    Section { ProgressView().frame(maxWidth: .infinity) }
                }

                Section {
                    TextField("http://172.17.0.1:10001", text: $transmissionURL)
                        .font(.callout.monospaced())
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                        .keyboardType(.URL)
                    TextField("Utilisateur", text: $transmissionUser)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                    SecureField(hasTransmissionPassword ? "(enregistré)" : "Mot de passe",
                                text: $transmissionPassword)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                    TextField("Répertoire de téléchargement", text: $downloadDir)
                        .font(.callout.monospaced())
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                } header: {
                    Text("Transmission")
                } footer: {
                    Text(hasTransmissionPassword
                         ? "Un mot de passe est déjà enregistré : laisse le champ vide pour le conserver."
                         : "Le répertoire vide laisse Transmission annoncer le sien ; il ne sert qu'à mesurer l'espace libre.")
                }

                keySection(title: "Jackett",
                           url: $jackettURL, placeholder: "http://172.17.0.1:10002",
                           key: $jackettKey, hasKey: loaded?.hasJackettAPIKey ?? false)
                keySection(title: "Sonarr",
                           url: $sonarrURL, placeholder: "http://172.17.0.1:10004",
                           key: $sonarrKey, hasKey: loaded?.hasSonarrAPIKey ?? false)
                keySection(title: "Radarr",
                           url: $radarrURL, placeholder: "http://172.17.0.1:10003",
                           key: $radarrKey, hasKey: loaded?.hasRadarrAPIKey ?? false)

                Section {
                    TextField("http://172.17.0.1:10005", text: $bazarrURL)
                        .font(.callout.monospaced())
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                        .keyboardType(.URL)
                    TextField("http://172.17.0.1:8191", text: $flaresolverrURL)
                        .font(.callout.monospaced())
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                        .keyboardType(.URL)
                } header: {
                    Text("Bazarr & FlareSolverr")
                } footer: {
                    Text("Les deux se consultent par simple sonde HTTP : aucune clé n'est nécessaire.")
                }

                detectionSection

                if let saveError {
                    Section {
                        VStack(alignment: .leading, spacing: 4) {
                            Text(saveError.message)
                                .font(.footnote.weight(.medium))
                            if let hint = saveError.hint {
                                Text(hint)
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                            }
                        }
                        .foregroundStyle(Palette.danger)
                    }
                }
            }
            .navigationTitle("Configuration seedbox")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Annuler") { dismiss() }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Enregistrer") { Task { await save() } }
                        .disabled(isSaving || !prepareDone)
                }
            }
            .task {
                await prepare()
                await loadHosts()
            }
        }
    }

    private var hasTransmissionPassword: Bool { loaded?.hasTransmissionPassword ?? false }

    // MARK: - Sections

    private func keySection(title: String, url: Binding<String>, placeholder: String,
                            key: Binding<String>, hasKey: Bool) -> some View {
        Section {
            TextField(placeholder, text: url)
                .font(.callout.monospaced())
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()
                .keyboardType(.URL)
            SecureField(hasKey ? "(enregistré)" : "Clé d'API", text: key)
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()
        } header: {
            Text(title)
        } footer: {
            if hasKey {
                Text("Une clé d'API est déjà enregistrée : laisse le champ vide pour la conserver.")
            }
        }
    }

    @ViewBuilder
    private var detectionSection: some View {
        Section {
            if hosts.isEmpty {
                Text("Aucune machine enregistrée : la détection SSH a besoin d'un hôte avec un identifiant SSH.")
                    .font(.footnote)
                    .foregroundStyle(.secondary)
            } else {
                Picker("Machine", selection: $selectedHostID) {
                    Text("Choisir…").tag(Int?.none)
                    ForEach(detectableHosts) { host in
                        Text("\(host.name) · \(host.address)").tag(Int?.some(host.id))
                    }
                }
                Button {
                    Task { await autodetect() }
                } label: {
                    if isDetecting {
                        HStack {
                            ProgressView().controlSize(.small)
                            Text("Interrogation de docker ps…")
                        }
                    } else {
                        Label("Détecter les services par SSH", systemImage: "wand.and.stars")
                    }
                }
                .disabled(selectedHostID == nil || isDetecting)
            }

            if let detectError {
                VStack(alignment: .leading, spacing: 4) {
                    Text(detectError.message)
                        .font(.footnote.weight(.medium))
                    if let hint = detectError.hint {
                        Text(hint)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                }
                .foregroundStyle(Palette.danger)
            }

            if let report {
                ForEach(report.entries) { entry in
                    HStack(alignment: .top, spacing: 8) {
                        Image(systemName: entry.ok ? "checkmark.circle.fill" : "xmark.circle.fill")
                            .foregroundStyle(entry.ok ? Palette.ok : Palette.danger)
                            .imageScale(.small)
                            .frame(width: 18)
                        VStack(alignment: .leading, spacing: 1) {
                            Text(entry.label)
                                .font(.footnote.weight(.medium))
                            if entry.ok {
                                Text(entry.url)
                                    .font(.caption2.monospaced())
                                    .foregroundStyle(.secondary)
                                    .lineLimit(1)
                                if entry.saved {
                                    Text("URL enregistrée")
                                        .font(.caption2)
                                        .foregroundStyle(Palette.ok)
                                }
                            } else if let error = entry.error {
                                Text(error)
                                    .font(.caption2)
                                    .foregroundStyle(.secondary)
                                    .lineLimit(2)
                            }
                        }
                    }
                }
            }
        } header: {
            Text("Détection automatique")
        } footer: {
            Text("Le serveur lit `docker ps` sur la machine choisie, en déduit les ports publiés et enregistre les URL trouvées.")
        }
    }

    /// Seuls les hôtes Linux et Docker portent un shell utilisable pour `docker ps`.
    private var detectableHosts: [Host] {
        hosts.filter { $0.kind.supportsTerminal }
            .sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
    }

    // MARK: - Préparation

    private func apply(_ value: SeedboxConfig) {
        loaded = value
        transmissionURL = value.transmissionURL
        transmissionUser = value.transmissionUser
        jackettURL = value.jackettURL
        sonarrURL = value.sonarrURL
        radarrURL = value.radarrURL
        bazarrURL = value.bazarrURL
        flaresolverrURL = value.flaresolverrURL
        downloadDir = value.downloadDir
        // Les secrets ne sont jamais relus : les champs repartent vides.
        transmissionPassword = ""
        jackettKey = ""
        sonarrKey = ""
        radarrKey = ""
    }

    private func prepare() async {
        if let config {
            apply(config)
            prepareDone = true
            return
        }
        guard let client = session.client else {
            prepareDone = true
            return
        }
        if let fetched: SeedboxConfig = try? await client.get("/seedbox/config") {
            apply(fetched)
        }
        prepareDone = true
    }

    private func loadHosts() async {
        guard let client = session.client else { return }
        hosts = (try? await client.get("/hosts")) ?? []
    }

    // MARK: - Réseau

    private func payload() -> SeedboxConfigPayload {
        SeedboxConfigPayload(
            transmission_url: transmissionURL.trimmingCharacters(in: .whitespaces),
            transmission_user: transmissionUser.trimmingCharacters(in: .whitespaces),
            transmission_password: transmissionPassword.isEmpty ? nil : transmissionPassword,
            jackett_url: jackettURL.trimmingCharacters(in: .whitespaces),
            jackett_api_key: jackettKey.isEmpty ? nil : jackettKey,
            sonarr_url: sonarrURL.trimmingCharacters(in: .whitespaces),
            sonarr_api_key: sonarrKey.isEmpty ? nil : sonarrKey,
            radarr_url: radarrURL.trimmingCharacters(in: .whitespaces),
            radarr_api_key: radarrKey.isEmpty ? nil : radarrKey,
            bazarr_url: bazarrURL.trimmingCharacters(in: .whitespaces),
            flaresolverr_url: flaresolverrURL.trimmingCharacters(in: .whitespaces),
            download_dir: downloadDir.trimmingCharacters(in: .whitespaces))
    }

    private func save() async {
        guard let client = session.client else { return }
        isSaving = true
        saveError = nil
        defer { isSaving = false }
        do {
            let response: SeedboxConfig = try await client.put("/seedbox/config", body: payload())
            apply(response)
            onSaved(response)
            dismiss()
        } catch let error as APIError {
            if error.kind == .unauthorized { session.handleUnauthorized() }
            saveError = error
        } catch {
            saveError = APIError.transport(error)
        }
    }

    private func autodetect() async {
        guard let client = session.client, let hostID = selectedHostID else { return }
        isDetecting = true
        detectError = nil
        defer { isDetecting = false }
        do {
            let response: SeedboxAutodetectReport = try await client.post(
                "/seedbox/config/autodetect",
                body: SeedboxAutodetectPayload(host_id: hostID, apply: true))
            report = response
            // `apply: true` enregistre les URL côté serveur : on relit la
            // configuration pour que le formulaire montre ce qui a été retenu.
            if let refreshed: SeedboxConfig = try? await client.get("/seedbox/config") {
                apply(refreshed)
                onSaved(refreshed)
            }
        } catch let error as APIError {
            if error.kind == .unauthorized { session.handleUnauthorized() }
            detectError = error
        } catch {
            detectError = APIError.transport(error)
        }
    }
}
