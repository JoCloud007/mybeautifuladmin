import SwiftUI

/// Découverte réseau : balayer, constater, adopter.
///
/// Deux sources d'inventaire : le balayage réseau en direct (WebSocket, avec
/// progression et arrêt possible) et l'inventaire d'un tailnet. Toutes deux
/// alimentent la même table de résultats, que l'on peut vider d'un geste.
struct DiscoveryView: View {
    @State private var tab: DiscoveryTab = .network

    var body: some View {
        Group {
            switch tab {
            case .network: DiscoveryNetworkTab()
            case .tailscale: DiscoveryTailscaleView()
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(Color(.systemGroupedBackground))
        .safeAreaInset(edge: .top, spacing: 0) {
            Picker("Source", selection: $tab) {
                ForEach(DiscoveryTab.allCases) { Text($0.label).tag($0) }
            }
            .pickerStyle(.segmented)
            .padding(.horizontal)
            .padding(.vertical, 8)
            .background(.bar)
        }
        .navigationTitle("Découverte")
    }
}

enum DiscoveryTab: String, CaseIterable, Identifiable, Sendable {
    case network, tailscale

    var id: String { rawValue }

    var label: String {
        switch self {
        case .network: "Réseau"
        case .tailscale: "Tailscale"
        }
    }
}

// MARK: - Onglet réseau

struct DiscoveryNetworkTab: View {
    @Environment(SessionStore.self) private var session

    @State private var state: Loadable<[DiscoveryResult]> = .idle
    @State private var suggestions: DiscoverySuggestions?
    @State private var scan = DiscoveryScanClient()
    @State private var targets = ""
    @State private var usesAllPorts = false
    @State private var search = ""
    @State private var runner = ActionRunner()
    @State private var adopting: DiscoveryResult?
    @State private var credentials: [Credential] = []

    var body: some View {
        List {
            scanSection

            if let error = state.error, state.value != nil {
                InlineErrorBanner(error: error) { Task { await load() } }
                    .listRowBackground(Color.clear)
            }

            if scan.isScanning { liveSection }

            if let results = state.value {
                summarySection(results)
                resultSections(results)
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
        .searchable(text: $search, prompt: "Adresse, nom, port")
        .refreshable { await load() }
        .task { await load() }
        .task { await loadCredentials() }
        .toolbar {
            ToolbarItem(placement: .topBarTrailing) {
                Menu {
                    Button("Effacer les résultats", systemImage: "trash", role: .destructive) {
                        confirmClear()
                    }
                    .disabled((state.value ?? []).isEmpty)
                } label: {
                    Label("Actions", systemImage: "ellipsis.circle")
                }
            }
        }
        .sheet(item: $adopting) { result in
            AdoptSheet(result: result, credentials: credentials) { payload in
                try await adopt(payload)
            }
        }
        .actionResult(runner)
        .onChange(of: scan.phase) { _, phase in
            if case .finished = phase { Task { await load() } }
        }
    }

    // MARK: - Balayage

    private var scanSection: some View {
        Section {
            TextField("192.168.1.0/24", text: $targets)
                .font(.callout.monospaced())
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()
                .keyboardType(.URL)

            Toggle("Tous les ports connus", isOn: $usesAllPorts)

            if scan.isScanning {
                VStack(alignment: .leading, spacing: 8) {
                    ProgressView(value: Double(scan.done), total: Double(max(scan.total, 1)))
                    Text(scan.total > 0
                         ? "\(scan.done) / \(scan.total) adresses testées"
                         : "Balayage en cours…")
                        .font(.caption.monospacedDigit())
                        .foregroundStyle(.secondary)
                    Button("Arrêter", systemImage: "stop.fill", role: .destructive) {
                        scan.stop()
                    }
                    .buttonStyle(.bordered)
                }
            } else {
                Button("Lancer le balayage", systemImage: "dot.radiowaves.left.and.right") {
                    startScan()
                }
                .disabled(cleanTargets.isEmpty)
            }

            if case .failed(let message) = scan.phase {
                Label(message, systemImage: "exclamationmark.triangle.fill")
                    .font(.footnote)
                    .foregroundStyle(Palette.warn)
            }
        } header: {
            Text("Balayage")
        } footer: {
            Text(usesAllPorts
                 ? "\(suggestions?.ports.count ?? 0) ports testés par adresse : plus complet, plus lent."
                 : "Le serveur choisit sa liste de ports par défaut. Un CIDR, une adresse ou une plage — plusieurs valeurs séparées par des virgules.")
        }
    }

    private var liveSection: some View {
        Section {
            if scan.found.isEmpty {
                HStack(spacing: 8) {
                    ProgressView().controlSize(.small)
                    Text("Aucune adresse pour l'instant…")
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                }
            } else {
                ForEach(scan.found) { candidate in
                    CandidateRow(candidate: candidate)
                }
            }
        } header: {
            Text("Trouvé en direct · \(scan.found.count)")
        }
    }

    private func startScan() {
        guard let profile = session.activeProfile else { return }
        scan.start(profile: profile,
                   targets: cleanTargets,
                   ports: usesAllPorts ? suggestions?.ports : nil)
    }

    // MARK: - Résultats

    private func summarySection(_ results: [DiscoveryResult]) -> some View {
        let newcomers = results.filter { !$0.isKnown }
        return Section {
            LazyVGrid(columns: [GridItem(.flexible(), spacing: 10),
                                GridItem(.flexible(), spacing: 10)], spacing: 10) {
                StatTile(value: "\(results.count)", label: "Adresses vues",
                         symbol: "dot.radiowaves.left.and.right")
                StatTile(value: "\(newcomers.count)", label: "À adopter",
                         symbol: "plus.circle",
                         tint: newcomers.isEmpty ? Palette.ok : Palette.warn)
            }
            .listRowInsets(EdgeInsets(top: 8, leading: 16, bottom: 8, trailing: 16))
        } footer: {
            if let subnets = suggestions?.subnets, !subnets.isEmpty {
                Text("Sous-réseaux proposés : \(subnets.joined(separator: ", ")).")
            }
        }
        .listRowBackground(Color.clear)
    }

    @ViewBuilder
    private func resultSections(_ results: [DiscoveryResult]) -> some View {
        let visible = results.filter { $0.matches(normalizedSearch) }
        if visible.isEmpty {
            Section {
                EmptyState(
                    title: results.isEmpty ? "Rien de découvert" : "Aucun résultat",
                    message: results.isEmpty
                        ? "Lance un balayage pour repérer ce qui répond sur ton réseau. Les adresses trouvées peuvent ensuite être adoptées dans le parc."
                        : "Rien ne correspond à « \(search) ».",
                    symbol: "dot.radiowaves.left.and.right")
                    .listRowBackground(Color.clear)
            }
        } else {
            let newcomers = visible.filter { !$0.isKnown }
            let known = visible.filter(\.isKnown)

            if !newcomers.isEmpty {
                Section {
                    ForEach(newcomers) { result in
                        ResultRow(result: result)
                            .swipeActions(edge: .trailing) {
                                Button("Ignorer", systemImage: "eye.slash") {
                                    confirmIgnore(result)
                                }
                                .tint(Palette.idle)
                                Button("Adopter", systemImage: "plus.circle") {
                                    adopting = result
                                }
                                .tint(.accentColor)
                            }
                    }
                } header: {
                    Text("Hors parc · \(newcomers.count)")
                } footer: {
                    Text("Balaie vers la gauche pour adopter une adresse dans le parc, ou l'écarter des prochains résultats.")
                }
            }

            if !known.isEmpty {
                Section("Déjà supervisés · \(known.count)") {
                    ForEach(known) { result in
                        ResultRow(result: result)
                    }
                }
            }
        }
    }

    // MARK: - Actions

    private func adopt(_ payload: DiscoveryAdoptPayload) async throws {
        guard let client = session.client else { return }
        let _: JSONValue = try await client.post("/discovery/adopt", body: payload)
        await load()
    }

    private func confirmIgnore(_ result: DiscoveryResult) {
        let address = result.address
        runner.confirm(
            "Ignorer \(address) ?",
            message: "Cette adresse n'apparaîtra plus dans les résultats de découverte, ici comme dans la carte du réseau.",
            confirmLabel: "Ignorer",
            isDestructive: false
        ) { [client = session.client] in
            guard let client else { return nil }
            let encoded = address.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? address
            try await client.perform("/discovery/ignore/\(encoded)")
            return "\(address) sera passée sous silence."
        }
        Task {
            try? await Task.sleep(for: .seconds(1))
            await load()
        }
    }

    private func confirmClear() {
        runner.confirm(
            "Effacer les résultats ?",
            message: "Toutes les adresses découvertes qui n'ont pas été adoptées sont oubliées. Les machines déjà dans le parc ne sont pas touchées.",
            confirmLabel: "Effacer"
        ) { [client = session.client] in
            guard let client else { return nil }
            try await client.delete("/discovery/results")
            return "Résultats de découverte effacés."
        }
        Task {
            try? await Task.sleep(for: .seconds(1))
            await load()
        }
    }

    // MARK: - Réseau

    private var cleanTargets: String {
        targets.trimmingCharacters(in: .whitespaces)
    }

    private var normalizedSearch: String {
        search.trimmingCharacters(in: .whitespaces).lowercased()
    }

    private func load() async {
        guard let client = session.client else { return }
        state.begin()
        do {
            let loaded: [DiscoveryResult] = try await client.get("/discovery/results")
            state = .loaded(loaded)
        } catch let error as APIError {
            if error.kind == .unauthorized { session.handleUnauthorized() }
            if !error.isCancellation { state = .failed(error) }
        } catch {
            state = .failed(APIError.transport(error))
        }
        if suggestions == nil {
            suggestions = try? await client.get("/discovery/suggestions")
        }
        if targets.isEmpty {
            targets = suggestions?.subnets.first ?? ""
        }
    }

    private func loadCredentials() async {
        guard let client = session.client else { return }
        credentials = (try? await client.get("/credentials")) ?? []
    }
}

// MARK: - Lignes

private struct ResultRow: View {
    let result: DiscoveryResult

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 10) {
                Image(systemName: result.isKnown ? "checkmark.circle.fill" : result.kind.symbol)
                    .foregroundStyle(result.isKnown ? Palette.ok : Palette.warn)
                    .imageScale(.small)
                    .frame(width: 22)

                VStack(alignment: .leading, spacing: 3) {
                    Text(result.displayName)
                        .font(.subheadline)
                        .lineLimit(1)
                    Text([result.address == result.displayName ? nil : result.address,
                          result.isTailscale ? "Tailscale" : nil,
                          "vue \(Format.ago(result.seenAt))"]
                        .compactMap { $0 }.joined(separator: " · "))
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }

                Spacer(minLength: 6)

                if !result.openPorts.isEmpty {
                    Text(Format.plural(result.openPorts.count, "port"))
                        .font(.caption2.monospacedDigit())
                        .foregroundStyle(.tertiary)
                }
            }

            let roles = WellKnownPort.labels(for: result.openPorts)
            if !roles.isEmpty {
                HStack(spacing: 4) {
                    // « Générique » n'apprend rien et pousse les rôles hors
                    // champ : ce sont eux qui disent ce qu'est la machine.
                    if result.kind != .generic {
                        TagChip(text: result.kind.label, symbol: result.kind.symbol)
                    }
                    ForEach(roles.prefix(3), id: \.self) { TagChip(text: $0) }
                }
                .lineLimit(1)
            }

            EvidenceList(lines: result.evidenceLines)
        }
        .padding(.vertical, 2)
    }
}

private struct CandidateRow: View {
    let candidate: DiscoveryCandidate

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 8) {
                Image(systemName: candidate.kind.symbol)
                    .foregroundStyle(Color.accentColor)
                    .imageScale(.small)
                    .frame(width: 20)
                VStack(alignment: .leading, spacing: 2) {
                    Text(candidate.displayName)
                        .font(.subheadline)
                    Text(candidate.openPorts.isEmpty
                         ? candidate.address
                         : "\(candidate.address) · \(candidate.openPorts.map(String.init).joined(separator: ", "))")
                        .font(.caption2.monospacedDigit())
                        .foregroundStyle(.secondary)
                        .lineLimit(2)
                }
            }
            EvidenceList(lines: candidate.evidenceLines)
        }
        .padding(.vertical, 2)
    }
}

