import SwiftUI

/// Ménage Docker : ce qui occupe l'espace, ce qui est récupérable, et la purge.
///
/// L'écran montre le coût avant de proposer l'action — et chiffre ce que la
/// sélection va rendre, cible par cible. Purger sans savoir ce qu'on récupère,
/// ni ce qu'on risque de perdre, est le meilleur moyen d'effacer un volume qui
/// portait des données.
struct DockerMaintenanceView: View {
    let onDone: () async -> Void

    @Environment(SessionStore.self) private var session
    @Environment(\.dismiss) private var dismiss

    @State private var host: Host
    @State private var state: Loadable<DockerUsage> = .idle
    @State private var selection: Set<PruneTarget> = [.containers, .buildCache, .images]
    @State private var runner = ActionRunner()
    @State private var report = PruneReport()
    private let hosts: [Host]

    init(host: Host, hosts: [Host] = [], onDone: @escaping () async -> Void = {}) {
        self.onDone = onDone
        _host = State(initialValue: host)
        self.hosts = hosts.isEmpty ? [host] : hosts
    }

    private var risky: [PruneTarget] { selection.filter(\.isRisky) }

    var body: some View {
        NavigationStack {
            List {
                if hosts.count > 1 { hostSection }

                if let usage = state.value {
                    Section {
                        HStack(spacing: 10) {
                            StatTile(value: Format.bytes(usage.sizeTotal),
                                     label: "Occupé", symbol: "internaldrive")
                            StatTile(value: Format.bytes(usage.reclaimableTotal),
                                     label: "Récupérable", symbol: "arrow.3.trianglepath",
                                     tint: usage.reclaimableTotal > 0 ? Palette.warn : .secondary)
                        }
                        .listRowInsets(EdgeInsets(top: 4, leading: 16, bottom: 8, trailing: 16))
                    }
                    .listRowBackground(Color.clear)

                    Section("Détail") {
                        ForEach(DockerUsage.order.filter { usage.usage[$0] != nil }, id: \.self) { key in
                            if let category = usage.usage[key] {
                                categoryRow(key, category)
                            }
                        }
                    }

                    pruneSection(usage)
                    actionSection(usage)
                    if report.hasResult { resultSection }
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
            .navigationTitle("Ménage Docker")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Fermer") { dismiss() }
                }
                ToolbarItem(placement: .principal) {
                    VStack(spacing: 0) {
                        Text("Ménage Docker").font(.headline)
                        Text(host.name).font(.caption2).foregroundStyle(.secondary)
                    }
                }
            }
            .refreshable { await load() }
            .task(id: host.id) { await load() }
            // Les chiffres sont relus dès que la purge a rendu son verdict :
            // l'estimation affichée ne survit pas à l'action.
            .onChange(of: report.hasResult) { _, hasResult in
                guard hasResult else { return }
                Task {
                    await load()
                    await onDone()
                }
            }
            .actionResult(runner)
        }
    }

    // MARK: - Sections

    private var hostSection: some View {
        Section {
            Picker("Machine", selection: Binding(
                get: { host.id },
                set: { newID in
                    if let next = hosts.first(where: { $0.id == newID }) { host = next }
                })) {
                ForEach(hosts) { entry in
                    Text("\(entry.name) (\(entry.address))").tag(entry.id)
                }
            }
        } header: {
            Text("Cible")
        } footer: {
            Text("La purge ne touche que la machine choisie : chaque hôte Docker a son propre espace récupérable.")
        }
    }

    private func pruneSection(_ usage: DockerUsage) -> some View {
        Section {
            ForEach(PruneTarget.allCases) { target in
                Toggle(isOn: binding(for: target)) {
                    VStack(alignment: .leading, spacing: 2) {
                        HStack(spacing: 6) {
                            Text(target.label)
                            Spacer(minLength: 6)
                            // Ce que cette cible rendrait sur cet hôte : le
                            // chiffre décide, pas l'intitulé.
                            Text(Format.bytes(estimate(for: target, usage: usage)))
                                .font(.caption.monospacedDigit())
                                .foregroundStyle(selection.contains(target) ? Palette.warn : .secondary)
                        }
                        if let caution = target.caution, selection.contains(target) {
                            Text(caution)
                                .font(.caption)
                                .foregroundStyle(Palette.warn)
                        }
                    }
                }
            }
        } header: {
            Text("Que purger")
        } footer: {
            Text("La purge est immédiate et sans retour. Elle ne touche jamais un conteneur en cours d'exécution ni un volume encore rattaché.")
        }
    }

    private func actionSection(_ usage: DockerUsage) -> some View {
        let total = totalEstimate(usage)
        return Section {
            Button {
                confirmPrune(estimate: total)
            } label: {
                HStack {
                    Spacer()
                    Text(total > 0 ? "Nettoyer (~\(Format.bytes(total)))" : "Nettoyer")
                        .fontWeight(.semibold)
                    Spacer()
                }
            }
            .buttonStyle(.borderedProminent)
            .tint(risky.isEmpty ? .accentColor : Palette.danger)
            .controlSize(.large)
            .disabled(selection.isEmpty || runner.isRunning)
            .listRowInsets(EdgeInsets())
            .listRowBackground(Color.clear)
        }
    }

