import XCTest
import SwiftData
@testable import CardShowScanner

@MainActor final class ScannerQuickActionTests: XCTestCase {
    private enum InjectedActionFailure: Error { case writeRefused }

    func testFinishActionsDistinguishAnEmptyDraftFromAnExistingListAndAStockCount() {
        let draft = ScannerFinishAction(purpose: .standard, pendingQuantity: 0, hasSavedList: false)
        XCTAssertEqual(draft.title, "Finish List")
        XCTAssertFalse(draft.isAvailable)
        XCTAssertEqual(draft.identifier, "scanner.finishSession")
        // An existing list stays finishable if its last copy was removed.
        let existing = ScannerFinishAction(purpose: .standard, pendingQuantity: 0, hasSavedList: true)
        XCTAssertTrue(existing.isAvailable)
        XCTAssertEqual(existing.title, draft.title)
        let game = ScannerFinishAction(purpose: .leftoverStock, pendingQuantity: 1, hasSavedList: true)
        XCTAssertEqual(game.title, "Finish Game")
        XCTAssertTrue(game.isAvailable)
        XCTAssertFalse(ScannerFinishAction(purpose: .inventoryRescan, pendingQuantity: 0, hasSavedList: true).isAvailable)
        let count = ScannerFinishAction(purpose: .inventoryRescan, pendingQuantity: 4, hasSavedList: true)
        XCTAssertEqual(count.title, "Review Count")
        XCTAssertEqual(count.identifier, "scanner.finishRescan")
        XCTAssertTrue(count.isAvailable)
        XCTAssertTrue(count.hint(location: "Binder").contains("Binder"))
    }

    func testInventoryFinishCountsPhysicalCopiesAfterEditsAndDeletion() throws {
        let container = try store(), context = container.mainContext
        let (session, list) = try batch(context)
        func action() -> ScannerFinishAction {
            ScannerFinishAction(purpose: .inventoryAddition, pendingQuantity: list.quantity, hasSavedList: true)
        }
        XCTAssertEqual(action().title, "Add Cards")
        XCTAssertFalse(action().isAvailable)
        try SessionService.add(card(1), session: session, list: list, context: context)
        XCTAssertEqual(action().identifier, "scanner.addToInventory")
        XCTAssertTrue(action().isAvailable)
        XCTAssertEqual(action().title, "Add 1 Card")
        let row = try XCTUnwrap(list.cards.first)
        try CardListService.edit(row, card: row.snapshot, quantity: 3, cashOverride: nil, tradeOverride: nil,
                                 maximumOverride: nil, context: context)
        XCTAssertEqual(action().title, "Add 3 Cards")
        XCTAssertTrue(action().hint(location: "TopLoaders").contains("TopLoaders"))
        try SessionService.removeScannedRow(row, from: list, session: session, context: context)
        XCTAssertEqual(action().title, "Add Cards")
        XCTAssertFalse(action().isAvailable)
    }

    private func store() throws -> ModelContainer {
        try ModelContainer(for: CardList.self, InventoryCard.self, ScanSession.self,
                           configurations: ModelConfiguration(isStoredInMemoryOnly: true))
    }
    private func batch(_ context: ModelContext) throws -> (ScanSession, CardList) {
        let session = try SessionService.start(game: "Pokémon", context: context)
        return (session, try XCTUnwrap(SessionService.list(for: session, context: context)))
    }
    private func card(_ id: Int, name: String? = nil) -> CardCandidate {
        CardCandidate(identity: CardIdentity(game: "Pokémon", productID: "p:\(id)", printing: "Normal"),
                      name: name ?? "Card \(id)", set: "Quick action fixtures", number: "\(id)/200",
                      marketPrice: nil, confidence: 96, printings: ["Normal", "Holofoil", "Reverse Holofoil"])
    }
    private func waitForIdle(_ model: ScannerViewModel) async throws {
        for _ in 0..<200 {
            if !model.priceLoading && !model.selectionInProgress { return }
            try await Task.sleep(for: .milliseconds(5))
        }
        XCTFail("The scanner did not finish the selected card")
        throw URLError(.timedOut)
    }
    private func waitForQuickActions(_ model: ScannerViewModel) async throws {
        for _ in 0..<200 {
            if model.canAddAnotherCopy && model.canUndoLastAdd { return }
            try await Task.sleep(for: .milliseconds(5))
        }
        XCTFail("The saved card did not become available for a quick action")
        throw URLError(.timedOut)
    }
    @discardableResult private func confirm(_ card: CardCandidate, model: ScannerViewModel,
                                           list: CardList, context: ModelContext, episode: UUID = UUID()) async throws -> InventoryCard {
        model.receive(ScanResult(id: episode, candidates: [card], accepted: true, same: false))
        try await waitForIdle(model)
        model.selectAndAdd(card, list: list, context: context)
        try await waitForIdle(model)
        XCTAssertNil(model.selected)
        return try XCTUnwrap(list.orderedCards.last)
    }

    private func binderPage(_ products: [Int]) -> ScanResult {
        var pockets = products.enumerated().map { offset, product in
            ScanResult(id: UUID(), candidates: [card(product)], accepted: true, same: false,
                       binderIndex: offset + 1, binderCount: products.count)
        }
        var first = pockets.removeFirst()
        first.binderRemainder = pockets
        return first
    }

    private func hostedDetections(_ ids: [Int], pack: NSPPack, printing: String? = "Holofoil") throws -> [NSPDetection] {
        let cards = ids.map { id -> [String: Any] in
            var entry: [String: Any] = ["accepted": true, "confidence": 98, "product_id": id,
                                        "name": "Hosted \(id)", "set": "Fixture Set"]
            if let printing { entry["printing"] = ["label": printing, "state": "detected"] }
            return entry
        }
        let data = try JSONSerialization.data(withJSONObject: ["ok": true, "game": pack.key, "cards": cards])
        return try NSPRecognition.decode(data, pack: pack, maxCards: 20)
    }

    func testHostedBinderPreservesEachCopyAndPageImageUntilExplicitConfirmation() async throws {
        let container = try store(), context = container.mainContext
        let (session, list) = try batch(context)
        let pack = try XCTUnwrap(NSPCatalog.pack(key: "tcgp:3"))
        let detections = try hostedDetections([50, 50], pack: pack)
        let model = ScannerViewModel(provider: QuickActionScannerProvider(), pricing: QuickActionPricing(quote: nil),
                                     quickActionCooldown: .zero)
        model.start(game: "Pokémon", list: list, context: context, session: session, inventoryLocation: .binder)
        defer { model.stop() }
        let photo = NSPPhoto(jpeg: Data([0xff, 0xd8, 0xff, 0xd9]), binder: true)
        XCTAssertFalse(model.reviewHosted(detections + [detections[0]], photo: photo, pack: pack, replacing: nil))
        XCTAssertNil(model.result)
        XCTAssertTrue(model.reviewHosted(detections, photo: photo, pack: pack, replacing: nil))
        for (index, detection) in detections.enumerated() {
            try await waitForIdle(model)
            let review = try XCTUnwrap(model.result)
            XCTAssertEqual(review.id, detection.id)
            XCTAssertEqual(review.source, .hosted)
            XCTAssertEqual(review.binderIndex, index + 1)
            XCTAssertEqual(review.binderCount, 2)
            XCTAssertTrue(review.hostedBinderPageImage)
            XCTAssertEqual(review.capturedImageData, photo.jpeg)
            XCTAssertEqual(list.quantity, index)
            model.selectAndAdd(try XCTUnwrap(review.candidates.first), list: list, context: context, reviewID: review.id)
        }
        XCTAssertNil(model.selected)
        XCTAssertEqual(list.orderedCards.map(\.inventoryLocation), [.binder, .binder])
        XCTAssertFalse(model.reviewHosted(detections, photo: photo, pack: pack, replacing: nil))
    }

    func testMissingHostedFinishRemainsVisibleButCannotSaveOrAcquireAPrice() async throws {
        let container = try store(), context = container.mainContext
        let (session, list) = try batch(context)
        let pack = try XCTUnwrap(NSPCatalog.pack(key: "tcgp:3"))
        let photo = NSPPhoto(jpeg: Data([0xff, 0xd8, 0xff, 0xd9]), binder: true)
        let matches = try hostedDetections([60], pack: pack, printing: nil)
        let request = NSPPhotoRequest(photo: photo, pack: pack, mode: .cloud)
        XCTAssertEqual(request.reviewable(matches).count, 1)
        let model = ScannerViewModel(provider: QuickActionScannerProvider(),
            pricing: QuickActionPricing(quote: .init(marketPrice: 100, skuID: "55")), quickActionCooldown: .zero)
        model.start(game: "Pokémon", list: list, context: context, session: session)
        defer { model.stop() }
        XCTAssertTrue(model.reviewHosted(matches, photo: photo, pack: pack, replacing: nil))
        let card = try XCTUnwrap(model.selected)
        XCTAssertTrue(card.identity.printing.isEmpty)
        XCTAssertTrue(model.result?.needsVariantReview == true)
        model.changePrinting("Made Up", for: card)
        model.confirmPrinting()
        model.addSelected(list: list, context: context)
        model.selectAndAdd(card, list: list, context: context, reviewID: matches[0].id)
        try await waitForIdle(model)
        XCTAssertEqual(list.quantity, 0)
        XCTAssertNil(model.selected?.marketPrice)
        XCTAssertNil(model.selected?.identity.skuID)
        XCTAssertEqual(model.result?.id, matches[0].id)
        model.skipBinderCard()
        XCTAssertNil(model.binderPage)
    }

    func testHostedTiePreservesUnlabeledRunnerAndOnlySavesExplicitPrinting() async throws {
        let container = try store(), context = container.mainContext
        let (session, list) = try batch(context)
        let pack = try XCTUnwrap(NSPCatalog.pack(key: "tcgp:3"))
        let response = Data("""
            {"ok":true,"game":"tcgp:3","cards":[{
                "product_id":713260,"name":"Nidorina","set":"MEP","confidence":97,"accepted":true,
                "printing":{"label":"Holofoil","state":"ambiguous"},
                "top":[{"product_id":713260,"name":"Nidorina","set":"MEP","confidence":97},
                       {"product_id":713261,"name":"Nidorina (Pokemon Center Exclusive)","set":"MEP",
                        "confidence":97,"price":58.88,"nm_market":97.37,"sku_id":123,
                        "printing":{"options":[{"label":"Holofoil"}]}}]}]}
            """.utf8)
        let matches = try NSPRecognition.decode(response, pack: pack, maxCards: 1)
        let model = ScannerViewModel(provider: QuickActionScannerProvider(),
            pricing: QuickActionPricing(quote: .init(marketPrice: 82, skuID: "53")), quickActionCooldown: .zero)
        model.start(game: "Pokémon", list: list, context: context, session: session)
        defer { model.stop() }
        XCTAssertTrue(model.reviewHosted(matches, photo: .init(jpeg: Data([1]), binder: false), pack: pack, replacing: nil))
        let review = try XCTUnwrap(model.result)
        XCTAssertTrue(review.needsVariantReview)
        XCTAssertEqual(review.candidates.map(\.identity.productID), ["p:713260", "p:713261"])
        let alt = try XCTUnwrap(review.candidates.last)
        XCTAssertNil(alt.marketPrice)
        XCTAssertNil(alt.identity.skuID)
        XCTAssertTrue(alt.identity.printing.isEmpty)
        XCTAssertTrue(model.printings(for: alt).contains("Holofoil"))
        model.selectAndAdd(alt, list: list, context: context, reviewID: review.id)
        XCTAssertTrue(list.cards.isEmpty)
        model.changePrinting("Holofoil", for: alt)
        model.changeCondition("Lightly Played")
        try await waitForIdle(model)
        XCTAssertTrue(list.cards.isEmpty)
        model.selectAndAdd(alt, list: list, context: context, reviewID: review.id)
        try await waitForIdle(model)
        let saved = try XCTUnwrap(list.orderedCards.first?.snapshot)
        XCTAssertEqual(saved.identity.productID, "p:713261")
        XCTAssertEqual(saved.identity.printing, "Holofoil")
        XCTAssertEqual(saved.identity.condition, "Lightly Played")
        XCTAssertEqual(saved.identity.skuID, "53")
        XCTAssertEqual(saved.marketPrice, 82)
    }

    func testSelectingPocketsOutOfOrderPreservesEditsLabelOrderDuplicatesAndUndo() async throws {
        let container = try store(), context = container.mainContext
        let (session, list) = try batch(context)
        let model = ScannerViewModel(provider: QuickActionScannerProvider(), pricing: QuickActionPricing(quote: nil),
                                     quickActionCooldown: .zero)
        model.start(game: "Pokémon", list: list, context: context, session: session, inventoryLocation: .binder)
        defer { model.stop() }
        try SessionService.add(card(5), session: session, list: list, context: context)
        let page = binderPage([10, 20, 30, 10])
        let second = page.binderRemainder[0], last = page.binderRemainder[2]
        model.receive(page)
        XCTAssertEqual(model.nextBinderPocket, 2)
        model.changePrinting("Holofoil")
        model.changeCondition("Lightly Played")
        model.selectBinderPocket(last.id, from: UUID())
        XCTAssertEqual(model.result?.id, page.id)
        model.selectBinderPocket(last.id, from: page.id)
        XCTAssertEqual(model.result?.binderIndex, 4)
        XCTAssertEqual(model.nextBinderPocket, 1, "Last physical pocket does not always finish the review")
        XCTAssertTrue(model.hasMoreBinderCards)
        model.selectAndAdd(card(10), list: list, context: context, reviewID: last.id)
        try await waitForIdle(model)
        XCTAssertEqual(model.result?.id, page.id)
        XCTAssertEqual(model.selected?.identity.condition, "Lightly Played")
        XCTAssertEqual(model.selected?.identity.printing, "Holofoil")
        model.selectBinderPocket(last.id, from: page.id)
        XCTAssertEqual(model.result?.id, page.id, "A saved position cannot be re-opened and added twice")
        model.selectAndAdd(card(10), list: list, context: context, reviewID: page.id)
        try await waitForIdle(model)
        XCTAssertEqual(model.result?.id, second.id)
        model.selectAndAdd(card(20), list: list, context: context, reviewID: second.id)
        try await waitForIdle(model)
        XCTAssertEqual(model.result?.binderIndex, 3)
        XCTAssertNil(model.nextBinderPocket, "The final pending pocket finishes the page")
        model.skipBinderCard()
        XCTAssertNil(model.binderPage)
        XCTAssertEqual(list.orderedCards.map(\.snapshot.identity.productID), ["p:5", "p:10", "p:20", "p:10"])
        XCTAssertEqual(list.orderedCards[1].snapshot.identity.printing, "Holofoil")
        XCTAssertEqual(list.orderedCards.last?.snapshot.identity.printing, "Normal")
        XCTAssertEqual(model.lastAddedCard?.identity.productID, "p:20")
        XCTAssertEqual(model.lastAddedItem?.id, list.orderedCards[2].id, "Collapsed feedback must match Undo after an out-of-order confirmation")
        model.undoLastAdd(list: list, context: context)
        XCTAssertEqual(list.orderedCards.map(\.snapshot.identity.productID), ["p:5", "p:10", "p:10"])
        XCTAssertEqual(model.selected?.identity.productID, "p:20")
        try await waitForIdle(model)
        model.selectAndAdd(card(20), list: list, context: context, reviewID: second.id)
        try await waitForIdle(model)
        XCTAssertEqual(list.orderedCards.map(\.snapshot.identity.productID), ["p:5", "p:10", "p:20", "p:10"])
        XCTAssertEqual(list.orderedCards.compactMap(\.binderSlot), [1, 2, 4])
        XCTAssertEqual(Set(list.orderedCards.compactMap(\.binderPageID)).count, 1)
        XCTAssertEqual(session.addedQuantity, 4)
    }

