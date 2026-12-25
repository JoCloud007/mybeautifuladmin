import SwiftUI

/// Inventaire d'un tailnet : soit par l'API Tailscale, soit en lisant
/// `tailscale status` sur une machine du parc qui porte le client.
///
/// Le test part en premier — il ne coûte qu'un appel et il dit tout de suite si
/// la clé est refusée, expirée, ou sans le périmètre « devices:read ».
struct DiscoveryTailscaleView: View {
    @Environment(SessionStore.self) private var session

    @State private var source: TailscaleSource = .api
    @State private var credentials: [Credential] = []
    @State private var hosts: [Host] = []
    @State private var credentialID: Int?
    @State private var apiKey = ""
    @State private var tailnet = "-"
    @State private var hostID: Int?
    @State private var probePorts = true

    @State private var isTesting = false
    @State private var isScanning = false
    @State private var testReport: TailscaleTestReport?
    @State private var state: Loadable<TailscaleResponse> = .idle
    @State private var error: APIError?

    var body: some View {
        List {
            sourceSection
            optionsSection
            actionsSection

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

            if let response = state.value {
                summarySection(response.summary)
                devicesSection(response.devices)
            }
        }
        .listStyle(.insetGrouped)
        .refreshable { await reloadSources() }
        .task { await reloadSources() }
    }

    // MARK: - Source

    private var sourceSection: some View {
        Section {
            Picker("Source", selection: $source) {
                ForEach(TailscaleSource.allCases) { Text($0.label).tag($0) }
            }
            .pickerStyle(.segmented)

            switch source {
            case .api:
                if apiCredentials.isEmpty {
                    Text("Aucun identifiant de type clé d'API dans le coffre : saisis la clé ci-dessous, elle ne sera pas enregistrée.")
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                } else {
                    Picker("Clé du coffre", selection: $credentialID) {
                        Text("Aucune").tag(Int?.none)
                        ForEach(apiCredentials) { credential in
                            Text("\(credential.name) · \(credential.kind.label)")
                                .tag(Int?.some(credential.id))
                        }
                    }
                }
                SecureField("Clé d'API Tailscale (non stockée)", text: $apiKey)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                TextField("Tailnet (- pour le tien)", text: $tailnet)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
            case .host:
                if hosts.isEmpty {
                    Text("Aucune machine ne porte de client Tailscale déclaré.")
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                } else {
                    Picker("Machine", selection: $hostID) {
                        Text("Choisir…").tag(Int?.none)
                        ForEach(hosts) { host in
                            Text("\(host.name) · \(host.address)").tag(Int?.some(host.id))
                        }
                    }
                }
            }
        } header: {
            Text("Source de l'inventaire")
        } footer: {
            Text(source == .api
                 ? "L'API Tailscale demande une clé avec le périmètre « devices:read ». Une clé fournie à la volée n'est jamais enregistrée."
                 : "La lecture se fait par SSH : `tailscale status --json` sur la machine choisie.")
        }
    }

    private var optionsSection: some View {
        Section {
            Toggle("Sonder les ports des machines en ligne", isOn: $probePorts)
        } footer: {
            Text("La sonde n'aboutit que si MBA est lui-même sur le tailnet ; elle enrichit chaque machine de ses ports ouverts et de ses empreintes.")
        }
    }

    private var actionsSection: some View {
        Section {
            Button {
                Task { await runTest() }
            } label: {
                if isTesting {
                    HStack {
                        ProgressView().controlSize(.small)
                        Text("Test de la clé…")
                    }
                } else {
                    Label("Tester l'accès", systemImage: "checkmark.shield")
                }
            }
            .disabled(!canSubmit || isTesting || isScanning)

            Button {
                Task { await runInventory() }
            } label: {
                if isScanning {
                    HStack {
                        ProgressView().controlSize(.small)
                        Text("Inventaire en cours…")
                    }
                } else {
                    Label("Lancer l'inventaire", systemImage: "arrow.triangle.2.circlepath")
                }
            }
            .disabled(!canSubmit || isTesting || isScanning)

            if let testReport {
                HStack(alignment: .top, spacing: 8) {
                    Image(systemName: testReport.ok ? "checkmark.circle.fill" : "xmark.circle.fill")
                        .foregroundStyle(testReport.ok ? Palette.ok : Palette.danger)
                        .imageScale(.small)
                        .frame(width: 18)
                    Text(testReport.detail.isEmpty
                         ? (testReport.ok ? "Clé acceptée." : "Clé refusée.")
                         : testReport.detail)
                        .font(.footnote)
                        .foregroundStyle(testReport.ok ? .secondary : Palette.danger)
                }
            }
        }
    }

    // MARK: - Résultats

    private func summarySection(_ summary: TailscaleSummary) -> some View {
        Section {
            LazyVGrid(columns: [GridItem(.flexible(), spacing: 10),
                                GridItem(.flexible(), spacing: 10),
                                GridItem(.flexible(), spacing: 10)], spacing: 10) {
                StatTile(value: "\(summary.total)", label: "Machines",
                         symbol: "network")
                StatTile(value: "\(summary.online)", label: "En ligne",
                         symbol: "bolt.fill", tint: Palette.ok)
                StatTile(value: "\(summary.known)", label: "Au parc",
                         symbol: "checkmark.seal")
            }
            .listRowInsets(EdgeInsets(top: 8, leading: 16, bottom: 8, trailing: 16))
            if summary.updates > 0 {
                Label("\(Format.plural(summary.updates, "machine")) avec une mise à jour disponible.",
                      systemImage: "arrow.down.circle")
                    .font(.caption)
                    .foregroundStyle(Palette.warn)
            }
        }
        .listRowBackground(Color.clear)
    }

