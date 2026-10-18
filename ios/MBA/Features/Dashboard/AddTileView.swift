import SwiftUI

/// Sélecteur de nouvelle tuile : type puis source, en deux étapes.
///
/// Les sources viennent de `GET /dashboards/catalog` : métriques statistiques,
/// entités Home Assistant par hub (avec recherche), hôtes (avec recherche) et
/// groupes par type de machine. Le titre et la largeur s'appliquent à la tuile
/// créée ; le journal d'activité n'a pas de source et est plafonné à 2 colonnes.
struct AddTileView: View {
    var onAdd: (Tile) -> Void

    @Environment(SessionStore.self) private var session
    @Environment(\.dismiss) private var dismiss

    @State private var step: Step = .type
    @State private var type: TileType?
    @State private var catalog: Loadable<DashboardCatalog> = .idle
    @State private var query = ""
    @State private var hubID: Int?
    @State private var title = ""
    @State private var width = 1

    private enum Step {
        case type
        case source
    }

    /// Ids générés côté front, comme la console web (« stat-cpu-… »).
    private var stamp: String {
        String(Int(Date().timeIntervalSince1970 * 1000))
    }

    private var clampedWidth: Int { min(max(width, 1), 4) }

    var body: some View {
        NavigationStack {
            List {
                switch step {
                case .type:
                    typeStep
                case .source:
                    sourceStep
                }
                optionsSection
            }
            .navigationTitle(type.map { "Ajouter — \($0.label)" } ?? "Ajouter une tuile")
            .navigationBarTitleDisplayMode(.inline)
            .overlay {
                if catalog.isEmptyLoading, !catalog.isFailed {
                    ProgressView().controlSize(.large)
                } else if let error = catalog.error, catalog.value == nil {
                    ErrorState(error: error) { Task { await load() } }
                }
            }
            .toolbar {
                if step == .source {
                    ToolbarItem(placement: .topBarLeading) {
                        Button("Retour", systemImage: "chevron.left") {
                            query = ""
                            step = .type
                        }
                    }
                    ToolbarItem(placement: .confirmationAction) {
                        Button("Annuler") { dismiss() }
                    }
                } else {
                    ToolbarItem(placement: .cancellationAction) {
                        Button("Annuler") { dismiss() }
                    }
                }
            }
            .task { await load() }
        }
    }

    // MARK: - Étape 1 : le type

    private var typeStep: some View {
        Section("Type de tuile") {
            ForEach([TileType.stat, .hassEntity, .hostsGroup, .host, .events], id: \.self) { type in
                Button {
                    choose(type)
                } label: {
                    HStack(spacing: 10) {
                        Image(systemName: DashboardDefaults.symbol(type: type))
                            .foregroundStyle(Color.accentColor)
                            .frame(width: 24)
                        VStack(alignment: .leading, spacing: 2) {
                            Text(type.label)
                                .font(.subheadline.weight(.medium))
                            Text(hint(type))
                                .font(.caption)
                                .foregroundStyle(.secondary)
                                .lineLimit(2)
                        }
                        Spacer(minLength: 6)
                        Image(systemName: "chevron.right")
                            .font(.caption)
                            .foregroundStyle(.tertiary)
                    }
                }
                .buttonStyle(.plain)
            }
        }
    }

    private func hint(_ type: TileType) -> String {
        switch type {
        case .stat: "Hôtes, CPU, RAM, conteneurs, services, mises à jour"
        case .hassEntity: "État d'une entité, par ex. « Outdoor Meter 00 »"
        case .hostsGroup: "Les cartes d'un type de machine (ou de tous)"
        case .events: "Alertes actives et derniers évènements"
        case .host: "La carte d'un seul serveur, NAS, onduleur…"
        case .unknown: ""
        }
    }

    private func choose(_ type: TileType) {
        if type == .events {
            // Le journal n'a pas de source : ajout immédiat, 2 colonnes max.
            add(Tile(id: "events-\(stamp)", type: .events,
                     title: title.isEmpty ? nil : title,
                     w: min(clampedWidth, 2)))
        } else {
            self.type = type
            query = ""
            step = .source
        }
    }

    // MARK: - Étape 2 : la source

    @ViewBuilder
    private var sourceStep: some View {
        if let type {
            switch type {
            case .stat:
                statSource
            case .hassEntity:
                hassSource
            case .hostsGroup:
                groupSource
            case .host:
                hostSource
            case .events, .unknown:
                EmptyView()
            }
        }
    }

    private var statSource: some View {
        let metrics = catalog.value?.statMetrics ?? DashboardLayout.statMetrics
        return Section("Statistique") {
            ForEach(metrics, id: \.self) { metric in
                Button {
                    add(Tile(id: "stat-\(metric)-\(stamp)", type: .stat,
                             title: title.isEmpty ? nil : title,
                             w: clampedWidth, metric: metric))
                } label: {
                    rowLabel(DashboardDefaults.statTitle(metric),
                             subtitle: nil,
                             symbol: DashboardDefaults.symbol(type: .stat, metric: metric))
                }
                .buttonStyle(.plain)
            }
        }
    }

