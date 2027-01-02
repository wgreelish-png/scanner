import SwiftUI
import UIKit

@MainActor struct ShowPickListBuilderView: View {
    @Environment(\.dismiss) private var dismiss
    @Environment(\.scenePhase) private var scenePhase
    @FocusState private var focusedField: Field?
    @State private var provider: any ShowPickInventoryProviding
    private let store: ShowPickListStore
    private let edit: Edit?
    private let onCreated: (ShowPickList) -> Void

    @State private var name = ""
    @State private var openedAt = Date.now
    @State private var filters = Filters()
    @State private var sort: ShowPickListSort = .location
    @State private var requestedReview: ReviewRequest?
    @State private var filterError: String?
    @State private var stock: WebsiteStock?
    @State private var review: Matches?
    @State private var selection = Selection()
    @State private var selectAllTask: Task<Void, Never>?
    @State private var showingFinalReview = false
    @State private var finalReviewID = UUID()
    @State private var destination: CardShowInventoryLocation?
    @State private var destinationNotice: String?
    @State private var stockChanges: [StockChange] = []
    @State private var locationLimit = 20
    @State private var rowLimits: [Int: Int] = [:]
    @State private var sortedRowLimit = 40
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

    init(store: ShowPickListStore? = nil, provider: (any ShowPickInventoryProviding)? = nil,
         editing list: ShowPickList? = nil, expectedRevision: Int? = nil,
         onCreated: @escaping (ShowPickList) -> Void) {
        let store = store ?? .shared
        self.store = store
        self.onCreated = onCreated
        edit = list.map { Edit(list: $0, revision: expectedRevision ?? store.revision(for: $0.id)) }
        _name = State(initialValue: list?.name ?? "")
        _provider = State(initialValue: provider ?? CardShowInventoryWebsiteClient())
    }

    private enum Field: Hashable { case name, minimumPrice, maximumPrice }

    private struct Edit: Sendable {
        let list: ShowPickList
        let revision: Int
    }

    private struct StockChange: Identifiable, Sendable {
        let previous: ShowPickListTarget
        let restoredQuantity: Int
        var id: ShowPickListRowID { previous.id }
    }

    private struct Filters: Equatable, Sendable {
        var game: String?
        var set: ShowPickListSet?
        var condition: String?
        var minimumPrice = ""
        var maximumPrice = ""
    }

    private struct ReviewRequest: Equatable, Sendable {
        let filters: Filters
        let sort: ShowPickListSort
    }

    private struct WebsiteStock: Sendable {
        let catalog: ShowPickListCatalog
        let rowCount: Int
        let copyCount: Int
        let titles: [Int: String]
        let games: [String]
        let sets: [ShowPickListSet]
        let conditions: [String]
        let locations: [CardShowInventoryLocation]
        let reportsSeparateCustomStock: Bool

        init?(_ snapshots: [CardShowInventorySnapshot]) {
            let catalog = ShowPickListCatalog(snapshots: snapshots)
            self.catalog = catalog
            games = catalog.games()
            guard !Task.isCancelled else { return nil }
            sets = catalog.sets()
            guard !Task.isCancelled else { return nil }
            conditions = catalog.conditions()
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

        func groups(for rows: [ShowPickListStockRow]) -> [LocationGroup] {
            let byLocation = Dictionary(grouping: rows) { $0.location.id }
            return locations.compactMap { location in
                guard let rows = byLocation[location.id] else { return nil }
                return LocationGroup(location: location, title: titles[location.id] ?? location.name, rows: rows)
            }
        }

        func restoredSelection(from edit: Edit?) -> (selection: Selection, changes: [StockChange]) {
            guard let edit else { return (Selection(), []) }
            let targets = edit.list.targets
            let ids = Set(targets.map(\.id))
            var result = Selection()
            for row in catalog.rows(identifiedBy: ids, isCancelled: { Task.isCancelled }) {
                guard !Task.isCancelled else { return (Selection(), []) }
                guard let saved = edit.list.target(for: row.id), saved.stock.card.identity == row.card.identity else { continue }
                result.set(min(saved.plannedQuantity, row.quantity), for: row)
            }
            let changes = targets.compactMap { target -> StockChange? in
                let restored = result.quantity(for: target.stock)
                return restored == target.plannedQuantity ? nil : StockChange(previous: target, restoredQuantity: restored)
            }
            return (result, changes)
        }
    }

