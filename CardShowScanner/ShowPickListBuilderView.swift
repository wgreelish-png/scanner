import SwiftUI
import UIKit

@MainActor struct ShowPickListBuilderView: View {
    @Environment(\.dismiss) private var dismiss
    @Environment(\.scenePhase) private var scenePhase
    @FocusState private var focusedField: Field?
    @State private var provider: any ShowPickInventoryProviding
    private let store: ShowPickListStore
    private let onCreated: (ShowPickList) -> Void

    @State private var name = ""
    @State private var openedAt = Date.now
    @State private var filters = Filters()
    @State private var requestedReview: Filters?
    @State private var filterError: String?
    @State private var stock: WebsiteStock?
    @State private var review: Matches?
    @State private var selection = Selection()
    @State private var selectionScope: Set<ShowPickListRowID> = []
    @State private var locationLimit = 20
    @State private var rowLimits: [Int: Int] = [:]
    @State private var showingSets = false
    @State private var editingRow: ShowPickListStockRow?
    @State private var showingSignIn = false
    @State private var started = false
    @State private var loadTask: Task<Void, Never>?
    @State private var loadID: UUID?
    @State private var previousIdleTimerSetting: Bool?
    @State private var progress: (completed: Int, total: Int)?
    @State private var loadError: String?
    @State private var needsSignIn = false
    @State private var isCreating = false
    @State private var saveError: String?

    init(store: ShowPickListStore = .shared, provider: (any ShowPickInventoryProviding)? = nil,
         onCreated: @escaping (ShowPickList) -> Void) {
        self.store = store
        self.onCreated = onCreated
        _provider = State(initialValue: provider ?? CardShowInventoryWebsiteClient())
    }

    private enum Field: Hashable { case name, minimumPrice, maximumPrice }

    private struct Filters: Equatable, Sendable {
        var game: String?
        var set: ShowPickListSet?
        var minimumPrice = ""
        var maximumPrice = ""
    }

    private struct WebsiteStock: Sendable {
        let catalog: ShowPickListCatalog
        let rowCount: Int
        let copyCount: Int
        let titles: [Int: String]
        let games: [String]
        let sets: [ShowPickListSet]
        let locations: [CardShowInventoryLocation]
        let reportsSeparateCustomStock: Bool

        init?(_ snapshots: [CardShowInventorySnapshot]) {
            let catalog = ShowPickListCatalog(snapshots: snapshots)
            self.catalog = catalog
            games = catalog.games()
            guard !Task.isCancelled else { return nil }
            sets = catalog.sets()
            reportsSeparateCustomStock = snapshots.contains(where: \.reportsSeparateCustomStock)
            var rows = 0, copies = 0
            for snapshot in snapshots {
                guard !Task.isCancelled else { return nil }
                for row in snapshot.rows where row.quantity > 0 {
                    rows += 1
                    copies += row.quantity
                }
            }
            rowCount = rows
            copyCount = copies
            let locations = catalog.locations
            self.locations = locations
            let duplicates = Dictionary(grouping: locations) { $0.name.lowercased() }
            titles = Dictionary(locations.map { location in
                let name = location.name
                return (location.id, (duplicates[name.lowercased()]?.count ?? 0) > 1 ? "\(name) (#\(location.id))" : name)
            }, uniquingKeysWith: { first, _ in first })
        }
    }

    private struct LocationGroup: Identifiable, Sendable {
        let location: CardShowInventoryLocation
        let title: String
        let rows: [ShowPickListStockRow]
        var id: Int { location.id }
    }

    private struct Matches: Sendable {
        let filters: Filters
        let groups: [LocationGroup]
        let rowIDs: Set<ShowPickListRowID>
        let copyCount: Int

        init(filters: Filters, rows: [ShowPickListStockRow], stock: WebsiteStock) {
            self.filters = filters
            var ids: Set<ShowPickListRowID> = []
            var copies = 0
            var byLocation: [Int: [ShowPickListStockRow]] = [:]
            ids.reserveCapacity(rows.count)
            for row in rows {
                ids.insert(row.id)
                copies += row.quantity
                byLocation[row.location.id, default: []].append(row)
            }
            rowIDs = ids
            copyCount = copies
            groups = stock.locations.compactMap { location in
                guard let rows = byLocation[location.id] else { return nil }
                return LocationGroup(location: location, title: stock.titles[location.id] ?? location.name, rows: rows)
            }
        }
    }

