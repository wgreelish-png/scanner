import SwiftUI
import SwiftData
import UniformTypeIdentifiers
import UIKit

struct CSVDocument: FileDocument {
    static var readableContentTypes: [UTType] { [.commaSeparatedText] }
    var text: String
    init(text: String) { self.text = text }
    init(configuration: ReadConfiguration) throws {
        guard let data = configuration.file.regularFileContents, let text = String(data: data, encoding: .utf8) else {
            throw CocoaError(.fileReadCorruptFile)
        }
        self.text = text
    }
    func fileWrapper(configuration: WriteConfiguration) throws -> FileWrapper {
        FileWrapper(regularFileWithContents: Data(text.utf8))
    }
}

/// Keep selection feedback visible while a finger is still on the row.
private struct ListSelectionButtonStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
    }
}

struct SavedListRoute: Hashable {
    let id: UUID
}

/// The task belongs to the visible list. Editing a printing, adding a card,
/// switching profiles or leaving the foreground retires the previous request.
@MainActor struct ListMarketRefresh: ViewModifier {
    @Environment(\.scenePhase) private var scenePhase
    let rows: [InventoryCard]

    func body(content: Content) -> some View {
        content
            .task(id: scenePhase == .active ? rows.map(\.data) : []) {
                await refresh(force: false)
            }
            .refreshable { await refresh(force: true) }
    }

    private func refresh(force: Bool) async {
        guard scenePhase == .active, !Task.isCancelled,
              ProcessInfo.processInfo.thermalState != .serious,
              ProcessInfo.processInfo.thermalState != .critical else { return }
#if DEBUG
        // Synthetic UI fixtures are offline and supply their own test prices.
        if ProcessInfo.processInfo.arguments.contains(where: { $0.hasPrefix("--uitest-") }) { return }
#endif
        await ListMarketPrices.shared.refresh(rows.map(\.snapshot), force: force)
    }
}

@MainActor struct SavedListsView: View {
    var onOpenScan: (() -> Void)? = nil
    @Environment(\.modelContext) private var context
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    @Query(sort: \CardList.createdAt, order: .reverse) private var lists: [CardList]
    @Query private var sessions: [ScanSession]
    @State private var search = ""
    @State private var newName = ""
    @State private var showingNewList = false
    @State private var error: String?
    @State private var creationError: String?
    @State private var pendingDeletion: ListDeletionRequest?
    @State private var selectingLists = false
    @State private var selectedListIDs = Set<UUID>()
    @State private var pendingBulkDeletion: ListBulkDeletionRequest?
    @State private var transactionStore = ShowBudgetStore.shared
    @FocusState private var nameFocused: Bool

    private var filtered: [CardList] {
        let query = search.trimmingCharacters(in: .whitespacesAndNewlines)
        return lists.filter { !$0.isCardShowInventory && (query.isEmpty || $0.name.localizedCaseInsensitiveContains(query) || ShowTransactionListService.outcomeTitle(for: $0, store: transactionStore).localizedCaseInsensitiveContains(query)) }
    }

    private var visibleSelectionIDs: Set<UUID> {
        Set(filtered.map(\.id))
    }

    var body: some View {
        let personal = lists.filter { !$0.isCardShowInventory }
        let rows = personal.flatMap(\.cards)
        let market = ListMarketPrices.shared.total(for: rows)
        List {
            Section {
                let layout = dynamicTypeSize.isAccessibilitySize
                    ? AnyLayout(VStackLayout(alignment: .leading, spacing: 8))
                    : AnyLayout(HStackLayout(alignment: .center, spacing: 12))
                VStack(alignment: .leading, spacing: 6) {
                    layout {
                        VStack(alignment: .leading, spacing: 3) {
                            Text(market.sourceTitle).font(.subheadline).foregroundStyle(.secondary)
                            Text(market.amount).font(.title2.bold()).monospacedDigit()
                                .accessibilityIdentifier("savedLists.market")
                        }.frame(maxWidth: .infinity, alignment: .leading)
                        HStack(spacing: 3) {
                            Text(personal.count.formatted()).accessibilityIdentifier("savedLists.count")
                            Text(personal.count == 1 ? "list" : "lists")
                            Text("·")
                            Text(ListMarketTotal.cardCount(market.quantity))
                        }.font(.footnote.weight(.medium)).foregroundStyle(.indigo)
                            .padding(.horizontal, 9).padding(.vertical, 6)
                            .background(.indigo.opacity(0.10), in: RoundedRectangle(cornerRadius: 10))
                    }
                    marketStatus(market)
                }.padding(.vertical, 4)
            }
            Section("Your lists") {
                if lists.allSatisfy({ $0.isCardShowInventory }) {
                    ContentUnavailableView {
                        Label("Your collection starts here", systemImage: "rectangle.stack")
                    } description: {
                        Text("Scan cards into a new list or create an empty one with the + button.")
                    } actions: {
                        if let onOpenScan { Button("Scan Cards", action: onOpenScan).buttonStyle(.borderedProminent) }
                    }
                } else if filtered.isEmpty {
                    ContentUnavailableView.search(text: search)
                }
                ForEach(filtered) { list in
                    Group {
                        if selectingLists {
                            Button { toggleSelection(list.id) } label: {
                                HStack(alignment: .top, spacing: 12) {
                                    selectionMark(list.id)
                                    savedListLabel(list)
                                }.frame(maxWidth: .infinity, alignment: .leading).contentShape(Rectangle())
                            }.buttonStyle(ListSelectionButtonStyle())
                                .accessibilityIdentifier("savedLists.select." + list.name)
                                .accessibilityAddTraits(selectedListIDs.contains(list.id) ? .isSelected : [])
                        } else {
                            NavigationLink(value: SavedListRoute(id: list.id)) { savedListLabel(list) }
                        }
                    }
                    .swipeActions(edge: .trailing, allowsFullSwipe: !selectingLists) {
                        if !selectingLists {
                            Button("Delete") {
                                guard pendingDeletion == nil else { return }
                                pendingDeletion = ListDeletionRequest(list: list)
                                DiagnosticLog.shared.record("list.delete_requested", ["quantity": String(list.quantity)])
                            }.tint(.red).accessibilityIdentifier("savedList.requestDelete")
                            Button("Duplicate") {
                                do { try CardListService.duplicate(list, context: context) }
                                catch { context.rollback(); self.error = error.localizedDescription }
                            }.tint(.blue)
                        }
                    }
                }
            }
        }
        .listStyle(.insetGrouped)
        .modifier(ListMarketRefresh(rows: rows))
        .navigationTitle("My Lists")
        .quickFeedback(.lists, screen: "My Lists")
        .navigationDestination(for: SavedListRoute.self) { route in
            if let list = lists.first(where: { $0.id == route.id }) {
                if LeftoverStockStore.shared.active?.countListIDs.contains(list.id) == true {
                    LeftoverStockView()
                } else {
                    CardListView(list: list, session: sessions.first { $0.listID == list.id })
                }
            } else {
                ContentUnavailableView("List unavailable", systemImage: "tray")
            }
        }
        .searchable(text: $search, prompt: "Search lists")
        .toolbar {
            ToolbarItem(placement: .topBarLeading) {
                Button(selectingLists ? "Done" : "Select") {
                    selectingLists.toggle()
                    if !selectingLists { selectedListIDs.removeAll() }
                }.disabled(lists.isEmpty).accessibilityIdentifier("savedLists.selectionMode")
            }
            ToolbarItem(placement: .topBarTrailing) {
                if selectingLists {
                    Button("Select All") { selectedListIDs.formUnion(visibleSelectionIDs) }
                        .disabled(visibleSelectionIDs.isEmpty).accessibilityIdentifier("savedLists.selectAll")
                } else {
                    Button {
                        newName = ""; creationError = nil; showingNewList = true
                    } label: { Image(systemName: "plus") }
                        .accessibilityLabel("New List").accessibilityIdentifier("savedLists.newList")
                }
            }
        }
        .safeAreaInset(edge: .bottom) {
            if selectingLists {
                Button("Delete Selected (\(selectedListIDs.count))", role: .destructive) {
                    guard pendingBulkDeletion == nil else { return }
                    let selected = lists.filter { selectedListIDs.contains($0.id) }
                    guard !selected.isEmpty else { return }
                    pendingBulkDeletion = ListBulkDeletionRequest(lists: selected)
                }.buttonStyle(.borderedProminent).tint(.red)
                    .frame(maxWidth: .infinity, minHeight: 44).padding().background(.regularMaterial)
                    .disabled(selectedListIDs.isEmpty).accessibilityIdentifier("savedLists.deleteSelected")
            }
        }
        .sheet(isPresented: $showingNewList) { newListSheet }
        .sheet(item: $pendingDeletion) { request in ListDeletionConfirmationView(request: request) }
        .sheet(item: $pendingBulkDeletion) { request in
            ListBulkDeletionConfirmationView(request: request) {
                selectedListIDs.subtract(request.ids)
                if selectedListIDs.isEmpty { selectingLists = false }
            }
        }
        .onChange(of: Set(lists.map(\.id))) { _, existing in selectedListIDs.formIntersection(existing) }
        .onAppear { DiagnosticLog.shared.activity(.screen, screen: .lists, state: .init(selectedCount: selectedListIDs.count)) }
        .onDisappear { DiagnosticLog.shared.activity(.exit, screen: .lists) }
        .onChange(of: selectedListIDs.count) { _, count in
            DiagnosticLog.shared.activity(.state, screen: .lists, state: .init(selectedCount: count))
        }
        .failureAlert($error)
    }

    private func toggleSelection(_ id: UUID) {
        if !selectedListIDs.insert(id).inserted { selectedListIDs.remove(id) }
    }
    private func selectionMark(_ id: UUID) -> some View {
        Image(systemName: selectedListIDs.contains(id) ? "checkmark.circle.fill" : "circle")
            .font(.title2).foregroundStyle(.indigo).frame(width: 28, height: 44).accessibilityHidden(true)
            .contentTransition(.identity)
            .transaction { transaction in
                transaction.animation = nil
                transaction.disablesAnimations = true
            }
    }
    private func savedListLabel(_ list: CardList) -> some View {
        let market = ListMarketPrices.shared.total(for: list.cards)
        let status = ShowTransactionListService.outcomeTitle(for: list, store: transactionStore)
        let layout = dynamicTypeSize.isAccessibilitySize
            ? AnyLayout(VStackLayout(alignment: .leading, spacing: 5))
            : AnyLayout(HStackLayout(alignment: .center, spacing: 10))
        return layout {
            if !dynamicTypeSize.isAccessibilitySize {
                Image(systemName: "rectangle.stack.fill").font(.title3).foregroundStyle(.indigo)
                    .frame(width: 40, height: 44)
                    .background(Color.indigo.opacity(0.08), in: RoundedRectangle(cornerRadius: 12))
                    .accessibilityHidden(true)
            }
            VStack(alignment: .leading, spacing: 4) {
                Text(list.name).font(.headline).fixedSize(horizontal: false, vertical: true)
                Text("\(ListMarketTotal.cardCount(market.quantity)) • \(list.createdAt.formatted(date: .abbreviated, time: .omitted))")
                    .font(.caption).foregroundStyle(.secondary)
                if status != "No status" {
                    Text(status).font(.caption.weight(.medium)).foregroundStyle(.secondary)
                        .accessibilityIdentifier("savedList.outcome." + list.id.uuidString)
                }
            }.frame(maxWidth: .infinity, alignment: .leading)
            VStack(alignment: .trailing, spacing: 3) {
                Text(market.amount).font(.headline).monospacedDigit()
                if market.unpriced > 0 || market.fallback > 0 {
                    Text(market.unpriced > 0 ? "\(market.unpriced) unpriced" : "\(market.fallback) saved")
                        .font(.caption).foregroundStyle(.secondary)
                }
            }.layoutPriority(1)
        }.padding(.vertical, 3)
    }

