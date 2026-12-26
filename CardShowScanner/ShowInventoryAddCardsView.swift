import SwiftUI
import SwiftData

/// A confirmation can outlive changes to the website location settings.
@MainActor struct ShowInventoryAddDestination {
    let location: ShowInventoryLocation
    let name: String
    private let websiteID: Int?

    init(_ location: ShowInventoryLocation, name: String? = nil, websiteLocations: ShowWebsiteLocations) {
        self.location = location
        let registered = websiteLocations.destination(for: location)
        self.name = registered.map { websiteLocations.displayName(for: $0) } ?? name ?? location.title
        websiteID = registered?.id
    }

    func verify(in websiteLocations: ShowWebsiteLocations) throws {
        guard websiteLocations.availableLocations.contains(location),
              websiteLocations.destination(for: location)?.id == websiteID else {
            throw ShowInventoryAddFailure.destinationUnavailable
        }
    }
}

enum ShowInventoryAddFailure: LocalizedError, Equatable {
    case destinationUnavailable

    var errorDescription: String? {
        "This inventory is no longer selected. Return to Show Inventory and choose a destination."
    }
}

/// Stable row and operation IDs allow a retry after a write that was committed
/// but could not be acknowledged, without recording another physical copy.
@MainActor struct ShowManualInventoryAddition {
    private let sourceID = UUID()
    private let rowID = UUID()

    @discardableResult func post(_ card: CardCandidate, quantity: Int, store: ShowBudgetStore,
                                 destination: ShowInventoryAddDestination,
                                 websiteLocations: ShowWebsiteLocations) throws -> ShowOwnedInventoryAdditionSummary {
        try destination.verify(in: websiteLocations)
        guard !store.isSaving else { throw ShowBudgetStoreFailure.saving }
        store.reload()
        guard store.isLoaded else { throw ShowBudgetStoreFailure.notLoaded }
        let rows = [ShowIncomingCard(id: rowID, card: card, quantity: quantity)]
        return try store.addOwnedInventory(listID: sourceID, listName: "Manual addition", rows: rows,
            operationID: sourceID, location: destination.location)
    }
}

@MainActor struct ShowInventorySourceFromListView: View {
    let store: ShowBudgetStore
    let websiteLocations: ShowWebsiteLocations
    @Environment(\.modelContext) private var context
    @Environment(\.dismiss) private var dismiss
    @Query(sort: \CardList.createdAt, order: .reverse) private var lists: [CardList]
    @State private var destination: ShowInventoryAddDestination
    @State private var query = ""
    @State private var review: ShowOwnedInventoryListService.InventoryReview?
    @State private var preparationError: String?
    @State private var postingError: String?
    @State private var didPost = false

    private struct ListSource: Identifiable {
        let id: UUID
        let list: CardList
        let quantity: Int
    }

    init(store: ShowBudgetStore, location: ShowInventoryLocation, destinationName: String,
         websiteLocations: ShowWebsiteLocations? = nil) {
        let websiteLocations = websiteLocations ?? .shared
        self.store = store; self.websiteLocations = websiteLocations
        _destination = State(initialValue: ShowInventoryAddDestination(location, name: destinationName,
            websiteLocations: websiteLocations))
    }

    private var eligibleLists: [ListSource] {
        let search = query.trimmingCharacters(in: .whitespacesAndNewlines)
        let clearedRows = ShowOwnedInventoryListService.clearedRows(in: destination.location, store: store)
        return lists.compactMap { list in
            guard !list.isCardShowInventory, !list.cards.isEmpty,
                  search.isEmpty || list.name.localizedCaseInsensitiveContains(search),
                  store.transaction(forListID: list.id) == nil,
                  list.transactionOutcomeData == nil || list.outcomeRecord?.kind == .nothingHappened else { return nil }
            let pending = ShowOwnedInventoryListService.pendingPlacements(for: list, store: store).quantity
            let quantity = (clearedRows[list.id] ?? []).reduce(pending) { $0 + $1.quantity }
            return quantity > 0 ? ListSource(id: list.id, list: list, quantity: quantity) : nil
        }
    }