    /// Treat a bulk pick as a default plus individual edits so selecting all is immediate.
    private struct Selection: Sendable {
        private var includesAll = false
        private var edits: [ShowPickListRowID: Int] = [:]
        private(set) var rowCount = 0
        private(set) var copyCount = 0

        func quantity(for row: ShowPickListStockRow) -> Int {
            edits[row.id] ?? (includesAll ? row.quantity : 0)
        }

        mutating func set(_ quantity: Int, for row: ShowPickListStockRow) {
            guard (0...row.quantity).contains(quantity) else { return }
            let old = self.quantity(for: row)
            guard old != quantity else { return }
            copyCount += quantity - old
            rowCount += (quantity > 0 ? 1 : 0) - (old > 0 ? 1 : 0)
            edits[row.id] = quantity == (includesAll ? row.quantity : 0) ? nil : quantity
        }

        init(all matches: Matches? = nil) {
            guard let matches else { return }
            includesAll = true
            rowCount = matches.rowIDs.count
            copyCount = matches.copyCount
        }

        func retained(from previousIDs: Set<ShowPickListRowID>, for current: Matches) -> Selection {
            guard copyCount > 0 else { return Selection() }
            var result = Selection(all: includesAll && current.rowIDs.isSubset(of: previousIDs) ? current : nil)
            for group in current.groups {
                if Task.isCancelled { return Selection() }
                for row in group.rows where previousIDs.contains(row.id) {
                    result.set(quantity(for: row), for: row)
                }
            }
            return result
        }
    }

    private var currentMatches: Matches? {
        guard requestedReview == filters, review?.filters == filters else { return nil }
        return review
    }

    var body: some View {
        List {
            websiteSection
            if let stock, stock.rowCount > 0 {
                filtersSection(stock)
                if let matches = currentMatches { matchSections(matches) }
            }
        }
        .navigationTitle("New Pick List")
        .navigationBarTitleDisplayMode(.inline)
        .scrollDismissesKeyboard(.interactively)
        .safeAreaInset(edge: .bottom, spacing: 0) { createActions }
        .toolbar {
            ToolbarItem(placement: .cancellationAction) {
                Button("Cancel") { dismiss() }.disabled(isCreating)
                    .accessibilityIdentifier("showPickList.builder.cancel")
            }
            ToolbarItemGroup(placement: .keyboard) {
                Spacer()
                Button("Done") { focusedField = nil }
                    .accessibilityIdentifier("showPickList.builder.keyboardDone")
            }
        }
        .interactiveDismissDisabled(isCreating)
        .sheet(isPresented: $showingSets) {
            PickListSetPicker(sets: stock?.sets ?? [], game: filters.game, selected: $filters.set)
        }
        .sheet(item: $editingRow) { row in
            PickListPlannedQuantityEditor(row: row, selectedQuantity: selection.quantity(for: row)) { quantity in
                guard currentMatches?.rowIDs.contains(row.id) == true else { return }
                selection.set(quantity, for: row)
            }
        }
        .fullScreenCover(isPresented: $showingSignIn, onDismiss: loadWebsiteStock) {
            TCGTrackingConnectionView(continueTitle: "Return to Pick List") { showingSignIn = false }
        }
        .task {
            guard !started else { return }
            started = true
            loadWebsiteStock()
        }
        .task(id: requestedReview) { await prepareReview() }
        .onChange(of: filters) { _, _ in
            requestedReview = nil
            review = nil
            filterError = nil
            locationLimit = 20
            rowLimits.removeAll()
        }
        .onDisappear { cancelLoad() }
        .onChange(of: scenePhase) { _, phase in
            switch phase {
            case .active:
                if loadID != nil { disableIdleTimerForLoad() }
            case .background: cancelLoad()
            default: restoreIdleTimer()
            }
        }
        .failureAlert($saveError)
    }