    private struct LocationGroup: Identifiable, Sendable {
        let location: CardShowInventoryLocation
        let title: String
        let rows: [ShowPickListStockRow]
        var id: Int { location.id }
    }

    private struct Matches: Sendable {
        let request: ReviewRequest
        let groups: [LocationGroup]
        let orderedRows: [ShowPickListStockRow]
        let rowIDs: Set<ShowPickListRowID>
        let copyCount: Int
        let locationCount: Int

        init(request: ReviewRequest, rows: [ShowPickListStockRow], stock: WebsiteStock) {
            self.request = request
            var ids: Set<ShowPickListRowID> = []
            var copies = 0
            var locationIDs: Set<Int> = []
            ids.reserveCapacity(rows.count)
            for row in rows {
                ids.insert(row.id)
                copies += row.quantity
                locationIDs.insert(row.location.id)
            }
            rowIDs = ids
            copyCount = copies
            locationCount = locationIDs.count
            groups = request.sort == .location ? stock.groups(for: rows) : []
            orderedRows = request.sort == .location ? [] : rows
        }
    }

    /// Selections stay keyed to physical rows even as filters or sort order change.
    private struct Selection: Sendable {
        private var quantities: [ShowPickListRowID: Int] = [:]
        private var locationQuantities: [Int: Int] = [:]
        private(set) var copyCount = 0
        var rowCount: Int { quantities.count }
        var ids: Set<ShowPickListRowID> { Set(quantities.keys) }

        func quantity(for row: ShowPickListStockRow) -> Int { quantities[row.id, default: 0] }
        func copies(at locationID: Int) -> Int { locationQuantities[locationID, default: 0] }

        mutating func set(_ quantity: Int, for row: ShowPickListStockRow) {
            guard (0...row.quantity).contains(quantity) else { return }
            let old = self.quantity(for: row)
            guard old != quantity else { return }
            let delta = quantity - old
            copyCount += delta
            locationQuantities[row.location.id, default: 0] += delta
            quantities[row.id] = quantity > 0 ? quantity : nil
        }

        mutating func includeAll(_ matches: Matches) {
            for group in matches.groups {
                if Task.isCancelled { return }
                includeAll(group.rows)
            }
            includeAll(matches.orderedRows)
        }

        private mutating func includeAll(_ rows: [ShowPickListStockRow]) {
            for (index, row) in rows.enumerated() {
                if index.isMultiple(of: 256), Task.isCancelled { return }
                set(row.quantity, for: row)
            }
        }
    }

    private var currentRequest: ReviewRequest { .init(filters: filters, sort: sort) }
    private var currentMatches: Matches? {
        guard requestedReview == currentRequest, review?.request == currentRequest else { return nil }
        return review
    }

