import SwiftUI

/// Cloud public : ce qui est stocké au dehors, et ce que ça coûte.
///
/// Deux choses comptent ici et ne se voient nulle part ailleurs : la dépense du
/// mois, qui ne prévient pas quand elle dérive, et la volumétrie du stockage
/// objet, dont la pente dit dans combien de temps un seuil sera franchi.
struct CloudView: View {
    @Environment(SessionStore.self) private var session

    @State private var state: Loadable<CloudOverview> = .idle
    @State private var tab: CloudTab = .resources
    @State private var search = ""
    @State private var runner = ActionRunner()
    @State private var isAdding = false
    @State private var editing: CloudAccount?

    var body: some View {
        List {
            if let error = state.error, state.value != nil {
                InlineErrorBanner(error: error) { Task { await load() } }
                    .listRowBackground(Color.clear)
            }

            if let overview = state.value {
                if overview.accounts.isEmpty {
                    Section {
                        EmptyState(
                            title: "Aucun compte",
                            message: "Rattache un projet de cloud public pour suivre sa dépense et la volumétrie de son stockage objet depuis MBA.\n\nIl faut des clés d'API OVH : la sonde du formulaire dit tout de suite si elles répondent et quels projets elles ouvrent.",
                            symbol: "cloud",
                            actionTitle: "Ajouter un compte",
                            action: { isAdding = true })
                            .listRowBackground(Color.clear)
                    }
                } else {
                    summarySection(overview)
                    switch tab {
                    case .resources: resourcesTab(overview)
                    case .accounts: accountsTab(overview)
                    }
                }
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
        .navigationTitle("Cloud public")
        .searchable(text: $search, prompt: "Ressource, région, compte")
        .refreshable { await load() }
        .task { await load() }
        .toolbar {
            ToolbarItem(placement: .topBarTrailing) {
                Button("Nouveau compte", systemImage: "plus") { isAdding = true }
            }
        }
        .sheet(isPresented: $isAdding) {
            AccountEditorView(account: nil) { await load() }
        }
        .sheet(item: $editing) { account in
            AccountEditorView(account: account) { await load() }
        }
        .navigationDestination(for: CloudResource.self) { resource in
            ResourceDetailView(resource: resource, currency: currency(for: resource))
        }
        .actionResult(runner)
    }

    /// La devise du compte dont dépend la ressource : chaque fournisseur
    /// facture dans la sienne.
    private func currency(for resource: CloudResource) -> String {
        state.value?.accounts.first { $0.id == resource.accountID }?.currency
            ?? state.value?.summary.currency
            ?? "EUR"
    }

    // MARK: - Synthèse

    private func summarySection(_ overview: CloudOverview) -> some View {
        let summary = overview.summary
        let overrun = summary.costForecast > 0 && summary.costForecast > summary.costCurrent * 1.5
        let watched = overview.resources.filter { $0.daysToQuota != nil }
            .min { ($0.daysToQuota ?? .infinity) < ($1.daysToQuota ?? .infinity) }

        return Section {
            VStack(spacing: Metrics.spacing) {
                LazyVGrid(columns: [GridItem(.flexible(), spacing: 10),
                                    GridItem(.flexible(), spacing: 10)], spacing: 10) {
                    StatTile(value: Format.money(summary.costCurrent, currency: summary.currency),
                             label: "Dépense du mois", symbol: "eurosign.circle",
                             tint: summary.costCurrent > 0 ? .primary : Palette.idle)
                    StatTile(value: Format.money(summary.costForecast, currency: summary.currency),
                             label: "Projection", symbol: "chart.line.uptrend.xyaxis",
                             tint: overrun ? Palette.warn : .primary)
                    StatTile(value: Format.bytes(summary.storedBytes), label: "Stocké",
                             symbol: "externaldrive.badge.icloud",
                             trailing: "\(summary.buckets) buckets")
                    StatTile(value: "\(summary.accountsOnline)", label: "Comptes joignables",
                             symbol: "cloud",
                             tint: summary.accountsOnline == summary.accounts
                                 ? Palette.ok : Palette.warn,
                             trailing: "/ \(summary.accounts)")
                }

                if let watched, let days = watched.daysToQuota {
                    // Une pente sur un stockage objet est la seule alerte qui
                    // arrive avec des semaines d'avance : autant la montrer.
                    Label("« \(watched.name) » atteint son seuil dans \(Format.number(days, digits: 0)) jours au rythme actuel.",
                          systemImage: "exclamationmark.triangle.fill")
                        .font(.caption)
                        .foregroundStyle(days < 30 ? Palette.danger : Palette.warn)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
                if summary.linkedPBS > 0 {
                    Label("\(Format.plural(summary.linkedPBS, "bucket")) sert\(summary.linkedPBS > 1 ? "vent" : "") de dépôt à un PBS.",
                          systemImage: "externaldrive.badge.timemachine")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }

                Picker("Vue", selection: $tab) {
                    ForEach(CloudTab.allCases) { Text($0.label).tag($0) }
                }
                .pickerStyle(.segmented)
            }
            .listRowInsets(EdgeInsets(top: 8, leading: 16, bottom: 4, trailing: 16))
        }
        .listRowBackground(Color.clear)
    }

    // MARK: - Ressources

    @ViewBuilder
    private func resourcesTab(_ overview: CloudOverview) -> some View {
        let visible = overview.resources.filter { $0.matches(normalizedSearch) }
        if visible.isEmpty {
            Section {
                EmptyState(
                    title: overview.resources.isEmpty ? "Aucune ressource" : "Aucun résultat",
                    message: overview.resources.isEmpty
                        ? "Synchronise un compte pour relever ses buckets, ses instances et ses volumes."
                        : "Aucune ressource ne correspond à « \(search) ».",
                    symbol: "cube")
                    .listRowBackground(Color.clear)
            }
        } else {
            // On regroupe par libellé, pas par `kind` : « bucket » et
            // « container » désignent le même stockage objet selon le
            // fournisseur, et deux sections du même nom n'auraient aucun sens.
            let grouped = Dictionary(grouping: visible.filter { !$0.isGone }, by: \.kindLabel)
            ForEach(grouped.keys.sorted(), id: \.self) { label in
                let resources = (grouped[label] ?? []).sorted {
                    ($0.sizeBytes ?? 0) > ($1.sizeBytes ?? 0)
                }
                Section("\(label) · \(resources.count)") {
                    ForEach(resources) { resource in
                        NavigationLink(value: resource) {
                            ResourceRow(resource: resource)
                        }
                    }
                }
            }

            let gone = visible.filter(\.isGone)
            if !gone.isEmpty {
                Section {
                    ForEach(gone) { resource in
                        NavigationLink(value: resource) {
                            ResourceRow(resource: resource)
                        }
                    }
                } header: {
                    Text("Disparues · \(gone.count)")
                } footer: {
                    Text("Ces ressources n'existent plus chez le fournisseur. Leur historique est conservé ici.")
                }
            }
        }
    }

    // MARK: - Comptes

    @ViewBuilder
    private func accountsTab(_ overview: CloudOverview) -> some View {
        Section {
            Button {
                syncAll(overview.accounts)
            } label: {
                Label("Synchroniser tous les comptes", systemImage: "arrow.triangle.2.circlepath")
            }
            Button {
                relinkPBS()
            } label: {
                Label("Re-détecter les datastores PBS", systemImage: "externaldrive.badge.timemachine")
            }
        } header: {
            Text("Actions")
        } footer: {
            Text("La détection PBS rapproche les buckets des datastores de sauvegarde : un lien posé à la main n'est jamais écrasé.")
        }

        Section {
            ForEach(overview.accounts) { account in
                AccountRow(account: account,
                           resources: overview.resources.filter { $0.accountID == account.id }.count)
                    .contentShape(.rect)
                    .onTapGesture { editing = account }
                    .swipeActions(edge: .leading) {
                        Button("Synchroniser", systemImage: "arrow.triangle.2.circlepath") {
                            sync(account)
                        }
                        .tint(.accentColor)
                        Button("Modifier", systemImage: "pencil") {
                            editing = account
                        }
                        .tint(Palette.warn)
                    }
                    .swipeActions(edge: .trailing) {
                        Button("Supprimer", systemImage: "trash", role: .destructive) {
                            confirmDelete(account, resources: overview.resources
                                .filter { $0.accountID == account.id }.count)
                        }
                    }
            }
        } footer: {
            Text("Une synchronisation interroge l'API du fournisseur : elle relève la volumétrie, la dépense du mois et l'inventaire des ressources. Touche un compte pour le modifier.")
        }
    }

    // MARK: - Actions

    private func sync(_ account: CloudAccount) {
        guard !account.needsProject else {
            // Sans projet, la synchronisation est refusée par le serveur :
            // autant emmener directement là où on le choisit.
            editing = account
            return
        }
        Task {
            await runner.run("Synchronisation de « \(account.name) »") { [client = session.client] in
                guard let client else { return nil }
                let result: CloudSyncResult = try await client.post("/cloud/accounts/\(account.id)/sync")
                return result.report
            }
            await load()
        }
    }

    private func syncAll(_ accounts: [CloudAccount]) {
        guard !accounts.isEmpty else { return }
        Task {
            // Une requête par compte, dans l'ordre : le fournisseur limite les
            // appels, et un compte en échec ne doit pas emporter les autres.
            await runner.run("Synchronisation de tous les comptes") { [client = session.client] in
                guard let client else { return nil }
                var lines: [String] = []
                var failures = 0
                for account in accounts {
                    guard !account.needsProject else {
                        lines.append("\(account.name) — aucun projet sélectionné")
                        failures += 1
                        continue
                    }
                    do {
                        let result: CloudSyncResult = try await client.post(
                            "/cloud/accounts/\(account.id)/sync")
                        lines.append("\(account.name) — \(Format.plural(result.resources, "ressource"))"
                                     + (result.errors.isEmpty ? "" : " (\(result.errors.count) avertissement(s))"))
                    } catch let error as APIError {
                        lines.append("\(account.name) — \(error.message)")
                        failures += 1
                    }
                }
                let header = failures == 0
                    ? "Tous les comptes ont répondu."
                    : "\(failures) compte(s) en échec."
                return ([header] + lines).joined(separator: "\n")
            }
            await load()
        }
    }

    private func relinkPBS() {
        Task {
            await runner.run("Détection des datastores PBS") { [client = session.client] in
                guard let client else { return nil }
                let result: CloudLinkPBSResult = try await client.post("/cloud/link-pbs")
                return result.report
            }
            await load()
        }
    }

    private func confirmDelete(_ account: CloudAccount, resources: Int) {
        runner.confirm(
            "Supprimer « \(account.name) » ?",
            message: resources > 0
                ? "Le compte et ses \(Format.plural(resources, "ressource")) relevées sortent de MBA, avec leur historique de volumétrie. Rien n'est supprimé chez le fournisseur : les buckets et les instances continuent d'exister (et d'être facturés)."
                : "Le compte sort de MBA. Rien n'est supprimé chez le fournisseur.",
            confirmLabel: "Supprimer"
        ) { [client = session.client] in
            guard let client else { return nil }
            try await client.delete("/cloud/accounts/\(account.id)")
            return "Compte supprimé."
        }
        Task {
            try? await Task.sleep(for: .seconds(2))
            await load()
        }
    }

    // MARK: - Données

    private var normalizedSearch: String {
        search.trimmingCharacters(in: .whitespaces).lowercased()
    }

    private func load() async {
        guard let client = session.client else { return }
        state.begin()
        do {
            state = .loaded(try await client.get("/cloud"))
        } catch let error as APIError {
            if error.kind == .unauthorized { session.handleUnauthorized() }
            if !error.isCancellation { state = .failed(error) }
        } catch {
            state = .failed(APIError.transport(error))
        }
    }
}

enum CloudTab: String, CaseIterable, Identifiable {
    case resources, accounts

    var id: String { rawValue }

    var label: String {
        switch self {
        case .resources: "Ressources"
        case .accounts: "Comptes"
        }
    }
}

// MARK: - Lignes

private struct ResourceRow: View {
    let resource: CloudResource

    var body: some View {
        HStack(spacing: 10) {
            Image(systemName: resource.symbol)
                .foregroundStyle(resource.isGone ? Palette.idle : .secondary)
                .imageScale(.small)
                .frame(width: 22)

            VStack(alignment: .leading, spacing: 3) {
                Text(resource.name)
                    .font(.subheadline)
                    .lineLimit(1)
                    .truncationMode(.middle)
                Text([resource.region, resource.accountName]
                    .compactMap { $0 }.joined(separator: " · "))
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)

                HStack(spacing: 5) {
                    if resource.isBackupStore {
                        StatusBadge(text: "dépôt PBS", color: Palette.ok,
                                    symbol: "externaldrive.badge.timemachine")
                    }
                    if let days = resource.daysToQuota {
                        StatusBadge(text: "seuil dans \(Format.number(days, digits: 0)) j",
                                    color: days < 30 ? Palette.danger : Palette.warn,
                                    symbol: "gauge.with.dots.needle.67percent")
                    } else if let label = resource.trend.label {
                        TagChip(text: label,
                                symbol: resource.trend.isGrowing
                                    ? "arrow.up.right" : "arrow.down.right")
                    }
                    if resource.isGone {
                        StatusBadge(text: "disparue", color: Palette.idle)
                    }
                }
            }

            Spacer(minLength: 4)

            VStack(alignment: .trailing, spacing: 2) {
                Text(Format.bytes(resource.sizeBytes))
                    .font(.caption.monospacedDigit())
                if let objects = resource.objects, objects > 0 {
                    Text("\(Format.integer(Int(objects))) objets")
                        .font(.caption2)
                        .foregroundStyle(.tertiary)
                }
            }
        }
        .padding(.vertical, 2)
        .opacity(resource.isGone ? 0.55 : 1)
        .accessibilityElement(children: .combine)
    }
}

private struct AccountRow: View {
    let account: CloudAccount
    let resources: Int

    var body: some View {
        HStack(spacing: 10) {
            Image(systemName: "cloud")
                .foregroundStyle(account.isOnline ? Palette.ok : Palette.danger)
                .imageScale(.small)
                .frame(width: 22)

            VStack(alignment: .leading, spacing: 3) {
                Text(account.name)
                    .font(.subheadline)
                    .lineLimit(1)
                Text([account.provider.uppercased(), account.endpoint, account.credentialName]
                    .compactMap { $0 }.joined(separator: " · "))
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)

                HStack(spacing: 5) {
                    StatusBadge(text: account.isOnline ? "joignable" : "muet",
                                color: account.isOnline ? Palette.ok : Palette.danger)
                    if account.needsProject {
                        StatusBadge(text: "aucun projet", color: Palette.warn,
                                    symbol: "exclamationmark.triangle.fill")
                    }
                    TagChip(text: "\(resources) ressources")
                }

                if let error = account.lastError, !error.isEmpty {
                    Text(error)
                        .font(.caption2)
                        .foregroundStyle(Palette.danger)
                        .lineLimit(2)
                }
            }

            Spacer(minLength: 4)

            VStack(alignment: .trailing, spacing: 2) {
                if let cost = account.costCurrent {
                    Text(Format.money(cost, currency: account.currency))
                        .font(.caption.monospacedDigit())
                }
                Text(Format.ago(account.lastSync))
                    .font(.caption2)
                    .foregroundStyle(.tertiary)
            }
        }
        .padding(.vertical, 2)
        .opacity(account.enabled ? 1 : 0.55)
        .accessibilityElement(children: .combine)
    }
}

// MARK: - Fiche

private struct ResourceDetailView: View {
    let resource: CloudResource
    /// La devise du fournisseur de ce bucket : afficher un coût OVH en dollars
    /// n'apprendrait rien.
    var currency: String = "EUR"

