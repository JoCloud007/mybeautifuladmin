import SwiftUI

/// Correction manuelle de la fiche technique d'une machine.
///
/// Les vingt champs sont ceux de `EDITABLE` côté serveur. Un champ vidé part à
/// `null` : la correction est supprimée et le relevé automatique reprend la main
/// au cycle suivant. C'est pour cela que le corps est un `[String: JSONValue]`
/// assemblé à la main — un `Encodable` dont les `nil` disparaissent enverrait
/// « ne touche pas » là où l'on veut dire « efface ».
struct IdentityEditorView: View {
    let item: InventoryItem
    /// Appelé après l'enregistrement : la fiche affichée doit être relue.
    var onSaved: () async -> Void = {}

    @Environment(SessionStore.self) private var session
    @Environment(\.dismiss) private var dismiss

    @State private var values: [IdentityField: String] = [:]
    @State private var didPrepare = false
    @State private var isSaving = false
    @State private var error: APIError?

    init(item: InventoryItem, onSaved: @escaping () async -> Void = {}) {
        self.item = item
        self.onSaved = onSaved
    }

    private var groups: [String] {
        var seen: [String] = []
        for field in IdentityField.allCases where !seen.contains(field.group) {
            seen.append(field.group)
        }
        return seen
    }

    var body: some View {
        NavigationStack {
            Form {
                ForEach(groups, id: \.self) { group in
                    Section {
                        ForEach(IdentityField.allCases.filter { $0.group == group }) { field in
                            row(field)
                        }
                    } header: {
                        Text(group)
                    } footer: {
                        if group == groups.last {
                            Text("Un champ vidé revient au relevé automatique. Les valeurs corrigées à la main portent une coche.")
                        }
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
            .navigationTitle("Fiche technique")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Annuler") { dismiss() }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Enregistrer") { Task { await save() } }
                        .disabled(isSaving)
                }
            }
            .task { prepareIfNeeded() }
        }
    }

    // MARK: - Ligne

    @ViewBuilder
    private func row(_ field: IdentityField) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            keyboarded(
                TextField(field.label, text: binding(for: field)),
                kind: field.keyboard
            )
            .font(.callout)

            if item.identity.isOverridden(field.rawValue) {
                Text(detectedLine(field, prefix: "Corrigé à la main"))
                    .font(.caption2)
                    .foregroundStyle(.tertiary)
            } else if let detected = item.identity.detectedText(for: field) {
                Text("Détecté : \(detected)")
                    .font(.caption2)
                    .foregroundStyle(.tertiary)
            } else if (values[field] ?? "").isEmpty, !field.placeholder.isEmpty {
                Text(field.placeholder)
                    .font(.caption2)
                    .foregroundStyle(.tertiary)
            }
        }
    }

    private func detectedLine(_ field: IdentityField, prefix: String) -> String {
        guard let detected = item.identity.detectedText(for: field) else { return prefix }
        return "\(prefix) · détecté : \(detected)"
    }

    private func binding(for field: IdentityField) -> Binding<String> {
        Binding(get: { values[field] ?? "" }, set: { values[field] = $0 })
    }

    /// Le type de clavier est déduit du champ, sans nommer `UIKeyboardType` :
    /// le modificateur évite d'importer UIKit dans un écran de formulaire.
    @ViewBuilder
    private func keyboarded<Content: View>(_ content: Content, kind: UIKeyboardKind) -> some View {
        switch kind {
        case .text: content
        case .number: content.keyboardType(.numberPad)
        case .decimal: content.keyboardType(.decimalPad)
        case .url: content.keyboardType(.URL).textInputAutocapitalization(.never)
        }
    }

    // MARK: - Enregistrement

    private func prepareIfNeeded() {
        guard !didPrepare else { return }
        didPrepare = true
        var loaded: [IdentityField: String] = [:]
        for field in IdentityField.allCases {
            loaded[field] = item.identity.text(for: field)
        }
        values = loaded
    }

    private func save() async {
        guard let client = session.client else { return }
        isSaving = true
        error = nil
        defer { isSaving = false }

        var payload: [String: JSONValue] = [:]
        for field in IdentityField.allCases {
            payload[field.rawValue] = field.json(values[field] ?? "")
        }

        do {
            let _: JSONValue = try await client.patch("/inventory/\(item.id)/identity",
                                                      body: payload)
            await onSaved()
            dismiss()
        } catch let apiError as APIError {
            if apiError.kind == .unauthorized { session.handleUnauthorized() }
            error = apiError
        } catch {
            self.error = APIError.transport(error)
        }
    }
}