    var body: some View {
        ScrollViewReader { scroll in
            List {
                websiteSection
                if !stockChanges.isEmpty { StockChangesSection(changes: stockChanges) }
                if let stock, stock.rowCount > 0 {
                    filtersSection(stock)
                    if let matches = currentMatches { matchSections(matches) }
                }
            }
            .onChange(of: currentMatches?.request) { _, request in
                if request != nil { scroll.scrollTo("pickListMatches", anchor: .top) }
            }
        }
        .navigationTitle(edit == nil ? "New Pick List" : "Edit Pick List")
        .quickFeedback(.inventory, screen: "Pick list builder")
        .navigationBarTitleDisplayMode(.inline)
        .scrollDismissesKeyboard(.interactively)
        .safeAreaInset(edge: .bottom, spacing: 0) {
            VStack(spacing: 0) {
                if let stock, stock.rowCount > 0, currentMatches == nil {
                    previewAction
                }
                reviewActions
            }.background(.bar)
                .accessibilityElement(children: .contain)
                .accessibilityIdentifier("showPickList.builder.actions")
        }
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
        .navigationDestination(isPresented: $showingFinalReview) {
            if let stock {
                FinalReview(stock: stock, name: listName, isEditing: edit != nil, selection: $selection,
                    destination: $destination, isCreating: $isCreating, error: $saveError,
                    stockChanges: stockChanges, destinationNotice: destinationNotice, onConfirm: create)
                    .id(finalReviewID)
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
            resetReviewPages()
        }
        .onChange(of: sort) { _, _ in
            if requestedReview?.filters == filters, filterError == nil { requestedReview = currentRequest }
            resetReviewPages()
        }
        .onDisappear {
            cancelLoad()
            selectAllTask?.cancel()
            selectAllTask = nil
        }
        .onChange(of: scenePhase) { _, phase in
            switch phase {
            case .active:
                if loadID != nil { disableIdleTimerForLoad() }
            case .background: cancelLoad()
            default: restoreIdleTimer()
            }
        }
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
            Label("TCGTracking inventory", systemImage: "link")
        } footer: {
            Text("Read-only access to all active locations. Your pick list stays on this iPhone.")
        }
    }

    private func filtersSection(_ stock: WebsiteStock) -> some View {
        Group {
            Section {
                Picker("Game", selection: gameSelection) {
                    Text("Any Game").tag(nil as String?)
                    ForEach(stock.games, id: \.self) { game in Text(game).tag(Optional(game)) }
                }.pickerStyle(.menu)
                    .accessibilityIdentifier("showPickList.builder.game")
                priceRange
                Button {
                    focusedField = nil
                    showingSets = true
                } label: {
                    LabeledContent("Set", value: selectedSetTitle)
                }.accessibilityIdentifier("showPickList.builder.set")
                Picker("Condition", selection: $filters.condition) {
                    Text("Any Condition").tag(nil as String?)
                    ForEach(stock.conditions, id: \.self) { condition in Text(condition).tag(Optional(condition)) }
                }.pickerStyle(.menu)
                    .accessibilityIdentifier("showPickList.builder.condition")
                Picker("Sort results", selection: $sort) {
                    Text("By Location").tag(ShowPickListSort.location)
                        .accessibilityIdentifier("showPickList.builder.sort.location")
                    Text("Market Price: Low to High").tag(ShowPickListSort.priceAscending)
                        .accessibilityIdentifier("showPickList.builder.sort.priceAscending")
                    Text("Market Price: High to Low").tag(ShowPickListSort.priceDescending)
                        .accessibilityIdentifier("showPickList.builder.sort.priceDescending")
                }.pickerStyle(.menu)
                    .accessibilityIdentifier("showPickList.builder.sort")
            } header: {
                Text("Filters")
            } footer: {
                Text("Price bounds use USD market value per copy. Cards without a market quote appear when both price fields are blank.")
            }
            Section("Pick list name (optional)") {
                TextField("Name", text: $name, prompt: Text(defaultName))
                    .focused($focusedField, equals: .name)
                    .textInputAutocapitalization(.words)
                    .accessibilityIdentifier("showPickList.builder.name")
            }
        }.disabled(selectAllTask != nil)
    }

    @Environment(\.dynamicTypeSize) private var typeSize