    private var hassSource: some View {
        let hubs = catalog.value?.hubs ?? []
        let hub = hubs.first(where: { $0.id == hubID }) ?? hubs.first
        let needle = query.trimmingCharacters(in: .whitespaces).lowercased()
        let entities = (hub?.entities ?? [])
            .filter { $0.matches(needle) }
            .prefix(60)
        return Group {
            if hubs.isEmpty {
                Section {
                    EmptyState(title: "Aucun hub Home Assistant",
                               message: "Ajoute d'abord une instance Home Assistant depuis l'écran Domotique.",
                               symbol: "house")
                }
            } else {
                if hubs.count > 1 {
                    Section("Hub") {
                        Picker("Hub", selection: Binding(
                            get: { hub?.id ?? 0 },
                            set: { hubID = $0 }
                        )) {
                            ForEach(hubs) { hub in
                                Text(hub.name).tag(hub.id)
                            }
                        }
                    }
                }
                Section {
                    searchField("Nom ou entity_id…")
                }
                Section("Entités · \(entities.count)") {
                    if entities.isEmpty {
                        Text("Aucune entité trouvée.")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                    ForEach(entities) { entity in
                        Button {
                            add(Tile(id: "hass-\(hub?.id ?? 0)-\(stamp)", type: .hassEntity,
                                     title: title.isEmpty ? entity.name : title,
                                     w: clampedWidth,
                                     hostID: hub?.id, entityID: entity.entityID))
                        } label: {
                            HStack(spacing: 10) {
                                Circle()
                                    .fill(entity.available ? Palette.ok : Palette.danger)
                                    .frame(width: 7, height: 7)
                                rowLabel(entity.name, subtitle: entity.entityID, symbol: entity.symbol)
                                Spacer(minLength: 6)
                                Text(entity.displayState)
                                    .font(.caption.monospacedDigit())
                                    .foregroundStyle(.secondary)
                            }
                        }
                        .buttonStyle(.plain)
                    }
                }
            }
        }
    }

    private var hostSource: some View {
        let needle = query.trimmingCharacters(in: .whitespaces).lowercased()
        let hosts = (catalog.value?.hosts ?? [])
            .filter { needle.isEmpty || $0.name.lowercased().contains(needle) }
        return Group {
            Section {
                searchField("Nom de l'hôte…")
            }
            Section("Hôtes · \(hosts.count)") {
                if hosts.isEmpty {
                    Text("Aucun hôte trouvé.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                ForEach(hosts) { host in
                    Button {
                        add(Tile(id: "host-\(host.id)-\(stamp)", type: .host,
                                 title: title.isEmpty ? host.name : title,
                                 w: clampedWidth, hostID: host.id))
                    } label: {
                        HStack(spacing: 10) {
                            Circle()
                                .fill((HostStatus(rawValue: host.status) ?? .unknown).color)
                                .frame(width: 7, height: 7)
                            rowLabel(host.name, subtitle: nil, symbol: "server.rack")
                            Spacer(minLength: 6)
                            TagChip(text: HostKind(rawValue: host.kind)?.label ?? host.kind)
                        }
                    }
                    .buttonStyle(.plain)
                }
            }
        }
    }

    private var groupSource: some View {
        let kinds = catalog.value?.hostKinds ?? []
        return Section("Groupe d'hôtes") {
            Button {
                add(Tile(id: "hosts-all-\(stamp)", type: .hostsGroup,
                         title: title.isEmpty ? nil : title,
                         w: clampedWidth))
            } label: {
                rowLabel("Tous les hôtes", subtitle: nil, symbol: "square.grid.2x2")
            }
            .buttonStyle(.plain)
            ForEach(kinds, id: \.self) { kind in
                Button {
                    add(Tile(id: "hosts-\(kind.kind)-\(stamp)", type: .hostsGroup,
                             title: title.isEmpty ? nil : title,
                             w: clampedWidth, metric: kind.kind))
                } label: {
                    HStack(spacing: 10) {
                        rowLabel(HostKind(rawValue: kind.kind)?.label ?? kind.kind,
                                 subtitle: kind.kind,
                                 symbol: HostKind(rawValue: kind.kind)?.symbol ?? "server.rack")
                        Spacer(minLength: 6)
                        Text("\(kind.count)")
                            .font(.caption.monospacedDigit())
                            .foregroundStyle(.secondary)
                    }
                }
                .buttonStyle(.plain)
            }
        }
    }

    // MARK: - Titre et largeur

    private var optionsSection: some View {
        Section {
            TextField("Titre (facultatif)", text: $title)
            Stepper(value: $width, in: 1...4) {
                Text("Largeur : \(clampedWidth) sur 4")
                    .foregroundStyle(.secondary)
            }
        } footer: {
            Text("La largeur occupe 1 ou 2 colonnes sur l'écran ; le journal d'activité est plafonné à 2 colonnes.")
        }
    }

    private func searchField(_ prompt: String) -> some View {
        HStack(spacing: 8) {
            Image(systemName: "magnifyingglass")
                .foregroundStyle(.secondary)
            TextField(prompt, text: $query)
                .autocorrectionDisabled()
        }
    }

    private func rowLabel(_ title: String, subtitle: String?, symbol: String) -> some View {
        HStack(spacing: 10) {
            Image(systemName: symbol)
                .foregroundStyle(Color.accentColor)
                .frame(width: 24)
            VStack(alignment: .leading, spacing: 2) {
                Text(title)
                    .font(.subheadline)
                    .lineLimit(1)
                if let subtitle {
                    Text(subtitle)
                        .font(.caption.monospaced())
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
            }
        }
    }

    // MARK: - Création

    private func add(_ tile: Tile) {
        onAdd(tile)
        dismiss()
    }

    private func load() async {
        guard let client = session.client else { return }
        catalog.begin()
        do {
            let value: DashboardCatalog = try await client.get("/dashboards/catalog")
            catalog = .loaded(value)
        } catch let error as APIError {
            if error.kind == .unauthorized { session.handleUnauthorized() }
            if !error.isCancellation { catalog = .failed(error) }
        } catch {
            catalog = .failed(APIError.transport(error))
        }
    }
}
