import SwiftUI

/// Ce que le formulaire d'hôte a besoin de savoir d'une machine existante.
///
/// Deux écrans arrivent ici avec deux modèles différents — la liste des machines
/// (`Host`) et l'inventaire (`InventoryItem`) : ce sujet commun évite de dupliquer
/// le formulaire ou de gonfler l'un des deux modèles pour l'autre.
struct HostFormSubject: Hashable, Sendable {
    var id: Int
    var name: String
    var kind: HostKind
    var address: String
    var port: Int?
    var credentialID: Int?
    var tags: [String]
    var enabled: Bool
    var category: String?
    var location: String?
    var notes: String?

    init(host: Host) {
        id = host.id
        name = host.name
        kind = host.kind
        address = host.address
        port = host.port
        credentialID = host.credentialID
        tags = host.tags
        enabled = host.enabled
        category = host.category
        location = host.location
        notes = host.notes
    }

    init(item: InventoryItem) {
        id = item.id
        name = item.name
        kind = item.hostKind
        address = item.address
        port = item.port
        credentialID = item.credentialID
        tags = item.tags
        enabled = item.enabled
        category = item.category
        location = item.location
        notes = item.notes
    }
}

extension HostFormSubject: Identifiable {}

/// Création et modification d'une machine.
///
/// Un seul formulaire pour les deux gestes : les champs sont les mêmes, seule
/// la requête finale change — `POST /hosts` avec le classement appliqué dans la
/// foulée par `POST /inventory/bulk`, ou `PATCH /inventory/{id}` qui envoie un
/// `null` explicite pour détacher un identifiant.
struct HostFormView: View {
    /// `nil` : création.
    var subject: HostFormSubject? = nil
    /// Types proposés — `nil` = tous. Protection n'ouvre que ses trois sources.
    var allowedKinds: [HostKind]? = nil
    var initialKind: HostKind = .linux
    /// Appelé après l'enregistrement, avec l'identifiant de la machine.
    var onSaved: (Int) async -> Void = { _ in }

    @Environment(SessionStore.self) private var session
    @Environment(\.dismiss) private var dismiss

    @State private var name = ""
    @State private var kind: HostKind = .linux
    @State private var address = ""
    @State private var port = ""
    /// 0 = aucun identifiant. Un `Int?` dans un `Picker` oblige à des
    /// contorsions de `tag` : la sentinelle est plus lisible.
    @State private var credentialSelection = 0
    @State private var tags: [String] = []
    @State private var newTag = ""
    @State private var category = ""
    @State private var location = ""
    @State private var notes = ""
    @State private var enabled = true

    @State private var credentials: Loadable<[Credential]> = .idle
    @State private var isSaving = false
    @State private var error: APIError?
    @State private var didPrepare = false

    /// Init explicite : le formulaire est construit depuis plusieurs écrans et
    /// la fermeture de rappel doit rester le dernier paramètre.
    init(subject: HostFormSubject? = nil, allowedKinds: [HostKind]? = nil,
         initialKind: HostKind = .linux,
         onSaved: @escaping (Int) async -> Void = { _ in }) {
        self.subject = subject
        self.allowedKinds = allowedKinds
        self.initialKind = initialKind
        self.onSaved = onSaved
    }

    private var isEditing: Bool { subject != nil }

    private var kinds: [HostKind] { allowedKinds ?? HostKind.allCases }