/// Les preuves relevées par le balayage : bannière SSH, titres HTTP, ports connus.
private struct EvidenceList: View {
    let lines: [DiscoveryEvidence]

    var body: some View {
        if !lines.isEmpty {
            VStack(alignment: .leading, spacing: 3) {
                ForEach(lines) { line in
                    HStack(alignment: .top, spacing: 5) {
                        Image(systemName: line.symbol)
                            .font(.caption2)
                            .foregroundStyle(.tertiary)
                            .frame(width: 14)
                        VStack(alignment: .leading, spacing: 0) {
                            Text(line.label)
                                .font(.caption2.weight(.medium))
                                .foregroundStyle(.secondary)
                            Text(line.value)
                                .font(.caption2.monospaced())
                                .foregroundStyle(.secondary)
                                .lineLimit(2)
                        }
                    }
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
    }
}

// MARK: - Adoption

private struct AdoptSheet: View {
    let result: DiscoveryResult
    let credentials: [Credential]
    let onAdopt: (DiscoveryAdoptPayload) async throws -> Void

    @Environment(\.dismiss) private var dismiss

    @State private var name = ""
    @State private var kind: HostKind = .linux
    @State private var port = ""
    @State private var category = ""
    @State private var tags = ""
    @State private var credentialID: Int?
    @State private var isSaving = false
    @State private var error: APIError?

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    LabeledValue(label: "Adresse", value: result.address, monospaced: true)
                    if !result.openPorts.isEmpty {
                        LabeledValue(label: "Ports ouverts",
                                     value: result.openPorts.map(String.init).joined(separator: ", "),
                                     monospaced: true)
                    }
                    let roles = WellKnownPort.labels(for: result.openPorts)
                    if !roles.isEmpty {
                        LabeledValue(label: "Semble être", value: roles.joined(separator: ", "))
                    }
                    ForEach(result.evidenceLines) { line in
                        LabeledValue(label: line.label, value: line.value, monospaced: true)
                    }
                } header: {
                    Text("Ce qui a été trouvé")
                }

                Section("Déclaration") {
                    TextField("Nom", text: $name)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                    Picker("Type", selection: $kind) {
                        ForEach(HostKind.allCases, id: \.self) { kind in
                            Label(kind.label, systemImage: kind.symbol).tag(kind)
                        }
                    }
                    TextField("Port (\(kind.defaultPort) par défaut)", text: $port)
                        .keyboardType(.numberPad)
                    TextField("Catégorie (facultative)", text: $category)
                    TextField("Étiquettes (séparées par des virgules)", text: $tags)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                }

                Section {
                    if matchingCredentials.isEmpty {
                        Text("Aucun identifiant compatible dans le coffre — l'hôte sera créé sans identifiant, à rattacher plus tard.")
                            .font(.footnote)
                            .foregroundStyle(.secondary)
                    } else {
                        Picker("Identifiant", selection: $credentialID) {
                            Text("Aucun").tag(Int?.none)
                            ForEach(matchingCredentials) { credential in
                                Text("\(credential.name) · \(credential.kind.label)")
                                    .tag(Int?.some(credential.id))
                            }
                        }
                    }
                } header: {
                    Text("Identifiant")
                } footer: {
                    Text(credentialFooter)
                }

                if let error {
                    Section {
                        Text(error.message)
                            .font(.footnote)
                            .foregroundStyle(Palette.danger)
                    }
                }
            }
            .navigationTitle("Adopter")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Annuler") { dismiss() }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Adopter") { Task { await save() } }
                        .disabled(cleanName.isEmpty || isSaving)
                }
            }
            .onAppear {
                if name.isEmpty { name = result.hostname ?? result.address }
                kind = result.kind == .generic ? .linux : result.kind
            }
        }
    }

    /// Identifiants du coffre compatibles avec le type choisi.
    private var matchingCredentials: [Credential] {
        let wanted = kind.acceptedCredentialKinds
        guard !wanted.isEmpty else { return credentials }
        return credentials.filter { wanted.contains($0.kind) }
    }

    private var cleanName: String { name.trimmingCharacters(in: .whitespaces) }

    private var credentialFooter: String {
        let hint = kind.credentialHint.map { " (\($0.lowercased()))" } ?? ""
        return "Seuls les identifiants utilisables pour ce type de machine sont proposés\(hint)."
    }

    private var parsedTags: [String] {
        tags.split(whereSeparator: { ",;\n ".contains($0) })
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty }
    }

    private func save() async {
        isSaving = true
        defer { isSaving = false }
        do {
            try await onAdopt(DiscoveryAdoptPayload(
                address: result.address,
                name: cleanName,
                kind: kind.rawValue,
                port: Int(port.trimmingCharacters(in: .whitespaces)),
                credential_id: credentialID,
                tags: parsedTags,
                category: category.trimmingCharacters(in: .whitespaces).isEmpty
                    ? nil : category.trimmingCharacters(in: .whitespaces)))
            dismiss()
        } catch let apiError as APIError {
            error = apiError
        } catch {
            self.error = APIError.transport(error)
        }
    }
}
