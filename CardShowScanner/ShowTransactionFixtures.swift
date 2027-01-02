#if DEBUG
import SwiftUI
import SwiftData

/// Explicit, isolated UI-test data. No camera, website or provider request runs.
@MainActor struct ShowTransactionFixtureScreen: View {
    private static let isolatedStore = ShowTransactionFixtureStore()
    private var fixture: ShowTransactionFixtureStore { Self.isolatedStore }

    static func inventorySourceScannerModel(draft: ShowInventoryScanDraft) -> ScannerViewModel? {
        if ProcessInfo.processInfo.arguments.contains("--scanner-photo-layout-fixture") {
            let provider = TCGTrackingScannerProvider()
            provider.usesPhotoLayoutFixture = true
            return ScannerViewModel(provider: provider, pricing: ShowInventorySourceFixturePricing())
        }
        if let card = ShowTransactionFixtureStore.rescanConditionCard {
            return ScannerViewModel(provider: ShowInventorySourceFixtureProvider(card: card), pricing: ShowInventorySourceFixturePricing())
        }
        guard ProcessInfo.processInfo.arguments.contains("--show-inventory-source-price-fixture") else { return nil }
        let name = draft.continuedSourceID == nil ? "Appended Show Card" : "Continued Show Card"
        let card = ShowTransactionFixtureStore.card(name, price: 8)
        return ScannerViewModel(provider: ShowInventorySourceFixtureProvider(card: card), pricing: ShowInventorySourceFixturePricing())
    }

    static func inventoryExportWebsiteProvider() -> (any CardShowInventoryProviding)? {
        guard ProcessInfo.processInfo.arguments.contains("--show-working-inventory-export-fixture") else { return nil }
        return ShowInventoryExportFixtureProvider()
    }

    var body: some View {
        NavigationStack {
            ShowHomeView(store: fixture.store)
                .toolbar {
                    if ProcessInfo.processInfo.arguments.contains("--show-offer-checkout-fixture"),
                       let list = fixture.offerList {
                        ToolbarItem(placement: .topBarTrailing) {
                            NavigationLink("Review Offer") {
                                CardListView(list: list, transactionStore: fixture.store)
                            }.accessibilityIdentifier("showFixture.reviewOffer")
                        }
                    }
                }
        }.modelContainer(fixture.container)
    }
}

