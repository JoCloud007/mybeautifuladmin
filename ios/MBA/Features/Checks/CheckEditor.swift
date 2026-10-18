import Foundation
import SwiftUI

/// Création et édition d'un check personnalisé.
///
/// Le formulaire suit la logique du check : ce qu'il exécute (nom et commande),
/// quand (intervalle, timeout), ce qu'il détecte (regex de seuil) et sur quoi
/// (cibles). Le bouton « Tester » exécute la commande sur un hôte sans rien
/// enregistrer — `POST /checks/preview` — puis l'enregistrement passe par le
/// `onSave` de l'écran parent : `POST /checks` à la création, `PATCH` à l'édition.
struct CheckEditor: View {
    let check: Check?
    let hosts: [Host]
    let onSave: (CheckDraft) async throws -> Void

    @Environment(\.dismiss) private var dismiss
    @Environment(SessionStore.self) private var session

    @State private var name: String
    @State private var command: String
    @State private var hostMode: String
    @State private var hostIDs: Set<Int>
    @State private var intervalS: Int
    @State private var timeoutS: Int
    @State private var warnPattern: String
    @State private var critPattern: String
    @State private var notify: Bool
    @State private var enabled: Bool

    @State private var preview: CheckPreviewResult?
    @State private var previewError: APIError?
    @State private var isPreviewing = false
    @State private var isSaving = false
    @State private var saveError: APIError?

    init(check: Check? = nil, hosts: [Host],
         onSave: @escaping (CheckDraft) async throws -> Void) {
        self.check = check
        self.hosts = hosts
        self.onSave = onSave
        _name = State(initialValue: check?.name ?? "")
        _command = State(initialValue: check?.command ?? "")
        _hostMode = State(initialValue: check?.hostMode ?? "all")
        _hostIDs = State(initialValue: Set(check?.hostIDs ?? []))
        _intervalS = State(initialValue: check?.intervalS ?? 60)
        _timeoutS = State(initialValue: check?.timeoutS ?? 10)
        _warnPattern = State(initialValue: check?.warnPattern ?? "")
        _critPattern = State(initialValue: check?.critPattern ?? "")
        _notify = State(initialValue: check?.notify ?? true)
        _enabled = State(initialValue: check?.enabled ?? true)
    }