    private var resultSection: some View {
        Section {
            VStack(alignment: .leading, spacing: 6) {
                Text("\(Format.bytes(report.reclaimed)) libérés sur \(host.name)")
                    .font(.footnote.weight(.semibold))
                    .foregroundStyle(Palette.ok)
                ForEach(report.lines, id: \.self) { line in
                    Text(line)
                        .font(.caption.monospacedDigit())
                        .foregroundStyle(.secondary)
                }
                ForEach(report.failures, id: \.self) { failure in
                    Text(failure)
                        .font(.caption)
                        .foregroundStyle(Palette.danger)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        } header: {
            Text("Résultat")
        } footer: {
            Text("Les compteurs ci-dessus ont été relus après la purge — ce qui reste récupérable l'est encore.")
        }
    }

    private func categoryRow(_ key: String, _ category: DockerUsage.Category) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack {
                Text(DockerUsage.label(key))
                Spacer()
                Text(Format.bytes(category.size))
                    .font(.callout.monospacedDigit())
            }
            HStack(spacing: 6) {
                Text(Format.plural(category.count, "élément"))
                if category.reclaimable > 0 {
                    Text("·")
                    Text("\(Format.bytes(category.reclaimable)) récupérables")
                        .foregroundStyle(Palette.warn)
                }
            }
            .font(.caption)
            .foregroundStyle(.secondary)
        }
    }

    // MARK: - Estimation

    /// Catégorie de `docker system df` que chaque cible recouvre.
    private func bucket(_ target: PruneTarget) -> String {
        switch target {
        case .containers: "containers"
        case .images, .imagesAll: "images"
        case .volumes: "volumes"
        case .networks: "networks"
        case .buildCache: "build_cache"
        }
    }

    private func estimate(for target: PruneTarget, usage: DockerUsage) -> Double {
        usage.usage[bucket(target)]?.reclaimable ?? 0
    }

    private func totalEstimate(_ usage: DockerUsage) -> Double {
        selection.reduce(0) { $0 + estimate(for: $1, usage: usage) }
    }

    private func binding(for target: PruneTarget) -> Binding<Bool> {
        Binding(
            get: { selection.contains(target) },
            set: { isOn in
                if isOn {
                    selection.insert(target)
                    // « Toutes les images » englobe « images sans conteneur » :
                    // les envoyer ensemble ferait deux passes pour rien.
                    if target == .imagesAll { selection.remove(.images) }
                    if target == .images { selection.remove(.imagesAll) }
                } else {
                    selection.remove(target)
                }
            })
    }

    // MARK: - Purge

    private func confirmPrune(estimate: Double) {
        guard let client = session.client else { return }
        let targets = Array(selection)
        let names = targets.map(\.label).joined(separator: ", ")
        let warning = risky.compactMap(\.caution).joined(separator: "\n\n")
        let hostID = host.id
        let hostName = host.name
        let expected = estimate > 0
            ? "Environ \(Format.bytes(estimate)) seront libérés."
            : "Le gain sera mesuré à l'exécution."
        let collector = report

        runner.confirm(
            "Nettoyer \(hostName) ?",
            message: [names, expected, warning].filter { !$0.isEmpty }.joined(separator: "\n\n"),
            confirmLabel: "Nettoyer"
        ) {
            let response = try await client.perform(
                "/hosts/\(hostID)/docker/prune",
                body: PrunePayload(targets: targets.map(\.rawValue)))
            await collector.record(response)
            let reclaimed = response["reclaimed"]?.doubleValue ?? 0
            let errors = response["errors"]?.arrayValue ?? []
            return errors.isEmpty
                ? "\(Format.bytes(reclaimed)) libérés sur \(hostName)."
                : "\(Format.bytes(reclaimed)) libérés, \(errors.count) cible(s) en échec.\n\nLe détail reste à l'écran."
        }
    }

    private func load() async {
        guard let client = session.client else { return }
        state.begin()
        do {
            let usage: DockerUsage = try await client.get("/hosts/\(host.id)/docker/usage")
            state = .loaded(usage)
        } catch let error as APIError {
            if !error.isCancellation { state = .failed(error) }
        } catch {
            state = .failed(APIError.transport(error))
        }
    }
}

/// Corps de `POST /hosts/{id}/docker/prune`.
private struct PrunePayload: Encodable, Sendable {
    let targets: [String]
}

/// Ce que la purge a rendu — conservé à l'écran une fois l'alerte refermée.
@MainActor
@Observable
private final class PruneReport {
    private(set) var reclaimed: Double = 0
    private(set) var lines: [String] = []
    private(set) var failures: [String] = []
    private(set) var hasResult = false

    func record(_ response: JSONValue) {
        reclaimed = response["reclaimed"]?.doubleValue ?? 0
        lines = (response["results"]?.arrayValue ?? []).compactMap { entry in
            guard let label = entry["label"]?.stringValue ?? entry["target"]?.stringValue
            else { return nil }
            let removed = entry["removed"]?.intValue ?? 0
            return "\(label) · \(Format.plural(removed, "objet")) · \(Format.bytes(entry["reclaimed"]?.doubleValue))"
        }
        failures = (response["errors"]?.arrayValue ?? []).compactMap { entry in
            guard let target = entry["target"]?.stringValue,
                  let message = entry["error"]?.stringValue else { return nil }
            return "\(target) : \(message)"
        }
        hasResult = true
    }
}