@MainActor private final class ShowTransactionFixtureStore {
    let container: ModelContainer
    let store: ShowBudgetStore
    var offerList: CardList? {
        let name = ProcessInfo.processInfo.arguments.contains("--uitest-illustrated-label") ? "Navigation Test List" : "Trade 5"
        return (try? container.mainContext.fetch(FetchDescriptor<CardList>()))?.first { $0.name == name }
    }
    init() {
        let argument = ProcessInfo.processInfo.arguments.first { $0.hasPrefix("--show-transactions-fixture-id=") }
        let token = argument.flatMap { UUID(uuidString: String($0.dropFirst("--show-transactions-fixture-id=".count))) } ?? UUID()
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("ShowTransactionsFixture-" + token.uuidString, isDirectory: true)
        try! FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let schema = Schema([CardList.self, InventoryCard.self, ScanSession.self])
        container = try! ModelContainer(for: schema, configurations: [ModelConfiguration(url: directory.appendingPathComponent("scans.store"))])
        store = ShowBudgetStore(url: directory.appendingPathComponent("budget.json"))
        // Printer preflight and completion tracking read the active profile's
        // store. They must see the very same isolated stock as the editor.
        InventoryProfiles.shared.resources.shows = store
        if store.book.shows.isEmpty {
            if ProcessInfo.processInfo.arguments.contains("--show-recording-setup-fixture") {
                let future = store.calendar.date(byAdding: .day, value: 7, to: store.currentDate)!
                _ = try! store.create(name: "Upcoming show", startingCents: 20_000, startDate: future, endDate: future)
                try! store.select(showID: nil)
            } else {
                _ = try! store.create(name: "Synthetic show", startingCents: 30_000)
            }
        }
        if ProcessInfo.processInfo.arguments.contains("--show-working-inventory-export-fixture") {
            if store.inventory.isEmpty { seedWorkingInventoryExportFixture() }
            for location in [Self.exportDisplay, Self.exportTrades, Self.exportVintage] {
                try! ShowWebsiteLocations.shared.setIncluded(true, destination: location, store: store)
            }
        } else if let scan = Self.rescanConditionCard, store.inventorySourceLocationID == nil {
            var played = scan
            played.identity.condition = "Lightly Played"
            played.identity.skuID = "841"
            var inventory = [ShowInventorySeed(sourceInventoryID: 1, card: played, quantity: 1)]
            if ProcessInfo.processInfo.arguments.contains("--show-rescan-mixed-conditions") {
                var mint = scan
                mint.identity.skuID = "842"
                inventory.append(.init(sourceInventoryID: 2, card: mint, quantity: 1))
            }
            try! store.seedInventory(inventory, sourceLocationID: 9001)
        } else if store.inventorySourceLocationID == nil {
            var inventory: [ShowInventorySeed] = [
                .init(sourceInventoryID: 1, card: Self.card("Stock A", price: 35), quantity: 2),
                .init(sourceInventoryID: 2, card: Self.card("Stock B", price: 5), quantity: 1)
            ]
            if ProcessInfo.processInfo.arguments.contains("--inventory-bulk-labels-fixture") {
                inventory.append(.init(sourceInventoryID: 3,
                    card: Self.card("Bulk Stock", price: Decimal(string: "0.50")!), quantity: 1))
            }
            if ProcessInfo.processInfo.arguments.contains("--inventory-write-in-labels-fixture") {
                inventory.append(.init(sourceInventoryID: 4, card: Self.card("Unavailable Stock", price: nil), quantity: 1))
                inventory.append(.init(sourceInventoryID: 5, card: Self.card("Zero Stock", price: 0), quantity: 1))
            }
            if ProcessInfo.processInfo.arguments.contains("--inventory-games-fixture") {
                inventory.append(.init(sourceInventoryID: 6,
                    card: Self.card("YGO Stock", price: 10, game: "Yu-Gi-Oh!"), quantity: 2))
                inventory.append(.init(sourceInventoryID: 7,
                    card: Self.card("Magic Stock", price: 20, game: "Magic: The Gathering"), quantity: 1))
            }
            try! store.seedInventory(inventory, sourceLocationID: 9001)
            if ProcessInfo.processInfo.arguments.contains("--show-split-checkout-fixture") {
                // The same lot in two locations catches checkout code keyed by lot ID alone.
                let lot = store.inventory.first { $0.card.name == "Stock A" }!
                try! store.moveInventory(itemID: lot.id, quantity: 1, from: .topLoaders, to: .binder)
            }
        }
        let context = container.mainContext
        if (try! context.fetchCount(FetchDescriptor<CardList>())) == 0 {
            for (name, price) in [("Trade 32", Decimal(40)), ("Trade 5", Decimal(string: "6.25")!),
                                  ("Trade 35", Decimal(string: "43.75")!), ("Buy 14", Decimal(20))] {
                let list = CardList(name: name), session = ScanSession(listName: name)
                session.listID = list.id; session.game = "Pokémon"
                session.setRates(OfferRates(cash: 70, trade: 80, maximum: 75))
                context.insert(list); context.insert(session)
                let row = try! InventoryCard(card: Self.card(name, price: price))
                context.insert(row); list.cards.append(row)
                if ProcessInfo.processInfo.arguments.contains("--show-transactions-large-incoming") {
                    for index in 1...79 {
                        let extra = try! InventoryCard(card: Self.card(name + " extra " + String(index), price: 0))
                        context.insert(extra); list.cards.append(extra)
                    }
                }
            }
            if ProcessInfo.processInfo.arguments.contains("--uitest-illustrated-label") {
                // Use the same card as the $25 label proof. Other flows keep Trade 5 and its rounding test.
                let list = CardList(name: "Navigation Test List")
                let session = ScanSession(listName: list.name)
                session.listID = list.id
                session.game = "Pokémon"
                session.setRates(OfferRates(cash: 70, trade: 80, maximum: 75))
                let row = try! InventoryCard(card: Self.card("Navigation Draft Card", price: 25))
                context.insert(list)
                context.insert(session)
                context.insert(row)
                list.cards.append(row)
            }
            if ProcessInfo.processInfo.arguments.contains("--show-cost-profit-ui-fixture") {
                let list = CardList(name: "Profit Example"), session = ScanSession(listName: "Profit Example")
                session.listID = list.id; session.game = "Pokémon"
                session.setRates(OfferRates(cash: 70, trade: 80, maximum: 75))
                context.insert(list); context.insert(session)
                let row = try! InventoryCard(card: Self.card("Profit Example", price: 10))
                context.insert(row); list.cards.append(row)
            }
            try! context.save()
            if ProcessInfo.processInfo.arguments.contains("--inventory-label-source-scope-fixture") {
                seedScopedLabelSources()
            }
            if ProcessInfo.processInfo.arguments.contains("--show-market-sticker-fixture") {
                // Both A copies belong to the same stock lot. Its older $35
                // inventory quote differs from the $5 quote on this scan.
                let lowerBoundary = ShowIncomingCard(card: Self.card("Stock A", price: 5))
                let changed = ShowIncomingCard(card: Self.card("Stock A", price: 5))
                let upperBoundary = ShowIncomingCard(card: Self.card("Stock B", price: 5))
                let keptID = store.inventory.first { $0.card.identity == upperBoundary.card.identity }!.id
                let oldPrice = StickerPrice.individual(800)
                try! TagApprovalStore.shared.approve([.init(id: keptID, approvedTag: oldPrice, currentMarket: 8)],
                                                     keepingExistingStickerIDs: [keptID])
                let check = ShowRescanTagCheck(readings: [
                    lowerBoundary.id: .detected(.individual(400)),
                    changed.id: .detected(.individual(300)),
                    upperBoundary.id: .detected(.individual(600))
                ], approvedTags: [keptID: oldPrice])
                try! store.replaceWithOwnedCount([lowerBoundary, changed, upperBoundary], expectedInventory: store.inventory,
                    expectedRescanID: store.lastInventoryRescanID, tagCheck: check)
            }
            let sourcePriceFixture = ProcessInfo.processInfo.arguments.contains("--show-inventory-source-price-fixture")
            if sourcePriceFixture || ProcessInfo.processInfo.arguments.contains("--show-unfinished-inventory-scan") {
                let replacing = ProcessInfo.processInfo.arguments.contains("--show-inventory-replacement-summary-fixture")
                let draft = try! ShowInventoryScanDraft.start(game: "Pokémon", store: store, checkPriceTags: sourcePriceFixture,
                                                               mode: replacing ? .replace : .add)
                try! SessionService.commitDraft(draft.batch, card: Self.card("Staged Show Card", price: 5),
                                                context: draft.container.mainContext)
                if sourcePriceFixture {
                    draft.batch.list.name = "Fixture Show Scan"
                    draft.batch.session.listName = draft.batch.list.name
                    let row = draft.batch.list.orderedCards[0]
                    try! draft.recordTagReading(.detected(.individual(200)), for: row.id)
                    try! draft.pause()
                }
            }
            // Seed only the prerequisite for a focused UI scenario. The purchase,
            // sale and undo controls each have their own test; every receipt and
            // balance here is produced by the same durable APIs as those controls.
            // Staying inside the empty-fixture branch preserves edits on relaunch.
            if ProcessInfo.processInfo.arguments.contains("--show-cost-profit-ui-fixture"),
               let stage = ProcessInfo.processInfo.arguments.first(where: { $0.hasPrefix("--show-cost-profit-stage=") }),
               let list = try! context.fetch(FetchDescriptor<CardList>()).first(where: { $0.name == "Profit Example" }),
               let showID = store.activeShow?.id {
                let purchased = "--show-cost-profit-stage=purchased", sold = "--show-cost-profit-stage=sold"
                precondition(stage == purchased || stage == sold, "Unknown cost/profit fixture stage")
                let snapshot = try! ShowTransactionListService.incomingSnapshot(for: list, kind: .purchase, context: context)
                let purchase = try! ShowTransactionListService.record(.init(kind: .purchase,
                    incomingListID: snapshot.listID, incomingListName: snapshot.name, incoming: snapshot.cards,
                    incomingValueCents: 700), showID: showID, context: context, store: store)
                if stage == sold {
                    _ = try! store.recordTransaction(.init(kind: .sale,
                        outgoing: [.init(inventoryID: purchase.incoming[0].inventoryID, quantity: 1)],
                        saleReceivedCents: 1_000), showID: showID)
                }
            }
        }
    }