    @Environment(SessionStore.self) private var session

    @State private var detail: Loadable<CloudResourceDetail> = .idle
    @State private var days = 30
    @State private var quotaTio = ""
    @State private var notes = ""
    @State private var linkRef = ""
    @State private var hostID: Int?
    @State private var pbsHosts: [Host] = []
    @State private var runner = ActionRunner()

    var body: some View {
        ScrollView {
            LazyVStack(alignment: .leading, spacing: Metrics.sectionSpacing) {
                overview
                historySection
                editSection
                identitySection
            }
            .padding(.horizontal)
            .padding(.bottom, Metrics.sectionSpacing)
        }
        .background(Color(.systemGroupedBackground))
        .navigationTitle(resource.name)
        .navigationBarTitleDisplayMode(.inline)
        .refreshable { await load() }
        .task { await loadHosts() }
        // La plage fait partie de la requête : changer de période relit
        // l'historique au lieu de recalculer sur les points déjà reçus.
        .task(id: days) { await load() }
        .actionResult(runner)
    }

    private var current: CloudResource { detail.value?.resource ?? resource }

    private var overview: some View {
        SectionBox {
            VStack(spacing: Metrics.spacing) {
                LazyVGrid(columns: [GridItem(.flexible(), spacing: 10),
                                    GridItem(.flexible(), spacing: 10)], spacing: 10) {
                    StatTile(value: Format.bytes(current.sizeBytes), label: "Volumétrie",
                             symbol: "externaldrive")
                    StatTile(value: current.objects.map { Format.integer(Int($0)) }
                                ?? Format.placeholder,
                             label: "Objets", symbol: "doc.on.doc")
                    if let trend = detail.value?.trend7d, let label = trend.label {
                        StatTile(value: label, label: "Croissance (7 j)",
                                 symbol: trend.isGrowing ? "arrow.up.right" : "arrow.down.right",
                                 tint: trend.isGrowing ? Palette.warn : Palette.ok)
                    }
                    if let price = current.priceMonth, price > 0 {
                        StatTile(value: Format.money(price, currency: currency),
                                 label: "Coût mensuel", symbol: "eurosign.circle")
                    }
                }

                if let hardware = current.hardwareSummary {
                    Label(hardware, systemImage: "cpu")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }

                if let percent = current.quotaPercent {
                    MetricBar(title: "Seuil de surveillance", value: percent,
                              detail: "\(Format.bytes(current.sizeBytes)) / \(Format.bytes(current.quotaBytes))")
                }
                if let days = current.daysToQuota {
                    Label("Au rythme actuel, le seuil est atteint dans \(Format.number(days, digits: 0)) jours.",
                          systemImage: "calendar.badge.exclamationmark")
                        .font(.caption)
                        .foregroundStyle(days < 30 ? Palette.danger : Palette.warn)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
                if current.isBackupStore {
                    Label("Ce bucket sert de dépôt au datastore « \(current.linkRef ?? "?") »\(current.pbsName.map { " sur \($0)" } ?? "").",
                          systemImage: "externaldrive.badge.timemachine")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
            }
        }
    }

    /// Deux courbes plutôt qu'une : des téraoctets et un nombre d'objets sur la
    /// même échelle écraseraient la seconde contre l'axe.
    @ViewBuilder
    private var historySection: some View {
        let stored = detail.value?.storagePoints ?? []
        let objects = detail.value?.objectPoints ?? []
        // La pente affichée suit la période choisie : une croissance calculée
        // sur 7 jours ne dit rien d'une courbe étalée sur un an.
        let growth = days <= 7 ? detail.value?.trend7d : detail.value?.trend30d

        SectionBox("Volumétrie", symbol: "chart.xyaxis.line") {
            VStack(alignment: .leading, spacing: 12) {
                Picker("Période", selection: $days) {
                    ForEach(CloudRange.allCases) { Text($0.label).tag($0.days) }
                }
                .pickerStyle(.segmented)

                if stored.count < 2 && objects.count < 2 {
                    Text("Pas encore assez de relevés sur cette période — la courbe se remplit à chaque synchronisation.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                } else {
                    MetricChart(title: "Volume stocké",
                                formatter: { Format.bytes($0) },
                                series: [("Volume", stored, Color.accentColor)])
                    MetricChart(title: "Objets",
                                formatter: { Format.number($0, digits: 0) },
                                series: [("Objets", objects, Palette.warn)])
                    HStack {
                        Text(Format.bytes(stored.map(\.value).min()))
                        Spacer()
                        if let label = growth?.label {
                            Text("\(CloudRange.label(for: days)) : \(label)")
                        }
                        Spacer()
                        Text(Format.bytes(stored.map(\.value).max()))
                    }
                    .font(.caption2.monospacedDigit())
                    .foregroundStyle(.secondary)
                }
            }
        }
    }

    // MARK: - Ce que l'exploitant sait

    /// Seuil de surveillance, dépôt PBS adossé, notes : les trois choses que le
    /// fournisseur ignore et que seule la console peut porter.
    private var editSection: some View {
        SectionBox("Fiche", symbol: "square.and.pencil") {
            VStack(alignment: .leading, spacing: 12) {
                VStack(alignment: .leading, spacing: 4) {
                    Text("Seuil de surveillance (Tio)")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    TextField("ex. 5", text: $quotaTio)
                        .keyboardType(.decimalPad)
                        .textFieldStyle(.roundedBorder)
                    Text("Au-delà, un évènement est journalisé et la notification « Seuil de stockage cloud dépassé » part si elle est activée. Vide = aucun seuil.")
                        .font(.caption2)
                        .foregroundStyle(.tertiary)
                        .fixedSize(horizontal: false, vertical: true)
                }

                VStack(alignment: .leading, spacing: 4) {
                    Text("Datastore PBS adossé")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    Picker("Machine PBS", selection: $hostID) {
                        Text("— aucune —").tag(Int?.none)
                        ForEach(pbsHosts) { host in
                            Text(host.name).tag(Int?.some(host.id))
                        }
                    }
                    .labelsHidden()
                    TextField("Référence du datastore", text: $linkRef)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                        .font(.callout.monospaced())
                        .textFieldStyle(.roundedBorder)
                    Text("Un lien posé à la main n'est plus remplacé par la détection automatique : c'est lui qui fait foi.")
                        .font(.caption2)
                        .foregroundStyle(.tertiary)
                        .fixedSize(horizontal: false, vertical: true)
                }

                VStack(alignment: .leading, spacing: 4) {
                    Text("Notes")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    TextField("À quoi sert ce bucket", text: $notes, axis: .vertical)
                        .lineLimit(2...5)
                        .textFieldStyle(.roundedBorder)
                }

                Button {
                    save()
                } label: {
                    Label("Enregistrer la fiche", systemImage: "checkmark.circle")
                        .frame(maxWidth: .infinity)
                }
                .buttonStyle(.borderedProminent)
            }
        }
    }

    private var identitySection: some View {
        SectionBox("Identité", symbol: "info.circle") {
            VStack(spacing: 10) {
                LabeledValue(label: "Type", value: current.kindLabel)
                LabeledValue(label: "Région", value: current.region)
                LabeledValue(label: "Compte", value: current.accountName)
                LabeledValue(label: "Identifiant", value: current.extID, monospaced: true)
                LabeledValue(label: "État", value: current.status)
                LabeledValue(label: "Vue pour la première fois",
                             value: Format.fullDate(current.firstSeen))
                LabeledValue(label: "Dernier relevé", value: Format.ago(current.lastSeen))
                if let notes = current.notes, !notes.isEmpty {
                    Divider()
                    Text(notes)
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
            }
        }
    }

    // MARK: - Réseau

    private func load() async {
        guard let client = session.client else { return }
        detail.begin()
        do {
            let loaded: CloudResourceDetail = try await client.get(
                "/cloud/resources/\(resource.id)", query: ["days": String(days)])
            detail = .loaded(loaded)
            prefill(loaded.resource)
        } catch let error as APIError {
            if !error.isCancellation { detail = .failed(error) }
        } catch {
            detail = .failed(APIError.transport(error))
        }
    }

    private func loadHosts() async {
        guard let client = session.client else { return }
        // Seuls les PBS peuvent adosser un bucket : la liste complète des
        // machines ne ferait qu'allonger le sélecteur.
        let all: [Host] = (try? await client.get("/hosts")) ?? []
        pbsHosts = all.filter { $0.kind == .pbs }
    }

    /// Les champs de la fiche sont remplis une fois, à partir de la ressource
    /// telle que le serveur la rend : les re-remplir à chaque changement de
    /// période écraserait une saisie en cours.
    private func prefill(_ resource: CloudResource) {
        guard quotaTio.isEmpty, notes.isEmpty, linkRef.isEmpty, hostID == nil else { return }
        // En Tio : personne ne raisonne en octets pour un seuil de stockage objet.
        if let quota = resource.quotaBytes {
            quotaTio = Format.number(quota / pow(1024, 4), digits: 2)
        }
        notes = resource.notes ?? ""
        linkRef = resource.linkRef ?? ""
        hostID = resource.hostID
    }

    private func save() {
        let resourceID = resource.id
        let quotaInput = quotaTio
        let notesInput = notes
        let linkInput = linkRef
        let hostInput = hostID
        let client = session.client
        Task {
            await runner.run("Fiche du bucket") {
                guard let client else { return nil }
                // Un champ vidé doit être effacé côté serveur : `null` explicite
                // plutôt qu'une absence de clé, qui laisserait l'ancienne valeur.
                let trimmedQuota = quotaInput.trimmingCharacters(in: .whitespaces)
                    .replacingOccurrences(of: ",", with: ".")
                let quotaBytes = Double(trimmedQuota).map { $0 * pow(1024, 4) }
                let trimmedNotes = notesInput.trimmingCharacters(in: .whitespacesAndNewlines)
                let trimmedLink = linkInput.trimmingCharacters(in: .whitespaces)

                let body: [String: JSONValue] = [
                    "quota_bytes": quotaBytes.map(JSONValue.number) ?? .null,
                    "notes": trimmedNotes.isEmpty ? .null : .string(trimmedNotes),
                    "host_id": hostInput.map { JSONValue.number(Double($0)) } ?? .null,
                    "link_ref": trimmedLink.isEmpty ? .null : .string(trimmedLink),
                ]
                let _: JSONValue = try await client.patch("/cloud/resources/\(resourceID)",
                                                          body: body)
                return "Fiche enregistrée."
            }
        }
    }
}

/// Les périodes proposées par la fiche d'un bucket.
enum CloudRange: Int, CaseIterable, Identifiable, Sendable {
    case week = 7, month = 30, quarter = 90, year = 365

    var id: Int { rawValue }
    var days: Int { rawValue }

    var label: String {
        switch self {
        case .week: "7 j"
        case .month: "30 j"
        case .quarter: "90 j"
        case .year: "365 j"
        }
    }

    static func label(for days: Int) -> String {
        CloudRange(rawValue: days)?.label ?? "\(days) j"
    }
}