    var body: some View {
        NavigationStack {
            Form {
                machineSection
                credentialSection
                tagSection
                classificationSection
                notesSection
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
            .navigationTitle(isEditing ? "Modifier la machine" : "Nouvelle machine")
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
            .task {
                prepareIfNeeded()
                await loadCredentials()
            }
            .onChange(of: kind) { previous, current in
                adjustPort(from: previous, to: current)
                dropIncompatibleCredential()
            }
        }
    }

    // MARK: - Sections

    private var machineSection: some View {
        Section {
            TextField("Nom", text: $name)
                .textInputAutocapitalization(.words)
            if kinds.count > 1 {
                Picker("Type", selection: $kind) {
                    ForEach(kinds, id: \.self) { candidate in
                        Label(candidate.label, systemImage: candidate.symbol).tag(candidate)
                    }
                }
            } else if let only = kinds.first {
                LabeledContent("Type") {
                    Label(only.label, systemImage: only.symbol)
                }
            }
            TextField("Adresse", text: $address)
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()
                .keyboardType(.URL)
            TextField("Port", text: $port)
                .keyboardType(.numberPad)
        } header: {
            Text("Machine")
        } footer: {
            if let hint = kind.credentialHint {
                Text("Identifiant attendu pour ce type : \(hint.lowercased())")
            } else {
                Text("Le port par défaut de « \(kind.label) » est \(kind.defaultPort). Laisse-le vide pour l'utiliser.")
            }
        }
    }

    private var credentialSection: some View {
        Section {
            Picker("Identifiant", selection: $credentialSelection) {
                Text("Aucun").tag(0)
                ForEach(pickerCredentials) { credential in
                    Text(credential.name).tag(credential.id)
                }
            }
            if credentials.isLoading && credentials.value == nil {
                HStack(spacing: 8) {
                    ProgressView().controlSize(.small)
                    Text("Chargement du coffre…")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            } else if let error = credentials.error, credentials.value == nil {
                InlineErrorBanner(error: error) { Task { await loadCredentials() } }
            } else if pickerCredentials.isEmpty {
                Text("Aucun identifiant enregistré pour ce type de machine. Ajoute-le depuis Réglages › Identifiants.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        } header: {
            Text("Identifiant")
        } footer: {
            Text("La liste est filtrée sur les types que « \(kind.label) » sait utiliser. Le secret reste sur le serveur : l'app ne le relit jamais.")
        }
    }

    private var tagSection: some View {
        Section {
            ForEach(tags, id: \.self) { tag in
                HStack {
                    Label(tag, systemImage: "tag")
                    Spacer()
                    Button {
                        tags.removeAll { $0 == tag }
                    } label: {
                        Image(systemName: "minus.circle.fill")
                            .foregroundStyle(Palette.danger)
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("Retirer l'étiquette \(tag)")
                }
            }
            HStack {
                TextField("Nouvelle étiquette", text: $newTag)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                    .onSubmit(addTag)
                Button("Ajouter", action: addTag)
                    .disabled(cleanedTag.isEmpty)
            }
        } header: {
            Text("Étiquettes")
        } footer: {
            Text("Les étiquettes servent de cible aux planifications et aux lots de mise à jour.")
        }
    }

    private var classificationSection: some View {
        Section {
            TextField("Catégorie", text: $category)
            TextField("Emplacement", text: $location)
            Toggle("Machine supervisée", isOn: $enabled)
        } header: {
            Text("Classement")
        } footer: {
            Text("Désactivée, la machine reste dans l'inventaire mais n'est plus collectée ni alertée.")
        }
    }

    private var notesSection: some View {
        Section("Notes") {
            TextField("Notes", text: $notes, axis: .vertical)
                .lineLimit(3...8)
        }
    }

    // MARK: - Logique

    private var cleanedTag: String {
        newTag.trimmingCharacters(in: .whitespaces).lowercased()
    }

    private var trimmedName: String { name.trimmingCharacters(in: .whitespacesAndNewlines) }
    private var trimmedAddress: String { address.trimmingCharacters(in: .whitespacesAndNewlines) }

    private var isValid: Bool {
        !trimmedName.isEmpty && !trimmedAddress.isEmpty
    }

    private func addTag() {
        let tag = cleanedTag
        guard !tag.isEmpty, !tags.contains(tag) else { return }
        tags.append(tag)
        newTag = ""
    }

    /// Les identifiants que ce type de machine sait utiliser. Un type sans
    /// attendu explicite (générique, onduleur) laisse tout le coffre ouvert.
    private var compatibleCredentials: [Credential] {
        let all = credentials.value ?? []
        let accepted = kind.acceptedCredentialKinds
        guard !accepted.isEmpty else { return all }
        return all.filter { accepted.contains($0.kind) }
    }

    /// La sélection courante reste visible même si le type vient de changer :
    /// sinon le `Picker` afficherait un identifiant qui n'existe plus dans sa liste.
    private var pickerCredentials: [Credential] {
        let list = compatibleCredentials
        guard credentialSelection != 0,
              !list.contains(where: { $0.id == credentialSelection }),
              let current = (credentials.value ?? []).first(where: { $0.id == credentialSelection })
        else { return list }
        return list + [current]
    }

    private func prepareIfNeeded() {
        guard !didPrepare else { return }
        didPrepare = true
        guard let subject else {
            kind = allowedKinds.map { $0.contains(initialKind) ? initialKind : ($0.first ?? initialKind) }
                ?? initialKind
            if port.isEmpty { port = String(kind.defaultPort) }
            return
        }
        name = subject.name
        kind = subject.kind
        address = subject.address
        port = subject.port.map(String.init) ?? ""
        credentialSelection = subject.credentialID ?? 0
        tags = subject.tags
        enabled = subject.enabled
        category = subject.category ?? ""
        location = subject.location ?? ""
        notes = subject.notes ?? ""
    }

    private func adjustPort(from previous: HostKind, to current: HostKind) {
        let trimmed = port.trimmingCharacters(in: .whitespaces)
        if trimmed.isEmpty || trimmed == String(previous.defaultPort) {
            port = String(current.defaultPort)
        }
    }

    private func dropIncompatibleCredential() {
        guard credentialSelection != 0 else { return }
        let accepted = kind.acceptedCredentialKinds
        let loaded = credentials.value
        guard let loaded else { return }
        guard !accepted.isEmpty,
              let credential = loaded.first(where: { $0.id == credentialSelection })
        else { return }
        if !accepted.contains(credential.kind) { credentialSelection = 0 }
    }

    private func loadCredentials() async {
        guard let client = session.client else { return }
        credentials.begin()
        do {
            credentials = .loaded(try await client.get("/credentials"))
        } catch let error as APIError {
            if error.kind == .unauthorized { session.handleUnauthorized() }
            if !error.isCancellation { credentials = .failed(error) }
        } catch {
            credentials = .failed(APIError.transport(error))
        }
    }

    private func save() async {
        guard let client = session.client else { return }
        isSaving = true
        error = nil
        defer { isSaving = false }

        let portValue = Int(port.trimmingCharacters(in: .whitespaces))
        let credentialID: Int? = credentialSelection == 0 ? nil : credentialSelection
        let trimmedCategory = category.trimmingCharacters(in: .whitespacesAndNewlines)

        do {
            if let subject {
                // Le type d'une machine ne passe pas par l'inventaire : on ne
                // l'envoie que s'il a changé, pour ne pas réécrire l'hôte pour rien.
                if kind != subject.kind {
                    let _: JSONValue = try await client.patch("/hosts/\(subject.id)",
                                                              body: HostPatchBody(kind: kind))
                }
                // Un identifiant détaché part en `null` explicite : une clé
                // absente aurait laissé l'ancien en place.
                let body = InventoryEditBody(
                    name: trimmedName,
                    address: trimmedAddress,
                    port: port,
                    credentialID: credentialID,
                    category: trimmedCategory,
                    location: location,
                    notes: notes,
                    tags: tags,
                    enabled: enabled)
                let _: JSONValue = try await client.patch("/inventory/\(subject.id)",
                                                          body: body.payload)
                await onSaved(subject.id)
            } else {
                let created: Host = try await client.post(
                    "/hosts",
                    body: HostCreateBody(name: trimmedName, kind: kind, address: trimmedAddress,
                                         port: portValue, credentialID: credentialID,
                                         tags: tags, enabled: enabled))
                // La catégorie n'existe pas sur `POST /hosts` : elle s'applique
                // par le lot d'inventaire, comme un classement en masse.
                if !trimmedCategory.isEmpty {
                    let patch = InventoryBulkPatch(hostIDs: [created.id], category: trimmedCategory)
                    let _: JSONValue = try await client.post("/inventory/bulk", body: patch)
                }
                await onSaved(created.id)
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