    /// The simulated camera identifies the product and printing only. A matching
    /// inventory lot supplies its condition and the original condition-specific SKU.
    fileprivate static var rescanConditionCard: CardCandidate? {
        guard ProcessInfo.processInfo.arguments.contains("--show-rescan-condition-fixture") else { return nil }
        var scan = card("Returned Show Card", price: 8)
        scan.identity.productID = "p:2841"
        return scan
    }

    private func seedScopedLabelSources() {
        let shared = Self.card("Shared SKU", price: 8, numericSKU: "801")
        let changed = Self.card("Changed in List A", price: 7, numericSKU: "802")
        let onlyB = Self.card("Only in List B", price: 6, numericSKU: "803")
        try! store.addOwnedInventory(listID: UUID(), listName: "Label List A", rows: [
            .init(card: shared, quantity: 2), .init(card: changed, quantity: 1)
        ], source: .showScan)
        try! store.addOwnedInventory(listID: UUID(), listName: "Label List B", rows: [
            .init(card: shared, quantity: 3), .init(card: onlyB, quantity: 1)
        ], source: .showScan)
        let changedID = store.inventory.first { $0.card.identity == changed.identity }!.id
        try! TagApprovalStore.shared.approve([.init(id: changedID, approvedTag: .individual(500), currentMarket: 5)],
                                            keepingExistingStickerIDs: [changedID])
        try! TagApprovalStore.shared.approve([.init(id: changedID, approvedTag: .individual(700), currentMarket: 7)])
    }

