import SwiftUI

/// Création de la clé d'API UniFi, avec découverte du contrôleur.
///
/// La clé suffit à tout : le serveur tente une découverte immédiate sur le
/// réseau local, puis adopte le contrôleur trouvé comme machine du parc. Une
/// adresse locale peut être précisée quand la découverte automatique tombe à
/// côté (VLAN séparé, mDNS muet, plusieurs contrôleurs).
struct UnifiKeyView: View {
    let onCreated: () async -> Void

    @Environment(SessionStore.self) private var session
    @Environment(\.dismiss) private var dismiss

    @State private var name = "Contrôleur UniFi"
    @State private var secret = ""
    @State private var address = ""
    @State private var isSaving = false
    @State private var saveError: APIError?
    @State private var report: UnifiDiscovery?

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    TextField("Nom", text: $name)
                    SecureField("Clé d'API UniFi", text: $secret)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                    TextField("IP locale du contrôleur (facultatif)", text: $address)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                        .keyboardType(.URL)
                        .font(.callout.monospaced())
                } header: {
                    Text("Clé d'API")
                } footer: {
                    Text("La clé se lit dans les réglages de ton contrôleur UniFi (Cloud Gateway, Dream Machine, console auto-hébergée). Elle est chiffrée côté serveur et ne sera plus jamais relue.")
                }

                if let report {
                    Section {
                        Label(report.message, systemImage: report.isSuccess
                              ? "checkmark.seal.fill" : "exclamationmark.triangle.fill")
                            .font(.footnote)
                            .foregroundStyle(report.isSuccess ? Palette.ok : Palette.warn)
                            .fixedSize(horizontal: false, vertical: true)
                    } header: {
                        Text("Découverte")
                    } footer: {
                        Text("Sans contrôleur trouvé, la machine reste à ajouter à la main dans « Machines » avec cette clé pour identifiant.")
                    }
                }

                if let saveError {
                    Section {
                        VStack(alignment: .leading, spacing: 4) {
                            Text(saveError.message)
                                .font(.footnote)
                                .foregroundStyle(Palette.danger)
                                .fixedSize(horizontal: false, vertical: true)
                            if let hint = saveError.hint {
                                Text(hint)
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                                    .fixedSize(horizontal: false, vertical: true)
                            }
                        }
                    }
                }
            }
            .navigationTitle("Clé UniFi")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Fermer") { dismiss() }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button(report == nil ? "Enregistrer" : "Terminer") {
                        if report == nil {
                            Task { await save() }
                        } else {
                            dismiss()
                        }
                    }
                    .disabled(!isValid || isSaving)
                }
            }
        }
    }

    private var isValid: Bool {
        !name.trimmingCharacters(in: .whitespaces).isEmpty
            && !secret.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    private func save() async {
        isSaving = true
        defer { isSaving = false }
        guard let client = session.client else { return }
        let trimmedAddress = address.trimmingCharacters(in: .whitespaces)
        do {
            let result: CredentialReport = try await client.post(
                "/credentials",
                body: CredentialCreate(
                    name: name.trimmingCharacters(in: .whitespaces),
                    kind: .unifi,
                    secret: secret.trimmingCharacters(in: .whitespacesAndNewlines),
                    address: trimmedAddress.isEmpty ? nil : trimmedAddress))
            if let discovery = result.discovered {
                // Le rapport de découverte est la réponse attendue : on le
                // laisse à l'écran, puis on rafraîchit la liste derrière.
                report = discovery
                // Le secret est effacé du champ : on ne le garde pas à l'écran
                // une fois qu'il est au coffre.
                secret = ""
                await onCreated()
            } else {
                await onCreated()
                dismiss()
            }
        } catch let error as APIError {
            if error.kind == .unauthorized { session.handleUnauthorized() }
            saveError = error
        } catch {
            saveError = APIError.transport(error)
        }
    }
}
