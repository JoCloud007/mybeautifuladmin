import SwiftUI

/// Mode « Personnaliser » du tableau de bord : ordre, largeur et suppression
/// des tuiles.
///
/// Chaque changement est persisté aussitôt (`PUT /dashboards/default`) et
/// l'état reprend la réponse normalisée de l'API — une tuile devenue invalide
/// est nettoyée côté serveur, jamais rejetée en bloc. Le bouton « Réinitialiser »
/// revient à la disposition canonique (comparaison sans largeur, tuile « Santé »
/// ignorée), derrière un `confirmationDialog`.
struct DashboardEditView: View {
    @Binding var layout: [Tile]

    @Environment(SessionStore.self) private var session
    @Environment(\.dismiss) private var dismiss

    @State private var isAddingTile = false
    @State private var confirmsReset = false
    @State private var saveError: APIError?

    /// Le layout édité, tel qu'affiché : la tuile « Santé » réinjectée comprise.
    private var tiles: [Tile] { DashboardLayout.withHealthTile(layout) }

    /// Rien à réinitialiser sur un layout canonique — la comparaison ignore la
    /// largeur et la tuile « Santé » injectée, comme le `canonical` de la
    /// console web.
    private var isCustom: Bool {
        !DashboardLayout.isCanonicallyEqual(tiles, DashboardDefaults.tiles)
    }

    var body: some View {
        NavigationStack {
            List {
                if let saveError {
                    Section {
                        InlineErrorBanner(error: saveError)
                            .listRowBackground(Color.clear)
                    }
                }

                Section {
                    ForEach(tiles) { tile in
                        tileRow(tile)
                    }
                    .onMove { source, destination in
                        var next = tiles
                        next.move(fromOffsets: source, toOffset: destination)
                        save(next)
                    }
                    .onDelete { offsets in
                        var next = tiles
                        next.remove(atOffsets: offsets)
                        save(next)
                    }
                } header: {
                    Text("Tuiles · \(tiles.count)")
                } footer: {
                    Text("Glisse les tuiles pour les réordonner, ou balaye pour en supprimer. Chaque changement est enregistré aussitôt.")
                }

                Section {
                    Button {
                        isAddingTile = true
                    } label: {
                        Label("Ajouter une tuile", systemImage: "plus")
                    }
                }

                if isCustom {
                    Section {
                        Button("Réinitialiser", systemImage: "arrow.counterclockwise",
                               role: .destructive) {
                            confirmsReset = true
                        }
                    } footer: {
                        Text("Toutes les personnalisations seront perdues et la disposition par défaut sera restaurée.")
                    }
                }
            }
            .navigationTitle("Personnaliser")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Fermer") { dismiss() }
                }
                ToolbarItem(placement: .topBarTrailing) {
                    EditButton()
                }
            }
            .sheet(isPresented: $isAddingTile) {
                AddTileView { tile in
                    save(tiles + [tile])
                }
            }
            .confirmationDialog("Réinitialiser la vue d'ensemble ?",
                                isPresented: $confirmsReset,
                                titleVisibility: .visible) {
                Button("Réinitialiser", role: .destructive) {
                    save(DashboardDefaults.tiles)
                }
                Button("Annuler", role: .cancel) {}
            } message: {
                Text("Toutes les personnalisations seront perdues et la disposition par défaut sera restaurée.")
            }
        }
    }

    // MARK: - Lignes

    private func tileRow(_ tile: Tile) -> some View {
        VStack(alignment: .leading, spacing: Metrics.tightSpacing) {
            HStack(spacing: 10) {
                Image(systemName: DashboardDefaults.symbol(for: tile))
                    .foregroundStyle(Color.accentColor)
                    .frame(width: 24)
                VStack(alignment: .leading, spacing: 2) {
                    Text(title(tile))
                        .font(.subheadline.weight(.medium))
                        .lineLimit(1)
                    Text(subtitle(tile))
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
            }
            Stepper(value: Binding(
                get: { tile.w },
                set: { save(width: $0, for: tile) }
            ), in: 1...widthLimit(tile)) {
                Text("Largeur : \(tile.w) sur \(widthLimit(tile))")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        }
        .padding(.vertical, 2)
    }

    /// Le journal d'activité reste lisible sur deux colonnes maximum.
    private func widthLimit(_ tile: Tile) -> Int {
        tile.type == .events ? 2 : 4
    }

    private func title(_ tile: Tile) -> String {
        if let title = tile.title, !title.isEmpty { return title }
        switch tile.type {
        case .stat:
            return DashboardDefaults.statTitle(tile.metric ?? "")
        case .hassEntity:
            return tile.entityID ?? "Capteur Home Assistant"
        case .hostsGroup:
            guard let kind = tile.metric else { return "Machines" }
            return HostKind(rawValue: kind)?.label ?? kind
        case .events:
            return "Derniers évènements"
        case .host:
            return "Hôte #\(tile.hostID ?? 0)"
        case .unknown:
            return "Tuile inconnue"
        }
    }

    private func subtitle(_ tile: Tile) -> String {
        switch tile.type {
        case .hostsGroup:
            return tile.metric == nil ? "\(tile.type.label) · tous les hôtes" : tile.type.label
        default:
            return tile.type.label
        }
    }

    // MARK: - Persistance

    private func save(width: Int, for tile: Tile) {
        guard let index = tiles.firstIndex(where: { $0.id == tile.id }) else { return }
        var next = tiles
        next[index].w = min(max(width, 1), widthLimit(tile))
        save(next)
    }

    /// Persiste le layout et reprend la réponse normalisée de l'API comme état :
    /// les tuiles mortes sont nettoyées côté serveur, l'éditeur suit.
    private func save(_ next: [Tile]) {
        let payload = DashboardLayout(layout: next)
        Task {
            guard let client = session.client else { return }
            do {
                let saved: DashboardLayout = try await client.put("/dashboards/default", body: payload)
                layout = saved.layout
                saveError = nil
            } catch let error as APIError {
                if error.kind == .unauthorized { session.handleUnauthorized() }
                if !error.isCancellation { saveError = error }
            } catch {
                saveError = APIError.transport(error)
            }
        }
    }
}