    private func seedWorkingInventoryExportFixture() {
        let display = ShowInventoryLocation.website(Self.exportDisplay.id)
        let trades = ShowInventoryLocation.website(Self.exportTrades.id)
        let baseline = Self.exportWebsiteRows(otherGameQuantity: 2).map {
            ShowInventorySeed(sourceInventoryID: $0.inventoryID, card: $0.card, quantity: $0.quantity)
        }
        try! store.reconcileInventory(baseline, sourceLocationID: Self.exportDisplay.id,
            snapshotID: Data("fixture-export-toploaders".utf8), scope: display)
        let remainingLot = store.inventory.first { $0.sourceInventoryID == 1 }!
        let soldLot = store.inventory.first { $0.sourceInventoryID == 2 }!
        _ = try! store.recordTransaction(.init(kind: .sale,
            outgoing: [.init(inventoryID: remainingLot.id, quantity: 1), .init(inventoryID: soldLot.id, quantity: 1)],
            saleReceivedCents: 1_500, location: display), showID: store.activeShow!.id)
        try! store.addOwnedInventory(listID: UUID(), listName: "Local Top Loader Scan",
            rows: [.init(card: Self.exportLocalAddition, quantity: 3)], source: .showScan, location: display)

        if Self.exportBinderRequiresSignIn {
            try! store.addOwnedInventory(listID: UUID(), listName: "Local Binder Scan",
                rows: [.init(card: Self.exportBinderCard), .init(card: Self.exportLocalAddition, quantity: 3)],
                source: .showScan, location: trades)
        } else {
            let binder = Self.exportBinderWebsiteRows(uniqueQuantity: 1, sharedQuantity: 2).map {
                ShowInventorySeed(sourceInventoryID: $0.inventoryID, card: $0.card, quantity: $0.quantity)
            }
            try! store.reconcileInventory(binder, sourceLocationID: Self.exportTrades.id,
                snapshotID: Data("fixture-export-binder".utf8), scope: trades)
            try! store.addOwnedInventory(listID: UUID(), listName: "Local Binder Scan",
                rows: [.init(card: Self.exportLocalAddition, quantity: 3)], source: .showScan, location: trades)
        }
    }

    fileprivate static var exportDisplay: CardShowInventoryLocation {
        .init(id: 9001, name: usesWebsiteSourceFolders ? "Show_East_Display case" : "Display case")
    }

    fileprivate static var exportTrades: CardShowInventoryLocation {
        .init(id: 9002, name: usesWebsiteSourceFolders ? "Show_West_Trade box" : "Trade box")
    }

    fileprivate static let exportVintage = CardShowInventoryLocation(id: 9003, name: "Vintage")

    fileprivate static var usesWebsiteSourceFolders: Bool {
        ProcessInfo.processInfo.arguments.contains("--show-website-source-folders-fixture")
    }