    private var newListSheet: some View {
        NavigationStack {
            Form {
                Section("List name") {
                    TextField("For example, Saturday inventory", text: $newName)
                        .focused($nameFocused).submitLabel(.done).onSubmit { nameFocused = false }
                        .accessibilityIdentifier("savedLists.newName")
                }
                Text("Add cards by scanning or searching the catalog.").font(.caption).foregroundStyle(.secondary)
            }
            .navigationTitle("New List").navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Cancel") { showingNewList = false } }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Create") { createList() }
                        .disabled(newName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                        .accessibilityIdentifier("savedLists.create")
                }
            }
            .failureAlert($creationError)
        }.presentationDetents([.medium])
    }

    private func createList() {
        let name = newName.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty else { return }
        let list = CardList(name: name)
        context.insert(list)
        do {
            try CardListService.save(context)
            showingNewList = false
            newName = ""
        } catch {
            context.delete(list)
            creationError = error.localizedDescription
        }
    }
}

struct ListDeletionConfirmationView: View {
    @Environment(\.modelContext) private var context
    @Environment(\.dismiss) private var dismiss
    @State private var model: ListDeletionModel
    init(request: ListDeletionRequest) { _model = State(initialValue: ListDeletionModel(request: request)) }
    var body: some View {
        NavigationStack {
            Form {
                Section {
                    Text(model.request.name).font(.headline)
                    Text("This list and its \(model.request.quantity) cards will be deleted.")
                    if model.request.isImportedInventory {
                        Text("This removes the saved copy from this iPhone. Import again to download your TCGTracking inventory.")
                            .font(.subheadline).foregroundStyle(.secondary)
                    }
                    Text("Saved offer estimates and session history will stay in All Sessions.")
                        .font(.subheadline).foregroundStyle(.secondary)
                }
            }
            .safeAreaInset(edge: .bottom, spacing: 0) {
                VStack(spacing: 12) {
                    if let error = model.error {
                        Text(error).font(.footnote).foregroundStyle(.red)
                            .fixedSize(horizontal: false, vertical: true).accessibilityIdentifier("listDeletion.error")
                    }
                    if model.isDeleting { ProgressView("Deleting list…") }
                    Button(role: .destructive) {
                        if model.confirm(context: context) { dismiss() }
                    } label: {
                        Text(model.error == nil ? "Delete List" : "Retry Delete")
                            .multilineTextAlignment(.center).fixedSize(horizontal: false, vertical: true)
                            .frame(maxWidth: .infinity, minHeight: 44)
                    }.buttonStyle(.borderedProminent).tint(.red).controlSize(.large)
                        .disabled(model.isDeleting || model.didDelete)
                        .accessibilityIdentifier("listDeletion.confirm")
                }
                .padding(16).frame(maxWidth: .infinity).background(.regularMaterial)
            }
            .navigationTitle("Delete List?").navigationBarTitleDisplayMode(.inline)
                .toolbar {
                    ToolbarItem(placement: .cancellationAction) {
                        Button("Cancel") { model.cancel(); dismiss() }
                            .disabled(model.isDeleting).accessibilityIdentifier("listDeletion.cancel")
                    }
                }
        }.presentationDetents([.medium, .large])
            .interactiveDismissDisabled(model.isDeleting)
            .onAppear { model.presented() }
            .onDisappear { model.dismissed() }
    }
}

@MainActor @ViewBuilder private func marketStatus(_ total: ListMarketTotal) -> some View {
    if ListMarketPrices.shared.isRefreshing {
        Text("Updating market prices…").font(.caption).foregroundStyle(.secondary)
    } else if let note = total.note {
        Text(note).font(.caption).foregroundStyle(.secondary)
            .accessibilityIdentifier("list.marketStatus")
    }
}

@MainActor struct CardListView: View {
    private enum ReviewDestination: Hashable {
        case scanner(UUID)
        case savedOffers(UUID)
        case workingInventory(ShowInventoryLocation)
        case inventoryPriceTags(ShowInventorySource.ID, ShowInventoryLocation)
    }
    private struct ReceiptRoute: Identifiable { let id: UUID }
    private struct OfferCheckoutRoute: Identifiable {
        let id = UUID()
        let context: ShowTransactionOfferContext
    }
    private struct QuantitySelection: Identifiable {
        let id: UUID
        let card: CardCandidate
        let openingQuantity: Int
        let hasShowTransfer: Bool
    }
    @Bindable var list: CardList
    @Environment(\.modelContext) private var context
    @Environment(\.scenePhase) private var scenePhase
    var session: ScanSession? = nil
    var onContinueScanning: (() -> Void)? = nil
    var onFinishScanning: (() -> Void)? = nil
    var transactionEditing = false
    @Query private var sessions: [ScanSession]
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    private enum ReviewSection: String, CaseIterable { case cards = "Cards", offer = "Offer" }
    @State private var reviewSection = ReviewSection.cards
    @State private var openingScanner = false
    @State private var offerCardPrice = ""
    @State private var offerTransactionMode = TradeTransactionMode.cashOnly
    @State private var restoredOfferInputs = false
    @State private var continueGame = "Pokémon"
    @State private var confirmContinue = false
    @State private var reviewDestination: ReviewDestination?
    @State private var destinationSession: ScanSession?
    @State private var search = ""
    @FocusState private var searchFocused: Bool
    @State private var sort = "Scan Order"
    @State private var rename = false
    @State private var name = ""
    @State private var error: String?
    @State private var selectedCard: InventoryCard?
    @State private var editingQuantity: QuantitySelection?
    @State private var showingCatalogSearch = false
    @State private var showingFeedback = false
    @State private var showingListTags = false
    @State private var showingInventoryImport = false
    @State private var showingOfferRates = false
    @State private var exportText = ""
    @State private var exporting = false
    @State private var shareURL: URL?
    @State private var savingOutcome = false
    @State private var outcomeError: String?
    @State private var outcomeBudgetMessage: String?
    @State private var pendingOutcomeBudget = false
    @State private var isVisible = false
    @State private var transactionStore: ShowBudgetStore
    @State private var offerCheckoutRoute: OfferCheckoutRoute?
    @State private var receiptRoute: ReceiptRoute?
    @State private var recentTransactionID: UUID?
    @State private var confirmingOwnedInventory = false
    @State private var addedLabels: [ShowInventorySelectionKey: Int] = [:]
    @State private var showingAddedLabels = false
    @State private var ownedInventoryLocation = ShowInventoryLocation.unassigned
    @State private var choosingWorkingInventory = false
    @State private var ownedInventoryMessage: String?
    @State private var missingPrices: MissingListPricesModel
    @State private var showingMissingPriceStatus = false