    func testManualReplacementKeepsItsPhysicalPositionAndRetiresPreviousUndo() async throws {
        let container = try store(), context = container.mainContext
        let (session, list) = try batch(context)
        let model = ScannerViewModel(provider: QuickActionScannerProvider(), pricing: QuickActionPricing(quote: nil),
                                     quickActionCooldown: .zero)
        model.start(game: "Pokémon", list: list, context: context, session: session)
        defer { model.stop() }
        let page = binderPage([10, 20])
        let last = page.binderRemainder[0]
        model.receive(page)
        model.selectBinderPocket(last.id, from: page.id)
        model.selectAndAdd(card(20), list: list, context: context, reviewID: last.id)
        try await waitForIdle(model)
        XCTAssertTrue(model.suspendForManualSearch(discardSelection: true))
        let date = try XCTUnwrap(model.manualPageScanDate)
        try SessionService.scannerSave(at: date, placement: model.manualPlacement)(card(11), session, list, context, nil, .binder)
        XCTAssertFalse(model.resumeBinderAfterManualSearch())
        model.resumeAfterManualSearch()
        XCTAssertFalse(model.canUndoLastAdd)
        XCTAssertFalse(model.canAddAnotherCopy)
        XCTAssertNil(model.binderPage)
        XCTAssertEqual(list.orderedCards.map(\.snapshot.identity.productID), ["p:11", "p:20"])
        XCTAssertEqual(list.orderedCards.compactMap(\.binderSlot), [1, 2])
    }

    func testMissingBinderCardCanCancelThenInsertBeforeActivePocketWithoutLosingEdits() async throws {
        let container = try store(), context = container.mainContext
        let (session, list) = try batch(context)
        let model = ScannerViewModel(provider: QuickActionScannerProvider(), pricing: QuickActionPricing(quote: nil),
                                     quickActionCooldown: .zero)
        model.start(game: "Pokémon", list: list, context: context, session: session, inventoryLocation: .binder)
        defer { model.stop() }
        try SessionService.add(card(5), session: session, list: list, context: context)
        let page = binderPage([10, 30, 40])
        let active = page.binderRemainder[0], last = page.binderRemainder[1]
        model.receive(page)
        model.selectBinderPocket(last.id, from: page.id)
        model.selectAndAdd(card(40), list: list, context: context, reviewID: last.id)
        try await waitForIdle(model)
        let savedLast = try XCTUnwrap(list.orderedCards.last)
        let pageID = try XCTUnwrap(savedLast.binderPageID)
        let originalDate = savedLast.addedAt
        model.selectBinderPocket(active.id, from: page.id)
        model.changePrinting("Holofoil")
        model.changeCondition("Lightly Played")
        try await waitForIdle(model)

        XCTAssertTrue(model.suspendForBinderInsertion(at: 2))
        XCTAssertEqual(model.manualPlacement?.position, BinderPosition(pageID: pageID, slot: 2))
        XCTAssertTrue(model.resumeBinderAfterManualSearch())
        try await waitForIdle(model)
        XCTAssertEqual(model.result?.id, active.id)
        XCTAssertEqual(model.result?.binderIndex, 2)
        XCTAssertEqual(model.selected?.identity.condition, "Lightly Played")
        XCTAssertEqual(savedLast.binderSlot, 3)
        XCTAssertEqual(session.addedQuantity, 2)

        XCTAssertTrue(model.suspendForBinderInsertion(at: 2))
        let placement = try XCTUnwrap(model.manualPlacement)
        XCTAssertEqual(placement.firstFree, 4)
        let save = SessionService.scannerSave(at: model.manualPageScanDate, placement: placement)
        try save(card(20), session, list, context, nil, .binder)
        XCTAssertTrue(model.resumeBinderAfterManualSearch())
        try await waitForIdle(model)
        XCTAssertEqual(model.result?.id, active.id)
        XCTAssertEqual(model.result?.binderPosition, BinderPosition(pageID: pageID, slot: 3))
        XCTAssertEqual(model.selected?.identity.printing, "Holofoil")
        XCTAssertEqual(model.selected?.identity.condition, "Lightly Played")
        XCTAssertEqual(savedLast.binderPosition, BinderPosition(pageID: pageID, slot: 4))
        XCTAssertEqual(savedLast.addedAt, originalDate)
        model.selectAndAdd(card(30), list: list, context: context, reviewID: active.id)
        try await waitForIdle(model)
        XCTAssertEqual(model.result?.id, page.id)
        model.selectAndAdd(card(10), list: list, context: context, reviewID: page.id)
        try await waitForIdle(model)
        XCTAssertNil(model.binderPage)
        XCTAssertEqual(list.orderedCards.map(\.snapshot.identity.productID), ["p:5", "p:10", "p:20", "p:30", "p:40"])
        XCTAssertEqual(list.orderedCards.compactMap(\.binderSlot), [1, 2, 3, 4])
        XCTAssertEqual(session.addedQuantity, 5)
    }

    func testSavedBinderChecksFollowRowsThroughInsertAndStayWithinPageAndSeller() throws {
        let container = try store(), context = container.mainContext
        let (session, list) = try batch(context)
        let pageID = UUID(), nextPageID = UUID()
        let suite = "BinderChecks-" + UUID().uuidString, otherSuite = suite + "-other"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        let otherSeller = try XCTUnwrap(UserDefaults(suiteName: otherSuite))
        defer {
            defaults.removePersistentDomain(forName: suite)
            otherSeller.removePersistentDomain(forName: otherSuite)
        }
        try SessionService.add(card(1), session: session, list: list, context: context)
        for slot in [1, 2, 3, 5] {
            try SessionService.add(card(10), session: session, list: list, context: context,
                                   inventoryLocation: .binder, binderPosition: .init(pageID: pageID, slot: slot, columns: 3))
        }
        try SessionService.add(card(10), session: session, list: list, context: context,
                               inventoryLocation: .binder, binderPosition: .init(pageID: nextPageID, slot: 1))
        let pages = SavedBinderPage.pages(in: SavedBinderPage.rows(in: list))
        XCTAssertEqual(pages.map(\.id), [pageID, nextPageID])
        let page = try XCTUnwrap(pages.first)
        let marked = try XCTUnwrap(page.slots[2]?.id)
        let unrelated = try XCTUnwrap(pages.last?.slots[1]?.id)
        page.saveChecks([marked, unrelated], in: defaults)
        XCTAssertEqual(page.checked(in: defaults), [marked])
        XCTAssertTrue(page.checked(in: otherSeller).isEmpty)
        XCTAssertTrue(try XCTUnwrap(pages.last).checked(in: defaults).isEmpty)

        let placement = try XCTUnwrap(page.placement(at: 2, in: list))
        XCTAssertEqual(placement.firstFree, 4)
        XCTAssertEqual(placement.position.columns, 3)
        let save = SessionService.scannerSave(at: nil, placement: placement)
        var wrongGame = card(20)
        wrongGame.identity.game = "Magic: The Gathering"
        XCTAssertThrowsError(try save(wrongGame, session, list, context, nil, .binder))
        XCTAssertEqual(list.orderedCards.compactMap(\.binderSlot), [1, 2, 3, 5, 1])
        try save(card(20), session, list, context, nil, .binder)
        XCTAssertThrowsError(try save(card(21), session, list, context, nil, .binder))
        XCTAssertEqual(session.addedQuantity, 7)
        let reader = ModelContext(container)
        let saved = try XCTUnwrap(SessionService.list(for: session, context: reader))
        let rows = SavedBinderPage.rows(in: saved)
        XCTAssertEqual(rows.compactMap { $0.binderPosition?.slot }, [1, 2, 3, 4, 5, 1])
        let reloaded = try XCTUnwrap(SavedBinderPage.pages(in: rows).first)
        XCTAssertEqual(reloaded.slots[2]?.card.identity.productID, "p:20")
        XCTAssertTrue(reloaded.slots.values.allSatisfy { $0.binderPosition?.columns == 3 })
        XCTAssertEqual(reloaded.slots[3]?.id, marked)
        XCTAssertEqual(reloaded.slots[5]?.id, page.slots[5]?.id)
        XCTAssertEqual(reloaded.checked(in: defaults), [marked])
        let removed = try XCTUnwrap(SavedBinderPage.pages(in: rows.filter { $0.id != marked }).first)
        XCTAssertTrue(removed.checked(in: defaults).isEmpty)
        reloaded.saveChecks([], in: defaults)
        XCTAssertTrue(reloaded.checked(in: defaults).isEmpty)
    }

    func testBinderPlacementRequiresAValidFreeSlotAndSpaceBetweenNeighbors() throws {
        let pageID = UUID(), now = Date.now
        XCTAssertFalse(BinderPosition(pageID: pageID, slot: 0).isValid)
        XCTAssertTrue(BinderPosition(pageID: pageID, slot: 20).isValid)
        XCTAssertFalse(BinderPosition(pageID: pageID, slot: 21).isValid)
        let dates = Dictionary(uniqueKeysWithValues: (1...20).map { ($0, now.addingTimeInterval(Double($0))) })
        XCTAssertNil(BinderPlacement(pageID: pageID, slot: 1, dates: dates, before: nil, after: nil))
        XCTAssertNil(BinderPlacement(pageID: pageID, slot: 20, dates: [20: now], before: nil, after: nil))
        XCTAssertNil(BinderPlacement(pageID: pageID, slot: 2, dates: [1: now, 3: now], before: nil, after: nil))
        let first = try XCTUnwrap(BinderPlacement(pageID: pageID, slot: 1, dates: [2: now], before: now.addingTimeInterval(-1), after: nil))
        XCTAssertLessThan(first.date, now)
        XCTAssertGreaterThan(first.date, now.addingTimeInterval(-1))
        XCTAssertEqual(first.shifted(2), 2)
    }

    func testBinderGridLeavesTheMissingCenterOpenAndFallsBackWhenCoordinatesAreUnreliable() throws {
        let slots = [1, 2, 3, 4, 6, 7, 8, 9]
        var reviews: [ScanResult] = []
        for slot in slots {
            let x = (slot - 1) % 3 * 100 + 5
            let y = (slot - 1) / 3 * 140 + 5
            let corners = [[x, y], [x + 90, y], [x + 90, y + 130], [x, y + 130]]
            let outline = try XCTUnwrap(BinderOutline.parse(points: corners, width: 300, height: 420))
            reviews.append(ScanResult(id: UUID(), candidates: [card(slot)], accepted: true, same: false,
                                      binderOutline: outline))
        }
        let positions = BinderPosition.positions(for: reviews)
        XCTAssertEqual(positions.map(\.slot), slots)
        XCTAssertTrue(positions.allSatisfy { $0.isValid && $0.columns == 3 })
        XCTAssertEqual(Set(positions.map(\.pageID)).count, 1)
        XCTAssertNotEqual(positions.first?.pageID, BinderPosition.positions(for: reviews).first?.pageID)

        let container = try store(), context = container.mainContext
        let (session, list) = try batch(context)
        let model = ScannerViewModel(provider: QuickActionScannerProvider(), pricing: QuickActionPricing(quote: nil),
                                     quickActionCooldown: .zero)
        model.start(game: "Pokémon", list: list, context: context, session: session, inventoryLocation: .binder)
        defer { model.stop() }
        var page = reviews[0]
        page.binderIndex = 1
        page.binderRemainder = Array(reviews.dropFirst())
        model.receive(page)
        for slot in [1, 2, 3] {
            XCTAssertEqual(model.result?.binderIndex, slot)
            model.skipBinderCard()
        }
        XCTAssertEqual(model.result?.binderIndex, 4)
        XCTAssertEqual(model.nextBinderPocket, 6, "The action must skip the missing center")
        model.skipBinderCard()
        XCTAssertEqual(model.result?.binderIndex, 6)
        XCTAssertTrue(list.cards.isEmpty)

        var incomplete = reviews
        incomplete[2].binderOutline = nil
        var overlapping = reviews
        overlapping[2].binderOutline = reviews[1].binderOutline
        var outOfOrder = reviews
        outOfOrder.swapAt(1, 2)
        for uncertain in [incomplete, overlapping, outOfOrder] {
            let sequential = BinderPosition.positions(for: uncertain)
            XCTAssertEqual(sequential.map(\.slot), Array(1...slots.count))
            XCTAssertTrue(sequential.allSatisfy { $0.columns == nil })
        }
    }

