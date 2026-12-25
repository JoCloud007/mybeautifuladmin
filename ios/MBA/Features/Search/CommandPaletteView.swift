import SwiftUI

/// Palette de commandes : un seul champ pour aller n'importe où.
///
/// Elle rassemble les écrans, les machines (avec leur pastille d'état), un accès
/// direct au terminal des hôtes Linux, les conteneurs et les services web. La
/// recherche ignore la casse et porte aussi sur le sous-titre : « 192.168 » ou
/// « nextcloud » suffisent à trouver ce qu'on cherche.
struct CommandPaletteView: View {
    @Environment(SessionStore.self) private var session
    @Environment(\.dismiss) private var dismiss
    @Environment(\.openURL) private var openURL

    @State private var query = ""
    @State private var path = NavigationPath()
    @State private var hosts: [Host] = []
    @State private var containers: [Container] = []
    @State private var services: [WebService] = []
    @FocusState private var searchFocused: Bool

    var body: some View {
        NavigationStack(path: $path) {
            List {
                Section {
                    searchField
                }

                if sections.isEmpty {
                    Section {
                        EmptyState(title: "Aucun résultat",
                                   message: "Rien ne correspond à « \(query) ». Essaie un nom de machine, une adresse, un conteneur ou un écran.",
                                   symbol: "magnifyingglass")
                            .listRowBackground(Color.clear)
                    }
                } else {
                    ForEach(sections) { section in
                        Section(section.group) {
                            ForEach(section.items) { item in
                                row(item)
                            }
                        }
                    }
                }
            }
            .listStyle(.insetGrouped)
            .navigationTitle("Palette")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Fermer") { dismiss() }
                }
            }
            .navigationDestination(for: PaletteRoute.self) { route in
                switch route {
                case .destination(let destination):
                    DestinationView(destination: destination)
                case .host(let id, let name):
                    HostDetailView(hostID: id, fallbackName: name)
                case .container(let container):
                    ContainerDetailView(container: container, onChange: {})
                case .terminal(let hostID, let hostName):
                    TerminalScreen(hostID: hostID, hostName: hostName)
                }
            }
            .task {
                // Le champ prend le focus tout de suite : on ouvre la palette
                // pour taper, pas pour lire.
                searchFocused = true
                await load()
            }
        }
    }

    // MARK: - Champ

    private var searchField: some View {
        HStack(spacing: 8) {
            Image(systemName: "magnifyingglass")
                .foregroundStyle(.secondary)
            TextField("Écran, machine, conteneur, service…", text: $query)
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()
                .submitLabel(.search)
                .focused($searchFocused)
            if !query.isEmpty {
                Button {
                    query = ""
                } label: {
                    Image(systemName: "xmark.circle.fill")
                        .foregroundStyle(.tertiary)
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Effacer la recherche")
            }
        }
    }

    // MARK: - Lignes

    @ViewBuilder
    private func row(_ item: PaletteItem) -> some View {
        if let route = item.route {
            NavigationLink(value: route) {
                PaletteRowContent(item: item)
            }
        } else if let url = item.url {
            Button {
                openURL(url)
                dismiss()
            } label: {
                PaletteRowContent(item: item)
            }
            .buttonStyle(.plain)
        } else {
            PaletteRowContent(item: item)
        }
    }

    // MARK: - Contenu

    /// Ordre d'affichage : l'écran d'abord, puis les machines, le terminal, les
    /// conteneurs et les services — du plus général au plus précis.
    private static let groupOrder = ["Aller à", "Machines", "Terminal", "Conteneurs", "Services"]

    private var sections: [PaletteSection] {
        var buckets: [String: [PaletteItem]] = [:]
        for item in filtered {
            buckets[item.group, default: []].append(item)
        }
        return Self.groupOrder.compactMap { group in
            guard let items = buckets[group], !items.isEmpty else { return nil }
            return PaletteSection(group: group, items: items)
        }
    }

    private var allItems: [PaletteItem] {
        var items: [PaletteItem] = []

        for destination in Destination.allCases {
            items.append(PaletteItem(id: "nav-\(destination.rawValue)",
                                     title: destination.title,
                                     hint: Self.groupTitle(for: destination),
                                     group: "Aller à",
                                     symbol: destination.symbol,
                                     status: nil,
                                     route: .destination(destination),
                                     url: nil))
        }

        for host in hosts {
            items.append(PaletteItem(id: "host-\(host.id)",
                                     title: host.name,
                                     hint: "\(host.kind.label) · \(host.address)",
                                     group: "Machines",
                                     symbol: host.kind.symbol,
                                     status: host.status.color,
                                     route: .host(id: host.id, name: host.name),
                                     url: nil))
            if host.kind.supportsTerminal {
                items.append(PaletteItem(id: "term-\(host.id)",
                                         title: "Terminal → \(host.name)",
                                         hint: host.address,
                                         group: "Terminal",
                                         symbol: "terminal",
                                         status: nil,
                                         route: .terminal(hostID: host.id, hostName: host.name),
                                         url: nil))
            }
        }

        for container in containers {
            let hint = [container.hostName, container.shortImage]
                .compactMap { $0 }
                .joined(separator: " · ")
            items.append(PaletteItem(id: "ct-\(container.id)",
                                     title: container.name,
                                     hint: hint.isEmpty ? container.kind : hint,
                                     group: "Conteneurs",
                                     symbol: "shippingbox",
                                     status: Palette.serviceStatus(container.state ?? ""),
                                     route: .container(container),
                                     url: nil))
        }

        for service in services {
            items.append(PaletteItem(id: "svc-\(service.id)",
                                     title: service.name,
                                     hint: service.url,
                                     group: "Services",
                                     symbol: "globe",
                                     status: Palette.serviceStatus(service.status),
                                     route: nil,
                                     url: URL(string: service.url)))
        }

        return items
    }

    private var filtered: [PaletteItem] {
        let needle = query.trimmingCharacters(in: .whitespaces).lowercased()
        guard !needle.isEmpty else {
            return Array(allItems.prefix(40))
        }
        let matches = allItems.filter { item in
            item.title.lowercased().contains(needle)
                || (item.hint?.lowercased().contains(needle) ?? false)
                || item.group.lowercased().contains(needle)
        }
        // Un titre qui *commence* par la saisie passe devant : « term » trouve
        // « Terminal » avant « Mon terminal perso ».
        let sorted = matches.sorted { left, right in
            let leftStarts = left.title.lowercased().hasPrefix(needle)
            let rightStarts = right.title.lowercased().hasPrefix(needle)
            return leftStarts && !rightStarts
        }
        return Array(sorted.prefix(40))
    }

    private static func groupTitle(for destination: Destination) -> String? {
        for group in Destination.groups where group.items.contains(destination) {
            return group.title
        }
        return Destination.primary.contains(destination) ? "Onglet principal" : nil
    }

    // MARK: - Chargement

    private func load() async {
        guard let client = session.client else { return }
        let loadedHosts: [Host]? = try? await client.get("/hosts")
        let loadedContainers: [Container]? = try? await client.get("/containers")
        let loadedServices: [WebService]? = try? await client.get("/services")
        hosts = loadedHosts ?? []
        containers = loadedContainers ?? []
        services = loadedServices ?? []
    }
}

