import SwiftUI

/// Le coffre d'identifiants du serveur.
///
/// Les secrets sont chiffrés côté serveur et ne redescendent jamais : la liste
/// montre le type, l'utilisateur et le nombre de machines qui s'en servent. Pour
/// modifier un secret, on en saisit un nouveau — un champ vide conserve l'ancien.
struct CredentialsView: View {
    @Environment(SessionStore.self) private var session

    @State private var state: Loadable<[Credential]> = .idle
    @State private var search = ""
    @State private var runner = ActionRunner()
    @State private var showsCreate = false
    @State private var editing: Credential?
    @State private var discovery: UnifiDiscovery?

    var body: some View {
        List {
            if let error = state.error, state.value != nil {
                InlineErrorBanner(error: error) { Task { await load() } }
                    .listRowBackground(Color.clear)
            }

            if let credentials = state.value {
                let visible = filtered(credentials)
                if visible.isEmpty {
                    Section {
                        if credentials.isEmpty {
                            EmptyState(
                                title: "Coffre vide",
                                message: "Aucun identifiant enregistré. Une machine supervisée en a presque toujours besoin : clé SSH, jeton d'API, compte DSM.",
                                symbol: "key",
                                actionTitle: "Ajouter un identifiant",
                                action: { showsCreate = true })
                                .listRowBackground(Color.clear)
                        } else {
                            EmptyState(title: "Aucun résultat",
                                       message: "Aucun identifiant ne correspond à « \(search) ».",
                                       symbol: "key")
                                .listRowBackground(Color.clear)
                        }
                    }
                } else {
                    Section {
                        ForEach(visible) { credential in
                            Button {
                                editing = credential
                            } label: {
                                CredentialRow(credential: credential)
                            }
                            .buttonStyle(.plain)
                            .swipeActions(edge: .trailing) {
                                Button("Supprimer", systemImage: "trash", role: .destructive) {
                                    confirmDelete(credential)
                                }
                            }
                        }
                    } footer: {
                        Text("Le secret n'est jamais renvoyé par le serveur : cette liste ne montre que le type, l'utilisateur et le nombre de machines rattachées.")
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
        .navigationTitle("Identifiants")
        .searchable(text: $search, prompt: "Nom, type, utilisateur")
        .refreshable { await load() }
        .task { await load() }
        .toolbar {
            ToolbarItem(placement: .topBarTrailing) {
                Button("Ajouter", systemImage: "plus") { showsCreate = true }
            }
        }
        .sheet(isPresented: $showsCreate) {
            CredentialFormView(credential: nil) { report in
                if let discovered = report?.discovered { discovery = discovered }
                await load()
            }
        }
        .sheet(item: $editing) { credential in
            CredentialFormView(credential: credential) { _ in
                await load()
            }
        }
        .alert("Découverte UniFi",
               isPresented: Binding(get: { discovery != nil },
                                    set: { if !$0 { discovery = nil } }),
               presenting: discovery) { _ in
            Button("OK", role: .cancel) { discovery = nil }
        } message: { report in
            Text(report.message)
        }
        .actionResult(runner)
        .onChange(of: runner.outcome?.id) { _, outcome in
            guard outcome != nil, runner.outcome?.succeeded == true else { return }
            Task { await load() }
        }
    }

    private func filtered(_ credentials: [Credential]) -> [Credential] {
        let query = search.trimmingCharacters(in: .whitespaces).lowercased()
        return credentials.filter { $0.matches(query) }
    }

    private func confirmDelete(_ credential: Credential) {
        guard let client = session.client else { return }
        // Le compte de machines est dans le message : supprimer un identifiant
        // partagé casse la collecte de chacune d'elles.
        let usage = credential.hostsCount == 0
            ? "Aucune machine n'utilise cet identifiant."
            : "\(Format.plural(credential.hostsCount, "machine l'utilise", "machines l'utilisent")) : leur collecte s'arrêtera jusqu'à ce qu'un autre identifiant leur soit rattaché."
        runner.confirm(
            "Supprimer « \(credential.name) »",
            message: "\(usage) Le secret est effacé du coffre et ne pourra pas être relu. Cette action est irréversible.",
            confirmLabel: "Supprimer"
        ) {
            try await client.delete("/credentials/\(credential.id)")
            return "« \(credential.name) » supprimé."
        }
    }

    private func load() async {
        guard let client = session.client else { return }
        state.begin()
        do {
            state = .loaded(try await client.get("/credentials"))
        } catch let error as APIError {
            if error.kind == .unauthorized { session.handleUnauthorized() }
            if !error.isCancellation { state = .failed(error) }
        } catch {
            state = .failed(APIError.transport(error))
        }
    }
}

// MARK: - Ligne

private struct CredentialRow: View {
    let credential: Credential

    var body: some View {
        HStack(spacing: 12) {
            Image(systemName: credential.kind.symbol)
                .foregroundStyle(.tint)
                .frame(width: 24)

            VStack(alignment: .leading, spacing: 3) {
                Text(credential.name)
                    .font(.subheadline)
                    .lineLimit(1)
                Text(credential.subtitle)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                if let created = credential.createdAt {
                    Text("Créé \(Format.ago(created))")
                        .font(.caption2)
                        .foregroundStyle(.tertiary)
                }
            }

            Spacer(minLength: 6)

            VStack(alignment: .trailing, spacing: 3) {
                TagChip(text: credential.kind.label,
                        symbol: credential.kind.symbol)
                Text(credential.hostsCount == 0
                     ? "inutilisé"
                     : Format.plural(credential.hostsCount, "machine", "machines"))
                    .font(.caption2)
                    .foregroundStyle(credential.hostsCount == 0 ? .tertiary : .secondary)
            }
        }
        .padding(.vertical, 2)
        .contentShape(Rectangle())
        .accessibilityElement(children: .combine)
    }
}

// MARK: - Formulaire

/// Création ou modification d'un identifiant.
private struct CredentialFormView: View {
    let credential: Credential?
    let onSaved: (CredentialReport?) async -> Void

    init(credential: Credential?, onSaved: @escaping (CredentialReport?) async -> Void) {
        self.credential = credential
        self.onSaved = onSaved
    }

    @Environment(SessionStore.self) private var session
    @Environment(\.dismiss) private var dismiss

    @State private var name = ""
    @State private var kind: CredentialKind = .sshPassword
    @State private var username = ""
    @State private var secret = ""
    @State private var passphrase = ""
    @State private var address = ""
    @State private var didPrepare = false
    @State private var isSaving = false
    @State private var error: APIError?

    private var isEditing: Bool { credential != nil }

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    TextField("Nom", text: $name)
                    Picker("Type", selection: $kind) {
                        ForEach(CredentialKind.allCases, id: \.self) { candidate in
                            Label(candidate.label, systemImage: candidate.symbol).tag(candidate)
                        }
                    }
                    if kind.requiresUsername {
                        TextField(kind.usernameLabel, text: $username)
                            .textInputAutocapitalization(.never)
                            .autocorrectionDisabled()
                    }
                } header: {
                    Text("Identifiant")
                } footer: {
                    Text(kind.hint)
                }

                Section {
                    SecureField(kind.secretLabel, text: $secret)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                    if kind.usesPassphrase {
                        SecureField("Phrase de passe (optionnelle)", text: $passphrase)
                            .textInputAutocapitalization(.never)
                            .autocorrectionDisabled()
                    }
                    if kind == .unifi && !isEditing {
                        TextField("Adresse du contrôleur (optionnelle)", text: $address)
                            .textInputAutocapitalization(.never)
                            .autocorrectionDisabled()
                            .keyboardType(.URL)
                    }
                } header: {
                    Text("Secret")
                } footer: {
                    if isEditing {
                        Text("Le secret n'est jamais relu : laisse le champ vide pour conserver celui du coffre.")
                    } else {
                        Text("Le secret est chiffré par le serveur et ne redescend jamais vers l'app.")
                    }
                }

                if let error {
                    Section {
                        VStack(alignment: .leading, spacing: 4) {
                            Text(error.message)
                                .font(.footnote.weight(.medium))
                            if let hint = error.hint {
                                Text(hint)
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                            }
                        }
                        .foregroundStyle(Palette.danger)
                    }
                }
            }
            .navigationTitle(isEditing ? "Modifier l'identifiant" : "Nouvel identifiant")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Annuler") { dismiss() }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Enregistrer") { Task { await save() } }
                        .disabled(!isValid || isSaving)
                }
            }
            .task { prepareIfNeeded() }
        }
    }

    private var isValid: Bool {
        guard !name.trimmingCharacters(in: .whitespaces).isEmpty else { return false }
        // À la création le secret est obligatoire ; en modification, vide veut
        // dire « ne touche pas ».
        return isEditing || !secret.isEmpty
    }

    private func prepareIfNeeded() {
        guard !didPrepare else { return }
        didPrepare = true
        guard let credential else { return }
        name = credential.name
        kind = credential.kind
        username = credential.username ?? ""
    }

    private func save() async {
        guard let client = session.client else { return }
        isSaving = true
        error = nil
        defer { isSaving = false }

        let trimmedName = name.trimmingCharacters(in: .whitespacesAndNewlines)
        let trimmedUsername = username.trimmingCharacters(in: .whitespaces)
        let trimmedAddress = address.trimmingCharacters(in: .whitespaces)

        do {
            if let credential {
                // Un secret vide n'est pas envoyé : `CredentialPatch` laisse
                // alors la clé hors du corps, et le serveur conserve l'ancien.
                let patch = CredentialPatch(
                    name: trimmedName,
                    kind: kind,
                    username: kind.requiresUsername ? trimmedUsername : nil,
                    secret: secret.isEmpty ? nil : secret,
                    passphrase: kind.usesPassphrase && !passphrase.isEmpty ? passphrase : nil)
                let _: JSONValue = try await client.patch("/credentials/\(credential.id)",
                                                          body: patch)
                await onSaved(nil)
            } else {
                let report: CredentialReport = try await client.post(
                    "/credentials",
                    body: CredentialCreate(
                        name: trimmedName,
                        kind: kind,
                        username: kind.requiresUsername ? trimmedUsername : nil,
                        secret: secret,
                        passphrase: kind.usesPassphrase && !passphrase.isEmpty ? passphrase : nil,
                        address: kind == .unifi && !trimmedAddress.isEmpty ? trimmedAddress : nil))
                await onSaved(report)
            }
            dismiss()
        } catch let apiError as APIError {
            if apiError.kind == .unauthorized { session.handleUnauthorized() }
            error = apiError
        } catch {
            self.error = APIError.transport(error)
        }
    }
}