    func testHybridPreservesLocalAlternativesEditsAndPendingBinderPockets() async throws {
        let container = try store(), context = container.mainContext
        let (session, list) = try batch(context)
        let pack = try XCTUnwrap(NSPCatalog.pack(key: "tcgp:3"))
        let model = ScannerViewModel(provider: QuickActionScannerProvider(),
                                     pricing: QuickActionPricing(quote: .init(marketPrice: 7, skuID: "321")),
                                     quickActionCooldown: .zero)
        model.start(game: "Pokémon", list: list, context: context, session: session, inventoryLocation: .topLoaders)
        defer { model.stop() }
        var local = binderPage([15, 16])
        local.candidates.append(card(17))
        local.capturedImageData = Data([0xff, 0xd8, 1, 0xff, 0xd9])
        model.receive(local)
        model.changeCondition("Lightly Played")
        model.changePrinting("Reverse Holofoil")
        try await waitForIdle(model)
        let original = try XCTUnwrap(model.selected)
        let photo = NSPPhoto(jpeg: try XCTUnwrap(local.capturedImageData), binder: false)
        let detections = try hostedDetections([18], pack: pack)
        XCTAssertFalse(model.reviewHosted(detections, photo: photo, pack: pack, replacing: UUID()))
        XCTAssertFalse(model.reviewHosted(detections, photo: photo, pack: pack, replacing: nil))
        XCTAssertEqual(model.selected, original)
        XCTAssertTrue(model.reviewHosted(detections, photo: photo, pack: pack, replacing: local.id))
        let hybrid = try XCTUnwrap(model.result)
        XCTAssertEqual(hybrid.candidates.map(\.identity.productID), ["p:18", "p:15", "p:17"])
        XCTAssertEqual(hybrid.hostedProductIDs, ["p:18"])
        XCTAssertFalse(hybrid.hostedBinderPageImage)
        XCTAssertEqual(hybrid.capturedImageData, photo.jpeg)
        XCTAssertEqual(hybrid.binderIndex, 1)
        XCTAssertEqual(hybrid.binderCount, 2)
        XCTAssertEqual(model.selected?.identity.condition, "Lightly Played")
        XCTAssertEqual(list.quantity, 0)
        let oldChoice = hybrid.candidates[1]
        XCTAssertEqual(oldChoice, original)
        model.selectAndAdd(oldChoice, list: list, context: context, reviewID: hybrid.id)
        try await waitForIdle(model)
        let added = try XCTUnwrap(list.orderedCards.first)
        XCTAssertEqual(added.snapshot.identity, original.identity)
        XCTAssertEqual(added.snapshot.marketPrice, 7)
        XCTAssertEqual(added.inventoryLocation, .topLoaders)
        XCTAssertEqual(session.lastConsumedRecognitionRef, "p:15")
        XCTAssertEqual(model.result?.id, local.binderRemainder.first?.id)
    }

    func testHostedReviewRejectsInactiveWrongGameTagAndStaleRequestsAndNeverAutoAdds() async throws {
        let container = try store(), context = container.mainContext
        let (session, list) = try batch(context)
        let pack = try XCTUnwrap(NSPCatalog.pack(key: "tcgp:3"))
        let other = try XCTUnwrap(NSPCatalog.pack(key: "tcgp:1"))
        let matches = try hostedDetections([32], pack: pack)
        let photo = NSPPhoto(jpeg: Data([0xff, 0xd8, 0xff, 0xd9]), binder: false)
        let model = ScannerViewModel(provider: QuickActionScannerProvider(),
                                     pricing: QuickActionPricing(quote: .init(marketPrice: 17, skuID: "111")))
        XCTAssertFalse(model.reviewHosted(matches, photo: photo, pack: pack, replacing: nil))
        model.start(game: "Pokémon", list: list, context: context, session: session)
        defer { model.stop() }
        XCTAssertFalse(model.reviewHosted(matches, photo: photo, pack: other, replacing: nil))
        model.onPriceTagCapture = { _, _ in XCTFail("Hosted photos have no tag evidence") }
        XCTAssertFalse(model.reviewHosted(matches, photo: photo, pack: pack, replacing: nil))
        model.onPriceTagCapture = nil
        model.paused = true
        XCTAssertFalse(model.reviewHosted(matches, photo: photo, pack: pack, replacing: nil))
        model.paused = false
        let local = ScanResult(id: UUID(), candidates: [card(32)], accepted: true, same: false)
        model.receive(local)
        model.changePrinting("Reverse Holofoil")
        try await waitForIdle(model)
        let quoted = try XCTUnwrap(model.selected)
        XCTAssertTrue(model.reviewHosted(matches, photo: photo, pack: pack, replacing: local.id))
        XCTAssertEqual(model.selected, quoted)
        XCTAssertEqual(model.selected?.identity.skuID, "111")
        XCTAssertFalse(model.priceLoading)
        var gate = RecognitionGate()
        let review = try XCTUnwrap(model.result)
        gate.receive(review)
        XCTAssertFalse(gate.consumeAutomatic(review))
        XCTAssertEqual(list.quantity, 0)
        model.selectAndAdd(quoted, list: list, context: context, reviewID: review.id)
        XCTAssertEqual(list.quantity, 1)
        let nextPhoto = NSPPhoto(jpeg: photo.jpeg, binder: false)
        XCTAssertTrue(model.reviewHosted(matches, photo: nextPhoto, pack: pack, replacing: nil))
        XCTAssertEqual(model.result?.capturedImageData, nextPhoto.jpeg)
        XCTAssertNil(model.result?.binderIndex)
        XCTAssertEqual(list.quantity, 1)
        model.scanNextCard()
        model.stop()
        XCTAssertFalse(model.reviewHosted(matches, photo: .init(jpeg: photo.jpeg, binder: false), pack: pack, replacing: nil))
    }

    func testWhiteFlareVersionsRequireAnExactLeadAndPreserveRecognizedProducts() throws {
        var recognized = card(642406, name: "Mienfoo (Poke Ball Pattern)")
        recognized.identity.printing = "Holofoil"
        recognized.printings = ["Holofoil"]
        var scan = ScanResult(id: UUID(), candidates: [recognized, card(642164)], accepted: true, same: false)
        let versions = PokemonPatternCatalog.versions(for: scan)
        XCTAssertEqual(versions.filter { $0.identity.productID == "p:642406" }, [recognized])
        scan.requestedComparison = true
        XCTAssertTrue(PokemonPatternCatalog.versions(for: scan).isEmpty)
        scan.requestedComparison = false
        scan.candidates[0].identity.game = "Pokemon Japan"
        XCTAssertTrue(PokemonPatternCatalog.versions(for: scan).isEmpty)
        scan.candidates = [card(642246, name: "Mienfoo"), recognized]
        XCTAssertTrue(PokemonPatternCatalog.versions(for: scan).isEmpty)
    }

    func testWhiteFlarePatternPreviewAndConfirmationUseDistinctProductsWithinOnePocket() async throws {
        let container = try store(), context = container.mainContext
        let (session, list) = try batch(context)
        let pricing = QuickActionPricing(quote: .init(marketPrice: 1, skuID: "101"))
        let model = ScannerViewModel(provider: QuickActionScannerProvider(), pricing: pricing, quickActionCooldown: .zero)
        model.start(game: "Pokémon", list: list, context: context, session: session, inventoryLocation: .binder)
        defer { model.stop() }

        var regular = card(642164, name: "Mienfoo")
        regular.set = "SV: White Flare"
        regular.number = "052/086"
        regular.printings = ["Normal", "Reverse Holofoil"]
        var illustration = card(642246, name: "Mienfoo - 133/086")
        illustration.set = regular.set
        illustration.number = "133/086"
        illustration.identity.printing = "Holofoil"
        illustration.printings = ["Holofoil"]
        var page = binderPage([642164, 642246])
        page.candidates = [regular, illustration, card(11), card(22), card(33)]
        page.binderRemainder[0].candidates = [illustration]
        model.receive(page)
        try await waitForIdle(model)
        XCTAssertEqual(model.selected?.identity.skuID, "101")
        XCTAssertEqual(Set(model.patternVersions.map(\.identity.productID)), ["p:642164", "p:642406", "p:642334"])
        let pattern = try XCTUnwrap(model.patternVersions.first { $0.identity.productID == "p:642406" })
        XCTAssertEqual(pattern.name, "Mienfoo (Poke Ball Pattern)")
        XCTAssertEqual(pattern.identity.printing, "Holofoil")
        XCTAssertEqual(pattern.printings, ["Holofoil"])
        XCTAssertNil(pattern.identity.skuID)
        XCTAssertNil(pattern.marketPrice)

        await pricing.replaceQuote(.init(marketPrice: 4, skuID: "404"))
        model.choose(pattern)
        XCTAssertNil(model.selected?.identity.skuID)
        XCTAssertNil(model.selected?.marketPrice)
        try await waitForIdle(model)
        XCTAssertEqual(model.selected?.identity.productID, "p:642406")
        XCTAssertEqual(model.result?.candidates, page.candidates, "A pattern correction cannot rewrite visual rankings")
        XCTAssertEqual(model.result?.id, page.id)
        XCTAssertEqual(list.quantity, 0)
        let requests = await pricing.identities
        XCTAssertEqual(requests.map(\.productID), ["p:642164", "p:642406"])
        XCTAssertEqual(requests.last?.printing, "Holofoil")

        model.selectAndAdd(pattern, list: list, context: context, reviewID: page.id)
        try await waitForIdle(model)
        XCTAssertEqual(list.quantity, 1)
        let saved = try XCTUnwrap(list.orderedCards.first)
        XCTAssertEqual(saved.inventoryLocation, .binder)
        XCTAssertEqual(saved.snapshot.identity.productID, "p:642406")
        XCTAssertEqual(saved.snapshot.identity.printing, "Holofoil")
        XCTAssertEqual(saved.snapshot.identity.skuID, "404")
        XCTAssertEqual(saved.snapshot.marketPrice, 4)
        XCTAssertEqual(model.result?.binderIndex, 2)
        XCTAssertEqual(model.selected?.identity.productID, "p:642246")
        XCTAssertTrue(model.patternVersions.isEmpty, "The illustration rare has a different collector number")
    }

    func testBinderRetryAdvancesOnlyAfterSaveAndIgnoresRepeatedTapOnIdenticalCopies() async throws {
        let container = try store(), context = container.mainContext
        let (session, list) = try batch(context)
        let suite = "BinderReview-" + UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let provider = QuickActionScannerProvider()
        var fail = true
        let model = ScannerViewModel(provider: provider, pricing: QuickActionPricing(quote: nil),
                                     quickActionCooldown: .zero, conditionDefaults: defaults,
                                     saveCard: { card, session, list, context, ref, location in
            if fail { throw InjectedActionFailure.writeRefused }
            try SessionService.add(card, session: session, list: list, context: context,
                                   recognitionRef: ref, inventoryLocation: location)
        })
        model.start(game: "Pokémon", list: list, context: context, session: session, inventoryLocation: .binder)
        defer { model.stop() }
        model.setScanCondition("Lightly Played")
        let page = binderPage([50, 50, 70])
        let second = page.binderRemainder[0]
        model.receive(page)
        model.changeCondition("Moderately Played")
        try await waitForIdle(model)
        XCTAssertEqual(model.result?.binderRemainder.count, 0)
        XCTAssertEqual(list.quantity, 0)
        model.selectAndAdd(card(50), list: list, context: context, reviewID: page.id)
        XCTAssertNotNil(model.error)
        XCTAssertEqual(model.result?.id, page.id)
        XCTAssertEqual(list.quantity, 0)

        fail = false
        model.selectAndAdd(card(50), list: list, context: context, reviewID: page.id)
        try await waitForIdle(model)
        XCTAssertEqual(model.result?.id, second.id)
        XCTAssertEqual(model.selected?.identity.condition, "Lightly Played")
        XCTAssertFalse(model.canAddAnotherCopy)
        model.selectAndAdd(card(50), list: list, context: context, reviewID: page.id)
        XCTAssertEqual(list.quantity, 1)
        model.selectAndAdd(card(50), list: list, context: context, reviewID: second.id)
        XCTAssertEqual(model.result?.binderIndex, 3)
        model.skipBinderCard()
        XCTAssertNil(model.selected)
        XCTAssertEqual(provider.starts, 1)
        XCTAssertEqual(provider.stops, 0)
        XCTAssertEqual(list.orderedCards.map(\.snapshot.identity.condition), ["Moderately Played", "Lightly Played"])
        XCTAssertEqual(list.orderedCards.map(\.inventoryLocation), [.binder, .binder])
        model.addAnotherCopy(list: list, context: context)
        XCTAssertEqual(list.quantity, 3)
        model.undoLastAdd(list: list, context: context)
        model.undoLastAdd(list: list, context: context)
        try await waitForIdle(model)
        XCTAssertEqual(list.quantity, 1)
        XCTAssertNil(model.result?.binderIndex, "Undo opens an individual correction after the page is closed")
        XCTAssertEqual(model.result?.id, second.id)
        model.selectAndAdd(card(50), list: list, context: context, reviewID: second.id)
        XCTAssertEqual(list.quantity, 2)
        XCTAssertNil(model.selected, "Undo must not replay other pockets from the photograph")
        model.receive(page)
        XCTAssertNil(model.selected, "A second delivery of the same capture must not recreate the queue")
    }

