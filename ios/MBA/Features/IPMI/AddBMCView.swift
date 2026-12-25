import SwiftUI

/// Ajout d'un contrôleur hors-bande, avec diagnostic pas à pas.
///
/// Un BMC muet dans la liste n'aide personne : le serveur refuse d'enregistrer
/// un contrôleur dont la chaîne de connexion casse, et renvoie l'étape fautive.
/// Le formulaire rejoue donc le même diagnostic avant l'envoi, et n'autorise
/// l'enregistrement forcé qu'en connaissance de cause.
struct AddBMCView: View {
    let onCreated: () async -> Void

    @Environment(SessionStore.self) private var session
    @Environment(\.dismiss) private var dismiss

    @State private var name = ""
    @State private var address = ""
    @State private var portText = "443"
    @State private var mode: BMCMode = .redfish
    @State private var credentialID: Int?
    @State private var secure = true
    @State private var proxyHostID: Int?
    @State private var serverHostID: Int?
    @State private var force = false

    @State private var credentials: Loadable<[Credential]> = .idle
    @State private var hosts: [Host] = []
    @State private var diagnose: Loadable<BMCDiagnoseResult> = .idle
    @State private var isSaving = false
    @State private var saveError: APIError?

    var body: some View {
        NavigationStack {
            Form {
                identitySection
                transportSection
                supervisionSection
                diagnoseSection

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
            .navigationTitle("Contrôleur BMC")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Annuler") { dismiss() }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Ajouter") { Task { await save() } }
                        .disabled(!isValid || isSaving)
                }
            }
            .task {
                await loadCredentials()
                await loadHosts()
            }
            .onChange(of: mode) { _, newMode in
                // Changer de transport invalide le diagnostic précédent : il a
                // été fait sur une autre chaîne.
                diagnose = .idle
                if newMode == .ipmitool { secure = false }
            }
        }
    }

    // MARK: - Identité

    private var identitySection: some View {
        Section {
            TextField("Nom", text: $name)
            TextField("Adresse (iDRAC, iLO, ASMB…)", text: $address)
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()
                .keyboardType(.URL)
            TextField("Port", text: $portText)
                .keyboardType(.numberPad)
        } header: {
            Text("Contrôleur")
        } footer: {
            Text("L'adresse du BMC est celle du contrôleur, pas celle du système : elles diffèrent presque toujours.")
        }
    }

    // MARK: - Transport

    private var transportSection: some View {
        Section {
            Picker("Transport", selection: $mode) {
                ForEach(BMCMode.allCases) { Text($0.label).tag($0) }
            }
            .pickerStyle(.segmented)

            Toggle("TLS vérifié", isOn: $secure)

            Picker("Identifiant", selection: $credentialID) {
                Text("Choisir…").tag(Int?.none)
                ForEach(credentials.value ?? []) { credential in
                    Text("\(credential.name) — \(credential.kind.label)")
                        .tag(Int?.some(credential.id))
                }
            }

            if mode == .ipmitool {
                Picker("Machine relais", selection: $proxyHostID) {
                    Text("Choisir…").tag(Int?.none)
                    ForEach(hosts) { host in
                        Text("\(host.name) (\(host.kind.label))").tag(Int?.some(host.id))
                    }
                }
            }
        } header: {
            Text("Connexion")
        } footer: {
            Text(mode.hint + " Un BMC presque toujours servi par un certificat auto-signé : décoche TLS vérifié seulement si le contrôleur en a un.")
        }
    }

    // MARK: - Supervision

    private var supervisionSection: some View {
        Section {
            Picker("Système supervisé", selection: $serverHostID) {
                Text("Aucun").tag(Int?.none)
                ForEach(hosts.filter { $0.kind != .ipmi }) { host in
                    Text("\(host.name) (\(host.kind.label))").tag(Int?.some(host.id))
                }
            }
        } header: {
            Text("Lien avec le parc")
        } footer: {
            Text("Relier le contrôleur à la machine qu'il gère permet d'ouvrir la fiche de l'un depuis l'autre. Un BMC et son OS sont deux hôtes distincts — on peut aussi le faire plus tard.")
        }
    }

    // MARK: - Diagnostic

    @ViewBuilder
    private var diagnoseSection: some View {
        Section {
            if mode == .ipmitool {
                Text("Le diagnostic automatique ne s'applique qu'à Redfish. En ipmitool, le test se fait après l'enregistrement, depuis la fiche du contrôleur.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            } else {
                Button {
                    Task { await runDiagnose() }
                } label: {
                    HStack {
                        Label("Diagnostiquer la connexion", systemImage: "stethoscope")
                        Spacer()
                        if diagnose.isLoading {
                            ProgressView().controlSize(.small)
                        }
                    }
                }
                .disabled(!canDiagnose)

                switch diagnose {
                case .idle, .loading:
                    EmptyView()
                case .failed(let error):
                    Label(error.message, systemImage: "exclamationmark.triangle.fill")
                        .font(.footnote)
                        .foregroundStyle(Palette.warn)
                case .loaded(let result):
                    ForEach(result.steps) { step in
                        DiagnosticStepRow(step: step)
                    }
                    if let failed = result.failedStep {
                        Toggle("Enregistrer quand même", isOn: $force)
                            .font(.footnote)
                        Text(failed.hint ?? "Le contrôleur ne répond pas à cette étape : l'enregistrer ne le rendra pas joignable.")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                }
            }
        } header: {
            Text("Diagnostic")
        } footer: {
            if mode == .redfish && diagnose.value == nil {
                Text("DNS, port, TLS, authentification, service Redfish : chaque étape dit où la chaîne casse, ce qui évite de chercher à l'aveugle après l'enregistrement.")
            }
        }
    }

    // MARK: - État

    /// Le port saisi, ramené dans les bornes utiles : un BMC écoute rarement
    /// ailleurs qu'en 443 ou 8443, mais rien n'interdit un autre port.
    private var port: Int {
        let value = Int(portText.trimmingCharacters(in: .whitespaces)) ?? 443
        return (1...65535).contains(value) ? value : 443
    }

    private var canDiagnose: Bool {
        credentialID != nil
            && !address.trimmingCharacters(in: .whitespaces).isEmpty
    }

    private var isValid: Bool {
        guard !name.trimmingCharacters(in: .whitespaces).isEmpty, canDiagnose else { return false }
        if mode == .ipmitool && proxyHostID == nil { return false }
        return true
    }

    private var body_: BMCCreateBody {
        BMCCreateBody(
            name: name.trimmingCharacters(in: .whitespaces),
            address: address.trimmingCharacters(in: .whitespaces),
            port: port,
            credentialID: credentialID ?? 0,
            mode: mode.rawValue,
            secure: secure,
            proxyHostID: mode == .ipmitool ? proxyHostID : nil,
            serverHostID: serverHostID,
            tags: [],
            force: force)
    }

    // MARK: - Réseau

    private func loadCredentials() async {
        guard let client = session.client else { return }
        credentials.begin()
        do {
            let all: [Credential] = try await client.get("/credentials")
            // Le serveur n'accepte qu'une poignée de types pour un BMC : on
            // n'affiche que ceux-là plutôt que de laisser choisir un compte
            // Linux qu'il refusera.
            let accepted = HostKind.ipmi.acceptedCredentialKinds
            credentials = .loaded(accepted.isEmpty
                ? all
                : all.filter { accepted.contains($0.kind) })
        } catch let error as APIError {
            if !error.isCancellation { credentials = .failed(error) }
        } catch {
            credentials = .failed(APIError.transport(error))
        }
    }

    private func loadHosts() async {
        guard let client = session.client else { return }
        hosts = (try? await client.get("/hosts")) ?? []
    }

    private func runDiagnose() async {
        guard let client = session.client, canDiagnose, let credentialID else { return }
        diagnose.begin()
        do {
            let result: BMCDiagnoseResult = try await client.post(
                "/ipmi/diagnose",
                body: BMCDiagnoseBody(address: address.trimmingCharacters(in: .whitespaces),
                                      port: port, credentialID: credentialID, secure: secure))
            diagnose = .loaded(result)
            if result.ok { force = false }
        } catch let error as APIError {
            if !error.isCancellation { diagnose = .failed(error) }
        } catch {
            diagnose = .failed(APIError.transport(error))
        }
    }

    private func save() async {
        isSaving = true
        defer { isSaving = false }
        guard let client = session.client else { return }
        do {
            let _: JSONValue = try await client.post("/ipmi", body: body_)
            await onCreated()
            dismiss()
        } catch let error as APIError {
            if error.kind == .unauthorized { session.handleUnauthorized() }
            saveError = error
        } catch {
            saveError = APIError.transport(error)
        }
    }
}

// MARK: - Étape

/// Une étape du diagnostic : ce qui a été testé, ce que le contrôleur a répondu,
/// et quoi corriger quand ça casse.
struct DiagnosticStepRow: View {
    let step: BMCDiagnosticStep

    var body: some View {
        HStack(alignment: .top, spacing: 10) {
            Image(systemName: step.ok ? "checkmark.circle.fill" : "xmark.octagon.fill")
                .foregroundStyle(step.ok ? Palette.ok : Palette.danger)
                .imageScale(.small)
                .padding(.top, 2)

            VStack(alignment: .leading, spacing: 2) {
                Text(step.label)
                    .font(.footnote.weight(.medium))
                if !step.detail.isEmpty {
                    Text(step.detail)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
                if let hint = step.hint, !step.ok {
                    Text(hint)
                        .font(.caption)
                        .foregroundStyle(Palette.warn)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            Spacer(minLength: 0)
        }
        .accessibilityElement(children: .combine)
    }
}