    private var priceRange: some View {
        let layout = typeSize >= .xxLarge
            ? AnyLayout(VStackLayout(alignment: .leading, spacing: 8))
            : AnyLayout(HStackLayout(spacing: 10))
        return layout {
            Text("Price per copy").font(.subheadline)
            TextField("Min $", text: $filters.minimumPrice)
                .focused($focusedField, equals: .minimumPrice).frame(minHeight: 44)
                .accessibilityLabel("Minimum USD").accessibilityIdentifier("showPickList.builder.minimumPrice")
            TextField("Max $", text: $filters.maximumPrice)
                .focused($focusedField, equals: .maximumPrice).frame(minHeight: 44)
                .accessibilityLabel("Maximum USD").accessibilityIdentifier("showPickList.builder.maximumPrice")
        }
        .keyboardType(.decimalPad).textFieldStyle(.roundedBorder)
    }

    private var previewAction: some View {
        VStack(spacing: 8) {
            if let filterError {
                Text(filterError).font(.subheadline).foregroundStyle(.red)
                    .accessibilityIdentifier("showPickList.builder.filterError")
            }
            Button {
                focusedField = nil
                filterError = nil
                requestedReview = currentRequest
            } label: {
                HStack {
                    if requestedReview == currentRequest && filterError == nil {
                        ProgressView()
                        Text("Finding matches…")
                    } else {
                        Label("Review Matches", systemImage: "list.bullet.rectangle")
                    }
                }.frame(maxWidth: .infinity, minHeight: 44)
            }.buttonStyle(.borderedProminent).tint(.indigo)
                .disabled(requestedReview == currentRequest || selectAllTask != nil)
                .accessibilityIdentifier("showPickList.builder.preview")
        }.padding(.horizontal, 16).padding(.vertical, 8)
    }

    private var defaultName: String {
        "Pick List · \(openedAt.formatted(.dateTime.month(.abbreviated).day().hour().minute()))"
    }