    private var websiteSection: some View {
        Section {
            if let stock {
                Text("\(copies(stock.copyCount)) in \(stockRows(stock.rowCount)) across \(locations(stock.locations.count, activeWebsite: true))")
                    .accessibilityIdentifier("showPickList.builder.coverage")
                if stock.reportsSeparateCustomStock {
                    Text("TCGTracking also reported custom stock. This checklist covers catalog cards only.")
                        .foregroundStyle(.secondary)
                        .accessibilityIdentifier("showPickList.builder.customStock")
                }
                if stock.rowCount == 0 {
                    Text("No available catalog cards were found in the active TCGTracking locations.")
                        .foregroundStyle(.secondary)
                    Button("Reload Website Stock") { loadWebsiteStock() }
                        .accessibilityIdentifier("showPickList.builder.retry")
                }
            } else if let loadError {
                Text(loadError).foregroundStyle(.secondary)
                    .accessibilityIdentifier("showPickList.builder.loadError")
                if needsSignIn {
                    Button("Sign In to TCGTracking") { showingSignIn = true }
                        .accessibilityIdentifier("showPickList.builder.signIn")
                }
                Button("Retry Loading") { loadWebsiteStock() }
                    .accessibilityIdentifier("showPickList.builder.retry")
            } else {
                if let progress, progress.total > 0 {
                    ProgressView(value: Double(progress.completed), total: Double(progress.total)) {
                        Text("Read \(progress.completed.formatted()) of \(progress.total.formatted()) locations")
                    }.accessibilityIdentifier("showPickList.builder.loading")
                } else {
                    ProgressView("Loading website stock…").accessibilityIdentifier("showPickList.builder.loading")
                }
                if loadID != nil { Button("Stop Loading") { cancelLoad() } }
            }
        } header: {
            Text("TCGTracking account stock")
        } footer: {
            Text("Counts catalog cards from every active website location, including locations outside Show Inventory. Website access is read-only. The checklist is saved on this iPhone.")
        }
    }

    private func filtersSection(_ stock: WebsiteStock) -> some View {
        Group {
            Section("Pick list name (optional)") {
                TextField("Name", text: $name, prompt: Text(defaultName))
                    .focused($focusedField, equals: .name)
                    .textInputAutocapitalization(.words)
                    .accessibilityIdentifier("showPickList.builder.name")
            }
            Section {
                Picker("Game", selection: gameSelection) {
                    Text("Any Game").tag(nil as String?)
                    ForEach(stock.games, id: \.self) { game in Text(game).tag(Optional(game)) }
                }.pickerStyle(.menu)
                    .accessibilityIdentifier("showPickList.builder.game")
                Button {
                    focusedField = nil
                    showingSets = true
                } label: {
                    LabeledContent("Set", value: selectedSetTitle)
                }.accessibilityIdentifier("showPickList.builder.set")
                LabeledContent("Minimum USD") {
                    TextField("No minimum", text: $filters.minimumPrice)
                        .keyboardType(.decimalPad).multilineTextAlignment(.trailing).focused($focusedField, equals: .minimumPrice)
                        .accessibilityIdentifier("showPickList.builder.minimumPrice")
                }
                LabeledContent("Maximum USD") {
                    TextField("No maximum", text: $filters.maximumPrice)
                        .keyboardType(.decimalPad).multilineTextAlignment(.trailing).focused($focusedField, equals: .maximumPrice)
                        .accessibilityIdentifier("showPickList.builder.maximumPrice")
                }
                Button("Review Matches", systemImage: "list.bullet.rectangle") {
                    focusedField = nil
                    requestedReview = filters
                }.disabled(requestedReview == filters)
                    .accessibilityIdentifier("showPickList.builder.preview")
                if let filterError {
                    Text(filterError).foregroundStyle(.red)
                        .accessibilityIdentifier("showPickList.builder.filterError")
                } else if requestedReview == filters, currentMatches == nil {
                    ProgressView("Finding matches…")
                }
            } header: {
                Text("Filters")
            } footer: {
                Text("Price bounds use USD market value per copy. Cards without a market quote appear when both price fields are blank.")
            }
        }.disabled(isCreating)
    }

    private var defaultName: String {
        "Pick List · \(openedAt.formatted(.dateTime.month(.abbreviated).day().hour().minute()))"
    }

    private var gameSelection: Binding<String?> {
        Binding(get: { filters.game }, set: { game in
            filters.game = game
            if let game, filters.set?.belongs(to: game) == false { filters.set = nil }
        })
    }

    private var selectedSetTitle: String {
        guard let set = filters.set else { return "Any Set" }
        return filters.game == nil ? "\(set.name) · \(set.game)" : set.name
    }