    init(list: CardList, session: ScanSession? = nil,
         onContinueScanning: (() -> Void)? = nil, onFinishScanning: (() -> Void)? = nil,
         transactionEditing: Bool = false,
         transactionStore: ShowBudgetStore? = nil, missingPricesModel: MissingListPricesModel? = nil) {
        self.list = list; self.session = session
        self.onContinueScanning = onContinueScanning; self.transactionEditing = transactionEditing
        self.onFinishScanning = onFinishScanning
        _transactionStore = State(initialValue: transactionStore ?? .shared)
        _missingPrices = State(initialValue: missingPricesModel ?? MissingListPricesModel())
    }
    private var inventoryTransaction: ShowTransactionReceipt? { transactionStore.transaction(forListID: list.id) }
    private var reviewSession: ScanSession? { session ?? sessions.first { $0.listID == list.id } }
    private var missingPriceStatus: some View {
        HStack(alignment: .center, spacing: 12) {
            VStack(alignment: .leading, spacing: 4) {
                if missingPrices.isRunning {
                    Text("Checking \(missingPrices.completed) of \(missingPrices.total) entries")
                        .font(.caption.weight(.semibold))
                        .accessibilityIdentifier("list.priceRefresh.progress")
                    ProgressView(value: missingPrices.progress).accessibilityLabel("Refreshing missing prices")
                } else {
                    Text(missingPrices.summary ?? "No missing prices to refresh.")
                        .font(.caption).foregroundStyle(.secondary)
                        .accessibilityIdentifier("list.priceRefresh.status")
                    if let error = missingPrices.error {
                        Text(error).font(.caption).foregroundStyle(.orange)
                            .accessibilityIdentifier("list.priceRefresh.error")
                    }
                }
            }.frame(maxWidth: .infinity, alignment: .leading)
            if missingPrices.isRunning {
                Button("Cancel") { missingPrices.cancel() }
                    .accessibilityIdentifier("list.priceRefresh.cancel")
            } else {
                Button { showingMissingPriceStatus = false } label: { Image(systemName: "xmark.circle") }
                    .accessibilityLabel("Dismiss price refresh summary")
                    .accessibilityIdentifier("list.priceRefresh.dismiss")
            }
        }.padding(.horizontal, 16).padding(.vertical, 10).background(.bar)
    }
    private var marketPrices: ListMarketPrices { .shared }
    private var marketRows: [InventoryCard] { list.isCardShowInventory ? [] : list.cards }
    private func marketValue(_ card: CardCandidate) -> ListMarketValue {
        if list.isCardShowInventory {
            return ListMarketValue(price: card.marketPrice, metadata: nil, isFallback: true)
        }
        return marketPrices.value(for: card)
    }
    var filtered: [InventoryCard] {
        list.orderedCards.filter { search.isEmpty || [$0.snapshot.name, $0.snapshot.set, $0.snapshot.number, $0.snapshot.identity.productID].contains { $0.localizedCaseInsensitiveContains(search) } }
            .sorted {
                switch sort {
                case "Scan Order": return $0.addedAt == $1.addedAt ? $0.id.uuidString < $1.id.uuidString : $0.addedAt < $1.addedAt
                case "Value":
                    let left = marketValue($0.snapshot).subtotal($0.quantity) ?? -1
                    let right = marketValue($1.snapshot).subtotal($1.quantity) ?? -1
                    return left > right
                default: return $0.snapshot.name.localizedStandardCompare($1.snapshot.name) == .orderedAscending
                }
            }
    }
    var body: some View {
        List {
            if dynamicTypeSize.isAccessibilitySize {
                reviewMetadata
                if showingMissingPriceStatus { missingPriceStatus }
            }
            if reviewSection == .cards { cardRows }
            else { offerSection }
        }
            .contentMargins(.top, 4, for: .scrollContent)
            .modifier(ListMarketRefresh(rows: marketRows))
            .navigationTitle(reviewSession == nil ? list.name : "Review & Offer")
            .navigationBarTitleDisplayMode(.inline)
            .sheet(isPresented: $showingFeedback) { QuickFeedbackSheet(area: .lists, screen: "List review") }
            .navigationDestination(isPresented: $showingListTags) {
                SavedListPriceTagsView(list: list, store: transactionStore)
            }
            .scrollDismissesKeyboard(.interactively)
            .safeAreaInset(edge: .top) {
                VStack(spacing: 0) {
                    reviewSummary
                    if showingMissingPriceStatus && !dynamicTypeSize.isAccessibilitySize { missingPriceStatus }
                }
            }
            .safeAreaInset(edge: .bottom) { reviewActions }
            .onChange(of: reviewSection) { _, _ in
                DiagnosticLog.shared.activity(.action, screen: .listReview, action: .changeSection,
                    state: .init(cardCount: list.quantity))
                endListSearchEditing()
            }
            .onAppear {
                isVisible = true; openingScanner = false
                DiagnosticLog.shared.activity(.screen, screen: .listReview, state: .init(cardCount: list.quantity))
                continueGame = reviewSession?.game ?? list.orderedCards.first?.snapshot.identity.game ?? "Pokémon"
                restoreOfferInputs()
                synchronizeBudgetOutcomes()
            }
            .onDisappear {
                DiagnosticLog.shared.activity(.exit, screen: .listReview, state: .init(cardCount: list.quantity))
                missingPrices.cancel()
                isVisible = false
            }
            .onChange(of: list.quantity) { _, count in
                guard isVisible else { return }
                DiagnosticLog.shared.activity(.state, screen: .listReview, state: .init(cardCount: count))
            }
            .onChange(of: scenePhase) { _, phase in
                if isVisible && phase == .active { synchronizeBudgetOutcomes() }
                if phase == .background { missingPrices.cancel() }
            }
            .confirmationDialog("Continue this list?", isPresented: $confirmContinue) {
                Button("Continue Scanning") {
                    guard reviewDestination == nil else { return }
                    do {
                        if let session = reviewSession {
                            try SessionService.resume(session, context: context, finishingOtherSession: true)
                            openingScanner = true; continueScanning(session)
                        } else {
                            let continued = try SessionService.continueList(list, game: continueGame, context: context, finishingOtherSession: true)
                            openingScanner = true; continueScanning(continued)
                        }
                        DiagnosticLog.shared.record("navigation.scan_opened", ["phase": "standalone_list"])
                    }
                    catch { self.error = error.localizedDescription }
                }.accessibilityIdentifier("list.confirmContinueScanning")
            } message: { Text("New cards append to this list. Any other active session will be finished and kept.") }
            // Register destinations on the List itself, never on a lazily
            // created offer row. One route permits only one push at a time.
            .navigationDestination(item: $reviewDestination) { destination in
                switch destination {
                case .scanner(let id):
                    if let batch = navigationSession(id) {
                        ScannerView(session: batch, list: list, onReturnToList: {
                            // This list is already directly beneath the scanner.
                            showFinishedCards()
                            reviewDestination = nil
                        })
                    }
                    else { ContentUnavailableView("Session unavailable", systemImage: "tray") }
                case .savedOffers(let id):
                    if let batch = navigationSession(id) { SavedOffersView(session: batch) }
                    else { ContentUnavailableView("Session unavailable", systemImage: "tray") }
                case .workingInventory(let location):
                    ShowWorkingInventoryView(store: transactionStore, initialGame: "", initialSourceID: .list(list.id),
                                             initialSourceName: list.name, initialLocation: location)
                case let .inventoryPriceTags(source, location):
                    PriceTagsView(store: transactionStore, initialSourceID: source, initialSourceName: list.name,
                                  inventoryLocation: location, returnToSource: true)
                }
            }
            .toolbar {
                ToolbarItemGroup(placement: .keyboard) {
                    if searchFocused {
                        Spacer()
                        Button("Done") { endListSearchEditing() }
                            .fixedSize().frame(minWidth: 64, minHeight: 44)
                            .accessibilityIdentifier("list.keyboardDone")
                    }
                }
                if !list.isCardShowInventory {
                    ToolbarItem(placement: .topBarTrailing) {
                        Button("Search & Add Card", systemImage: "plus") {
                            DiagnosticLog.shared.activity(.action, screen: .listReview, action: .openManualSearch,
                                state: .init(cardCount: list.quantity))
                            showingCatalogSearch = true
                        }
                            .accessibilityIdentifier("list.searchAndAdd")
                    }
                }
                if canOfferInventory && list.cards.count > 1 {
                    ToolbarItem(placement: .topBarTrailing) { addInventoryButton.labelStyle(.iconOnly) }
                }
                ToolbarItem(placement: .topBarTrailing) {
                    Menu {
                        if !list.isCardShowInventory { Button("Rename") { name = list.name; rename = true } }
                        if !list.isCardShowInventory {
                            Button("Refresh Missing Prices", systemImage: "arrow.clockwise") {
                                endListSearchEditing()
                                showingMissingPriceStatus = true
                                DiagnosticLog.shared.activity(.action, screen: .listReview, action: .refreshMissingPrices,
                                    state: .init(cardCount: list.quantity))
                                _ = missingPrices.start(list: list, context: context)
                            }.disabled(missingPrices.isRunning || list.unpricedQuantity == 0)
                                .accessibilityIdentifier("list.refreshMissingPrices")
                        }
                        Button("Export CSV to Files", systemImage: "square.and.arrow.up") { exportCSV() }
                            .disabled(list.cards.isEmpty || exporting || shareURL != nil).accessibilityIdentifier("list.exportCSV")
                        Button("Share CSV", systemImage: "paperplane") { share() }
                            .disabled(list.cards.isEmpty || exporting || shareURL != nil).accessibilityIdentifier("list.shareCSV")
                        if let session = reviewSession {
                            Button("Offer Percentages", systemImage: "percent") { showingOfferRates = true }
                                .accessibilityIdentifier("list.offerPercentages")
                            if (try? session.savedOffers().isEmpty) == false {
                                Button("Previous Estimates", systemImage: "clock.arrow.circlepath") {
                                    open(.savedOffers(session.id), session: session)
                                }
                            }
                        }
                        if !transactionEditing {
                            Button("Clear List Outcome", systemImage: "arrow.uturn.backward") { recordOutcome(nil) }
                                .disabled(list.transactionOutcomeData == nil || savingOutcome || pendingOutcomeBudget || inventoryTransaction != nil || transactionStore.hasOwnedInventory(forListID: list.id))
                                .accessibilityIdentifier("list.clearOutcome")
                        }
                        Divider()
                        Button("Quick feedback", systemImage: "ladybug") { showingFeedback = true }
                            .accessibilityIdentifier("quickFeedback.open")
                    } label: {
                        Image(systemName: "ellipsis.circle")
                            .frame(width: 44, height: 44).contentShape(Rectangle())
                    }
                        .accessibilityLabel("List options")
                        .accessibilityIdentifier("list.options")
                }
            }
            .alert("Rename List", isPresented: $rename) {
                TextField("Name", text: $name)
                Button("Save") { if !name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { list.name = name; save() } }
                Button("Cancel", role: .cancel) {}
            }
            .navigationDestination(item: $selectedCard) { item in
                CardResearchView(card: item.snapshot, initialSection: .market,
                    context: list.isCardShowInventory ? .importedCard(item) : .savedCard(item))
            }
            .confirmationDialog("View Inventory", isPresented: $choosingWorkingInventory) {
                let counts = availableQuantities(for: .list(list.id))
                ForEach(ShowWebsiteLocations.shared.availableLocations.filter { counts[$0, default: 0] > 0 }) { location in
                    Button("\(location.title) · \(counts[location, default: 0].formatted())") {
                        reviewDestination = .workingInventory(location)
                    }.accessibilityIdentifier("list.viewInventory." + location.rawValue)
                }
                Button("Cancel", role: .cancel) {}
            }
            .sheet(isPresented: $confirmingOwnedInventory, onDismiss: {
                showingAddedLabels = !addedLabels.isEmpty
            }) { ownedInventoryDestination }
            .sheet(isPresented: $showingAddedLabels, onDismiss: { addedLabels = [:] }) {
                InventoryLabelFlowView(selectedQuantities: addedLabels, inventoryStore: transactionStore,
                    sourceID: .list(list.id), sourceName: list.name, onPrintingCompleted: { showingAddedLabels = false })
            }
            .sheet(isPresented: $showingOfferRates) {
                if let session = reviewSession { SessionRatesView(session: session) }
            }
            .sheet(item: $editingQuantity) { selection in
                ListRowQuantityEditor(card: selection.card, openingQuantity: selection.openingQuantity,
                    hasShowTransfer: selection.hasShowTransfer) { count in
                    guard list.modelContext === context,
                          !context.deletedModelsArray.contains(where: { ObjectIdentifier($0) == ObjectIdentifier(list) }),
                          let row = list.cards.first(where: { $0.id == selection.id }) else {
                        throw ScannerRowRemovalFailure.missingRow
                    }
                    try SessionService.setRowQuantity(row, in: list, to: count, expectedQuantity: selection.openingQuantity,
                                                     context: context)
                }
            }
            .safeAreaInset(edge: .bottom, spacing: 0) {
                ShowRecentTransaction(store: transactionStore, transactionID: $recentTransactionID)
            }
            .sheet(item: $offerCheckoutRoute) { route in
                ShowTransactionForm(store: transactionStore, initialKind: route.context.kind, initialListID: list.id,
                    offerContext: route.context, onRecorded: { recentTransactionID = $0 })
            }
            .sheet(item: $receiptRoute) { route in
                NavigationStack {
                    ShowTransactionDetailView(transactionID: route.id, store: transactionStore, onDone: { receiptRoute = nil })
                }
            }
            .sheet(isPresented: $showingInventoryImport) {
                NavigationStack {
                    Group {
                        if let location = list.cardShowInventory?.websiteLocation {
                            CardShowInventoryView(workingStore: transactionStore, entry: .website, inventoryLocation: location)
                        } else {
                            CardShowInventoryWebsiteLocationsView(workingStore: transactionStore)
                        }
                    }
                        .toolbar { ToolbarItem(placement: .cancellationAction) { Button("Done") { showingInventoryImport = false } } }
                }
            }
            .sheet(isPresented: $showingCatalogSearch) {
                ManualCardSearchView(list: list, game: reviewSession?.game ?? list.orderedCards.first?.snapshot.identity.game ?? continueGame,
                    allowsGameChange: reviewSession == nil && list.cards.isEmpty)
            }
            .sheet(isPresented: Binding(get: { shareURL != nil }, set: { if !$0 { cleanupShare() } })) {
                if let shareURL { ShareSheet(url: shareURL) }
            }
            .fileExporter(isPresented: $exporting, document: CSVDocument(text: exportText), contentType: .commaSeparatedText, defaultFilename: "CardShowList.csv") { result in
                if case .failure(let failure) = result { DiagnosticLog.shared.failure("csv.export_failed", failure); error = failure.localizedDescription }
                else { DiagnosticLog.shared.record("csv.exported") }
            }.failureAlert($error)
    }
    @ViewBuilder private var cardRows: some View {
        if !transactionEditing, list.cards.contains(where: { $0.binderPageID != nil }) {
            BinderPagesLink(rows: SavedBinderPage.rows(in: list), sourceID: list.id)
        }
        if list.isCardShowInventory {
            Section("TCGTracking inventory") {
                if let link = list.cardShowInventory {
                    Text("Saved on this iPhone · Updated " + link.refreshedAt.formatted(date: .abbreviated, time: .shortened))
                        .font(.caption).foregroundStyle(.secondary)
                }
                if let link = list.cardShowInventory, link.websiteLocation != nil {
                    Text("This snapshot mirrors \(link.locationName). Use an editable copy to change cards locally.")
                        .font(.caption).foregroundStyle(.secondary)
                } else {
                    Text("This is a saved snapshot from the former combined Card Show location.")
                        .font(.caption).foregroundStyle(.secondary)
                    if list.cardShowInventory?.pendingWorkingSync == true {
                        Text("This snapshot has a pending inventory update. Use the current website locations for fresh counts.")
                            .font(.caption).foregroundStyle(.secondary)
                    }
                }
            }
        }
        if !list.cards.isEmpty {
            let layout = dynamicTypeSize >= .xxLarge
                ? AnyLayout(VStackLayout(alignment: .leading, spacing: 4))
                : AnyLayout(HStackLayout(spacing: 8))
            layout {
                Menu {
                    Picker("Sort", selection: $sort) {
                        ForEach(["Scan Order", "Name", "Value"], id: \.self) { key in
                            Text(sortTitle(key)).tag(key)
                        }
                    }
                } label: {
                    Label(sortTitle(sort), systemImage: "arrow.up.arrow.down")
                        .frame(minHeight: 44)
                }.accessibilityIdentifier("list.sort")
                if !transactionEditing, let labelSource = SavedListLabelSource.forList(list, store: transactionStore) {
                    if dynamicTypeSize < .xxLarge { Spacer(minLength: 0) }
                    savedListPriceTags(labelSource)
                }
            }.buttonStyle(.borderless).font(.subheadline.weight(.medium))
                .listRowInsets(EdgeInsets(top: 0, leading: 12, bottom: 0, trailing: 12))
        }
        if list.cards.isEmpty { ContentUnavailableView("No cards yet", systemImage: "rectangle.stack", description: Text(list.isCardShowInventory ? "Your last imported location is empty. Refresh inventory to check for changes." : "Open the scanner to add cards.")) }
        else if filtered.isEmpty { ContentUnavailableView.search(text: search) }
        ForEach(filtered) { item in
            cardRow(item).swipeActions {
                if !list.isCardShowInventory {
                    Button("Remove", role: .destructive) {
                        do {
                            try SessionService.removeScannedRow(item, from: list, session: reviewSession,
                                context: context, store: transactionStore)
                        } catch { self.error = error.localizedDescription }
                    }
                }
            }
        }

        if canOfferInventory && list.cards.count == 1 {
            addInventoryButton.buttonStyle(.borderless)
        }
    }