    private var listName: String {
        let enteredName = name.trimmingCharacters(in: .whitespacesAndNewlines)
        return enteredName.isEmpty ? defaultName : enteredName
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
            Text("\(copies(matches.copyCount)) in \(stockRows(matches.rowIDs.count)) across \(locations(matches.locationCount))")
                .accessibilityIdentifier("showPickList.builder.matches")
                .id("pickListMatches")
            if matches.rowIDs.isEmpty {
                Text("No cards match these filters.").foregroundStyle(.secondary)
            } else if selectAllTask != nil {
                ProgressView("Selecting matches…")
            } else {
                Button("Select All Matches") { selectAll(matches) }
                    .accessibilityIdentifier("showPickList.builder.selectAll")
            }
            if selection.rowCount > 0 {
                Button("Clear Selection") { selection = Selection() }
                    .disabled(selectAllTask != nil)
                    .accessibilityIdentifier("showPickList.builder.clearSelection")
            }
        }
        if matches.request.sort == .location {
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
                }.disabled(selectAllTask != nil)
            }
            if matches.groups.count > locationLimit {
                Button("Show more locations") { locationLimit += 20 }
                    .accessibilityIdentifier("showPickList.builder.moreLocations")
            }
        } else if !matches.orderedRows.isEmpty {
            Section("Sorted across all locations") {
                ForEach(matches.orderedRows.prefix(sortedRowLimit)) { row in
                    stockRow(row, sourceTitle: stock?.titles[row.location.id] ?? row.location.name)
                }
                if matches.orderedRows.count > sortedRowLimit {
                    Button("Show more cards") { sortedRowLimit += 40 }
                        .accessibilityIdentifier("showPickList.builder.moreSortedCards")
                }
            }.disabled(selectAllTask != nil)
        }
    }

    private func stockRow(_ row: ShowPickListStockRow, sourceTitle: String? = nil) -> some View {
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
                        if let sourceTitle { Text(sourceTitle).font(.subheadline).foregroundStyle(.secondary) }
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

    @ViewBuilder private var reviewActions: some View {
        if selection.rowCount > 0 || currentMatches?.rowIDs.isEmpty == false {
            VStack(spacing: 8) {
                if !store.isLoaded {
                    Text(store.error ?? "Your saved Pick Lists are unavailable.").font(.footnote)
                    Button("Retry Saved Lists") { store.reload() }
                } else {
                    Text("\(copies(selection.copyCount)) selected in \(stockRows(selection.rowCount))")
                        .font(.subheadline).accessibilityIdentifier("showPickList.builder.selection")
                    Button {
                        focusedField = nil
                        saveError = nil
                        finalReviewID = UUID()
                        showingFinalReview = true
                    } label: {
                        Text("Review Pick List").frame(maxWidth: .infinity, minHeight: 44)
                    }.buttonStyle(.borderedProminent).tint(.indigo)
                        .disabled(selectAllTask != nil || selection.rowCount == 0)
                        .accessibilityIdentifier("showPickList.builder.reviewSelection")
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
                let edit = self.edit
                let work = Task.detached(priority: .userInitiated) { () -> (WebsiteStock, Selection, [StockChange])? in
                    guard let stock = WebsiteStock(snapshots) else { return nil }
                    let restored = stock.restoredSelection(from: edit)
                    return (stock, restored.selection, restored.changes)
                }
                let loaded = await withTaskCancellationHandler { await work.value } onCancel: { work.cancel() }
                guard !Task.isCancelled, loadID == id, let (loaded, previousSelection, changes) = loaded else { return }
                stock = loaded
                selection = previousSelection
                stockChanges = changes
                if let saved = edit?.list.destination {
                    destination = loaded.locations.first { $0 == saved }
                    if destination == nil {
                        destinationNotice = "\(saved.name) (#\(saved.id)) is no longer available under its saved name. Choose the current show destination."
                    }
                }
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
        guard let input = requestedReview, input == currentRequest, currentMatches == nil, let stock else { return }
        do {
            let filters = input.filters
            let criteria = try ShowPickListFilters(game: filters.game, set: filters.set, condition: filters.condition,
                minimumPrice: filters.minimumPrice, maximumPrice: filters.maximumPrice)
            let work = Task.detached(priority: .userInitiated) { () -> Matches? in
                let rows = stock.catalog.rows(matching: criteria, sort: input.sort, isCancelled: { Task.isCancelled })
                guard !Task.isCancelled else { return nil }
                return Matches(request: input, rows: rows, stock: stock)
            }
            let result = await withTaskCancellationHandler { await work.value } onCancel: { work.cancel() }
            guard !Task.isCancelled, requestedReview == input, currentRequest == input, let result else { return }
            review = result
        } catch {
            guard requestedReview == input, currentRequest == input else { return }
            filterError = error.localizedDescription
        }
    }

    private func resetReviewPages() {
        locationLimit = 20
        rowLimits.removeAll()
        sortedRowLimit = 40
    }

    private func selectAll(_ matches: Matches) {
        guard selectAllTask == nil else { return }
        let picked = selection
        selectAllTask = Task {
            let work = Task.detached(priority: .userInitiated) {
                var next = picked
                next.includeAll(matches)
                return next
            }
            let next = await withTaskCancellationHandler { await work.value } onCancel: { work.cancel() }
            guard !Task.isCancelled else { return }
            selectAllTask = nil
            guard currentMatches?.request == matches.request else { return }
            selection = next
        }
    }

    private func create(_ destination: CardShowInventoryLocation, groups: [LocationGroup]) {
        guard !isCreating, stock?.locations.contains(destination) == true,
              selection.copyCount > selection.copies(at: destination.id) else { return }
        let listName = self.listName
        isCreating = true
        let picked = selection
        Task {
            defer { isCreating = false }
            let targets = await Task.detached(priority: .userInitiated) {
                var targets: [ShowPickListTarget] = []
                targets.reserveCapacity(picked.rowCount)
                for group in groups where group.id != destination.id {
                    for row in group.rows {
                        let quantity = picked.quantity(for: row)
                        if quantity > 0 { targets.append(.init(stock: row, plannedQuantity: quantity)) }
                    }
                }
                return targets
            }.value
            do {
                let saved: ShowPickList
                if let edit {
                    saved = try await store.replaceUnstarted(id: edit.list.id, expectedRevision: edit.revision,
                        name: listName, targets: targets, destination: destination)
                } else {
                    saved = try await store.create(name: listName, targets: targets, destination: destination)
                }
                onCreated(saved)
            } catch { saveError = error.localizedDescription }
        }
    }

    private func copies(_ count: Int) -> String { "\(count.formatted()) \(count == 1 ? "copy" : "copies")" }
    private func stockRows(_ count: Int) -> String { "\(count.formatted()) \(count == 1 ? "stock row" : "stock rows")" }
    private func locations(_ count: Int, activeWebsite: Bool = false) -> String {
        let description = activeWebsite ? "active website " : ""
        return "\(count.formatted()) \(description)\(count == 1 ? "location" : "locations")"
    }

    private struct StockChangesSection: View {
        let changes: [StockChange]
        @State private var limit = 20

        var body: some View {
            Section {
                Text("\(changes.count.formatted()) saved rows have fewer available copies in the latest website stock.")
                    .accessibilityIdentifier("showPickList.builder.stockChanges")
                ForEach(changes.prefix(limit)) { change in
                    VStack(alignment: .leading, spacing: 4) {
                        Text(change.previous.stock.card.name).font(.headline)
                        Text("\(change.previous.stock.location.name) (#\(change.previous.stock.location.id))")
                        Text("\(change.previous.stock.card.identity.condition) · \(change.previous.stock.card.identity.printing) · \(change.previous.stock.card.identity.language)")
                        Text("Previously planned: \(change.previous.plannedQuantity.formatted()) · Restored: \(change.restoredQuantity.formatted())")
                    }.font(.subheadline)
                    .accessibilityIdentifier("showPickList.builder.stockChange.\(change.id.locationID).\(change.id.inventoryID)")
                }
                if changes.count > limit {
                    Button("Show more changed rows") { limit += 20 }
                }
            } header: {
                Text("Changes to saved cards")
            }
        }
    }

    @MainActor private struct FinalReview: View {
        private struct ReviewGroup: Sendable {
            let source: LocationGroup
            var selected: IndexSet

            init(_ source: LocationGroup) {
                self.source = source
                selected = IndexSet(integersIn: source.rows.indices)
            }
        }

        let stock: WebsiteStock
        let name: String
        let isEditing: Bool
        @Binding var selection: Selection
        @Binding var destination: CardShowInventoryLocation?
        @Binding var isCreating: Bool
        @Binding var error: String?
        let stockChanges: [StockChange]
        let destinationNotice: String?
        let onConfirm: (CardShowInventoryLocation, [LocationGroup]) -> Void

        @State private var groups: [ReviewGroup]?
        @State private var showingDestinations = false
        @State private var editingRow: ShowPickListStockRow?
        @State private var locationLimit = 20
        @State private var rowLimits: [Int: Int] = [:]

        init(stock: WebsiteStock, name: String, isEditing: Bool, selection: Binding<Selection>,
             destination: Binding<CardShowInventoryLocation?>, isCreating: Binding<Bool>, error: Binding<String?>,
             stockChanges: [StockChange], destinationNotice: String?,
             onConfirm: @escaping (CardShowInventoryLocation, [LocationGroup]) -> Void) {
            self.stock = stock
            self.name = name
            self.isEditing = isEditing
            self.stockChanges = stockChanges
            self.destinationNotice = destinationNotice
            self.onConfirm = onConfirm
            _selection = selection
            _destination = destination
            _isCreating = isCreating
            _error = error
        }

        private var alreadyThere: Int { destination.map { selection.copies(at: $0.id) } ?? 0 }
        private var toPick: Int { selection.copyCount - alreadyThere }

        var body: some View {
            List {
                Section {
                    LabeledContent("Pick list name", value: name)
                    Button { showingDestinations = true } label: {
                        LabeledContent("Show destination", value: destination.map { "\($0.name) (#\($0.id))" } ?? "Choose Location")
                    }.accessibilityIdentifier("showPickList.builder.destination")
                    if destination == nil, let destinationNotice {
                        Text(destinationNotice).foregroundStyle(.secondary)
                    }
                    if let destination, alreadyThere > 0 {
                        Text("\(alreadyThere.formatted()) selected \(alreadyThere == 1 ? "copy is" : "copies are") already at \(destination.name). Only copies from other locations need picking.")
                            .foregroundStyle(.secondary)
                            .accessibilityIdentifier("showPickList.builder.alreadyAtDestination")
                    }
                } header: {
                    Text("Confirm pick list")
                } footer: {
                    Text("Choose the active website location where these cards will go after you pick them.")
                }
                if !stockChanges.isEmpty { StockChangesSection(changes: stockChanges) }
                if let groups { selectedSections(groups) }
                else { ProgressView("Preparing selected cards…") }
            }
            .disabled(isCreating)
            .navigationTitle("Review Pick List")
            .navigationBarTitleDisplayMode(.inline)
            .navigationBarBackButtonHidden(isCreating)
            .interactiveDismissDisabled(isCreating)
            .safeAreaInset(edge: .bottom, spacing: 0) { confirmActions }
            .sheet(isPresented: $showingDestinations) {
                PickListDestinationPicker(locations: stock.locations, selected: $destination)
            }
            .sheet(item: $editingRow) { row in
                PickListPlannedQuantityEditor(row: row, selectedQuantity: selection.quantity(for: row)) { quantity in
                    if selection.quantity(for: row) > 0 { selection.set(quantity, for: row) }
                }
            }
            .task { await prepare() }
            .failureAlert($error)
        }

        @ViewBuilder private func selectedSections(_ groups: [ReviewGroup]) -> some View {
            let nonempty = groups.indices.filter { !groups[$0].selected.isEmpty }
            if nonempty.isEmpty {
                ContentUnavailableView("No cards selected", systemImage: "checklist",
                    description: Text("Go back to choose cards for this pick list."))
            }
            ForEach(nonempty.prefix(locationLimit), id: \.self) { index in
                let group = groups[index]
                let limit = rowLimits[group.source.id] ?? 40
                Section {
                    ForEach(Array(group.selected.prefix(limit)), id: \.self) { position in
                        reviewRow(group.source.rows[position], groupIndex: index, position: position)
                    }
                    if group.selected.count > limit {
                        Button("Show more cards") { rowLimits[group.source.id] = limit + 40 }
                            .accessibilityIdentifier("showPickList.builder.moreReviewCards.\(group.source.id)")
                    }
                } header: {
                    VStack(alignment: .leading, spacing: 3) {
                        Text(group.source.title)
                            .accessibilityIdentifier("showPickList.builder.reviewLocation.\(group.source.id)")
                        if group.source.id == destination?.id { Text("Already at destination").foregroundStyle(.secondary) }
                    }
                }
            }
            if nonempty.count > locationLimit {
                Button("Show more locations") { locationLimit += 20 }
                    .accessibilityIdentifier("showPickList.builder.moreReviewLocations")
            }
        }

        private func reviewRow(_ row: ShowPickListStockRow, groupIndex: Int, position: Int) -> some View {
            let quantity = selection.quantity(for: row)
            let key = "\(row.location.id).\(row.inventoryID)"
            return VStack(alignment: .leading, spacing: 8) {
                ShowTransactionCardRow(card: row.card, quantity: row.quantity, quantityTitle: "Available")
                    .accessibilityElement(children: .combine)
                    .accessibilityIdentifier("showPickList.builder.reviewRow.\(key)")
                HStack {
                    if row.quantity > 1 {
                        Button {
                            editingRow = row
                        } label: {
                            Label("\(quantity.formatted()) selected", systemImage: "pencil")
                        }
                            .accessibilityHint("Change the quantity to pick.")
                            .accessibilityIdentifier("showPickList.builder.reviewQuantity.\(key)")
                    } else {
                        Text("1 selected").font(.subheadline)
                    }
                    Spacer()
                    Button("Remove", role: .destructive) {
                        selection.set(0, for: row)
                        groups?[groupIndex].selected.remove(position)
                    }.accessibilityIdentifier("showPickList.builder.remove.\(key)")
                }.buttonStyle(.borderless)
            }.padding(.vertical, 4)
        }

        private var confirmActions: some View {
            VStack(spacing: 8) {
                Text("\(toPick.formatted()) \(toPick == 1 ? "copy" : "copies") to pick")
                    .font(.subheadline).accessibilityIdentifier("showPickList.builder.confirmQuantity")
                Button {
                    guard let destination, let groups else { return }
                    onConfirm(destination, groups.map(\.source))
                } label: {
                    Group {
                        if isCreating { ProgressView().accessibilityLabel("Saving Pick List") }
                        else { Text(isEditing ? "Save Pick List" : "Create Pick List") }
                    }.frame(maxWidth: .infinity, minHeight: 32)
                }.buttonStyle(.borderedProminent)
                    .disabled(isCreating || destination == nil || groups?.isEmpty != false || toPick == 0)
                    .accessibilityIdentifier("showPickList.builder.create")
            }.padding(.horizontal, 16).padding(.vertical, 10).background(.regularMaterial)
        }

        private func prepare() async {
            guard groups == nil else { return }
            let chosen = selection
            let work = Task.detached(priority: .userInitiated) { [stock] () -> [ReviewGroup]? in
                let rows = stock.catalog.rows(identifiedBy: chosen.ids, isCancelled: { Task.isCancelled })
                guard !Task.isCancelled, rows.count == chosen.rowCount else { return nil }
                return stock.groups(for: rows).map(ReviewGroup.init)
            }
            let prepared = await withTaskCancellationHandler { await work.value } onCancel: { work.cancel() }
            guard !Task.isCancelled else { return }
            groups = prepared ?? []
            if prepared == nil { error = "The selection could not be verified. Go back and review the selected stock." }
        }
    }
}

@MainActor private struct PickListDestinationPicker: View {
    @Environment(\.dismiss) private var dismiss
    @State private var search = ""
    let locations: [CardShowInventoryLocation]
    @Binding var selected: CardShowInventoryLocation?

    var body: some View {
        let query = search.trimmingCharacters(in: .whitespacesAndNewlines)
        let matches = query.isEmpty ? locations : locations.filter {
            $0.name.localizedStandardContains(query) || "#\($0.id)".contains(query)
        }
        NavigationStack {
            List {
                if matches.isEmpty { ContentUnavailableView.search(text: query) }
                ForEach(matches) { destination in
                    Button {
                        selected = destination
                        dismiss()
                    } label: {
                        HStack {
                            VStack(alignment: .leading, spacing: 4) {
                                Text(destination.name)
                                Text("#\(destination.id)").font(.caption).foregroundStyle(.secondary)
                            }
                            Spacer()
                            if selected?.id == destination.id { Image(systemName: "checkmark").accessibilityHidden(true) }
                        }.contentShape(Rectangle())
                    }.accessibilityAddTraits(selected?.id == destination.id ? .isSelected : [])
                        .accessibilityIdentifier("showPickList.builder.chooseDestination.\(destination.id)")
                }
            }.navigationTitle("Choose Show Destination")
                .navigationBarTitleDisplayMode(.inline)
                .searchable(text: $search, prompt: "Search location names or IDs")
                .toolbar { ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } } }
        }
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