    @ViewBuilder private func matchSections(_ matches: Matches) -> some View {
        Section("Matching cards") {
            Text("\(copies(matches.copyCount)) in \(stockRows(matches.rowIDs.count)) across \(locations(matches.groups.count))")
                .accessibilityIdentifier("showPickList.builder.matches")
            if matches.groups.isEmpty {
                Text("No cards match these filters.").foregroundStyle(.secondary)
            } else {
                Button("Select All Matches") { selection = Selection(all: matches) }
                    .accessibilityIdentifier("showPickList.builder.selectAll")
                if selection.rowCount > 0 {
                    Button("Clear Selection") { selection = Selection() }
                        .accessibilityIdentifier("showPickList.builder.clearSelection")
                }
            }
        }.disabled(isCreating)
        ForEach(matches.groups.prefix(locationLimit)) { group in
            Section {
                let limit = rowLimits[group.id] ?? 40
                ForEach(group.rows.prefix(limit)) { row in stockRow(row) }
                if group.rows.count > limit {
                    Button("Show more cards") { rowLimits[group.id] = limit + 40 }
                        .accessibilityHint("Show more matching cards in \(group.title).")
                        .accessibilityIdentifier("showPickList.builder.moreCards.\(group.id)")
                }
            } header: {
                Text(group.title).accessibilityIdentifier("showPickList.builder.location.\(group.id)")
            }.disabled(isCreating)
        }
        if matches.groups.count > locationLimit {
            Button("Show more locations") { locationLimit += 20 }
                .disabled(isCreating)
                .accessibilityIdentifier("showPickList.builder.moreLocations")
        }
    }

    private func stockRow(_ row: ShowPickListStockRow) -> some View {
        let quantity = selection.quantity(for: row)
        let key = "\(row.location.id).\(row.inventoryID)"
        return VStack(alignment: .leading, spacing: 8) {
            Button {
                selection.set(quantity == 0 ? 1 : 0, for: row)
            } label: {
                HStack(spacing: 12) {
                    VStack(alignment: .leading, spacing: 0) {
                        ShowTransactionCardRow(card: row.card, quantity: row.quantity, quantityTitle: "Available")
                        Text("\(row.card.identity.game) · \(row.card.identity.language)")
                            .font(.caption).foregroundStyle(.secondary)
                    }
                    Image(systemName: quantity == 0 ? "circle" : "checkmark.circle.fill")
                        .font(.title2).foregroundStyle(quantity == 0 ? Color.secondary : Color.accentColor)
                        .accessibilityHidden(true)
                }.contentShape(Rectangle())
            }.buttonStyle(.plain)
                .accessibilityAddTraits(quantity > 0 ? .isSelected : [])
                .accessibilityValue("\(copies(quantity)) selected")
                .accessibilityIdentifier("showPickList.builder.row.\(key)")
            if quantity > 0, row.quantity > 1 {
                Button { editingRow = row } label: {
                    LabeledContent("Quantity to pick", value: quantity.formatted())
                }.buttonStyle(.bordered)
                    .accessibilityIdentifier("showPickList.builder.quantity.\(key)")
            }
        }.padding(.vertical, 4)
    }

    @ViewBuilder private var createActions: some View {
        if currentMatches?.groups.isEmpty == false {
            VStack(spacing: 8) {
                if !store.isLoaded {
                    Text(store.error ?? "Your saved Pick Lists are unavailable.").font(.footnote)
                    Button("Retry Saved Lists") { store.reload() }
                } else {
                    Text("\(copies(selection.copyCount)) selected in \(stockRows(selection.rowCount))")
                        .font(.subheadline).accessibilityIdentifier("showPickList.builder.selection")
                    Button(action: create) {
                        Group {
                            if isCreating { ProgressView().accessibilityLabel("Saving Pick List") }
                            else { Text("Create Pick List") }
                        }.frame(maxWidth: .infinity, minHeight: 32)
                    }.buttonStyle(.borderedProminent)
                        .disabled(isCreating || selection.rowCount == 0)
                        .accessibilityIdentifier("showPickList.builder.create")
                }
            }.padding(.horizontal, 16).padding(.vertical, 10).background(.regularMaterial)
        }
    }