    private func sortTitle(_ key: String) -> String {
        key == "Scan Order" && list.isCardShowInventory ? "Import Order" : key
    }

    private var priceTagsLabel: some View {
        Label("Price tags", systemImage: "tag").frame(minHeight: 44).accessibilityLabel("Print Price Tags")
    }

    @ViewBuilder private func savedListPriceTags(_ labelSource: SavedListLabelSource) -> some View {
        switch labelSource {
        case .standalone:
            Button { showingListTags = true } label: {
                priceTagsLabel
            }.accessibilityIdentifier("list.printPriceTags")
        case let .inventory(.namedWebsite(location, id)):
            Button {
                reviewDestination = .inventoryPriceTags(.namedWebsite(location, id), location)
            } label: {
                priceTagsLabel
            }.accessibilityIdentifier("list.printPriceTags")
        case .inventory(let source):
            let counts = availableQuantities(for: source)
            let locations = ShowWebsiteLocations.shared.availableLocations.filter { counts[$0, default: 0] > 0 }
            if locations.count > 1 {
                Menu {
                    ForEach(locations) { location in
                        Button("\(location.title) · \(counts[location, default: 0].formatted())") {
                            reviewDestination = .inventoryPriceTags(source, location)
                        }.accessibilityIdentifier("list.printPriceTags." + location.rawValue)
                    }
                } label: {
                    priceTagsLabel
                }.accessibilityIdentifier("list.printPriceTags")
            } else {
                Button {
                    reviewDestination = .inventoryPriceTags(source, locations.first ?? lastOwnedInventoryLocation)
                } label: {
                    priceTagsLabel
                }.accessibilityIdentifier("list.printPriceTags")
            }
        }
    }

    private func cardRow(_ item: InventoryCard) -> some View {
        let card = item.snapshot
        let canEdit = SessionService.canEditQuantity(of: item, in: list)
        let quote = marketValue(card)
        let details = [card.identity.printing, InventoryLabelDraft.shortCondition(card.identity.condition), card.identity.language]
            .filter { !$0.isEmpty }.joined(separator: " · ")
        let setAndNumber = [card.set, card.number.isEmpty ? "" : "#\(card.number)"]
            .filter { !$0.isEmpty }.joined(separator: " · ")
        let overridden = item.cashOverrideText != nil || item.tradeOverrideText != nil || item.maximumOverrideText != nil
        let overrideNote = OfferOverrideFeedback.badge(hasOverrides: overridden, marketPrice: quote.price)
        let spokenDetails = [card.name, setAndNumber, card.identity.printing, card.identity.condition, card.identity.language, item.inventoryLocation?.title ?? "",
            quote.label(quantity: item.quantity), "Qty \(item.quantity)", overrideNote.map { "Offer override: " + $0 } ?? ""]
            .filter { !$0.isEmpty }.joined(separator: ", ")
        let layout = dynamicTypeSize.isAccessibilitySize
            ? AnyLayout(VStackLayout(alignment: .leading, spacing: 4))
            : AnyLayout(HStackLayout(alignment: .center, spacing: 8))
        return layout {
            Button {
                DiagnosticLog.shared.activity(.action, screen: .listReview, action: .openCard,
                    state: .init(cardCount: list.quantity))
                endListSearchEditing()
                selectedCard = item
            } label: {
                HStack(spacing: 9) {
                    CardImageView(url: card.imageURL, context: .thumbnail) { phase in
                        if let image = phase.image { image.resizable().scaledToFit() }
                        else {
                            RoundedRectangle(cornerRadius: 5).fill(.quaternary)
                                .overlay { Image(systemName: "rectangle.portrait").foregroundStyle(.secondary) }
                        }
                    }.frame(width: 39, height: 55).clipShape(RoundedRectangle(cornerRadius: 5))
                        .accessibilityIdentifier("list.cardThumbnail").accessibilityHidden(true)
                    VStack(alignment: .leading, spacing: 2) {
                        Text(card.name).font(.subheadline.bold()).fixedSize(horizontal: false, vertical: true)
                        if !setAndNumber.isEmpty { Text(setAndNumber).font(.caption).foregroundStyle(.secondary) }
                        Text(details).font(.caption).foregroundStyle(.secondary)
                        if let destination = item.inventoryLocation {
                            Label(destination.title, systemImage: "shippingbox")
                                .font(.caption).foregroundStyle(.secondary)
                                .accessibilityIdentifier("list.scanDestination." + item.id.uuidString)
                        }
                        if let overrideNote {
                            Text("Offer override · " + overrideNote).font(.caption).foregroundStyle(.secondary)
                        }
                    }.frame(maxWidth: .infinity, alignment: .leading)
                }.frame(maxWidth: .infinity, minHeight: 55, alignment: .leading).contentShape(Rectangle())
            }.buttonStyle(.plain).accessibilityLabel(spokenDetails)
                .accessibilityIdentifier("list.card." + item.id.uuidString)

            VStack(alignment: .trailing, spacing: 0) {
                Text(quote.subtotal(item.quantity)?.money ?? "Unpriced")
                    .font(.subheadline.bold()).monospacedDigit()
                if item.quantity > 1, let price = quote.price {
                    Text(price.money + " each").font(.caption).foregroundStyle(.secondary)
                }
                if canEdit {
                    Button {
                        endListSearchEditing()
                        editingQuantity = .init(id: item.id, card: card, openingQuantity: item.quantity,
                            hasShowTransfer: transactionStore.inventorySource(id: .list(list.id)) != nil)
                    } label: {
                        Label("× \(item.quantity.formatted())", systemImage: "pencil")
                            .font(.subheadline.weight(.semibold)).monospacedDigit()
                            .padding(.horizontal, 8).frame(minHeight: 32)
                            .background(Color.accentColor.opacity(0.1), in: RoundedRectangle(cornerRadius: 8))
                            .frame(minWidth: 44, minHeight: 44).contentShape(Rectangle())
                    }.buttonStyle(.borderless)
                        .accessibilityLabel("Edit quantity for \(card.name)").accessibilityValue(item.quantity.formatted())
                        .accessibilityIdentifier("list.cardQuantity." + item.id.uuidString)
                } else {
                    Text("Qty \(item.quantity.formatted())").font(.subheadline).foregroundStyle(.secondary)
                }
            }.layoutPriority(1)
        }.listRowInsets(EdgeInsets(top: 2, leading: 12, bottom: 2, trailing: 12))
    }

    private var offerSection: some View {
        Section {
            if let session = reviewSession {
                SessionReviewHeader(session: session, list: list, totals: currentOfferTotals,
                    onContinue: { continueScanning(session) },
                    onFinish: onFinishScanning ?? showFinishedCards,
                    myCardPriceText: $offerCardPrice, transactionMode: $offerTransactionMode,
                    restoredInputs: $restoredOfferInputs,
                    outcomeActions: transactionEditing ? nil : { totals, transaction in AnyView(listOutcomeActions(totals: totals, transaction: transaction)) },
                    showsContinueAction: false)
                    .buttonStyle(.borderless)
            } else {
                let totals = currentOfferTotals
                CashOfferPreview(totals: totals, rates: SessionService.defaults())
                DisclosureGroup("Offer calculation") {
                    OfferBreakdownView(totals: totals, rates: SessionService.defaults())
                }
                if !transactionEditing { listOutcomeActions(totals: totals, transaction: nil) }
                if !list.isCardShowInventory {
                    Picker("Game for continued scanning", selection: $continueGame) {
                        ForEach(CatalogOptions.games(including: continueGame), id: \.self) { Text($0) }
                    }
                }
            }
        }
    }

    private var importedValue: String {
        if list.quantity > 0 && list.unpricedQuantity == list.quantity { return "Market unavailable" }
        return list.knownValue.money + (list.unpricedQuantity > 0 ? " known" : " imported")
    }

    private var reviewMetadata: some View {
        let market = marketPrices.total(for: marketRows)
        let status = ShowTransactionListService.outcomeTitle(for: list, store: transactionStore)
        return VStack(alignment: .leading, spacing: 6) {
            summaryValues(market)
            if !transactionEditing && !list.isCardShowInventory && status != "No status" {
                HStack {
                    Text(status).accessibilityIdentifier("list.outcomeValue")
                    Spacer()
                    if let recordedAt = inventoryTransaction?.recordedAt ?? list.outcomeRecord?.recordedAt {
                        Text(recordedAt.formatted(date: .abbreviated, time: .shortened))
                            .accessibilityIdentifier("list.outcomeRecordedAt")
                    }
                }.font(.caption).foregroundStyle(.secondary)
            }
            if !transactionEditing && !list.isCardShowInventory && (pendingOutcomeBudget || outcomeError != nil) {
                Button {
                    reviewSection = .offer
                } label: {
                    Label(pendingOutcomeBudget ? "Outcome sync needs attention" : "Review outcome error", systemImage: "exclamationmark.circle")
                        .font(.caption)
                }.buttonStyle(.borderless).foregroundStyle(.orange)
                    .accessibilityIdentifier("list.outcomeAttention")
            }
        }
    }