    func testBinderManualSearchAndBackgroundPreserveNextPocketAndDiscardEndsPage() async throws {
        let container = try store(), context = container.mainContext
        let (session, list) = try batch(context)
        let provider = QuickActionScannerProvider()
        let model = ScannerViewModel(provider: provider, pricing: QuickActionPricing(quote: nil))
        model.start(game: "Pokémon", list: list, context: context, session: session)
        defer { model.stop() }
        let page = binderPage([11, 22, 33, 44])
        model.receive(page)
        model.skipBinderCard()
        XCTAssertEqual(model.result?.binderIndex, 2)
        XCTAssertTrue(model.suspendForManualSearch(discardSelection: true))
        XCTAssertNil(model.selected)
        model.receive(page)
        model.stop()
        // The catalog commits its chosen replacement through the existing list service.
        let scanDate = try XCTUnwrap(model.manualPageScanDate)
        try SessionService.scannerSave(at: scanDate, placement: model.manualPlacement)(card(202), session, list, context, nil, .binder)
        XCTAssertTrue(model.resumeBinderAfterManualSearch())
        XCTAssertFalse(model.resumeBinderAfterManualSearch())
        XCTAssertEqual(model.result?.binderIndex, 3)
        model.start(game: "Pokémon", list: list, context: context, session: session)
        XCTAssertEqual(model.selected?.identity.productID, "p:33")
        model.scanNextCard()
        XCTAssertNil(model.selected)
        XCTAssertFalse(model.resumeBinderAfterManualSearch())
        XCTAssertEqual(list.orderedCards.map(\.snapshot.identity.productID), ["p:202"])
        let single = binderPage([55])
        model.receive(single)
        model.changeCondition("Moderately Played")
        XCTAssertTrue(model.suspendForManualSearch(discardSelection: true))
        XCTAssertTrue(model.resumeBinderAfterManualSearch())
        XCTAssertFalse(model.manualSearchSuspended)
        XCTAssertEqual(model.result?.id, single.id)
        XCTAssertEqual(model.selected?.identity.condition, "Moderately Played")
        model.scanNextCard()
        XCTAssertNil(model.selected)
        XCTAssertEqual(list.quantity, 1)
    }

    func testBinderRequiresExplicitReviewAndIsUnavailableDuringPriceTagReading() {
        let page = binderPage([11, 22])
        var gate = RecognitionGate()
        for pocket in [page] + page.binderRemainder {
            gate.receive(pocket)
            XCTAssertFalse(gate.consumeAutomatic(pocket))
        }
        let model = ScannerViewModel(provider: QuickActionScannerProvider(), pricing: QuickActionPricing(quote: nil))
        model.onPriceTagCapture = { _, _ in XCTFail("A binder page cannot supply a single card's tag") }
        model.receive(page)
        XCTAssertNil(model.selected)
    }

    func testBinderTagExceptionUsesWholeLocationWordsAndExcludesTopLoaders() throws {
        let suite = "BinderLocation-" + UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(suite)
        defer {
            defaults.removePersistentDomain(forName: suite)
            try? FileManager.default.removeItem(at: directory)
        }
        let ledger = ShowBudgetStore(url: directory.appendingPathComponent("inventory.json"))
        let locations = ShowWebsiteLocations(defaults: defaults)
        XCTAssertTrue(locations.isBinderLocation(.binder))
        XCTAssertFalse(locations.isBinderLocation(.topLoaders))
        XCTAssertFalse(locations.isBinderLocation(.unassigned))
        let local = try locations.addLocalLocation(named: "BINDERS")
        XCTAssertTrue(locations.isBinderLocation(local))
        XCTAssertFalse(locations.isBinderLocation(try locations.addLocalLocation(named: "Binderless")))
        try locations.setIncluded(true, destination: .init(id: 721, name: "Card Show - Binder"), store: ledger)
        XCTAssertTrue(locations.isBinderLocation(.website(721)))

        let draft = try ShowInventoryScanDraft.start(game: "Pokémon", store: ledger, checkPriceTags: true,
                                                      mode: .add, location: .topLoaders)
        let model = ScannerViewModel(provider: QuickActionScannerProvider(), pricing: QuickActionPricing(quote: nil))
        model.configureInventoryTags(draft: draft, locations: locations)
        model.start(game: "Pokémon", list: draft.batch.list, context: draft.container.mainContext,
                    session: draft.batch.session, draft: draft.batch, inventoryLocation: draft.location)
        defer { model.stop() }
        XCTAssertNotNil(model.onPriceTagCapture)
        model.receive(binderPage([11, 22]))
        XCTAssertNil(model.selected)
        XCTAssertTrue(draft.batch.list.cards.isEmpty)
        try draft.pause()
    }

    func testBinderPocketsStayUncheckedAfterResumeAlongsideSingleCardTag() async throws {
        for mode in [ShowInventoryScanDraft.Mode.replace, .add] {
            let suite = "BinderTagReview-" + UUID().uuidString
            let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
            let directory = FileManager.default.temporaryDirectory.appendingPathComponent(suite)
            defer {
                defaults.removePersistentDomain(forName: suite)
                try? FileManager.default.removeItem(at: directory)
            }
            let url = directory.appendingPathComponent("inventory.json")
            let ledger = ShowBudgetStore(url: url)
            let locations = ShowWebsiteLocations(defaults: defaults)
            let draft = try ShowInventoryScanDraft.start(game: "Pokémon", store: ledger, checkPriceTags: true,
                                                          mode: mode, location: .binder)
            let list = draft.batch.list, context = draft.container.mainContext
            let pricing = QuickActionPricing(quote: nil)
            let model = ScannerViewModel(provider: QuickActionScannerProvider(), pricing: pricing,
                                         quickActionCooldown: .zero, conditionDefaults: defaults,
                                         inventoryLocationDefaults: defaults)
            model.configureInventoryTags(draft: draft, locations: locations)
            model.start(game: "Pokémon", list: list, context: context, session: draft.batch.session,
                        draft: draft.batch, inventoryLocation: draft.location)
            defer { model.stop() }
            XCTAssertNotNil(model.onPriceTagCapture)
            let pack = try XCTUnwrap(NSPCatalog.pack(key: "tcgp:3"))
            let hosted = try hostedDetections([11, 22], pack: pack)
            let photo = NSPPhoto(jpeg: Data([0xff, 0xd8, 0xff, 0xd9]), binder: true)
            XCTAssertFalse(model.reviewHosted(hosted, photo: photo, pack: pack, replacing: nil))
            var mixedPage = binderPage([11, 22])
            mixedPage.binderRemainder[0].priceTagImageData = photo.jpeg
            model.receive(mixedPage)
            XCTAssertNil(model.result, "Reject a whole page if a pocket carries single-card tag evidence")

            model.receive(binderPage([11, 22]))
            for index in 1...2 {
                try await waitForIdle(model)
                let pocket = try XCTUnwrap(model.result)
                XCTAssertEqual(pocket.binderIndex, index)
                XCTAssertEqual(list.quantity, index - 1)
                model.selectAndAdd(try XCTUnwrap(pocket.candidates.first), list: list, context: context, reviewID: pocket.id)
                try await waitForIdle(model)
                let row = try XCTUnwrap(list.orderedCards.last)
                XCTAssertEqual(row.inventoryLocation, .binder)
                XCTAssertTrue(draft.isTagUnchecked(for: row.id))
                XCTAssertFalse(draft.hasRecordedTag(for: row.id))
                XCTAssertFalse(draft.isReadingTags)
            }
            // Correcting an accepted pocket restores just that card, without a new photo.
            model.undoLastAdd(list: list, context: context)
            try await waitForIdle(model)
            let correction = try XCTUnwrap(model.result)
            XCTAssertNil(correction.binderIndex)
            model.selectAndAdd(try XCTUnwrap(correction.candidates.first), list: list,
                               context: context, reviewID: correction.id)
            try await waitForIdle(model)
            let pocketIDs = list.orderedCards.map(\.id)
            XCTAssertEqual(pocketIDs.count, 2)
            XCTAssertTrue(pocketIDs.allSatisfy { draft.isTagUnchecked(for: $0) })
            await pricing.replaceQuote(.init(marketPrice: 5, skuID: "501"))
            let single = try await confirm(card(33), model: model, list: list, context: context)
            let singleID = single.id
            XCTAssertFalse(draft.isTagUnchecked(for: singleID))
            try draft.recordTagReading(.detected(.individual(500)), for: singleID)
            try draft.pause()

            let restored = try XCTUnwrap(ShowInventoryScanDraft.restore(store: ledger, location: .binder))
            XCTAssertEqual(try restored.rows().map(\.id), pocketIDs + [singleID])
            for id in pocketIDs {
                XCTAssertTrue(restored.isTagUnchecked(for: id))
                XCTAssertFalse(restored.hasRecordedTag(for: id))
            }
            XCTAssertEqual(restored.tagCheck()?.readings, [singleID: .detected(.individual(500))])
            let review = mode == .replace ? try restored.review(in: ledger) : nil
            try restored.finish(in: ledger, reviewed: review)
            let reopened = ShowBudgetStore(url: url)
            let tags = try XCTUnwrap(reopened.finishedInventoryScan(operationID: restored.id)?.tags)
            XCTAssertEqual(tags.unchecked, 2)
            XCTAssertEqual(tags.keep, 1)
            XCTAssertEqual(tags.replace, 0)
            XCTAssertEqual(tags.review, 0)
        }
    }

    func testVisualChoiceTracksCommittedRankAcrossRetryCopyUndoAndCorrection() async throws {
        let suite = "VisualChoice-" + UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(suite)
        defer {
            defaults.removePersistentDomain(forName: suite)
            try? FileManager.default.removeItem(at: directory)
        }
        let diagnostics = DiagnosticLog(directory: directory, defaults: defaults)
        let container = try store(), context = container.mainContext
        let (session, list) = try batch(context)
        var refuseSave = true
        var refuseUndo = false
        let provider = TCGTrackingScannerProvider()
        XCTAssertTrue(provider.setCaptureMode(.photo))
        let model = ScannerViewModel(provider: provider, pricing: StockCountPricing(),
            quickActionCooldown: .zero, diagnostics: diagnostics, saveCard: { candidate, session, list, context, ref, location in
                if refuseSave { throw InjectedActionFailure.writeRefused }
                try SessionService.add(candidate, session: session, list: list, context: context, recognitionRef: ref, inventoryLocation: location)
            }, undoCard: { receipt, session, list, context in
                if refuseUndo { throw InjectedActionFailure.writeRefused }
                try SessionService.undoScannerAdd(receipt, session: session, list: list, context: context)
            })
        // Feed settled frames directly without starting a camera or opening a web document.
        model.session = session
        let episode = UUID()
        var first = card(351), alternate = card(352)
        first.confidence = 94.8
        alternate.confidence = 68.1
        model.receive(.init(id: episode, candidates: [first, alternate], accepted: false, same: false))
        try await waitForIdle(model)
        XCTAssertTrue(provider.setCaptureMode(.live))
        model.selectAndAdd(alternate, list: list, context: context)
        try await waitForIdle(model)
        XCTAssertEqual(list.quantity, 0)
        XCTAssertEqual(try diagnostics.recentVisualChoiceCounts().alternate, 0)

        refuseSave = false
        model.selectAndAdd(alternate, list: list, context: context)
        try await waitForQuickActions(model)
        model.addAnotherCopy(list: list, context: context)
        XCTAssertEqual(list.quantity, 2)
        model.undoLastAdd(list: list, context: context)
        XCTAssertEqual(list.quantity, 1)
        refuseUndo = true
        model.undoLastAdd(list: list, context: context)
        XCTAssertEqual(list.quantity, 1)
        XCTAssertEqual(try diagnostics.recentVisualChoiceCounts().alternate, 1)

        refuseUndo = false
        model.undoLastAdd(list: list, context: context)
        XCTAssertEqual(list.quantity, 0)
        XCTAssertEqual(try diagnostics.recentVisualChoiceCounts().alternate, 0)
        try await waitForIdle(model)
        model.selectAndAdd(first, list: list, context: context)
        try await waitForQuickActions(model)
        model.receive(.init(id: UUID(), candidates: [card(353)], accepted: false, same: false, source: .text))
        try await waitForIdle(model)
        model.selectAndAdd(card(353), list: list, context: context)
        try await waitForQuickActions(model)
        XCTAssertEqual(list.quantity, 2)

        let demo = ScannerViewModel(provider: MockScannerProvider(), pricing: StockCountPricing(), diagnostics: diagnostics)
        demo.session = session
        try await confirm(card(354), model: demo, list: list, context: context)

        let reopened = DiagnosticLog(directory: directory, defaults: defaults)
        let counts = try reopened.recentVisualChoiceCounts()
        XCTAssertEqual(counts.first, 1)
        XCTAssertEqual(counts.alternate, 0)
        let url = directory.appendingPathComponent("current.jsonl")
        let lines = String(decoding: try Data(contentsOf: url), as: UTF8.self).split(separator: "\n")
        let events = try lines.map { try XCTUnwrap(JSONSerialization.jsonObject(with: Data($0.utf8)) as? [String: Any]) }
        func fields(_ event: String) -> [[String: String]] {
            events.compactMap { ($0["event"] as? String) == event ? $0["fields"] as? [String: String] : nil }
        }
        XCTAssertEqual(fields("recognition.selected").count, 5)
        let choices = fields("recognition.choice")
        XCTAssertEqual(choices.count, 2)
        let original = try XCTUnwrap(choices.first), correction = try XCTUnwrap(choices.last)
        let choiceID = try XCTUnwrap(original["choice_id"])
        XCTAssertNotNil(UUID(uuidString: choiceID))
        XCTAssertEqual(original, ["choice_id": choiceID, "episode": episode.uuidString, "source": "visual", "capture_mode": "photo",
                                  "candidate_index": "1", "candidates": "2", "accepted": "false",
                                  "first_confidence": "95", "selected_confidence": "68"])
        XCTAssertEqual(fields("recognition.choice_undone"), [["choice_id": choiceID, "episode": episode.uuidString]])
        XCTAssertNotEqual(correction["choice_id"], choiceID)
        XCTAssertEqual(correction["episode"], episode.uuidString)
        XCTAssertEqual(correction["capture_mode"], "photo")
        XCTAssertEqual(correction["candidate_index"], "0")
        XCTAssertEqual(correction["selected_confidence"], "95")
    }