    private func loadWebsiteStock() {
        guard loadID == nil, (stock?.rowCount ?? 0) == 0 else { return }
        let id = UUID()
        loadID = id
        disableIdleTimerForLoad()
        stock = nil
        loadError = nil
        needsSignIn = false
        progress = nil
        loadTask = Task {
            defer {
                if loadID == id {
                    loadID = nil
                    loadTask = nil
                    restoreIdleTimer()
                }
            }
            do {
                let snapshots = try await provider.fetchPickInventory { completed, total in
                    guard loadID == id else { return }
                    progress = (completed, total)
                }
                guard !Task.isCancelled, loadID == id else { return }
                let work = Task.detached(priority: .userInitiated) { WebsiteStock(snapshots) }
                let loaded = await withTaskCancellationHandler { await work.value } onCancel: { work.cancel() }
                guard !Task.isCancelled, loadID == id, let loaded else { return }
                stock = loaded
            } catch {
                guard !Task.isCancelled, loadID == id else { return }
                let failure = error as? CardShowInventoryFailure
                needsSignIn = failure == .signInRequired
                switch failure {
                case .signInRequired:
                    loadError = "Sign in to TCGTracking to load your active locations."
                case .networkUnavailable:
                    loadError = "Couldn’t connect to TCGTracking. Check your connection and try again."
                case .rateLimited:
                    loadError = "TCGTracking is limiting inventory requests. Wait a moment, then try again."
                case .responseTooLarge:
                    loadError = "This account’s stock exceeds the supported read size for a Pick List."
                case .invalidResponse, .locationChanged, .locationNotFound, .ambiguousLocation:
                    loadError = "TCGTracking didn’t return a complete inventory. Retry loading the entire account."
                default:
                    loadError = error is CancellationError ? "Website loading was interrupted. Try again when you’re ready." : error.localizedDescription
                }
            }
        }
    }

    private func cancelLoad() {
        restoreIdleTimer()
        guard loadID != nil else { return }
        loadID = nil
        loadTask?.cancel()
        loadTask = nil
        provider.cancel()
        loadError = "Website loading was interrupted. Try again when you’re ready."
    }

    private func disableIdleTimerForLoad() {
        guard scenePhase == .active, previousIdleTimerSetting == nil else { return }
        let app = UIApplication.shared
        previousIdleTimerSetting = app.isIdleTimerDisabled
        app.isIdleTimerDisabled = true
    }

    private func restoreIdleTimer() {
        guard let previousIdleTimerSetting else { return }
        UIApplication.shared.isIdleTimerDisabled = previousIdleTimerSetting
        self.previousIdleTimerSetting = nil
    }

    private func prepareReview() async {
        guard let input = requestedReview, input == filters, currentMatches == nil, let stock else { return }
        do {
            let criteria = try ShowPickListFilters(game: input.game, set: input.set,
                minimumPrice: input.minimumPrice, maximumPrice: input.maximumPrice)
            let previousIDs = selectionScope
            let picked = selection
            let work = Task.detached(priority: .userInitiated) { () -> (matches: Matches, selection: Selection)? in
                let rows = stock.catalog.rows(matching: criteria, isCancelled: { Task.isCancelled })
                guard !Task.isCancelled else { return nil }
                let matches = Matches(filters: input, rows: rows, stock: stock)
                return (matches, picked.retained(from: previousIDs, for: matches))
            }
            let result = await withTaskCancellationHandler { await work.value } onCancel: { work.cancel() }
            guard !Task.isCancelled, requestedReview == input, filters == input, let result else { return }
            review = result.matches
            selectionScope = result.matches.rowIDs
            selection = result.selection
        } catch {
            guard requestedReview == input, filters == input else { return }
            filterError = error.localizedDescription
        }
    }

    private func create() {
        guard !isCreating, store.isLoaded, let matches = currentMatches, selection.rowCount > 0 else { return }
        let enteredName = name.trimmingCharacters(in: .whitespacesAndNewlines)
        let listName = enteredName.isEmpty ? defaultName : enteredName
        focusedField = nil
        isCreating = true
        let picked = selection
        Task {
            defer { isCreating = false }
            let targets = await Task.detached(priority: .userInitiated) {
                var targets: [ShowPickListTarget] = []
                targets.reserveCapacity(picked.rowCount)
                for group in matches.groups {
                    for row in group.rows {
                        let quantity = picked.quantity(for: row)
                        if quantity > 0 { targets.append(.init(stock: row, plannedQuantity: quantity)) }
                    }
                }
                return targets
            }.value
            do { onCreated(try await store.create(name: listName, targets: targets)) }
            catch { saveError = error.localizedDescription }
        }
    }