    private var reviewSummary: some View {
        VStack(alignment: .leading, spacing: 6) {
            if !dynamicTypeSize.isAccessibilitySize { reviewMetadata }
            Picker("List section", selection: $reviewSection) {
                ForEach(ReviewSection.allCases, id: \.self) { Text($0.rawValue).tag($0) }
            }.pickerStyle(.segmented).accessibilityIdentifier("list.section")
            if reviewSection == .cards { listLookup }
        }.padding(.horizontal, 16).padding(.vertical, 10).background(.regularMaterial)
    }

    private func summaryValues(_ market: ListMarketTotal) -> some View {
        let layout = dynamicTypeSize.isAccessibilitySize
            ? AnyLayout(VStackLayout(alignment: .leading, spacing: 4))
            : AnyLayout(HStackLayout(alignment: .center, spacing: 10))
        return VStack(alignment: .leading, spacing: 4) {
            layout {
                VStack(alignment: .leading, spacing: 2) {
                    if reviewSession != nil {
                        Text(list.name).font(.headline).lineLimit(2).accessibilityIdentifier("list.name")
                    }
                    Text(ListMarketTotal.cardCount(list.quantity)).font(.subheadline)
                        .foregroundStyle(.secondary).accessibilityIdentifier("list.quantity")
                }.frame(maxWidth: .infinity, alignment: .leading)
                if list.isCardShowInventory {
                    Text(importedValue).font(.headline).monospacedDigit()
                } else {
                    VStack(alignment: .trailing, spacing: 2) {
                        Text(market.amount).font(.headline).monospacedDigit().accessibilityLabel(market.label)
                        Text(market.sourceTitle).font(.caption).foregroundStyle(.secondary)
                    }.layoutPriority(1)
                }
            }
            if !list.isCardShowInventory && (market.unpriced > 0 || market.fallback < market.quantity || marketPrices.isRefreshing) {
                marketStatus(market)
            }
        }
    }

    private var listLookup: some View {
        HStack(spacing: 8) {
            Image(systemName: "magnifyingglass").foregroundStyle(.secondary)
                .accessibilityHidden(true)
            TextField("Search cards in this list", text: $search)
                .frame(minHeight: 44).focused($searchFocused)
                .textInputAutocapitalization(.never).autocorrectionDisabled()
                .submitLabel(.search).onSubmit { endListSearchEditing() }
                .accessibilityLabel("Search cards in this list")
                .accessibilityIdentifier("list.search")
            if !search.isEmpty {
                Button {
                    search = ""
                    searchFocused = true
                } label: {
                    Image(systemName: "xmark.circle.fill").foregroundStyle(.secondary)
                        .frame(minWidth: 44, minHeight: 44)
                }.buttonStyle(.plain)
                    .accessibilityLabel("Clear list search")
                    .accessibilityIdentifier("list.clearSearch")
            }
        }.padding(.horizontal, 10).frame(minHeight: 44)
            .background(Color(uiColor: .tertiarySystemFill), in: RoundedRectangle(cornerRadius: 10))
    }