    func testHomeAndCameraValidateConditionAndDestinationAgainstTheSameChoices() throws {
        let suite = "ScanHome-" + UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let website = ShowInventoryLocation.website(395)
        let local = ShowInventoryLocation.local(UUID())
        let available: [ShowInventoryLocation] = [.unassigned, .binder, website, local]
        let inputs: [(String?, ShowInventoryLocation)] = [
            (nil, .unassigned), ("retired", .unassigned), ("topLoaders", .unassigned),
            ("website:396", .unassigned), (website.rawValue, website), (local.rawValue, local), ("binder", .binder)
        ]
        for (raw, expected) in inputs {
            defaults.set(raw, forKey: ScannerViewModel.scanInventoryLocationDefaultsKey)
            let model = ScannerViewModel(provider: QuickActionScannerProvider(), pricing: StockCountPricing(),
                                         inventoryLocationDefaults: defaults)
            model.updateAvailableInventoryLocations(available)
            XCTAssertEqual(ScannerViewModel.preferredLocation(raw, in: available), expected)
            XCTAssertEqual(model.scanInventoryLocation, expected)
            XCTAssertEqual(defaults.string(forKey: ScannerViewModel.scanInventoryLocationDefaultsKey), raw)
        }
        XCTAssertEqual(ScannerViewModel.preferredCondition(nil), "Near Mint")
        XCTAssertEqual(ScannerViewModel.preferredCondition("invalid"), "Near Mint")
        for condition in CatalogOptions.conditions {
            XCTAssertEqual(ScannerViewModel.preferredCondition(condition), condition)
        }
    }

    func testFreshScanUsesUnassignedUntilAnExplicitProfileDestinationIsChosen() async throws {
        let suite = "FreshScanInventoryLocation-" + UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let container = try store(), context = container.mainContext
        let (session, list) = try batch(context)
        let locations = ShowWebsiteLocations(defaults: defaults)
        let custom = try locations.addLocalLocation(named: "Front table")
        let model = ScannerViewModel(provider: QuickActionScannerProvider(), pricing: StockCountPricing(),
                                     inventoryLocationDefaults: defaults)
        model.updateAvailableInventoryLocations(locations.availableLocations)
        model.start(game: "Pokémon", list: list, context: context, session: session)
        defer { model.stop() }
        try await confirm(card(601), model: model, list: list, context: context)
        model.setScanInventoryLocation(custom)
        try await confirm(card(602), model: model, list: list, context: context)
        XCTAssertEqual(list.orderedCards.map(\.inventoryLocation), [.unassigned, custom])
        let reopened = ScannerViewModel(provider: QuickActionScannerProvider(), pricing: StockCountPricing(),
                                        inventoryLocationDefaults: defaults)
        XCTAssertEqual(reopened.scanInventoryLocation, custom)
    }

    func testUpcomingScanDestinationAndQuickActionsKeepEachRowsAssignment() async throws {
        let suite = "ScanInventoryLocation-" + UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let container = try store(), context = container.mainContext
        let draft = try SessionService.prepareDraft(game: "Pokémon", rememberGame: false, defaults: defaults)
        let model = ScannerViewModel(provider: QuickActionScannerProvider(),
            pricing: QuickActionPricing(quote: .init(marketPrice: 5, skuID: "501")), quickActionCooldown: .zero,
            inventoryLocationDefaults: defaults)
        model.start(game: "Pokémon", list: draft.list, context: context, session: draft.session, draft: draft)
        defer { model.stop() }
        XCTAssertEqual(model.scanInventoryLocation, .unassigned)

        let first = card(101)
        model.setScanInventoryLocation(.binder)
        model.receive(.init(id: UUID(), candidates: [first], accepted: true, same: false))
        try await waitForIdle(model)
        model.selectAndAdd(first, list: draft.list, context: context)
        try await waitForIdle(model)
        XCTAssertTrue(draft.isCommitted)
        let original = try XCTUnwrap(draft.list.orderedCards.first)
        XCTAssertEqual(original.inventoryLocation, .binder)
        model.setScanInventoryLocation(.topLoaders)
        model.addAnotherCopy(list: draft.list, context: context)
        XCTAssertEqual(draft.list.orderedCards.map(\.inventoryLocation), [.binder, .topLoaders])

        model.undoLastAdd(list: draft.list, context: context)
        model.undoLastAdd(list: draft.list, context: context)
        try await waitForIdle(model)
        XCTAssertEqual(draft.list.quantity, 0)
        model.setScanInventoryLocation(.topLoaders)
        XCTAssertEqual(model.scanInventoryLocation, .binder, "Restoring a review restores the card's original destination")
        XCTAssertEqual(defaults.string(forKey: ScannerViewModel.scanInventoryLocationDefaultsKey), ShowInventoryLocation.topLoaders.rawValue)
        model.selectAndAdd(first, list: draft.list, context: context)
        try await waitForIdle(model)
        XCTAssertEqual(model.scanInventoryLocation, .topLoaders)
        try await confirm(card(102), model: model, list: draft.list, context: context)
        XCTAssertEqual(draft.list.orderedCards.map(\.inventoryLocation), [.binder, .topLoaders])

        model.stop()
        model.start(game: "Pokémon", list: draft.list, context: context, session: draft.session, draft: draft, inventoryLocation: .binder)
        model.setScanInventoryLocation(.topLoaders)
        XCTAssertEqual(model.scanInventoryLocation, .binder)
        try await confirm(card(103), model: model, list: draft.list, context: context)
        XCTAssertEqual(draft.list.orderedCards.map(\.inventoryLocation), [.binder, .topLoaders, .binder])
        XCTAssertEqual(defaults.string(forKey: ScannerViewModel.scanInventoryLocationDefaultsKey), ShowInventoryLocation.topLoaders.rawValue)
    }

    func testArbitraryScannerDestinationPersistsAndStampsItsOwnSavedRows() async throws {
        let suite = "ScanWebsiteLocation-" + UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let container = try store(), context = container.mainContext
        let (session, list) = try batch(context)
        let model = ScannerViewModel(provider: QuickActionScannerProvider(), pricing: StockCountPricing(),
                                     inventoryLocationDefaults: defaults)
        model.start(game: "Pokémon", list: list, context: context, session: session)
        defer { model.stop() }
        let display = ShowInventoryLocation.website(601)
        model.setScanInventoryLocation(display)
        try await confirm(card(501), model: model, list: list, context: context)
        model.setScanInventoryLocation(.binder)
        try await confirm(card(502), model: model, list: list, context: context)
        model.setScanInventoryLocation(display)

        let reopened = ScannerViewModel(provider: QuickActionScannerProvider(), pricing: StockCountPricing(),
                                        inventoryLocationDefaults: defaults)
        XCTAssertEqual(reopened.scanInventoryLocation, display)
        XCTAssertEqual(list.orderedCards.map(\.inventoryLocation), [display, .binder])
        XCTAssertEqual(list.orderedCards.first?.inventoryLocationRaw, display.rawValue)

        model.stop()
        reopened.updateAvailableInventoryLocations([.binder, .unassigned])
        XCTAssertEqual(reopened.scanInventoryLocation, .unassigned)
        reopened.updateAvailableInventoryLocations([display, .unassigned])
        XCTAssertEqual(reopened.scanInventoryLocation, display)
        reopened.updateAvailableInventoryLocations([.binder])
        XCTAssertNil(reopened.scanInventoryLocation, "Removing a saved preference cannot silently select another destination")
        reopened.updateAvailableInventoryLocations([])
        reopened.start(game: "Pokémon", list: list, context: context, session: session)
        defer { reopened.stop() }
        try await confirm(card(503), model: reopened, list: list, context: context)
        XCTAssertEqual(list.orderedCards.map(\.inventoryLocation), [display, .binder, nil])

        reopened.stop()
        reopened.start(game: "Pokémon", list: list, context: context, session: session, inventoryLocation: display)
        try await confirm(card(504), model: reopened, list: list, context: context)
        XCTAssertEqual(list.orderedCards.map(\.inventoryLocation), [display, .binder, nil, display])
    }