    private func copies(_ count: Int) -> String { "\(count.formatted()) \(count == 1 ? "copy" : "copies")" }
    private func stockRows(_ count: Int) -> String { "\(count.formatted()) \(count == 1 ? "stock row" : "stock rows")" }
    private func locations(_ count: Int, activeWebsite: Bool = false) -> String {
        let description = activeWebsite ? "active website " : ""
        return "\(count.formatted()) \(description)\(count == 1 ? "location" : "locations")"
    }
}

@MainActor private struct PickListSetPicker: View {
    @Environment(\.dismiss) private var dismiss
    @State private var search = ""
    private let sets: [ShowPickListSet]
    private let showsGame: Bool
    @Binding var selected: ShowPickListSet?

    init(sets: [ShowPickListSet], game: String?, selected: Binding<ShowPickListSet?>) {
        self.sets = game.map { game in sets.filter { $0.belongs(to: game) } } ?? sets
        showsGame = game == nil
        _selected = selected
    }

    var body: some View {
        NavigationStack {
            List {
                choose(nil, title: "Any Set", caption: nil, identifier: "any")
                let query = search.trimmingCharacters(in: .whitespacesAndNewlines)
                let matches = query.isEmpty ? sets : sets.filter {
                    $0.name.localizedStandardContains(query) || (showsGame && $0.game.localizedStandardContains(query))
                }
                if matches.isEmpty, !query.isEmpty { ContentUnavailableView.search(text: query) }
                ForEach(matches) { set in
                    choose(set, title: set.name, caption: showsGame ? set.game : nil, identifier: "\(set.game).\(set.name)")
                }
            }.navigationTitle("Choose a Set")
                .navigationBarTitleDisplayMode(.inline)
                .searchable(text: $search, prompt: "Search sets")
                .toolbar { ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } } }
        }
    }

    private func choose(_ value: ShowPickListSet?, title: String, caption: String?, identifier: String) -> some View {
        Button {
            selected = value
            dismiss()
        } label: {
            HStack {
                VStack(alignment: .leading, spacing: 4) {
                    Text(title)
                    if let caption { Text(caption).font(.caption).foregroundStyle(.secondary) }
                }
                Spacer()
                if value == selected { Image(systemName: "checkmark").accessibilityHidden(true) }
            }.contentShape(Rectangle())
        }.accessibilityAddTraits(value == selected ? .isSelected : [])
            .accessibilityIdentifier("showPickList.builder.chooseSet.\(identifier)")
    }
}

@MainActor private struct PickListPlannedQuantityEditor: View {
    @Environment(\.dismiss) private var dismiss
    @State private var text: String
    let row: ShowPickListStockRow
    let onSave: (Int) -> Void

    init(row: ShowPickListStockRow, selectedQuantity: Int, onSave: @escaping (Int) -> Void) {
        self.row = row
        self.onSave = onSave
        _text = State(initialValue: String(selectedQuantity))
    }

    private var quantity: Int? {
        guard let number = Int(text.trimmingCharacters(in: .whitespacesAndNewlines)), (1...row.quantity).contains(number) else { return nil }
        return number
    }

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    TextField("Quantity", text: $text).keyboardType(.numberPad)
                        .accessibilityIdentifier("showPickList.builder.quantityInput")
                    Button("Use All Available Copies") { text = String(row.quantity) }
                        .accessibilityIdentifier("showPickList.builder.useAvailableQuantity")
                } header: {
                    Text(row.card.name)
                } footer: {
                    Text("Choose up to \(row.quantity.formatted()) copies from \(row.location.name).")
                }
            }.navigationTitle("Quantity to Pick")
                .navigationBarTitleDisplayMode(.inline)
                .toolbar {
                    ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } }
                    ToolbarItem(placement: .confirmationAction) {
                        Button("Save") {
                            guard let quantity else { return }
                            onSave(quantity)
                            dismiss()
                        }.disabled(quantity == nil)
                            .accessibilityIdentifier("showPickList.builder.saveQuantity")
                    }
                }
        }.presentationDetents([.medium, .large])
    }
}