    private func endListSearchEditing() {
        searchFocused = false
        UIApplication.shared.sendAction(#selector(UIResponder.resignFirstResponder), to: nil, from: nil, for: nil)
    }

    @ViewBuilder private var reviewActions: some View {
        if list.isCardShowInventory {
            Button { showingInventoryImport = true } label: {
                Label(list.cardShowInventory?.websiteLocation == nil ? "Choose Website Location" : "Inventory Source", systemImage: "shippingbox")
                    .frame(maxWidth: .infinity, minHeight: 44)
            }.buttonStyle(.borderedProminent)
                .accessibilityIdentifier("list.manageCardShowInventory")
                .accessibilityHint("Rescan your show stock, refresh the imported snapshot, or make an editable copy.")
                .padding(.horizontal, 16).padding(.vertical, 10).background(.regularMaterial)
        } else {
            VStack(spacing: 8) {
                Group {
                    if dynamicTypeSize.isAccessibilitySize {
                        VStack(spacing: 8) { primaryReviewActions }
                    } else {
                        HStack(spacing: 12) { primaryReviewActions }
                    }
                }
                if let ownedInventoryMessage {
                    Text(ownedInventoryMessage).font(.caption).foregroundStyle(.secondary)
                        .accessibilityIdentifier("list.inventoryAdded")
                }
            }.padding(.horizontal, 16).padding(.vertical, 10).background(.regularMaterial)
        }
    }

    private var canOfferInventory: Bool {
        !transactionEditing && !list.isCardShowInventory && reviewSection == .cards &&
            inventoryTransaction == nil && recordedTransaction == nil && ownedInventoryPending.quantity > 0
    }

    private var addInventoryButton: some View {
        Button {
            endListSearchEditing()
            ownedInventoryLocation = ShowWebsiteLocations.shared.availableLocations.contains(lastOwnedInventoryLocation)
                ? lastOwnedInventoryLocation : .unassigned
            confirmingOwnedInventory = true
        } label: {
            Label("Add to Inventory", systemImage: "shippingbox").frame(minWidth: 44, minHeight: 44)
        }.disabled(!transactionStore.isLoaded || transactionStore.isSaving || savingOutcome || pendingOutcomeBudget)
            .accessibilityIdentifier("list.addOwnedInventory")
            .accessibilityHint("Add cards you already own without recording a purchase.")
    }

    @ViewBuilder private var primaryReviewActions: some View {
        Button(action: requestContinueScanning) {
            Label("Scan", systemImage: "viewfinder")
                .font(.subheadline.weight(.semibold)).fixedSize(horizontal: true, vertical: false)
                .frame(minWidth: 64, minHeight: 44)
        }.buttonStyle(.bordered).disabled(openingScanner)
            .accessibilityLabel("Continue Scanning")
            .accessibilityIdentifier("list.continueScanning")
        if !transactionEditing { recordTransactionButton }
    }

    private var transactionTitle: String {
        if inventoryTransaction != nil { return "View Transaction" }
        if transactionStore.hasOwnedInventory(forListID: list.id) { return "View Inventory" }
        if let recordedTransaction { return recordedTransaction.title }
        if reviewSection == .offer && reviewSession != nil {
            return offerTransactionMode == .cashOnly ? "Review purchase" : "Review trade"
        }
        return "Record Transaction"
    }

    private var recordTransactionButton: some View {
        Button {
            DiagnosticLog.shared.activity(.action, screen: .listReview,
                action: inventoryTransaction != nil || transactionStore.hasOwnedInventory(forListID: list.id) ? .open : .recordTransaction,
                state: .init(cardCount: list.quantity))
            if let receipt = inventoryTransaction { receiptRoute = ReceiptRoute(id: receipt.id) }
            else if transactionStore.hasOwnedInventory(forListID: list.id) { openWorkingInventory() }
            else { openTransactionCheckout() }
        } label: {
            Text(transactionTitle).font(.subheadline.weight(.semibold)).multilineTextAlignment(.center)
                .frame(maxWidth: .infinity, minHeight: 44)
        }.buttonStyle(.borderedProminent)
            .disabled(savingOutcome || pendingOutcomeBudget)
            .accessibilityIdentifier("list.recordTransaction")
            .accessibilityHint(transactionStore.hasOwnedInventory(forListID: list.id)
                ? "Open the cards already added to your local inventory."
                : "Review a purchase or trade using this scanned list.")
    }

    private func availableQuantities(for source: ShowInventorySource.ID) -> [ShowInventoryLocation: Int] {
        Dictionary(uniqueKeysWithValues: ShowWebsiteLocations.shared.availableLocations.compactMap { location in
            transactionStore.availableInventorySources(in: location).first { $0.id == source }.map {
                (location, $0.quantity)
            }
        })
    }

    private func openWorkingInventory() {
        let counts = availableQuantities(for: .list(list.id))
        let locations = ShowWebsiteLocations.shared.availableLocations.filter { counts[$0, default: 0] > 0 }
        if locations.count > 1 { choosingWorkingInventory = true }
        else { reviewDestination = .workingInventory(locations.first ?? lastOwnedInventoryLocation) }
    }

    private var ownedInventoryPending: ShowOwnedInventoryListService.PendingPlacements {
        ShowOwnedInventoryListService.pendingPlacements(for: list, store: transactionStore)
    }

    private var lastOwnedInventoryLocation: ShowInventoryLocation {
        transactionStore.inventoryListAdditions.last { $0.listID == list.id }?.location ?? .unassigned
    }

    private var ownedInventoryDestination: some View {
        let pending = ownedInventoryPending
        let count = pending.quantity
        let destinations = pending.quantities(using: ownedInventoryLocation)
        let destinationsAvailable = Set(destinations.keys).isSubset(of: Set(ShowWebsiteLocations.shared.availableLocations))
        let canAdd = count > 0 && transactionStore.isLoaded && !transactionStore.isSaving && destinationsAvailable
        return NavigationStack {
            Form {
                if pending.unassigned > 0 {
                    Section {
                        Picker(pending.assigned.isEmpty ? "Inventory location" : "Location for unassigned cards",
                            selection: $ownedInventoryLocation) {
                            ForEach(ShowWebsiteLocations.shared.availableLocations) { location in Text(location.title).tag(location) }
                        }.pickerStyle(.menu)
                            .accessibilityIdentifier("list.ownedInventoryLocation")
                        if !pending.assigned.isEmpty {
                            Text("\(pending.unassigned.formatted()) copies without a scan destination")
                                .font(.footnote).foregroundStyle(.secondary)
                        }
                    }
                }
                Section {
                    ForEach(destinations.keys.inDisplayOrder.filter { destinations[$0, default: 0] > 0 }) { location in
                        LabeledContent(location.title, value: destinations[location, default: 0].formatted())
                            .accessibilityIdentifier("list.addDestination." + location.rawValue)
                    }
                } header: {
                    Text("Cards to add")
                } footer: {
                    Text(pending.assigned.isEmpty
                         ? "For cards you already own. Acquisition cost starts as unknown."
                         : "Cards keep their scan destinations. Acquisition cost starts as unknown.")
                }
                if !destinationsAvailable {
                    Text("Enable the scanned destinations in Website Locations, or source this list from the inventory you want.")
                        .font(.footnote)
                }
                Section {
                    Button("Add \(count.formatted()) \(count == 1 ? "Card" : "Cards") to Inventory") {
                        confirmingOwnedInventory = false
                        addOwnedInventory(to: ownedInventoryLocation)
                    }.accessibilityIdentifier("list.confirmAddOwnedInventory")
                    if pending.fitsLabelBatch {
                        Button("Add & Prepare Price Tags", systemImage: "printer") {
                            confirmingOwnedInventory = false
                            addOwnedInventory(to: ownedInventoryLocation, prepareTags: true)
                        }.accessibilityIdentifier("list.addAndPrepareTags")
                    }
                } footer: {
                    Text(pending.fitsLabelBatch
                        ? "Prepare one tag per newly added copy. Review the labels before printing."
                        : "After adding, select smaller batches in Price Tags. Each batch supports up to 250 labels and 100 copies per entry.")
                }.disabled(!canAdd)
            }
            .navigationTitle("Add to Inventory").navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") { confirmingOwnedInventory = false }
                }
            }
        }.presentationDetents([.large])
    }

    private func addOwnedInventory(to location: ShowInventoryLocation, prepareTags: Bool = false) {
        DiagnosticLog.shared.activity(.action, screen: .listReview, action: .addToInventory,
            state: .init(cardCount: list.quantity))
        do {
            guard Set(ownedInventoryPending.quantities(using: location).keys).isSubset(of: Set(ShowWebsiteLocations.shared.availableLocations)) else {
                throw CardShowInventoryFailure.locationChanged
            }
            let priorCount = transactionStore.inventoryListAdditions.count
            let result = try ShowOwnedInventoryListService.add(list, context: context, store: transactionStore, location: location)
            if prepareTags, result.addedQuantity > 0 {
                // Use only this commit's lots, even when a resumed list spans
                // multiple destinations or earlier cards have already sold.
                var copies: [ShowInventorySelectionKey: Int] = [:]
                for addition in transactionStore.inventoryListAdditions.dropFirst(priorCount) where addition.listID == list.id {
                    for row in addition.rows {
                        copies[.init(lotID: row.inventoryID, location: addition.location)] = row.quantity
                    }
                }
                if copies.values.reduce(0, +) == result.addedQuantity { addedLabels = copies }
            }
            DiagnosticLog.shared.activity(.outcome, screen: .listReview, action: .addSucceeded,
                state: .init(cardCount: result.addedQuantity))
            let locations = result.addedQuantitiesByLocation.keys.inDisplayOrder
            if result.addedQuantity == 0 {
                ownedInventoryMessage = "These cards are already in inventory."
            } else if locations.count > 1 {
                let counts = locations.map { "\($0.title) \(result.addedQuantitiesByLocation[$0, default: 0].formatted())" }
                ownedInventoryMessage = "\(result.addedQuantity.formatted()) cards added · \(counts.joined(separator: " · ")) · Cost unknown"
            } else {
                let destination = locations.first ?? location
                ownedInventoryMessage = "\(result.addedQuantity.formatted()) \(result.addedQuantity == 1 ? "card" : "cards") added to \(destination.title) · Cost unknown"
            }
        } catch {
            DiagnosticLog.shared.activity(.outcome, screen: .listReview, action: .addFailed,
                state: .init(cardCount: list.quantity))
            self.error = error.localizedDescription
        }
    }

    private func openTransactionCheckout() {
        guard offerCheckoutRoute == nil else { return }
        UIApplication.shared.sendAction(#selector(UIResponder.resignFirstResponder), to: nil, from: nil, for: nil)
        do {
            restoreOfferInputs()
            let hasPrice = !offerCardPrice.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            let price = CustomOfferAmount.parse(offerCardPrice)
            if offerTransactionMode != .cashOnly && hasPrice && price == nil {
                throw TradeTransactionFailure.invalidPrice
            }
            let input = TradeTransactionInput(mode: offerTransactionMode,
                myCardPrice: offerTransactionMode == .cashOnly ? nil : price)
            var checkout = try ShowTransactionOfferContext.make(totals: currentOfferTotals, input: input)
            if !list.isCardShowInventory { checkout.listMarket = marketPrices.snapshot(for: list) }
            // Present the exact offer snapshot with its route. Independent
            // state could leave the first sheet with a stale nil context.
            offerCheckoutRoute = OfferCheckoutRoute(context: checkout)
        } catch { self.error = error.localizedDescription }
    }

    private func restoreOfferInputs() {
        guard !restoredOfferInputs, let session = reviewSession else { return }
        restoredOfferInputs = true
        do {
            if let transaction = try session.savedOffers().last?.tradeTransaction {
                offerTransactionMode = transaction.mode
                if transaction.mode != .cashOnly, let price = transaction.myCardPrice {
                    offerCardPrice = CSVExportService.number(price)
                }
            }
        } catch { self.error = error.localizedDescription }
    }

    private func requestContinueScanning() {
        guard !openingScanner, !confirmContinue, reviewDestination == nil else { return }
        DiagnosticLog.shared.activity(.action, screen: .listReview, action: .resumeScanner,
            state: .init(cardCount: list.quantity))
        UIApplication.shared.sendAction(#selector(UIResponder.resignFirstResponder), to: nil, from: nil, for: nil)
        DiagnosticLog.shared.record("navigation.scan_requested", ["phase": "list_action_bar"])
        if let session = reviewSession, session.isActive {
            openingScanner = true
            continueScanning(session)
            DiagnosticLog.shared.record("navigation.scan_opened", ["phase": "list_action_bar"])
        } else { confirmContinue = true }
    }

    private var recordedTransaction: ListOutcomeKind? {
        guard let kind = list.outcomeRecord?.kind, kind != .nothingHappened else { return nil }
        return kind
    }
    private var currentOfferTotals: OfferTotals {
        let rates = reviewSession?.rates ?? SessionService.defaults()
        if list.isCardShowInventory { return OfferCalculator.calculate(list.cards.map(\.offerLine), rates: rates) }
        return marketPrices.offers(for: list, rates: rates)
    }
    private func listOutcomeActions(totals: OfferTotals, transaction: TradeTransactionResult?) -> some View {
        VStack(alignment: .leading, spacing: 12) {
            VStack(alignment: .leading, spacing: 6) {
                if let outcomeError {
                    Text(outcomeError).font(.caption).foregroundStyle(.red)
                        .accessibilityIdentifier("list.outcomeError")
                }
                if let outcomeBudgetMessage {
                    Text(outcomeBudgetMessage).font(.caption).foregroundStyle(.secondary)
                        .accessibilityIdentifier("list.outcomeBudgetStatus")
                }
                if pendingOutcomeBudget {
                    Button("Retry Outcome Sync") { synchronizeBudgetOutcomes() }
                        .accessibilityIdentifier("list.retryOutcomeSync")
                }
            }
            Button {
                recordOutcome(.nothingHappened, totals: totals, transaction: transaction)
            } label: {
                Label("Nothing Happened", systemImage: list.outcomeRecord?.kind == .nothingHappened
                      ? "checkmark.circle.fill" : "minus.circle")
                    .frame(maxWidth: .infinity, minHeight: 44)
            }.buttonStyle(.bordered).tint(list.outcomeRecord?.kind == .nothingHappened ? Color.orange : Color.gray)
                .disabled(savingOutcome || pendingOutcomeBudget || inventoryTransaction != nil || transactionStore.hasOwnedInventory(forListID: list.id))
                .accessibilityIdentifier("list.nothingHappened")
                .accessibilityHint("Record that this deal did not go ahead.")

        }
    }
    private func recordOutcome(_ kind: ListOutcomeKind?, totals: OfferTotals? = nil, transaction: TradeTransactionResult? = nil) {
        guard !savingOutcome, !pendingOutcomeBudget else { return }
        savingOutcome = true
        defer { savingOutcome = false }
        do {
            let result = try ListBudgetOutcomeService.record(kind, totals: totals ?? currentOfferTotals,
                transaction: transaction, for: list, context: context)
            outcomeError = nil; outcomeBudgetMessage = result.message; pendingOutcomeBudget = result.isPending
        } catch {
            outcomeError = (error as? LocalizedError)?.errorDescription ?? "The outcome and budget could not be updated. Please try again."
        }
    }
    private func synchronizeBudgetOutcomes() {
        let wasPending = pendingOutcomeBudget
        do {
            let result = try ListBudgetOutcomeService.synchronizePending(context: context)
            pendingOutcomeBudget = result.isPending
            if wasPending {
                outcomeBudgetMessage = result.message ?? "Outcome and budget are up to date."
                if !result.isPending { outcomeError = nil }
            }
            else if let message = result.message { outcomeBudgetMessage = message }
        } catch {
            pendingOutcomeBudget = true
            outcomeError = (error as? LocalizedError)?.errorDescription ?? "The saved outcome needs to finish syncing. Tap Retry Outcome Sync."
        }
    }
    private func showFinishedCards() {
        reviewSection = .cards
        search = ""
        endListSearchEditing()
    }
    private func continueScanning(_ session: ScanSession) {
        guard reviewDestination == nil else { return }
        // A review opened from an existing scanner returns to that screen;
        // saved-list reviews open their scanner through the parent route.
        if let onContinueScanning { onContinueScanning() }
        else { open(.scanner(session.id), session: session) }
    }
    private func open(_ destination: ReviewDestination, session: ScanSession) {
        guard reviewDestination == nil else { return }
        // Retain the returned model until @Query observes a newly resumed list.
        destinationSession = session
        reviewDestination = destination
    }
    private func navigationSession(_ id: UUID) -> ScanSession? {
        if let destinationSession, destinationSession.id == id { return destinationSession }
        if let session, session.id == id { return session }
        return sessions.first { $0.id == id }
    }
    private var csv: String {
        let prices = list.isCardShowInventory ? nil : marketPrices.snapshot(for: list)
        return CSVExportService.render(list.orderedCards.map { row in
            let saved = row.snapshot
            return ExportRow(card: prices?.applying(to: row.id, card: saved) ?? saved, quantity: row.quantity)
        })
    }
    private func exportCSV() {
        guard !list.cards.isEmpty, !exporting, shareURL == nil else { return }
        exportText = csv; exporting = true
    }
    private func save() { do { try CardListService.save(context) } catch { self.error = error.localizedDescription } }
    private func share() {
        guard !list.cards.isEmpty, !exporting, shareURL == nil else { return }
        do {
            let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            let url = directory.appendingPathComponent("CardShowList.csv")
            try Data(csv.utf8).write(to: url, options: .atomic); shareURL = url
            DiagnosticLog.shared.record("csv.share_prepared", ["records": String(list.cards.count)])
        } catch { self.error = error.localizedDescription }
    }
    private func cleanupShare() { if let shareURL { try? FileManager.default.removeItem(at: shareURL.deletingLastPathComponent()) }; shareURL = nil }
}

struct ShareSheet: UIViewControllerRepresentable {
    let url: URL
    func makeUIViewController(context: Context) -> UIActivityViewController { UIActivityViewController(activityItems: [url], applicationActivities: nil) }
    func updateUIViewController(_ controller: UIActivityViewController, context: Context) {}
}

@MainActor private struct ListRowQuantityEditor: View {
    let card: CardCandidate
    let openingQuantity: Int
    let hasShowTransfer: Bool
    let save: (Int) throws -> Void

    @Environment(\.dismiss) private var dismiss
    @State private var text: String
    @State private var error: String?

    init(card: CardCandidate, openingQuantity: Int, hasShowTransfer: Bool, save: @escaping (Int) throws -> Void) {
        self.card = card
        self.openingQuantity = openingQuantity
        self.hasShowTransfer = hasShowTransfer
        self.save = save
        _text = State(initialValue: String(openingQuantity))
    }

    private var range: ClosedRange<Int> { SessionService.editableQuantityRange(for: openingQuantity) }
    private var count: Int? {
        let digits = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !digits.isEmpty, digits.unicodeScalars.allSatisfy({ CharacterSet.decimalDigits.contains($0) }),
              let count = Int(digits.compactMap(\.wholeNumberValue).map(String.init).joined()), range.contains(count) else { return nil }
        return count
    }

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    Text(card.name).font(.headline)
                    Text([card.set, card.number, card.identity.printing, card.identity.condition, card.identity.language]
                        .filter { !$0.isEmpty }.joined(separator: " · "))
                        .font(.subheadline).foregroundStyle(.secondary)
                }
                Section {
                    HStack {
                        Button {
                            if let count, count > range.lowerBound { text = String(count - 1) }
                        } label: { Image(systemName: "minus").frame(minWidth: 44, minHeight: 44) }
                            .buttonStyle(.borderless).disabled(count.map { $0 <= range.lowerBound } ?? true)
                            .accessibilityLabel("Decrease quantity").accessibilityIdentifier("list.quantityDecrease")
                        TextField("Quantity", text: $text)
                            .keyboardType(.numberPad).multilineTextAlignment(.center).monospacedDigit()
                            .frame(minWidth: 60, minHeight: 44)
                            .accessibilityLabel("Quantity").accessibilityIdentifier("list.quantityInput")
                        Button {
                            if let count, count < range.upperBound { text = String(count + 1) }
                        } label: { Image(systemName: "plus").frame(minWidth: 44, minHeight: 44) }
                            .buttonStyle(.borderless).disabled(count.map { $0 >= range.upperBound } ?? true)
                            .accessibilityLabel("Increase quantity").accessibilityIdentifier("list.quantityIncrease")
                    }
                } header: {
                    Text("Copies on this row")
                } footer: {
                    VStack(alignment: .leading, spacing: 6) {
                        Text("Enter a whole number from 1 to \(range.upperBound.formatted()).")
                        if hasShowTransfer { Text("This edits the saved list only. Copies already transferred to Show inventory keep their recorded quantities.") }
                    }
                }
            }
            .navigationTitle("Edit Quantity").navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") { dismiss() }.accessibilityIdentifier("list.quantityCancel")
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Save") {
                        guard let count, count != openingQuantity else { return }
                        do { try save(count); dismiss() }
                        catch { self.error = error.localizedDescription }
                    }.disabled(count == nil || count == openingQuantity)
                        .accessibilityIdentifier("list.quantitySave")
                }
            }
            .failureAlert($error)
        }
    }
}