    fileprivate static var exportBinderRequiresSignIn: Bool {
        ProcessInfo.processInfo.arguments.contains("--show-export-binder-sign-in-fixture")
    }

    fileprivate static var exportLocalAddition: CardCandidate {
        card("Local Show Addition", price: 20, numericSKU: "104")
    }

    private static var exportBinderCard: CardCandidate {
        card("Binder Only", price: 12, numericSKU: "105")
    }

    fileprivate static func exportBinderWebsiteRows(uniqueQuantity: Int, sharedQuantity: Int) -> [CardShowInventoryRow] {
        [
            .init(inventoryID: 11, card: exportBinderCard, quantity: uniqueQuantity),
            .init(inventoryID: 12, card: exportLocalAddition, quantity: sharedQuantity)
        ]
    }

    fileprivate static func exportWebsiteRows(otherGameQuantity: Int) -> [CardShowInventoryRow] {
        [
            .init(inventoryID: 1, card: card("Export Pokémon", price: 5, numericSKU: "101"), quantity: 3),
            .init(inventoryID: 2, card: card("Sold Out On Show Day", price: 10, numericSKU: "102"), quantity: 1),
            .init(inventoryID: 3, card: card("Export Yu-Gi-Oh!", price: 15, game: "Yu-Gi-Oh!", numericSKU: "103"),
                  quantity: otherGameQuantity)
        ]
    }

    fileprivate static func card(_ name: String, price: Decimal?, game: String = "Pokémon",
                                 numericSKU: String? = nil) -> CardCandidate {
        CardCandidate(identity: .init(game: game, productID: numericSKU.map { "p:2" + $0 } ?? "mock:" + name,
            skuID: numericSKU, printing: "Normal"),
            name: name, set: "Synthetic set", number: "1", marketPrice: price,
            confidence: 100, printings: ["Normal"])
    }
}

@MainActor private struct ShowInventoryExportFixtureProvider: CardShowInventoryProviding {
    func fetch(locationID: Int) async throws -> CardShowInventorySnapshot {
        let location: CardShowInventoryLocation
        let rows: [CardShowInventoryRow]
        switch locationID {
        case ShowTransactionFixtureStore.exportDisplay.id:
            location = ShowTransactionFixtureStore.exportDisplay
            rows = ShowTransactionFixtureStore.exportWebsiteRows(otherGameQuantity: 4) + [
                .init(inventoryID: 4, card: ShowTransactionFixtureStore.exportLocalAddition, quantity: 2)
            ]
        case ShowTransactionFixtureStore.exportTrades.id:
            if ShowTransactionFixtureStore.exportBinderRequiresSignIn { throw CardShowInventoryFailure.signInRequired }
            location = ShowTransactionFixtureStore.exportTrades
            rows = ShowTransactionFixtureStore.exportBinderWebsiteRows(uniqueQuantity: 4,
                sharedQuantity: ShowTransactionFixtureStore.usesWebsiteSourceFolders ? 2 : 3)
        default: throw CardShowInventoryFailure.locationChanged
        }
        return .init(location: location, rows: rows, fetchedAt: Date())
    }

    func cancel() {}
}

/// Emits one known match per opening of the real inventory scanner.
@MainActor private final class ShowInventorySourceFixtureProvider: ScannerProvider {
    let label = "Show inventory source fixture"
    private let card: CardCandidate
    private(set) var results: AsyncStream<ScanResult>
    private var continuation: AsyncStream<ScanResult>.Continuation

    init(card: CardCandidate) {
        self.card = card
        let pair = AsyncStream<ScanResult>.makeStream(bufferingPolicy: .bufferingNewest(1))
        results = pair.stream
        continuation = pair.continuation
    }

    func start(game: String) {
        stop()
        let pair = AsyncStream<ScanResult>.makeStream(bufferingPolicy: .bufferingNewest(1))
        results = pair.stream
        continuation = pair.continuation
        var candidate = card
        candidate.identity.game = game
        continuation.yield(ScanResult(id: UUID(), candidates: [candidate], accepted: true, same: false))
    }

    func stop() { continuation.finish() }
    func clearCache() async throws {}
}

private struct ShowInventorySourceFixturePricing: MarketPricing {
    func quote(for card: CardCandidate) async throws -> MarketQuote? {
        MarketQuote(marketPrice: 8, skuID: nil)
    }
}
#endif