    func testV4MigrationLeavesLegacyRowsUnassignedAndPreservesMixedDestinationsAcrossReopenAndCopy() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let url = directory.appendingPathComponent("mixed-destinations.store")
        let listID: UUID, legacyRowID: UUID
        do {
            let schema = Schema(versionedSchema: ScannerSchemaV4.self)
            let config = ModelConfiguration("default", schema: schema, url: url, cloudKitDatabase: .none)
            let container = try ModelContainer(for: schema, configurations: [config]), context = container.mainContext
            let list = ScannerSchemaV4.CardList(name: "Mixed show list")
            let legacyRow = ScannerSchemaV4.InventoryCard(data: try JSONEncoder().encode(card(100)), quantity: 2)
            listID = list.id; legacyRowID = legacyRow.id
            context.insert(list); context.insert(legacyRow); list.cards.append(legacyRow)
            try context.save()
        }
        let rowIDs: [UUID]
        do {
            let container = try AppPersistence.open(url: url), context = container.mainContext
            let list = try XCTUnwrap(context.fetch(FetchDescriptor<CardList>()).first)
            let old = try XCTUnwrap(list.orderedCards.first)
            XCTAssertEqual(list.id, listID)
            XCTAssertEqual(old.id, legacyRowID)
            XCTAssertNil(old.inventoryLocationRaw)
            XCTAssertNil(old.inventoryLocation)
            let session = try SessionService.continueList(list, game: "Pokémon", context: context)
            try SessionService.add(card(101), session: session, list: list, context: context, inventoryLocation: .binder)
            try SessionService.add(card(102), session: session, list: list, context: context, inventoryLocation: .topLoaders)
            let binder = try XCTUnwrap(list.orderedCards.first { $0.inventoryLocation == .binder })
            try SessionService.setRowQuantity(binder, in: list, to: 3, expectedQuantity: 1, context: context)
            var repriced = binder.snapshot
            repriced.marketPrice = 4
            try CardListService.edit(binder, card: repriced, quantity: 3, cashOverride: nil,
                tradeOverride: nil, maximumOverride: nil, context: context)
            rowIDs = list.orderedCards.map(\.id)
            try CardListService.duplicate(list, context: context)
        }
        let reopened = try AppPersistence.open(url: url), context = reopened.mainContext
        let lists = try context.fetch(FetchDescriptor<CardList>())
        let original = try XCTUnwrap(lists.first { $0.id == listID })
        let duplicate = try XCTUnwrap(lists.first { $0.id != listID })
        XCTAssertEqual(original.orderedCards.map(\.id), rowIDs)
        XCTAssertEqual(original.orderedCards.map(\.inventoryLocation), [nil, .binder, .topLoaders])
        XCTAssertEqual(original.orderedCards.map(\.quantity), [2, 3, 1])
        XCTAssertEqual(original.orderedCards.map { $0.snapshot.marketPrice }, [nil, 4, nil])
        XCTAssertEqual(duplicate.orderedCards.map(\.inventoryLocation), [nil, .binder, .topLoaders])
        XCTAssertEqual(duplicate.orderedCards.map(\.quantity), [2, 3, 1])
        XCTAssertTrue(Set(original.orderedCards.map(\.id)).isDisjoint(with: duplicate.orderedCards.map(\.id)))
    }

    func testV5MigrationKeepsExistingBinderStockUnpositionedAndPersistsNewV6Pockets() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let url = directory.appendingPathComponent("binder-migration.store")
        let listID: UUID, rowID: UUID, sessionID: UUID
        var original = card(100).withCondition("Lightly Played")
        original.identity.skuID = "1001"
        original.marketPrice = Decimal(25) / 2
        let data = try JSONEncoder().encode(original)
        do {
            let schema = Schema(versionedSchema: ScannerSchemaV5.self)
            let config = ModelConfiguration("default", schema: schema, url: url, cloudKitDatabase: .none)
            let container = try ModelContainer(for: schema, configurations: [config]), context = container.mainContext
            let list = ScannerSchemaV5.CardList(name: "Saturday binder")
            let row = ScannerSchemaV5.InventoryCard(data: data, quantity: 2)
            row.inventoryLocationRaw = ShowInventoryLocation.binder.rawValue
            let session = ScannerSchemaV5.ScanSession(listName: list.name)
            session.listID = list.id
            session.game = "Pokémon"
            session.statusRaw = "active"
            session.addedQuantity = 2
            session.knownValueText = "25"
            listID = list.id
            rowID = row.id
            sessionID = session.id
            context.insert(list)
            context.insert(row)
            list.cards.append(row)
            context.insert(session)
            try context.save()
        }
        let position = BinderPosition(pageID: UUID(), slot: 5, columns: 3)
        do {
            let migrated = try AppPersistence.open(url: url), context = migrated.mainContext
            let session = try XCTUnwrap(SessionService.active(context: context))
            let list = try XCTUnwrap(SessionService.list(for: session, context: context))
            let row = try XCTUnwrap(list.cards.first)
            XCTAssertEqual(list.id, listID)
            XCTAssertEqual(list.name, "Saturday binder")
            XCTAssertEqual(session.id, sessionID)
            XCTAssertEqual(row.id, rowID)
            XCTAssertEqual(row.data, data)
            XCTAssertEqual(row.quantity, 2)
            XCTAssertEqual(row.snapshot, original)
            XCTAssertEqual(row.inventoryLocation, .binder)
            XCTAssertNil(row.binderPageID)
            XCTAssertNil(row.binderSlot)
            XCTAssertNil(row.binderColumns)
            XCTAssertTrue(SavedBinderPage.rows(in: list).isEmpty)
            try SessionService.add(card(101), session: session, list: list, context: context,
                                   inventoryLocation: .binder, binderPosition: position)
        }
        let reopened = try AppPersistence.open(url: url), context = reopened.mainContext
        let session = try XCTUnwrap(SessionService.active(context: context))
        let list = try XCTUnwrap(SessionService.list(for: session, context: context))
        XCTAssertEqual(list.id, listID)
        XCTAssertEqual(session.id, sessionID)
        XCTAssertEqual(session.addedQuantity, 3)
        XCTAssertEqual(list.orderedCards.first?.id, rowID)
        XCTAssertEqual(list.orderedCards.first?.snapshot.marketPrice, original.marketPrice)
        XCTAssertEqual(list.orderedCards.map(\.inventoryLocation), [.binder, .binder])
        XCTAssertEqual(list.orderedCards.map(\.quantity), [2, 1])
        XCTAssertEqual(list.orderedCards.map(\.binderPosition), [nil, position])
        XCTAssertEqual(SavedBinderPage.rows(in: list).map(\.card.identity.productID), ["p:101"])
    }

    func testRescanPreselectsOnlyRemainingVariantAtThisLocationBeforePricing() async throws {
        let container = try store(), context = container.mainContext
        let (session, list) = try batch(context)
        let suite = "RescanConditions-" + UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let pricing = QuickActionPricing(quote: .init(marketPrice: 7, skuID: "501"))
        let model = ScannerViewModel(provider: QuickActionScannerProvider(), pricing: pricing,
            quickActionCooldown: .zero, conditionDefaults: defaults)
        model.setScanCondition("Moderately Played")
        let scan = card(101), played = scan.withCondition("Lightly Played")
        var japanese = scan, differentGame = scan, holo = scan.withCondition("Damaged")
        japanese.identity.language = "Japanese"
        differentGame.identity.game = "Magic: The Gathering"
        holo.identity.printing = "Holofoil"
        let index = RescanConditionIndex(inventory: [
            .init(card: played, quantity: 1, location: .binder),
            .init(card: played, quantity: 2, location: .binder),
            .init(card: scan, quantity: 3, location: .topLoaders),
            .init(card: japanese, quantity: 1, location: .binder),
            .init(card: differentGame, quantity: 1, location: .binder),
            .init(card: holo, quantity: 1, location: .binder)
        ], location: .binder)
        model.useRescanConditions(index)
        model.start(game: "Pokémon", list: list, context: context, session: session, inventoryLocation: .binder)
        defer { model.stop() }

        XCTAssertEqual(index.options(for: scan), [.init(condition: "Lightly Played", quantity: 3)])
        let first = try await confirm(scan, model: model, list: list, context: context)
        XCTAssertEqual(first.snapshot.identity.condition, "Lightly Played")
        XCTAssertEqual(first.snapshot.identity.skuID, "501")
        let quoted = await pricing.identities
        XCTAssertEqual(quoted.map(\.condition), ["Lightly Played"])
        XCTAssertEqual(model.scanCondition, "Moderately Played")
        XCTAssertEqual(defaults.string(forKey: ScannerViewModel.scanConditionDefaultsKey), "Moderately Played")

        model.receive(.init(id: UUID(), candidates: [scan, card(102)], accepted: true, same: false))
        XCTAssertEqual(model.conditionOptions(for: scan).first?.quantity, 2)
        XCTAssertEqual(model.reviewCandidate(card(102)).identity.condition, "Moderately Played")
        model.changePrinting("Holofoil")
        XCTAssertEqual(model.selected?.identity.condition, "Damaged")
        model.changeCondition("Heavily Played")
        model.changePrinting("Normal")
        XCTAssertEqual(model.selected?.identity.condition, "Lightly Played")
        model.changePrinting("Holofoil")
        XCTAssertEqual(model.selected?.identity.condition, "Heavily Played")
        model.selectAndAdd(scan, list: list, context: context)
        try await waitForIdle(model)
        XCTAssertEqual(list.orderedCards.last?.snapshot.identity.condition, "Heavily Played")
        model.receive(.init(id: UUID(), candidates: [card(102), scan], accepted: true, same: false))
        XCTAssertEqual(model.selected?.identity.condition, "Moderately Played")
        XCTAssertEqual(model.reviewCandidate(scan).identity.condition, "Lightly Played")
        model.selectAndAdd(scan, list: list, context: context)
        try await waitForIdle(model)
        XCTAssertEqual(list.orderedCards.last?.snapshot.identity.condition, "Lightly Played")
    }

    func testMixedRescanBlocksSaveAndQuotesUntilChoiceThenUsesOnlyRemainingCopies() async throws {
        let container = try store(), context = container.mainContext
        let (session, list) = try batch(context)
        let suite = "RescanChoices-" + UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let pricing = QuickActionPricing(quote: nil)
        let model = ScannerViewModel(provider: QuickActionScannerProvider(), pricing: pricing,
            quickActionCooldown: .zero, conditionDefaults: defaults)
        let scan = card(123)
        model.useRescanConditions(RescanConditionIndex(inventory: [
            .init(card: scan, quantity: 1), .init(card: scan.withCondition("Lightly Played"), quantity: 1)
        ], location: .topLoaders))
        model.start(game: "Pokémon", list: list, context: context, session: session)
        defer { model.stop() }
        model.receive(.init(id: UUID(), candidates: [scan], accepted: true, same: false))
        XCTAssertFalse(model.confirmed)
        model.confirmPrinting()
        model.addSelected(list: list, context: context)
        model.selectAndAdd(scan, list: list, context: context)
        let cancelled = try XCTUnwrap(model.conditionRequest)
        XCTAssertEqual(cancelled.options.map(\.condition), ["Near Mint", "Lightly Played"])
        XCTAssertTrue(list.cards.isEmpty)
        let calls = await pricing.count
        XCTAssertEqual(calls, 0)
        model.cancelConditionChoice()
        model.selectAndAdd(scan, list: list, context: context)
        let request = try XCTUnwrap(model.conditionRequest)
        model.confirmCondition("Lightly Played", request: cancelled, list: list, context: context)
        XCTAssertTrue(list.cards.isEmpty)
        model.confirmCondition("Near Mint", request: request, list: list, context: context)
        model.confirmCondition("Near Mint", request: request, list: list, context: context)
        try await waitForIdle(model)
        let first = try XCTUnwrap(list.orderedCards.first)
        XCTAssertEqual(list.quantity, 1)
        XCTAssertEqual(first.snapshot.identity.condition, "Near Mint")
        let second = try await confirm(scan, model: model, list: list, context: context)
        XCTAssertEqual(second.snapshot.identity.condition, "Lightly Played")
        let extra = try await confirm(scan, model: model, list: list, context: context)
        XCTAssertEqual(extra.snapshot.identity.condition, "Near Mint")
        XCTAssertTrue(model.conditionOptions(for: scan).isEmpty)
        let quotes = await pricing.identities
        XCTAssertEqual(quotes.map(\.condition), ["Near Mint", "Lightly Played", "Near Mint"])
        XCTAssertTrue(model.deleteScannedRow(second, session: session, list: list, context: context))
        let rescanned = try await confirm(scan, model: model, list: list, context: context)
        XCTAssertEqual(rescanned.snapshot.identity.condition, "Lightly Played")
        try await waitForQuickActions(model)
        model.undoLastAdd(list: list, context: context)
        try await waitForIdle(model)
        XCTAssertEqual(model.selected?.identity.condition, "Lightly Played")
        model.scanNextCard()
        let restored = try await confirm(scan, model: model, list: list, context: context)
        XCTAssertEqual(restored.snapshot.identity.condition, "Lightly Played")
    }

    func testBinderConditionChoicesKeepConflictingCopiesUntilTheirExactSKUIsCounted() async throws {
        let container = try store(), context = container.mainContext
        let (session, list) = try batch(context)
        let scan = card(170)
        var mint = scan, played = scan.withCondition("Lightly Played")
        mint.identity.skuID = "1701"
        played.identity.skuID = "1702"
        let stock: [ShowInventoryItem] = [
            .init(card: mint, quantity: 1, location: .binder),
            .init(card: played, quantity: 1, location: .binder)
        ]
        let pricing = QuickActionPricing(quote: .init(marketPrice: 5, skuID: "1703"))
        let model = ScannerViewModel(provider: QuickActionScannerProvider(), pricing: pricing,
            quickActionCooldown: .zero)
        let index = RescanConditionIndex(inventory: stock, location: .binder)
        model.useRescanConditions(index)
        model.start(game: "Pokémon", list: list, context: context, session: session, inventoryLocation: .binder)
        defer { model.stop() }
        model.receive(binderPage([170, 170, 170]))
        for sku in ["1703", "1701"] {
            XCTAssertFalse(model.confirmed)
            model.selectAndAdd(scan, list: list, context: context)
            let request = try XCTUnwrap(model.conditionRequest)
            XCTAssertEqual(request.options.map(\.condition), ["Near Mint", "Lightly Played"])
            await pricing.replaceQuote(.init(marketPrice: 5, skuID: sku))
            model.confirmCondition("Near Mint", request: request, list: list, context: context)
            try await waitForIdle(model)
        }
        XCTAssertEqual(list.orderedCards.map { $0.snapshot.identity.skuID }, ["1703", "1701"])
        XCTAssertEqual(model.selected?.identity.condition, "Lightly Played")
        let reopened = RescanConditionIndex(inventory: stock, location: .binder)
        reopened.refresh(from: list)
        XCTAssertEqual(reopened.options(for: scan), [.init(condition: "Lightly Played", quantity: 1)])
        model.skipBinderCard()
        let exact = try XCTUnwrap(list.orderedCards.last)
        XCTAssertTrue(model.deleteScannedRow(exact, session: session, list: list, context: context))
        XCTAssertEqual(index.options(for: scan).map(\.condition), ["Near Mint", "Lightly Played"])
    }

    func testAConflictingPriceLookupRestoresPreviouslyUnpricedConditionUntilConflictIsRemoved() throws {
        let container = try store(), context = container.mainContext
        let (session, list) = try batch(context)
        let scan = card(171)
        var mint = scan, conflict = scan
        mint.identity.skuID = "1711"
        conflict.identity.skuID = "1712"
        let index = RescanConditionIndex(inventory: [
            .init(card: mint, quantity: 1, location: .binder),
            .init(card: conflict, quantity: 1, location: .topLoaders)
        ], location: .binder)
        try SessionService.add(scan, session: session, list: list, context: context)
        index.refresh(from: list)
        XCTAssertTrue(index.options(for: scan).isEmpty)
        try SessionService.add(conflict, session: session, list: list, context: context)
        index.refresh(from: list)
        XCTAssertEqual(index.options(for: scan), [.init(condition: "Near Mint", quantity: 1)])
        let row = try XCTUnwrap(list.cards.first { $0.snapshot.identity.skuID == "1712" })
        try CardListService.edit(row, card: mint, quantity: 1, cashOverride: nil, tradeOverride: nil,
                                 maximumOverride: nil, context: context)
        index.refresh(from: list)
        XCTAssertTrue(index.options(for: scan).isEmpty)
    }

    func testWebsiteCountMatchesFrozenStockAcrossBinderPocketsWithoutCarryingACondition() async throws {
        let container = try store(), context = container.mainContext
        let (session, list) = try batch(context)
        let scan = card(180)
        var played = scan.withCondition("Lightly Played")
        played.identity.skuID = "1201"
        let baseline = LeftoverStockBaseline(location: .init(id: 81, name: "Shelf"), fetchedAt: Date(),
            rows: [.init(inventoryID: 9, card: played, quantity: 1)])
        let suite = "WebsiteCount-" + UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let model = ScannerViewModel(provider: QuickActionScannerProvider(), pricing: StockCountPricing(),
            quickActionCooldown: .zero, conditionDefaults: defaults)
        model.useRescanConditions(RescanConditionIndex(baseline: baseline))
        model.start(game: "Pokémon", list: list, context: context, session: session)
        defer { model.stop() }
        model.receive(binderPage([180, 180]))
        XCTAssertEqual(model.selected?.identity.condition, "Lightly Played")
        model.selectAndAdd(scan, list: list, context: context)
        try await waitForIdle(model)
        XCTAssertEqual(model.selected?.identity.condition, "Near Mint")
        model.skipBinderCard()
        let comparison = LeftoverStockReconciliation.compare(baseline: baseline, counts: list.cards.map {
            .init(id: $0.id, card: $0.snapshot, quantity: $0.quantity)
        })
        XCTAssertTrue(comparison.canExport)
        XCTAssertEqual(comparison.rows.first?.skuID, "1201")
        XCTAssertTrue(RescanConditionIndex(baseline: baseline, otherLists: [list]).options(for: scan).isEmpty)
    }

    func testScanConditionAppliesToNewReviewsAndPersistsWithoutSavingOrOverridingAPerCardChoice() async throws {
        let suite = "ScannerConditions-" + UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let container = try store(), context = container.mainContext
        let (session, list) = try batch(context)
        let pricing = QuickActionPricing(quote: .init(marketPrice: 5, skuID: "501"))
        let model = ScannerViewModel(provider: QuickActionScannerProvider(), pricing: pricing,
            quickActionCooldown: .zero, conditionDefaults: defaults)
        model.start(game: "Pokémon", list: list, context: context, session: session)
        defer { model.stop() }

        XCTAssertEqual(model.scanCondition, "Near Mint")
        model.setScanCondition("Lightly Played")
        model.setScanCondition("Unknown")
        let first = card(101)
        model.receive(.init(id: UUID(), candidates: [first], accepted: true, same: false))
        XCTAssertEqual(model.selected?.identity.condition, "Lightly Played")
        try await waitForIdle(model)
        XCTAssertEqual(list.quantity, 0, "A confident match still requires confirmation")
        model.selectAndAdd(first, list: list, context: context)
        try await waitForIdle(model)

        let suggested = card(102), alternate = card(103)
        model.receive(.init(id: UUID(), candidates: [suggested, alternate], accepted: false, same: false))
        XCTAssertEqual(model.selected?.identity.condition, "Lightly Played")
        XCTAssertEqual(model.reviewCandidate(alternate).identity.condition, "Lightly Played")
        try await waitForIdle(model)
        model.changeCondition("Damaged")
        try await waitForIdle(model)
        model.setScanCondition("Heavily Played")
        XCTAssertEqual(model.selected?.identity.condition, "Damaged")
        XCTAssertEqual(model.reviewCandidate(alternate).identity.condition, "Damaged")
        model.selectAndAdd(alternate, list: list, context: context)
        try await waitForIdle(model)
        model.addAnotherCopy(list: list, context: context)

        let last = card(104)
        model.receive(.init(id: UUID(), candidates: [last], accepted: false, same: false, source: .text))
        XCTAssertEqual(model.selected?.identity.condition, "Heavily Played")
        try await waitForIdle(model)
        model.selectAndAdd(last, list: list, context: context)
        try await waitForIdle(model)

        XCTAssertEqual(list.orderedCards.map { $0.snapshot.identity.productID }, ["p:101", "p:103", "p:103", "p:104"])
        XCTAssertEqual(list.orderedCards.map { $0.snapshot.identity.condition }, ["Lightly Played", "Damaged", "Damaged", "Heavily Played"])
        XCTAssertEqual(session.addedQuantity, 4)
        let requests = await pricing.identities
        XCTAssertEqual(requests.map(\.condition), ["Lightly Played", "Lightly Played", "Damaged", "Damaged", "Heavily Played"])
        let restored = ScannerViewModel(provider: QuickActionScannerProvider(), pricing: pricing, conditionDefaults: defaults)
        XCTAssertEqual(restored.scanCondition, "Heavily Played")
    }

    func testConditionOverrideAndAlternateConfirmationDiscardOldPriceAndSKU() async throws {
        let suite = "ScannerConditionPricing-" + UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let container = try store(), context = container.mainContext
        let (session, list) = try batch(context)
        let pricing = DeferredScannerConditionPricing()
        let model = ScannerViewModel(provider: QuickActionScannerProvider(), pricing: pricing,
            confirmationTimeout: .seconds(10), quickActionCooldown: .zero, conditionDefaults: defaults)
        model.start(game: "Pokémon", list: list, context: context, session: session)
        defer {
            model.stop()
            Task { await pricing.resolveRemaining() }
        }

        var first = card(101), alternate = card(102)
        let originalMetadata = MarketPriceMetadata(source: .tcgTracking, fetchedAt: Date(timeIntervalSince1970: 1))
        first.marketPrice = 99
        first.identity.skuID = "9901"
        first.marketPriceMetadata = originalMetadata
        alternate.marketPrice = 89
        alternate.identity.skuID = "8901"
        alternate.marketPriceMetadata = originalMetadata
        alternate.printingQuotes = [.init(label: "Normal", skuID: "8901", marketPrice: 89)]
        model.setScanCondition("Lightly Played")
        model.receive(.init(id: UUID(), candidates: [first, alternate], accepted: true, same: false))
        try await waitForRequests(1, pricing: pricing)
        XCTAssertEqual(model.result?.candidates, [first, alternate])
        let otherReview = model.reviewCandidate(alternate)
        XCTAssertNil(otherReview.identity.skuID)
        XCTAssertNil(otherReview.marketPrice)
        XCTAssertNil(otherReview.marketPriceMetadata)
        XCTAssertTrue(otherReview.printingQuotes?.isEmpty ?? true)
        await pricing.resolve(0, quote: .init(marketPrice: 6, skuID: "616"), metadata: originalMetadata)
        try await waitForIdle(model)
        XCTAssertEqual(model.selected?.marketPrice, 6)
        XCTAssertEqual(model.selected?.identity.skuID, "616")

        model.changeCondition("Moderately Played")
        XCTAssertNil(model.selected?.marketPrice)
        XCTAssertNil(model.selected?.identity.skuID)
        XCTAssertNil(model.selected?.marketPriceMetadata)
        try await waitForRequests(2, pricing: pricing)
        model.selectAndAdd(alternate, list: list, context: context)
        try await waitForRequests(3, pricing: pricing)
        let requests = await pricing.identities
        XCTAssertEqual(requests.map(\.condition), ["Lightly Played", "Moderately Played", "Moderately Played"])
        XCTAssertEqual(requests.map(\.productID), ["p:101", "p:101", "p:102"])
        XCTAssertTrue(requests.allSatisfy { $0.skuID == nil })

        await pricing.resolve(1, quote: .init(marketPrice: 64, skuID: "646"), metadata: originalMetadata)
        for _ in 0..<20 { await Task.yield() }
        XCTAssertTrue(model.selectionInProgress)
        XCTAssertNil(model.selected?.marketPrice)
        XCTAssertNil(model.selected?.identity.skuID)
        XCTAssertEqual(list.quantity, 0)
        await pricing.resolve(2, quote: nil)
        try await waitForIdle(model)

        let saved = try XCTUnwrap(list.orderedCards.first?.snapshot)
        XCTAssertEqual(saved.identity.productID, "p:102")
        XCTAssertEqual(saved.identity.condition, "Moderately Played")
        XCTAssertNil(saved.identity.skuID)
        XCTAssertNil(saved.marketPrice)
        XCTAssertNil(saved.marketPriceMetadata)
        XCTAssertTrue(saved.printingQuotes?.isEmpty ?? true)
        XCTAssertEqual(session.unpricedQuantity, 1)
    }

    private func waitForRequests(_ count: Int, pricing: DeferredScannerConditionPricing) async throws {
        for _ in 0..<200 {
            let requestCount = await pricing.identities.count
            if requestCount >= count { return }
            try await Task.sleep(for: .milliseconds(5))
        }
        XCTFail("The scanner did not request a quote for the expected condition")
        throw URLError(.timedOut)
    }

    func testCopyUsesConfirmedPrintingConditionAndQuoteWithoutPricingOrCameraRestart() async throws {
        let container = try store(), context = container.mainContext
        let (session, list) = try batch(context)
        let provider = QuickActionScannerProvider()
        let pricing = QuickActionPricing(quote: MarketQuote(marketPrice: Decimal(string: "2.35"), skuID: "98765"))
        let model = ScannerViewModel(provider: provider, pricing: pricing, quickActionCooldown: .zero)
        model.start(game: "Pokémon", list: list, context: context, session: session)
        defer { model.stop() }
        let original = card(101)
        model.receive(ScanResult(id: UUID(), candidates: [original], accepted: true, same: false))
        model.changeCondition("Lightly Played"); model.changePrinting("Holofoil")
        try await waitForIdle(model)
        model.selectAndAdd(original, list: list, context: context)
        try await waitForIdle(model)
        let first = try XCTUnwrap(list.orderedCards.first)
        let confirmed = first.snapshot
        XCTAssertEqual(confirmed.identity.printing, "Holofoil")
        XCTAssertEqual(confirmed.identity.condition, "Lightly Played")
        XCTAssertEqual(confirmed.identity.skuID, "98765")
        try SessionService.saveOffer(session, list: list, context: context, customCashOffer: 3)
        let offers = session.savedOffersData
        let requests = await pricing.count
        let starts = provider.starts, stops = provider.stops
        await pricing.replaceQuote(MarketQuote(marketPrice: 999, skuID: "unrelated-new-quote"))

        model.addAnotherCopy(list: list, context: context)

        XCTAssertEqual(list.orderedCards.count, 2)
        XCTAssertEqual(list.orderedCards.map(\.quantity), [1, 1])
        XCTAssertEqual(list.orderedCards.map(\.snapshot), [confirmed, confirmed])
        XCTAssertNotEqual(list.orderedCards[0].id, list.orderedCards[1].id)
        XCTAssertLessThan(list.orderedCards[0].addedAt, list.orderedCards[1].addedAt)
        XCTAssertEqual(session.addedQuantity, 2)
        XCTAssertEqual(session.knownValue, Decimal(string: "4.70"))
        XCTAssertEqual(session.savedOffersData, offers)
        XCTAssertNil(model.selected)
        XCTAssertEqual(model.lastAddedCard, confirmed)
        let requestsAfterCopy = await pricing.count
        XCTAssertEqual(requestsAfterCopy, requests)
        XCTAssertEqual(provider.starts, starts); XCTAssertEqual(provider.stops, stops)
    }

    func testCopyPreservesKnownZeroAndUnavailablePricesAsDifferentStates() async throws {
        let prices: [Decimal?] = [Decimal.zero, nil]
        for price in prices {
            let container = try store(), context = container.mainContext
            let (session, list) = try batch(context)
            let pricing = QuickActionPricing(quote: MarketQuote(marketPrice: price, skuID: "1234"))
            let model = ScannerViewModel(provider: QuickActionScannerProvider(), pricing: pricing, quickActionCooldown: .zero)
            model.start(game: "Pokémon", list: list, context: context, session: session)
            defer { model.stop() }
            try await confirm(card(102), model: model, list: list, context: context)
            model.addAnotherCopy(list: list, context: context)
            XCTAssertEqual(list.orderedCards.map { $0.snapshot.marketPrice }, [price, price])
            XCTAssertEqual(list.orderedCards.map { $0.snapshot.identity.skuID }, ["1234", "1234"])
            XCTAssertEqual(session.knownValue, 0)
            XCTAssertEqual(session.unpricedQuantity, price == nil ? 2 : 0)
        }
    }

    func testUndoRestoresFrozenCandidatesAndSelectionsForCorrection() async throws {
        let container = try store(), context = container.mainContext
        let (session, list) = try batch(context)
        let pricing = QuickActionPricing(quote: MarketQuote(marketPrice: 2, skuID: "22"))
        let model = ScannerViewModel(provider: QuickActionScannerProvider(), pricing: pricing, quickActionCooldown: .zero)
        model.start(game: "Pokémon", list: list, context: context, session: session)
        defer { model.stop() }
        let prior = try await confirm(card(101), model: model, list: list, context: context)
        try SessionService.saveOffer(session, list: list, context: context)
        let offers = session.savedOffersData
        let candidates = [card(102), card(103)]
        let frozen = ScanResult(id: UUID(), candidates: candidates, accepted: true, same: false,
                                capturedImageData: Data([1, 2, 3]))
        model.receive(frozen)
        model.changeCondition("Moderately Played"); model.changePrinting("Reverse Holofoil")
        try await waitForIdle(model)
        model.selectAndAdd(candidates[0], list: list, context: context)
        try await waitForIdle(model)
        let savedIdentity = try XCTUnwrap(list.orderedCards.last).snapshot.identity
        XCTAssertEqual(list.quantity, 2)

        model.undoLastAdd(list: list, context: context)
        try await waitForIdle(model)

        XCTAssertEqual(list.orderedCards.map(\.id), [prior.id])
        XCTAssertEqual(session.addedQuantity, 1); XCTAssertEqual(session.knownValue, 2)
        XCTAssertEqual(session.savedOffersData, offers)
        XCTAssertEqual(model.result?.id, frozen.id)
        XCTAssertEqual(model.result?.candidates, frozen.candidates)
        XCTAssertEqual(model.selected?.identity.productID, savedIdentity.productID)
        XCTAssertEqual(model.selected?.identity.printing, "Reverse Holofoil")
        XCTAssertEqual(model.selected?.identity.condition, "Moderately Played")
        XCTAssertFalse(model.canAddAnotherCopy, "A restored review must not be bypassed by copying a prior row")
        XCTAssertFalse(model.canUndoLastAdd)
        XCTAssertEqual(list.quantity, 1, "Restoring a review does not save it")
        model.selectAndAdd(candidates[1], list: list, context: context)
        try await waitForIdle(model)
        XCTAssertEqual(list.orderedCards.map { $0.snapshot.identity.productID }, ["p:101", "p:103"])
        XCTAssertEqual(list.orderedCards.map(\.quantity), [1, 1])
        XCTAssertEqual(list.orderedCards.last?.snapshot.identity.condition, "Moderately Played")
    }

    func testUndoCopyRemovesOnlyTheCopyAndStaysReadyForAnotherCard() async throws {
        let container = try store(), context = container.mainContext
        let (session, list) = try batch(context)
        let model = ScannerViewModel(provider: QuickActionScannerProvider(),
                                     pricing: QuickActionPricing(quote: MarketQuote(marketPrice: nil, skuID: "555")),
                                     quickActionCooldown: .zero)
        model.start(game: "Pokémon", list: list, context: context, session: session)
        defer { model.stop() }
        let original = try await confirm(card(101), model: model, list: list, context: context)
        model.addAnotherCopy(list: list, context: context)
        let copy = try XCTUnwrap(list.orderedCards.last)
        XCTAssertNotEqual(copy.id, original.id)
        model.undoLastAdd(list: list, context: context)
        XCTAssertEqual(list.orderedCards.map(\.id), [original.id])
        XCTAssertEqual(session.addedQuantity, 1); XCTAssertEqual(session.unpricedQuantity, 1)
        XCTAssertNil(model.selected); XCTAssertNil(model.result)
        XCTAssertEqual(model.lastAddedCard, original.snapshot)
        XCTAssertTrue(model.canAddAnotherCopy)
        XCTAssertTrue(model.canUndoLastAdd)
    }

    func testSwipeDeletesOnlyRequestedCopyAndKeepsCurrentCameraEpisodeConsumed() async throws {
        let container = try store(), context = container.mainContext
        let (session, list) = try batch(context)
        let model = ScannerViewModel(provider: QuickActionScannerProvider(),
                                     pricing: QuickActionPricing(quote: MarketQuote(marketPrice: 2, skuID: "sku")),
                                     quickActionCooldown: .zero)
        model.start(game: "Pokémon", list: list, context: context, session: session)
        defer { model.stop() }
        let candidate = card(101), episode = UUID()
        let first = try await confirm(candidate, model: model, list: list, context: context, episode: episode)
        model.addAnotherCopy(list: list, context: context)
        let copy = try XCTUnwrap(list.orderedCards.last), keptID = copy.id

        XCTAssertTrue(model.deleteScannedRow(first, session: session, list: list, context: context))
        XCTAssertEqual(list.orderedCards.map(\.id), [keptID])
        XCTAssertEqual(session.addedQuantity, 1)
        XCTAssertEqual(session.knownValue, 2)
        XCTAssertTrue(model.canUndoLastAdd)
        XCTAssertTrue(model.deleteScannedRow(copy, session: session, list: list, context: context))
        XCTAssertEqual(session.addedQuantity, 0)
        XCTAssertEqual(session.knownValue, 0)
        XCTAssertTrue(list.cards.isEmpty)
        XCTAssertFalse(model.canUndoLastAdd)
        XCTAssertFalse(model.canAddAnotherCopy)
        model.receive(ScanResult(id: episode, candidates: [candidate], accepted: true, same: false))
        XCTAssertNil(model.selected)
        XCTAssertEqual(session.lastConsumedRecognitionRef, candidate.identity.productID)
        try await confirm(candidate, model: model, list: list, context: context, episode: UUID())
        XCTAssertEqual(list.quantity, 1)
    }

    func testRapidRepeatedCopyTapAddsOneCopyAndLaterExplicitTapAddsAnother() async throws {
        let container = try store(), context = container.mainContext
        let (session, list) = try batch(context)
        let model = ScannerViewModel(provider: QuickActionScannerProvider(),
                                     pricing: QuickActionPricing(quote: MarketQuote(marketPrice: 1, skuID: "1")),
                                     quickActionCooldown: .milliseconds(50))
        model.start(game: "Pokémon", list: list, context: context, session: session)
        defer { model.stop() }
        try await confirm(card(101), model: model, list: list, context: context)
        try await waitForQuickActions(model)
        model.addAnotherCopy(list: list, context: context)
        model.addAnotherCopy(list: list, context: context)
        XCTAssertEqual(list.quantity, 2, "A double tap must not create two copies")
        XCTAssertFalse(model.canAddAnotherCopy)
        try await waitForQuickActions(model)
        model.addAnotherCopy(list: list, context: context)
        XCTAssertEqual(list.orderedCards.map(\.quantity), [1, 1, 1])
        XCTAssertEqual(Set(list.orderedCards.map(\.id)).count, 3)
    }

    func testRapidRepeatedUndoOfCopyCannotRemoveTheOriginalRow() async throws {
        let container = try store(), context = container.mainContext
        let (session, list) = try batch(context)
        let model = ScannerViewModel(provider: QuickActionScannerProvider(),
                                     pricing: QuickActionPricing(quote: MarketQuote(marketPrice: 1, skuID: "1")),
                                     quickActionCooldown: .milliseconds(50))
        model.start(game: "Pokémon", list: list, context: context, session: session)
        defer { model.stop() }
        let original = try await confirm(card(101), model: model, list: list, context: context)
        let originalID = original.id
        try await waitForQuickActions(model)
        model.addAnotherCopy(list: list, context: context)
        try await waitForQuickActions(model)

        model.undoLastAdd(list: list, context: context)
        model.undoLastAdd(list: list, context: context)

        XCTAssertEqual(list.orderedCards.map(\.id), [originalID], "A double Undo tap must remove only the added copy")
        XCTAssertEqual(try context.fetchCount(FetchDescriptor<InventoryCard>()), 1)
        XCTAssertEqual(session.addedQuantity, 1); XCTAssertEqual(session.knownValue, 1)
        XCTAssertNil(model.selected, "Undoing the copy must not reopen the original review")
        XCTAssertEqual(model.lastAddedCard, original.snapshot)
        XCTAssertFalse(model.canUndoLastAdd)
        try await waitForQuickActions(model)
        model.undoLastAdd(list: list, context: context)
        try await waitForIdle(model)
        XCTAssertEqual(list.quantity, 0, "A later explicit Undo can still remove the original addition")
        XCTAssertEqual(model.selected?.identity.productID, "p:101")
    }

    func testFailedCopyKeepsPriorReceiptAndStagedDataThenRetryAddsExactlyOneRow() async throws {
        let container = try store(), context = container.mainContext
        let (session, list) = try batch(context)
        var saves = 0, refuseCopy = true
        let model = ScannerViewModel(provider: QuickActionScannerProvider(),
                                     pricing: QuickActionPricing(quote: MarketQuote(marketPrice: 3, skuID: "3")),
                                     quickActionCooldown: .zero, saveCard: { card, session, list, context, ref, location in
            saves += 1
            if saves > 1 && refuseCopy {
                try CardListService.add(card, to: list, context: context, inventoryLocation: location); session.record(card)
                throw InjectedActionFailure.writeRefused
            }
            try SessionService.add(card, session: session, list: list, context: context, recognitionRef: ref, inventoryLocation: location)
        })
        model.start(game: "Pokémon", list: list, context: context, session: session)
        defer { model.stop() }
        let original = try await confirm(card(101), model: model, list: list, context: context)
        let pending = CardList(name: "Unrelated pending list"); context.insert(pending)
        model.addAnotherCopy(list: list, context: context)
        XCTAssertNotNil(model.error)
        XCTAssertEqual(list.orderedCards.map(\.id), [original.id])
        XCTAssertEqual(session.addedQuantity, 1); XCTAssertEqual(session.knownValue, 3)
        XCTAssertEqual(model.lastAddedCard, original.snapshot)
        XCTAssertTrue(model.canAddAnotherCopy)
        XCTAssertTrue(try context.fetch(FetchDescriptor<CardList>()).contains { $0.id == pending.id })
        XCTAssertEqual(try ModelContext(container).fetchCount(FetchDescriptor<CardList>()), 1,
                       "A failed copy must leave unrelated insertion staged")
        refuseCopy = false
        model.addAnotherCopy(list: list, context: context)
        XCTAssertNil(model.error); XCTAssertEqual(list.quantity, 2)
        XCTAssertEqual(try context.fetchCount(FetchDescriptor<InventoryCard>()), 2)
        XCTAssertEqual(session.addedQuantity, 2); XCTAssertEqual(session.knownValue, 6)
    }

    func testFailedUndoKeepsTheCommittedRowAndCanBeRetried() async throws {
        let container = try store(), context = container.mainContext
        let (session, list) = try batch(context)
        var refuseUndo = true
        let model = ScannerViewModel(provider: QuickActionScannerProvider(),
                                     pricing: QuickActionPricing(quote: MarketQuote(marketPrice: 4, skuID: "4")),
                                     quickActionCooldown: .zero, undoCard: { receipt, session, list, context in
            if refuseUndo {
                try SessionService.undoScannerAdd(receipt, session: session, list: list, context: context, save: { _ in
                    throw InjectedActionFailure.writeRefused
                })
                return
            }
            try SessionService.undoScannerAdd(receipt, session: session, list: list, context: context)
        })
        model.start(game: "Pokémon", list: list, context: context, session: session)
        defer { model.stop() }
        let original = try await confirm(card(101), model: model, list: list, context: context)
        model.undoLastAdd(list: list, context: context)
        XCTAssertNotNil(model.error); XCTAssertNil(model.selected)
        XCTAssertEqual(list.orderedCards.map(\.id), [original.id])
        XCTAssertEqual(session.addedQuantity, 1); XCTAssertEqual(session.knownValue, 4)
        XCTAssertEqual(model.lastAddedCard, original.snapshot)
        XCTAssertTrue(model.canUndoLastAdd)
        refuseUndo = false
        model.undoLastAdd(list: list, context: context)
        try await waitForIdle(model)
        XCTAssertNil(model.error); XCTAssertEqual(list.quantity, 0)
        XCTAssertEqual(session.addedQuantity, 0); XCTAssertEqual(session.knownValue, 0)
        XCTAssertEqual(model.selected?.identity.productID, "p:101")
    }

    func testQuickActionsCannotReplaceAPendingReviewAndWorkWhileCameraIsPaused() async throws {
        let container = try store(), context = container.mainContext
        let (session, list) = try batch(context)
        let model = ScannerViewModel(provider: QuickActionScannerProvider(),
                                     pricing: QuickActionPricing(quote: MarketQuote(marketPrice: 1, skuID: "1")),
                                     quickActionCooldown: .zero)
        model.start(game: "Pokémon", list: list, context: context, session: session)
        defer { model.stop() }
        let original = try await confirm(card(101), model: model, list: list, context: context)
        let pending = ScanResult(id: UUID(), candidates: [card(102)], accepted: true, same: false)
        model.receive(pending); try await waitForIdle(model)
        XCTAssertFalse(model.canAddAnotherCopy); XCTAssertFalse(model.canUndoLastAdd)
        model.addAnotherCopy(list: list, context: context); model.undoLastAdd(list: list, context: context)
        XCTAssertEqual(model.result?.id, pending.id)
        XCTAssertEqual(model.selected?.identity.productID, "p:102")
        XCTAssertEqual(list.orderedCards.map(\.id), [original.id])
        model.scanNextCard(); model.paused = true
        XCTAssertTrue(model.canAddAnotherCopy)
        model.addAnotherCopy(list: list, context: context)
        XCTAssertEqual(list.quantity, 2)
        model.undoLastAdd(list: list, context: context)
        XCTAssertEqual(list.orderedCards.map(\.id), [original.id])
        XCTAssertTrue(model.paused); XCTAssertNil(model.selected)
    }

    func testEditedDeletedNewerAndCompletedTargetsDisableBothQuickActions() async throws {
        for change in 0..<4 {
            let container = try store(), context = container.mainContext
            let (session, list) = try batch(context)
            let model = ScannerViewModel(provider: QuickActionScannerProvider(),
                                         pricing: QuickActionPricing(quote: MarketQuote(marketPrice: 1, skuID: "1")),
                                         quickActionCooldown: .zero)
            model.start(game: "Pokémon", list: list, context: context, session: session)
            defer { model.stop() }
            let saved = try await confirm(card(101), model: model, list: list, context: context)
            switch change {
            case 0:
                var edited = saved.snapshot; edited.identity.condition = "Damaged"
                try CardListService.edit(saved, card: edited, quantity: 1, cashOverride: nil,
                                         tradeOverride: nil, maximumOverride: nil, context: context)
            case 1:
                list.cards.removeAll { $0.id == saved.id }; context.delete(saved); try context.save()
            case 2:
                try SessionService.add(card(102), session: session, list: list, context: context)
            default:
                try SessionService.finish(session, context: context)
            }
            let expectedIDs = list.orderedCards.map(\.id), quantity = session.addedQuantity
            XCTAssertNil(model.lastAddedItem)
            XCTAssertFalse(model.canAddAnotherCopy); XCTAssertFalse(model.canUndoLastAdd)
            model.addAnotherCopy(list: list, context: context); model.undoLastAdd(list: list, context: context)
            XCTAssertEqual(list.orderedCards.map(\.id), expectedIDs)
            XCTAssertEqual(session.addedQuantity, quantity)
            XCTAssertNil(model.selected)
        }
    }

    func testRepeatedSavedFramesCannotPersistCopiesWithoutExplicitCopyAction() async throws {
        let container = try store(), context = container.mainContext
        let (session, list) = try batch(context)
        let model = ScannerViewModel(provider: QuickActionScannerProvider(),
                                     pricing: QuickActionPricing(quote: MarketQuote(marketPrice: 1, skuID: "1")),
                                     quickActionCooldown: .zero)
        model.start(game: "Pokémon", list: list, context: context, session: session)
        defer { model.stop() }
        let current = card(101), episode = UUID()
        try await confirm(current, model: model, list: list, context: context, episode: episode)
        for index in 0..<40 {
            model.receive(ScanResult(id: episode, candidates: [current], accepted: true, same: index % 2 == 0))
        }
        XCTAssertNil(model.selected); XCTAssertEqual(list.quantity, 1)
        model.addAnotherCopy(list: list, context: context)
        for _ in 0..<40 {
            model.receive(ScanResult(id: episode, candidates: [current], accepted: true, same: false))
        }
        XCTAssertNil(model.selected); XCTAssertEqual(list.quantity, 2)
        XCTAssertEqual(list.orderedCards.map(\.quantity), [1, 1])
    }

    func testCopiedRowsRetainPhysicalOrderAndCSVAfterReopeningInventory() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let url = directory.appendingPathComponent("scanner-copy.store")
        let expected = ["p:101", "p:101", "p:102", "p:101"]
        var expectedIDs: [UUID] = []
        do {
            let container = try AppPersistence.open(url: url), context = container.mainContext
            let (session, list) = try batch(context)
            let model = ScannerViewModel(provider: QuickActionScannerProvider(),
                                         pricing: QuickActionPricing(quote: MarketQuote(marketPrice: 2, skuID: "2")),
                                         quickActionCooldown: .zero)
            model.start(game: "Pokémon", list: list, context: context, session: session)
            try await confirm(card(101), model: model, list: list, context: context)
            model.addAnotherCopy(list: list, context: context)
            try await confirm(card(102), model: model, list: list, context: context)
            try await confirm(card(101), model: model, list: list, context: context)
            expectedIDs = list.orderedCards.map(\.id)
            XCTAssertEqual(Set(expectedIDs).count, 4)
            model.stop()
        }
        let reopened = try AppPersistence.open(url: url), context = reopened.mainContext
        let list = try XCTUnwrap(context.fetch(FetchDescriptor<CardList>()).first)
        XCTAssertEqual(list.orderedCards.map(\.id), expectedIDs)
        XCTAssertEqual(list.orderedCards.map { $0.snapshot.identity.productID }, expected)
        XCTAssertEqual(list.orderedCards.map(\.quantity), [1, 1, 1, 1])
        let csv = CSVExportService.render(list.orderedCards.map { ExportRow(card: $0.snapshot, quantity: $0.quantity) })
        let lines = csv.components(separatedBy: "\r\n").filter { !$0.isEmpty }
        XCTAssertEqual(lines.count, 5)
        for (index, ref) in expected.enumerated() {
            XCTAssertTrue(lines[index + 1].contains(CSVExportService.escape(ref)))
        }
    }
}