struct CardEditorView: View {
    private enum Sheet: String, Identifiable { case artwork, correction; var id: Self { self } }
    private enum Field: Hashable { case market, cash, trade, maximum }
    let item: InventoryCard
    @Environment(\.modelContext) private var context
    @Environment(\.dismiss) private var dismiss
    @Environment(\.dynamicTypeSize) private var textSize
    @State private var pricing: CardEditorPricingModel
    @State private var quantity: Int
    @State private var openingQuantity: Int
    @State private var error: String?
    @State private var cashOverride: String
    @State private var tradeOverride: String
    @State private var maximumOverride: String
    @State private var sheet: Sheet?
    @State private var adjustingPrice = false
    @State private var showingOffers = false
    @State private var saving = false
    @FocusState private var focusedField: Field?

    init(item: InventoryCard) {
        self.item = item
        _pricing = State(initialValue: CardEditorPricingModel(card: item.snapshot, listMarket: .shared))
        _quantity = State(initialValue: item.quantity)
        _openingQuantity = State(initialValue: item.quantity)
        _cashOverride = State(initialValue: item.cashOverrideText ?? "")
        _tradeOverride = State(initialValue: item.tradeOverrideText ?? "")
        _maximumOverride = State(initialValue: item.maximumOverrideText ?? "")
    }

    private var hasOfferOverrides: Bool { !cashOverride.isEmpty || !tradeOverride.isEmpty || !maximumOverride.isEmpty }
    private var overrideInputs: [(String, String?)] {
        [(cashOverride, item.cashOverrideText), (tradeOverride, item.tradeOverrideText), (maximumOverride, item.maximumOverrideText)]
    }
    private var overridesValid: Bool {
        overrideInputs.allSatisfy { OfferOverrideInput.isValidEdit($0.0, preserving: $0.1) }
    }
    private var hasLegacyOverridePrecision: Bool {
        overrideInputs.contains { text, original in
            !text.isEmpty && text == original && MoneyInput.parse(text) != nil && OfferOverrideInput.parse(text) == nil
        }
    }
    private var activityState: DiagnosticActivityState {
        .init(isPreparing: saving, canProceed: !pricing.priceLoading && !saving && overridesValid,
              blockReason: saving ? .saving : (pricing.priceLoading ? .preparing : (overridesValid ? .ready : .invalidInput)), cardCount: quantity)
    }
    var body: some View {
        Form {
            Section {
                if textSize.isAccessibilitySize {
                    VStack(alignment: .leading, spacing: 14) { artworkButton; cardIdentity }
                } else {
                    HStack(alignment: .top, spacing: 16) { artworkButton; cardIdentity }
                }
            }.listRowBackground(Color.indigo.opacity(0.07))

            marketSection
            Section("Printing & language") {
                Picker("Printing", selection: identityBinding(\.printing)) {
                    ForEach(Array(Set(pricing.card.printings + [pricing.card.identity.printing])).sorted(), id: \.self) { Text($0) }
                }.pickerStyle(.menu).accessibilityIdentifier("cardEditor.printing")
                Menu {
                    ForEach(pricing.languages, id: \.self) { language in
                        Button(language) {
                            DiagnosticLog.shared.activity(.action, screen: .cardEditor, action: .changeLanguage, state: activityState)
                            pricing.changeIdentity { $0.language = language }
                        }
                    }
                } label: {
                    LabeledContent("Language", value: pricing.card.identity.language)
                }.disabled(pricing.languages.isEmpty).accessibilityIdentifier("cardEditor.language")
            }
            Section("Your inventory") {
                if let destination = item.inventoryLocation {
                    LabeledContent("Scan destination", value: destination.title)
                        .accessibilityIdentifier("cardEditor.scanDestination")
                }
                if let list = item.list, SessionService.canEditQuantity(of: item, in: list) {
                    Stepper(value: $quantity, in: SessionService.editableQuantityRange(for: openingQuantity)) {
                        LabeledContent("Quantity", value: quantity.formatted())
                    }.accessibilityIdentifier("cardEditor.quantity")
                } else {
                    LabeledContent("Quantity", value: quantity.formatted())
                }
                if quantity > 1, let price = pricing.displayedMarket.price {
                    LabeledContent("Total market value", value: (price * Decimal(quantity)).money)
                        .foregroundStyle(.secondary).accessibilityIdentifier("cardEditor.totalValue")
                }
            }
            Section {
                Button("Find Correct Card", systemImage: "magnifyingglass") {
                    DiagnosticLog.shared.activity(.action, screen: .cardEditor, action: .openManualSearch, state: activityState)
                    focusedField = nil; sheet = .correction
                }.accessibilityIdentifier("cardEditor.correctMatch")
            }
            Section("Research") {
                NavigationLink { CardResearchView(card: pricing.card) } label: {
                    Label("Market & Graded Research", systemImage: "magnifyingglass")
                }.accessibilityIdentifier("cardEditor.research")
            }
            offerSection
        }
        .navigationTitle("Card Details").navigationBarTitleDisplayMode(.inline)
        .navigationBarBackButtonHidden(true)
        .toolbar(.visible, for: .tabBar)
        .scrollDismissesKeyboard(.interactively)
        .toolbar {
            ToolbarItem(placement: .cancellationAction) {
                Button("Cancel") {
                    DiagnosticLog.shared.activity(.action, screen: .cardEditor, action: .cancel, state: activityState)
                    dismiss()
                }.disabled(saving).accessibilityIdentifier("cardEditor.cancel")
            }
            ToolbarItem(placement: .confirmationAction) {
                Button("Save") { save() }.disabled(pricing.priceLoading || saving || !overridesValid)
                    .accessibilityIdentifier("cardEditor.save")
            }
            if focusedField != nil {
                ToolbarItemGroup(placement: .keyboard) {
                    Spacer()
                    Button { focusedField = nil } label: { Text("Done").fixedSize() }
                        .frame(minWidth: 64, minHeight: 44).layoutPriority(1)
                        .accessibilityIdentifier("cardEditor.keyboardDone")
                }
            }
        }
        .onAppear {
            DiagnosticLog.shared.activity(.screen, screen: .cardEditor, state: activityState)
            pricing.resumeAfterNavigation()
        }
        .onChange(of: activityState) { _, state in
            DiagnosticLog.shared.activity(.state, screen: .cardEditor, state: state)
        }
        .onDisappear {
            DiagnosticLog.shared.activity(.exit, screen: .cardEditor, state: activityState)
            focusedField = nil; pricing.suspendForNavigation()
        }
        .sheet(item: $sheet) { selected in
            switch selected {
            case .artwork:
                CardArtworkSheet(card: pricing.card)
            case .correction:
                CardMatchCorrectionSheet(game: pricing.card.identity.game) { candidate in
                    pricing.replaceCard(with: candidate); sheet = nil
                }
            }
        }
        .failureAlert($error)
    }

    private var artworkButton: some View {
        Button { focusedField = nil; sheet = .artwork } label: {
            CardDetailsArtwork(url: pricing.card.imageURL, context: .detail)
                .frame(width: textSize.isAccessibilitySize ? 120 : 104, height: textSize.isAccessibilitySize ? 168 : 146)
        }.buttonStyle(.plain).accessibilityLabel("Enlarge card image")
            .accessibilityIdentifier("cardEditor.artwork")
    }

    private var cardIdentity: some View {
        VStack(alignment: .leading, spacing: 7) {
            Text(pricing.card.name).font(.title2.bold()).fixedSize(horizontal: false, vertical: true)
                .accessibilityIdentifier("cardEditor.name")
            Text(pricing.card.set).font(.subheadline).foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            if !pricing.card.number.isEmpty {
                Text("#" + pricing.card.number).font(.subheadline.weight(.semibold))
                    .accessibilityIdentifier("cardEditor.number")
            }
            Text(pricing.card.identity.game).font(.caption.weight(.medium)).foregroundStyle(.indigo)
                .padding(.horizontal, 9).padding(.vertical, 5)
                .background(Color.indigo.opacity(0.1), in: Capsule())
                .accessibilityIdentifier("cardEditor.game")
        }.frame(maxWidth: .infinity, alignment: .leading).padding(.vertical, 3)
    }

    private var marketSection: some View {
        let market = pricing.displayedMarket
        let fallbackTitle = market.metadata == nil ? "Saved price" : "Last known price"
        return Section {
            let layout = textSize.isAccessibilitySize
                ? AnyLayout(VStackLayout(alignment: .leading, spacing: 4))
                : AnyLayout(HStackLayout(alignment: .center, spacing: 6))
            layout {
                VStack(alignment: .leading, spacing: 3) {
                    Text(market.isFallback && market.price != nil ? fallbackTitle : "Market price")
                        .font(.subheadline).foregroundStyle(.secondary)
                    if pricing.priceLoading || pricing.refreshingMarket {
                        HStack(spacing: 8) { ProgressView(); Text("Checking…").font(.headline) }
                    } else {
                        Text(market.price?.money ?? "Market unavailable")
                            .font(market.price == nil ? .headline : .largeTitle.bold()).monospacedDigit()
                            .accessibilityIdentifier("cardEditor.marketPrice")
                    }
                    Text("per card").font(.caption).foregroundStyle(.secondary)
                }.frame(maxWidth: .infinity, alignment: .leading)
                HStack(spacing: 4) {
                    Button { focusedField = nil; pricing.loadPrintingOptions(forceRefresh: true) } label: {
                        Image(systemName: "arrow.clockwise").font(.title3).frame(width: 44, height: 44)
                    }.buttonStyle(.borderless).disabled(pricing.priceLoading || pricing.refreshingMarket)
                        .accessibilityLabel("Refresh market price and printings").accessibilityIdentifier("cardEditor.refreshPrice")
                    Button {
                        adjustingPrice.toggle()
                        focusedField = adjustingPrice ? .market : nil
                    } label: {
                        Image(systemName: adjustingPrice ? "chevron.up" : "pencil").font(.title3)
                            .frame(width: 44, height: 44).background(.indigo.opacity(0.1), in: RoundedRectangle(cornerRadius: 10))
                    }.buttonStyle(.plain).foregroundStyle(.indigo)
                        .accessibilityLabel(adjustingPrice ? "Close price editor" : "Edit saved price")
                        .accessibilityIdentifier("cardEditor.adjustPrice")
                }
            }.padding(.vertical, 4)

            if adjustingPrice {
                TextField("Saved price", text: Binding(get: { pricing.price }, set: { pricing.setPrice($0) }))
                    .keyboardType(.decimalPad).focused($focusedField, equals: .market)
                    .accessibilityIdentifier("cardEditor.manualPrice")
                Text("Saved price in USD per card. Lists use the market quote when available.")
                    .font(.caption).foregroundStyle(.secondary)
            }
            CardConditionPicker(selection: identityBinding(\.condition))
            if let metadata = market.metadata {
                Text(compactPriceStatus(metadata)).font(.caption).foregroundStyle(.secondary)
                    .accessibilityIdentifier("cardEditor.priceStatus")
            }
            if let message = pricing.priceMessage { Text(message).font(.footnote).foregroundStyle(.secondary) }
        }
    }