    var body: some View {
        let available = eligibleLists
        List {
            LabeledContent("Inventory destination", value: destination.name)
                .accessibilityIdentifier("showInventory.listAddDestination")
            if available.isEmpty {
                ContentUnavailableView("No lists with cards to add", systemImage: "list.bullet.rectangle")
            }
            ForEach(available) { item in
                Button {
                    do {
                        try destination.verify(in: websiteLocations)
                        postingError = nil
                        review = try ShowOwnedInventoryListService.review(item.list, to: destination.location, store: store)
                    } catch { preparationError = error.localizedDescription }
                } label: {
                    LabeledContent(item.list.name, value: item.quantity.formatted())
                }
                .accessibilityIdentifier("showInventory.listAddSource." + item.list.id.uuidString)
            }
        }
        .navigationTitle("Source from List").navigationBarTitleDisplayMode(.inline)
        .searchable(text: $query, prompt: "Find a saved list")
        .sheet(item: $review, onDismiss: { if didPost { dismiss() } }) { review in
            confirmation(review)
        }
        .failureAlert($preparationError)
    }

    private func confirmation(_ review: ShowOwnedInventoryListService.InventoryReview) -> some View {
        NavigationStack {
            Form {
                Section {
                    LabeledContent("Saved list", value: review.name)
                    LabeledContent("Inventory destination", value: destination.name)
                        .accessibilityIdentifier("showInventory.listAddReviewDestination")
                    LabeledContent("Copies to add", value: review.quantity.formatted())
                        .accessibilityIdentifier("showInventory.listAddQuantity")
                } footer: {
                    Text("These cards enter stock you already own. Acquisition cost starts as unknown.")
                }
                if !review.newRows.isEmpty {
                    Section("Cards to add") { reviewedRows(review.newRows) }
                }
                if !review.clearedRows.isEmpty {
                    Section("Copies cleared from \(destination.name)") { reviewedRows(review.clearedRows) }
                }
                if let postingError {
                    Text(postingError).foregroundStyle(.red)
                        .accessibilityIdentifier("showInventory.listAddError")
                }
            }
            .safeAreaInset(edge: .bottom, spacing: 0) {
                Button { commit(review) } label: {
                    Label("Add to Inventory", systemImage: "plus.circle.fill").frame(maxWidth: .infinity)
                }
                .buttonStyle(.borderedProminent).controlSize(.large)
                .disabled(didPost || !store.isLoaded || store.isSaving)
                .accessibilityIdentifier("showInventory.confirmListAdd")
                .padding().frame(maxWidth: .infinity).background(.regularMaterial)
            }
            .navigationTitle("Add Saved List").navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") { self.review = nil }
                }
            }
        }
    }

    private func reviewedRows(_ rows: [ShowIncomingCard]) -> some View {
        ForEach(rows) { row in
            LabeledContent {
                Text(row.quantity.formatted()).monospacedDigit()
            } label: {
                VStack(alignment: .leading, spacing: 3) {
                    Text(row.card.name)
                    Text("\(row.card.set) · \(row.card.identity.printing) · \(row.card.identity.condition)")
                        .font(.caption).foregroundStyle(.secondary)
                }
            }
        }
    }

    private func commit(_ review: ShowOwnedInventoryListService.InventoryReview) {
        guard !didPost, self.review?.id == review.id else { return }
        do {
            try destination.verify(in: websiteLocations)
            guard let list = lists.first(where: { $0.id == review.listID }) else {
                throw ShowTransactionListFailure.listUnavailable
            }
            _ = try ShowOwnedInventoryListService.add(list, context: context, store: store,
                location: destination.location, review: review)
            didPost = true
            self.review = nil
        } catch { postingError = error.localizedDescription }
    }
}

@MainActor struct ShowInventoryManualAddView: View {
    let store: ShowBudgetStore
    let game: String
    let websiteLocations: ShowWebsiteLocations
    private let catalog: any CardCatalogSearching
    private let pricing: any MarketPricing
    @State private var destination: ShowInventoryAddDestination
    @State private var addition = ShowManualInventoryAddition()

    init(store: ShowBudgetStore, location: ShowInventoryLocation, destinationName: String, game: String,
         websiteLocations: ShowWebsiteLocations? = nil, catalog: any CardCatalogSearching = CachedCardCatalog.shared,
         pricing: any MarketPricing = StandardMarketPricing()) {
        let websiteLocations = websiteLocations ?? .shared
        self.store = store; self.game = game
        self.websiteLocations = websiteLocations; self.catalog = catalog; self.pricing = pricing
        _destination = State(initialValue: ShowInventoryAddDestination(location, name: destinationName,
            websiteLocations: websiteLocations))
    }

    var body: some View {
        ManualCardSearchView(list: nil, game: game, allowsGameChange: true, focusSearchOnAppear: true,
            catalog: catalog, pricing: pricing, inventoryDestination: .init(name: destination.name) { card, quantity in
                _ = try addition.post(card, quantity: quantity, store: store,
                    destination: destination, websiteLocations: websiteLocations)
            })
    }
}