    var body: some View {
        NavigationStack {
            Form {
                identitySection
                triggerSection
                detectionSection
                targetsSection
                previewSection

                if let saveError {
                    Section {
                        Text(saveError.message)
                            .font(.footnote)
                            .foregroundStyle(Palette.danger)
                    }
                }
            }
            .navigationTitle(check == nil ? "Nouveau check" : "Modifier le check")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Annuler") { dismiss() }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button(check == nil ? "Créer" : "Enregistrer") {
                        Task { await save() }
                    }
                    .disabled(!isValid || isSaving)
                }
            }
        }
    }

    // MARK: - Sections

    private var identitySection: some View {
        Section {
            TextField("Nom", text: $name)

            // Champ monoligne : la validation refuse un saut de ligne, la
            // commande reste lisible et éditable comme une ligne de shell.
            TextField("Commande SSH (une seule ligne)", text: $command)
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()
                .font(.callout.monospaced())
        } header: {
            Text("Check")
        } footer: {
            if let commandError {
                Text(commandError)
                    .foregroundStyle(Palette.danger)
            } else {
                Text("Une seule ligne. Code de sortie : 0 = OK · 1 = avertissement · 2 = critique.")
            }
        }
    }

    private var triggerSection: some View {
        Section {
            Stepper("Toutes les \(Format.duration(Double(intervalS)))",
                    value: $intervalS, in: 10...3600, step: 10)
            Stepper("Timeout \(Format.integer(timeoutS)) s",
                    value: $timeoutS, in: 1...60)
            Toggle("Notifications sur transition d'état", isOn: $notify)
            Toggle("Check actif", isOn: $enabled)
        } header: {
            Text("Déclenchement")
        } footer: {
            Text("L'intervalle borne la fréquence d'exécution sur chaque cible (10 s à 1 h). Le timeout coupe l'exécution SSH au-delà.")
        }
    }

    private var detectionSection: some View {
        Section {
            TextField("Regex → avertissement (optionnel)", text: $warnPattern)
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()
                .font(.callout.monospaced())
            TextField("Regex → critique (optionnel)", text: $critPattern)
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()
                .font(.callout.monospaced())
        } header: {
            Text("Détection")
        } footer: {
            if let warnError = patternError(warnPattern, label: "avertissement") {
                Text(warnError).foregroundStyle(Palette.danger)
            } else if let critError = patternError(critPattern, label: "critique") {
                Text(critError).foregroundStyle(Palette.danger)
            } else {
                Text("Si la sortie contient la regex, elle force l'état correspondant. Laisse vide pour ne retenir que le code de sortie. Ex. « stale|timeout ».")
            }
        }
    }

    private var targetsSection: some View {
        Section {
            Picker("Cibles", selection: $hostMode) {
                Text("Tout le parc").tag("all")
                Text("Sélection").tag("hosts")
            }
            .pickerStyle(.segmented)

            if hostMode == "hosts" {
                if hosts.isEmpty {
                    Text("Aucun hôte enregistré pour l'instant.")
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                }
                ForEach(hosts) { host in
                    Button {
                        if hostIDs.contains(host.id) {
                            hostIDs.remove(host.id)
                        } else {
                            hostIDs.insert(host.id)
                        }
                    } label: {
                        HStack {
                            Text(host.name)
                                .foregroundStyle(.primary)
                            Spacer(minLength: 8)
                            if hostIDs.contains(host.id) {
                                Image(systemName: "checkmark")
                                    .foregroundStyle(Color.accentColor)
                            }
                        }
                    }
                }
            }
        } header: {
            Text("Cibles")
        } footer: {
            if hostMode == "hosts" && hostIDs.isEmpty {
                Text("Sélectionne au moins un hôte.")
                    .foregroundStyle(Palette.danger)
            } else {
                Text("En sélection, le check ne tourne que sur les hôtes cochés.")
            }
        }
    }

    @ViewBuilder
    private var previewSection: some View {
        Section {
            HStack {
                Text("Exécution test, sans enregistrer le check.")
                    .font(.footnote)
                    .foregroundStyle(.secondary)
                Spacer(minLength: 8)
                Button {
                    Task { await runPreview() }
                } label: {
                    if isPreviewing {
                        ProgressView().controlSize(.small)
                    } else {
                        Label("Tester", systemImage: "play.fill")
                    }
                }
                .buttonStyle(.borderedProminent)
                .controlSize(.small)
                .disabled(!canPreview || isPreviewing)
            }

            if let previewError {
                Label(previewError.message, systemImage: "exclamationmark.triangle.fill")
                    .font(.footnote)
                    .foregroundStyle(Palette.warn)
            } else if let preview {
                HStack(spacing: 6) {
                    StatusBadge(text: preview.state.shortLabel, color: preview.state.color)
                    LabeledValue(label: "Exit", value: "\(preview.exitCode)")
                }
                Text(previewOutput)
                    .font(.caption.monospaced())
                    .foregroundStyle(.secondary)
                    .textSelection(.enabled)
                    .fixedSize(horizontal: false, vertical: true)
                if preview.output.count > 2000 {
                    Text("Sortie tronquée à 2 000 caractères.")
                        .font(.caption2)
                        .foregroundStyle(.tertiary)
                }
            }
        } header: {
            Text("Aperçu")
        } footer: {
            Text("La commande est exécutée sur une machine du parc, puis classée avec tes regex — exactement comme le fera le check.")
        }
    }

    // MARK: - Validation

    private var trimmedCommand: String {
        command.trimmingCharacters(in: .whitespaces)
    }

    private var commandError: String? {
        if trimmedCommand.isEmpty { return "Commande requise." }
        if command.contains("\n") || trimmedCommand.contains("\n") {
            return "Une seule ligne est autorisée."
        }
        return nil
    }

    private func patternError(_ pattern: String, label: String) -> String? {
        let trimmed = pattern.trimmingCharacters(in: .whitespaces)
        guard !trimmed.isEmpty else { return nil }
        guard (try? NSRegularExpression(pattern: trimmed)) != nil else {
            return "Regex « \(label) » invalide : « \(trimmed) » ne compile pas."
        }
        return nil
    }

    private var isValid: Bool {
        guard commandError == nil,
              !name.trimmingCharacters(in: .whitespaces).isEmpty else { return false }
        guard patternError(warnPattern, label: "avertissement") == nil,
              patternError(critPattern, label: "critique") == nil else { return false }
        if hostMode == "hosts" && hostIDs.isEmpty { return false }
        return true
    }

    private var canPreview: Bool {
        commandError == nil
            && patternError(warnPattern, label: "avertissement") == nil
            && patternError(critPattern, label: "critique") == nil
    }

    /// Sortie bornée à 2 000 caractères, comme le fait déjà l'API.
    private var previewOutput: String {
        guard let preview else { return "" }
        if preview.output.isEmpty { return "(sortie vide)" }
        return String(preview.output.prefix(2000))
    }

    private var draft: CheckDraft {
        CheckDraft(
            name: name.trimmingCharacters(in: .whitespaces),
            command: trimmedCommand,
            hostMode: hostMode,
            hostIDs: hostIDs.sorted(),
            intervalS: intervalS,
            timeoutS: timeoutS,
            warnPattern: warnPattern.trimmingCharacters(in: .whitespaces).isEmpty
                ? nil : warnPattern.trimmingCharacters(in: .whitespaces),
            critPattern: critPattern.trimmingCharacters(in: .whitespaces).isEmpty
                ? nil : critPattern.trimmingCharacters(in: .whitespaces),
            notify: notify,
            enabled: enabled)
    }

    // MARK: - Actions

    private func runPreview() async {
        guard canPreview, let client = session.client else { return }
        isPreviewing = true
        defer { isPreviewing = false }
        let payload = CheckPreviewPayload(
            command: trimmedCommand,
            timeoutS: timeoutS,
            warnPattern: warnPattern.trimmingCharacters(in: .whitespaces).isEmpty
                ? nil : warnPattern.trimmingCharacters(in: .whitespaces),
            critPattern: critPattern.trimmingCharacters(in: .whitespaces).isEmpty
                ? nil : critPattern.trimmingCharacters(in: .whitespaces),
            hostID: hostIDs.sorted().first ?? hosts.first?.id)
        do {
            preview = try await client.post("/checks/preview", body: payload)
            previewError = nil
        } catch let error as APIError {
            guard !error.isCancellation else { return }
            preview = nil
            previewError = error
        } catch {
            preview = nil
            previewError = APIError.transport(error)
        }
    }

    private func save() async {
        isSaving = true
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

/// Corps de `POST /checks/preview` : la commande à tester, ses seuils et
/// l'hôte d'essai (`host_id` absent → le premier hôte actif côté API).
private struct CheckPreviewPayload: Encodable, Sendable {
    var command: String
    var timeoutS: Int
    var warnPattern: String?
    var critPattern: String?
    var hostID: Int?

    enum CodingKeys: String, CodingKey {
        case command
        case timeoutS = "timeout_s"
        case warnPattern = "warn_pattern"
        case critPattern = "crit_pattern"
        case hostID = "host_id"
    }
}