@MainActor private final class QuickActionScannerProvider: ScannerProvider {
    let label = "Quick action test scanner"
    let results: AsyncStream<ScanResult> = AsyncStream { _ in }
    private(set) var starts = 0
    private(set) var stops = 0
    func start(game: String) { starts += 1 }
    func stop() { stops += 1 }
    func clearCache() async throws {}
}

private actor QuickActionPricing: MarketPricing {
    private var response: MarketQuote?
    private(set) var identities: [CardIdentity] = []
    var count: Int { identities.count }
    init(quote: MarketQuote?) { response = quote }
    func quote(for card: CardCandidate) async throws -> MarketQuote? {
        identities.append(card.identity)
        return response
    }
    func replaceQuote(_ quote: MarketQuote?) { response = quote }
}

private actor DeferredScannerConditionPricing: MarketPricing {
    private(set) var identities: [CardIdentity] = []
    private var pending: [Int: CheckedContinuation<MarketDetails, Never>] = [:]

    func quote(for card: CardCandidate) async throws -> MarketQuote? {
        await details(for: card, candidates: [card], forceRefresh: false).quote
    }

    func details(for card: CardCandidate, candidates: [CardCandidate], forceRefresh: Bool) async -> MarketDetails {
        let index = identities.count
        identities.append(card.identity)
        return await withCheckedContinuation { pending[index] = $0 }
    }

    func resolve(_ index: Int, quote: MarketQuote?, metadata: MarketPriceMetadata? = nil) {
        pending.removeValue(forKey: index)?.resume(returning: .init(quote: quote, metadata: metadata))
    }

    func resolveRemaining() {
        for request in pending.values { request.resume(returning: .init(quote: nil)) }
        pending.removeAll()
    }
}