/// Une entrée de la palette : un écran, une machine, un conteneur, un service.
fileprivate struct PaletteItem: Identifiable {
    let id: String
    let title: String
    let hint: String?
    let group: String
    let symbol: String
    var status: Color?
    var route: PaletteRoute?
    var url: URL?
}

/// Un groupe d'entrées, dans l'ordre d'affichage de la palette.
fileprivate struct PaletteSection: Identifiable {
    let group: String
    let items: [PaletteItem]
    var id: String { group }
}

/// Destination de navigation de la palette.
enum PaletteRoute: Hashable {
    case destination(Destination)
    case host(id: Int, name: String)
    case container(Container)
    case terminal(hostID: Int, hostName: String)
}

private struct PaletteRowContent: View {
    let item: PaletteItem

    var body: some View {
        HStack(spacing: 10) {
            Image(systemName: item.symbol)
                .foregroundStyle(.secondary)
                .imageScale(.small)
                .frame(width: 22)
            VStack(alignment: .leading, spacing: 1) {
                Text(item.title)
                    .foregroundStyle(.primary)
                    .lineLimit(1)
                if let hint = item.hint, !hint.isEmpty {
                    Text(hint)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .truncationMode(.middle)
                }
            }
            Spacer(minLength: 6)
            if let status = item.status {
                Circle()
                    .fill(status)
                    .frame(width: 8, height: 8)
            }
        }
        .padding(.vertical, 1)
        .contentShape(Rectangle())
    }
}

// MARK: - Bouton de la barre de navigation

/// Branche la loupe de la palette sur la barre de navigation d'un écran.
extension View {
    func commandPalette() -> some View {
        modifier(CommandPaletteModifier())
    }
}

private struct CommandPaletteModifier: ViewModifier {
    @State private var showsPalette = false

    func body(content: Content) -> some View {
        content
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    Button("Rechercher", systemImage: "magnifyingglass") {
                        showsPalette = true
                    }
                }
            }
            .sheet(isPresented: $showsPalette) {
                CommandPaletteView()
            }
    }
}
