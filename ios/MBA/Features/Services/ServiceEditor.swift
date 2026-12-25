import SwiftUI

/// Création et édition d'une sonde HTTP.
///
/// L'écran suit la sonde : ce qu'elle interroge (nom, URL, machine), ce qu'elle
/// attend (méthode, code, contenu) et à quel rythme. L'enregistrement remonte
/// au parent — `POST /services` à la création, `PATCH /services/{id}` à
/// l'édition — pour que la liste se rafraîchisse sans que l'éditeur ait à
/// connaître l'API.
struct ServiceEditor: View {
    let service: WebService?
    let hosts: [Host]
    let onSave: (ServiceDraft) async throws -> Void

    @Environment(\.dismiss) private var dismiss

    @State private var draft: ServiceDraft
    @State private var isSaving = false
    @State private var saveError: APIError?

    init(service: WebService? = nil, hosts: [Host],
         onSave: @escaping (ServiceDraft) async throws -> Void) {
        self.service = service
        self.hosts = hosts
        self.onSave = onSave
        _draft = State(initialValue: service.map { ServiceDraft($0) } ?? ServiceDraft())
    }

    var body: some View {
        NavigationStack {
            Form {
                targetSection
                expectationSection
                scheduleSection

                if let saveError {
                    Section {
                        VStack(alignment: .leading, spacing: 4) {
                            Text(saveError.message)
                                .font(.footnote)
                                .foregroundStyle(Palette.danger)
                            if let hint = saveError.hint {
                                Text(hint)
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                            }
                        }
                    }
                }
            }
            .navigationTitle(service == nil ? "Nouvelle sonde" : "Modifier la sonde")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Annuler") { dismiss() }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button(service == nil ? "Créer" : "Enregistrer") {
                        Task { await save() }
                    }
                    .disabled(!draft.isValid || isSaving)
                }
            }
        }
    }

    // MARK: - Sections

    private var targetSection: some View {
        Section {
            TextField("Nom (Plex, Portainer…)", text: $draft.name)
            TextField("URL (https://exemple.fr)", text: $draft.url)
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()
                .keyboardType(.URL)
                .font(.callout.monospaced())
            TextField("Groupe (Maison, Pro…)", text: $draft.groupName)
        } header: {
            Text("Cible")
        } footer: {
            if !draft.trimmedURL.isEmpty, !draft.urlIsValid {
                Text("L'URL doit commencer par http:// ou https://.")
                    .foregroundStyle(Palette.danger)
            } else {
                Text("Le groupe range la sonde dans la liste ; laissé vide, elle tombe dans « Sans groupe ».")
            }
        }
    }

    private var expectationSection: some View {
        Section {
            Picker("Méthode", selection: $draft.method) {
                ForEach(ServiceDraft.methods, id: \.self) { Text($0).tag($0) }
            }
            Stepper(value: $draft.expectStatus, in: 100...599, step: 1) {
                LabeledContent("Code attendu", value: String(draft.expectStatus))
            }
            TextField("Contenu attendu (optionnel)", text: $draft.expectBody)
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()
                .font(.callout.monospaced())
        } header: {
            Text("Ce qu'elle attend")
        } footer: {
            Text("Tout code différent, ou un corps qui ne contient pas le texte attendu, met la sonde en panne.")
        }
    }

    private var scheduleSection: some View {
        Section {
            Stepper("Toutes les \(Format.duration(Double(draft.intervalSeconds)))",
                    value: $draft.intervalSeconds, in: 5...3600, step: 5)
            Picker("Machine", selection: $draft.hostID) {
                Text("Aucune").tag(Int?.none)
                ForEach(hosts) { host in
                    Text(host.name).tag(Int?.some(host.id))
                }
            }
            Toggle("Sonde active", isOn: $draft.enabled)
        } header: {
            Text("Rythme")
        } footer: {
            Text("La machine rattachée sert au diagnostic : c'est elle qu'on ouvre quand la sonde tombe. Le contrôle se fait depuis le serveur MBA.")
        }
    }

    // MARK: - Enregistrement

    private func save() async {
        isSaving = true
        saveError = nil
        defer { isSaving = false }
        do {
            try await onSave(draft)
            dismiss()
        } catch let error as APIError {
            saveError = error
        } catch {
            saveError = APIError.transport(error)
        }
    }
}