    @ViewBuilder
    private func devicesSection(_ devices: [TailscaleDevice]) -> some View {
        if devices.isEmpty {
            Section {
                EmptyState(title: "Aucune machine",
                           message: "Le tailnet ne rend aucune machine à cette clé — vérifie le tailnet et le périmètre de la clé.",
                           symbol: "network.slash")
                    .listRowBackground(Color.clear)
            }
        } else {
            Section("Machines du tailnet · \(devices.count)") {
                ForEach(devices) { device in
                    TailscaleDeviceRow(device: device)
                }
            }
        }
    }

    // MARK: - État

    private var apiCredentials: [Credential] {
        credentials.filter { $0.kind == .apiToken || $0.kind == .token }
    }

    private var canSubmit: Bool {
        switch source {
        case .api: credentialID != nil || !apiKey.trimmingCharacters(in: .whitespaces).isEmpty
        case .host: hostID != nil
        }
    }

    private func payload() -> TailscalePayload {
        TailscalePayload(
            source: source.rawValue,
            credential_id: source == .api ? credentialID : nil,
            api_key: source == .api && !apiKey.trimmingCharacters(in: .whitespaces).isEmpty
                ? apiKey.trimmingCharacters(in: .whitespaces) : nil,
            tailnet: tailnet.trimmingCharacters(in: .whitespaces).isEmpty
                ? "-" : tailnet.trimmingCharacters(in: .whitespaces),
            host_id: source == .host ? hostID : nil,
            probe_ports: probePorts)
    }

    // MARK: - Réseau

    private func reloadSources() async {
        guard let client = session.client else { return }
        credentials = (try? await client.get("/credentials")) ?? []
        hosts = (try? await client.get("/hosts")) ?? []
    }

    private func runTest() async {
        guard let client = session.client else { return }
        isTesting = true
        error = nil
        defer { isTesting = false }
        do {
            testReport = try await client.post("/discovery/tailscale/test", body: payload())
        } catch let apiError as APIError {
            if apiError.kind == .unauthorized { session.handleUnauthorized() }
            error = apiError
        } catch {
            self.error = APIError.transport(error)
        }
    }

    private func runInventory() async {
        guard let client = session.client else { return }
        isScanning = true
        error = nil
        defer { isScanning = false }
        do {
            state = .loaded(try await client.post("/discovery/tailscale", body: payload()))
        } catch let apiError as APIError {
            if apiError.kind == .unauthorized { session.handleUnauthorized() }
            if !apiError.isCancellation {
                error = apiError
                if state.value == nil { state = .failed(apiError) }
            }
        } catch let transportError {
            let apiError = APIError.transport(transportError)
            error = apiError
            if state.value == nil { state = .failed(apiError) }
        }
    }
}

enum TailscaleSource: String, CaseIterable, Identifiable, Sendable {
    case api, host

    var id: String { rawValue }

    var label: String {
        switch self {
        case .api: "Clé d'API"
        case .host: "Machine du parc"
        }
    }
}

// MARK: - Ligne

private struct TailscaleDeviceRow: View {
    let device: TailscaleDevice

    var body: some View {
        VStack(alignment: .leading, spacing: 5) {
            HStack(spacing: 8) {
                Circle()
                    .fill(device.online ? Palette.ok : Palette.idle)
                    .frame(width: 7, height: 7)
                Text(device.displayName)
                    .font(.subheadline)
                    .lineLimit(1)
                Spacer(minLength: 4)
                if device.known {
                    StatusBadge(text: "au parc", color: Palette.ok, symbol: "checkmark.seal.fill")
                }
                if device.updateAvailable {
                    StatusBadge(text: "MAJ", color: Palette.warn, symbol: "arrow.down.circle.fill")
                }
            }

            Text([device.address.isEmpty ? nil : device.address,
                  device.os.isEmpty ? nil : device.os,
                  device.version.isEmpty ? nil : device.version,
                  device.user]
                    .compactMap { $0 }.joined(separator: " · "))
                .font(.caption2.monospacedDigit())
                .foregroundStyle(.secondary)
                .lineLimit(1)

            let roles = WellKnownPort.labels(for: device.openPorts)
            if !roles.isEmpty {
                HStack(spacing: 4) {
                    if device.kind != .generic {
                        TagChip(text: device.kind.label, symbol: device.kind.symbol)
                    }
                    ForEach(roles.prefix(3), id: \.self) { TagChip(text: $0) }
                }
                .lineLimit(1)
            } else if device.kind != .generic {
                TagChip(text: device.kind.label, symbol: device.kind.symbol)
            }

            ForEach(device.evidenceLines) { line in
                Text("\(line.label) : \(line.value)")
                    .font(.caption2)
                    .foregroundStyle(.tertiary)
                    .lineLimit(2)
            }
        }
        .padding(.vertical, 2)
        .accessibilityElement(children: .combine)
    }
}