    private var offerSection: some View {
        Section {
            DisclosureGroup(isExpanded: $showingOffers) {
                TextField("Cash", text: $cashOverride).keyboardType(.decimalPad).focused($focusedField, equals: .cash)
                    .accessibilityIdentifier("cardEditor.cashOverride")
                TextField("Trade", text: $tradeOverride).keyboardType(.decimalPad).focused($focusedField, equals: .trade)
                    .accessibilityIdentifier("cardEditor.tradeOverride")
                TextField("Maximum buy", text: $maximumOverride).keyboardType(.decimalPad).focused($focusedField, equals: .maximum)
                    .accessibilityIdentifier("cardEditor.maximumOverride")
                Text("USD per card. Leave blank to use session rates.").font(.caption).foregroundStyle(.secondary)
                if let explanation = OfferOverrideFeedback.explanation(hasOverrides: hasOfferOverrides, marketPrice: pricing.displayedMarket.price) {
                    Text(explanation).font(.caption).foregroundStyle(.secondary)
                        .accessibilityIdentifier("cardEditor.overrideStatus")
                }
                if !overridesValid {
                    Text("Use nonnegative USD amounts with at most two decimal places, or leave blank.")
                        .font(.caption).foregroundStyle(.orange)
                        .accessibilityIdentifier("cardEditor.overrideValidation")
                } else if hasLegacyOverridePrecision {
                    Text("A saved override uses fractions of a cent. Change it to at most two decimal places before recording a transaction.")
                        .font(.caption).foregroundStyle(.orange)
                }
            } label: {
                HStack {
                    Text("Offer overrides")
                    Spacer()
                    if let badge = OfferOverrideFeedback.badge(hasOverrides: hasOfferOverrides, marketPrice: pricing.displayedMarket.price) {
                        Text(badge).font(.caption).foregroundStyle(.indigo)
                    }
                }
            }.accessibilityIdentifier("cardEditor.offerOverrides")
        }
    }

    private func compactPriceStatus(_ metadata: MarketPriceMetadata) -> String {
        var labels: [String] = []
        if metadata.isOffline == true { labels.append("Offline cache") }
        else if metadata.isCached == true { labels.append("Cached") }
        if let updated = metadata.updatedAt {
            labels.append("Updated " + updated.formatted(date: .abbreviated, time: .omitted))
        } else {
            labels.append("Checked " + metadata.fetchedAt.formatted(date: .abbreviated, time: .omitted))
        }
        return labels.joined(separator: " · ")
    }

    private func identityBinding(_ keyPath: WritableKeyPath<CardIdentity, String>) -> Binding<String> {
        Binding(get: { pricing.card.identity[keyPath: keyPath] }, set: { value in
            focusedField = nil
            pricing.changeIdentity { $0[keyPath: keyPath] = value }
        })
    }

    private func save() {
        guard !pricing.priceLoading, !saving else { return }
        DiagnosticLog.shared.activity(.action, screen: .cardEditor, action: .save, state: activityState)
        focusedField = nil
        guard !pricing.card.name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              !pricing.card.identity.productID.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              !pricing.card.identity.language.isEmpty, !pricing.card.identity.printing.isEmpty else {
            error = "Choose a card, printing and language before saving."; return
        }
        let text = pricing.price.trimmingCharacters(in: .whitespacesAndNewlines)
        let parsed = Decimal(string: text, locale: Locale(identifier: "en_US_POSIX"))
        guard text.isEmpty || (text.range(of: #"^[0-9]+(?:\.[0-9]{1,6})?$"#, options: .regularExpression) != nil && parsed != nil && parsed! >= 0) else {
            error = "Enter a nonnegative USD price or leave it blank."; return
        }
        guard overridesValid else {
            error = "Offer overrides must be nonnegative USD amounts with at most two decimal places, or blank."; return
        }
        let cashText = OfferOverrideInput.storedText(cashOverride, preserving: item.cashOverrideText)
        let tradeText = OfferOverrideInput.storedText(tradeOverride, preserving: item.tradeOverrideText)
        let maximumText = OfferOverrideInput.storedText(maximumOverride, preserving: item.maximumOverrideText)
        saving = true
        defer { saving = false }
        do {
            let batches = try context.fetch(FetchDescriptor<ScanSession>())
            if let batch = batches.first(where: { $0.listID != nil && $0.listID == item.list?.id }), pricing.card.identity.game != batch.game {
                error = "The card game must match this batch. Start a new session for a different game."; return
            }
            pricing.card.marketPrice = text.isEmpty ? nil : parsed
            try CardListService.edit(item, card: pricing.card, quantity: quantity,
                cashOverride: cashText, tradeOverride: tradeText, maximumOverride: maximumText, context: context,
                expectedQuantity: openingQuantity)
            DiagnosticLog.shared.record("inventory.edited")
            DiagnosticLog.shared.activity(.outcome, screen: .cardEditor, action: .saveSucceeded, state: activityState)
            dismiss()
        } catch {
            DiagnosticLog.shared.activity(.outcome, screen: .cardEditor, action: .saveFailed, state: activityState)
            self.error = (error as? LocalizedError)?.errorDescription ?? "The card could not be saved. Your changes are kept; try Save again."
        }
    }
}

struct CardConditionPicker: View {
    @Binding var selection: String
    var accessibilityPrefix = "cardEditor.condition"
    @Environment(\.dynamicTypeSize) private var textSize
    private let conditions = [("Near Mint", "NM"), ("Lightly Played", "LP"), ("Moderately Played", "MP"),
                              ("Heavily Played", "HP"), ("Damaged", "DMG")]
    init(selection: Binding<String>, accessibilityPrefix: String = "cardEditor.condition") {
        _selection = selection; self.accessibilityPrefix = accessibilityPrefix
    }
    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("Condition").font(.subheadline).foregroundStyle(.secondary)
            LazyVGrid(columns: Array(repeating: GridItem(.flexible(), spacing: 6), count: textSize.isAccessibilitySize ? 2 : 5), spacing: 8) {
                ForEach(conditions, id: \.0) { condition, short in
                    Button { selection = condition } label: {
                        Text(short).font(.subheadline.weight(.semibold)).frame(maxWidth: .infinity, minHeight: 44)
                            .foregroundStyle(selection == condition ? Color.white : Color.primary)
                            .background(selection == condition ? Color.indigo : Color.indigo.opacity(0.09), in: RoundedRectangle(cornerRadius: 10))
                    }.buttonStyle(.plain).accessibilityLabel(condition)
                        .accessibilityAddTraits(selection == condition ? .isSelected : [])
                        .accessibilityIdentifier(accessibilityPrefix + "." + short)
                }
            }
            if !conditions.contains(where: { $0.0 == selection }) {
                Text(selection).font(.footnote).foregroundStyle(.secondary)
            }
        }.padding(.vertical, 3)
    }
}

private struct CardDetailsArtwork: View {
    let url: URL?
    let context: CardImageContext
    var body: some View {
        CardImageView(url: url, context: context) { phase in
            if let image = phase.image { image.resizable().scaledToFit() }
            else {
                RoundedRectangle(cornerRadius: 8).fill(.quaternary)
                    .overlay { Image(systemName: "rectangle.portrait").font(.largeTitle).foregroundStyle(.secondary) }
            }
        }.clipShape(RoundedRectangle(cornerRadius: 8)).accessibilityHidden(true)
    }
}

private struct CardArtworkSheet: View {
    let card: CardCandidate
    @Environment(\.dismiss) private var dismiss
    var body: some View {
        NavigationStack {
            CardDetailsArtwork(url: card.imageURL, context: .detail).padding(20).frame(maxWidth: .infinity, maxHeight: .infinity)
                .background(Color(uiColor: .systemGroupedBackground))
                .navigationTitle(card.name).navigationBarTitleDisplayMode(.inline)
                .toolbar { ToolbarItem(placement: .confirmationAction) { Button("Done") { dismiss() } } }
        }
    }
}

private struct CardMatchCorrectionSheet: View {
    let onSelect: (CardCandidate) -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var search: ManualCardSearchModel
    init(game: String, onSelect: @escaping (CardCandidate) -> Void) {
        self.onSelect = onSelect
        _search = State(initialValue: ManualCardSearchModel(game: TCGGameRegistry.scannerKey(for: game) != nil ? game : "Pokémon"))
    }
    var body: some View {
        NavigationStack {
            List {
                Section {
                    Picker("Game", selection: Binding(get: { search.game }, set: { search.changeGame($0) })) {
                        ForEach(CatalogOptions.games(including: search.game), id: \.self) { Text($0) }
                    }.accessibilityIdentifier("cardCorrection.game")
                    TextField("Name, card number or set", text: Binding(get: { search.query }, set: { search.updateQuery($0) }))
                        .textInputAutocapitalization(.never).autocorrectionDisabled().accessibilityIdentifier("cardCorrection.query")
                }
                if search.isSearching { ProgressView("Searching saved catalog…") }
                if let error = search.error {
                    Section {
                        Text(error).font(.footnote).foregroundStyle(.secondary)
                        Button("Retry Search") { search.load() }
                    }
                } else if !search.isSearching && !search.query.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty && search.results.isEmpty {
                    ContentUnavailableView("No matches", systemImage: "magnifyingglass", description: Text("Try a name, number or set."))
                }
                ForEach(search.results) { card in
                    Button { onSelect(card) } label: {
                        HStack(spacing: 14) {
                            CardDetailsArtwork(url: card.imageURL, context: .thumbnail).frame(width: 64, height: 90)
                            VStack(alignment: .leading, spacing: 5) {
                                Text(card.name).font(.headline)
                                Text(card.set).font(.caption).foregroundStyle(.secondary)
                                Text(card.number).font(.caption.weight(.semibold)).foregroundStyle(.secondary)
                            }.frame(maxWidth: .infinity, alignment: .leading)
                            Image(systemName: "chevron.right").font(.caption).foregroundStyle(.secondary)
                        }.foregroundStyle(.primary).padding(.vertical, 3)
                    }.buttonStyle(.plain).accessibilityIdentifier("cardCorrection.result." + card.identity.productID)
                }
            }
            .navigationTitle("Find Correct Card").navigationBarTitleDisplayMode(.inline)
            .scrollDismissesKeyboard(.interactively)
            .toolbar { ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } } }
            .task { search.load() }
            .onDisappear { search.cancel() }
        }
    }
}
