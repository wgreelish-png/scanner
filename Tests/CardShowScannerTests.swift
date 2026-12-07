import XCTest
import SwiftData
@testable import CardShowScanner

@MainActor final class CardShowScannerTests: XCTestCase {
    func store() throws -> ModelContainer {
        try ModelContainer(for: CardList.self, InventoryCard.self, ScanSession.self,
                           configurations: ModelConfiguration(isStoredInMemoryOnly: true))
    }
    func testRepeatedFramesNeverAutomaticallyAddTwice() async {
        var gate = RecognitionGate()
        let cards = MockScannerProvider.samples(game: "Pokémon", index: 0)
        var result = ScanResult(id: UUID(), candidates: cards, accepted: true, same: false)
        gate.receive(result)
        XCTAssertTrue(gate.consumeAutomatic(result))
        XCTAssertFalse(gate.consumeAutomatic(result))
        result.same = true
        for _ in 0..<10 { gate.receive(result); XCTAssertFalse(gate.consumeAutomatic(result)) }
        result = ScanResult(id: UUID(), candidates: cards, accepted: true, same: false)
        gate.receive(result)
        XCTAssertTrue(gate.consumeAutomatic(result), "A new physical copy is another episode")
    }
    func testAmbiguousAndLowConfidenceNeverAutomaticallyAdd() async {
        var gate = RecognitionGate()
        var cards = MockScannerProvider.samples(game: "Pokémon", index: 0)
        var scan = ScanResult(id: UUID(), candidates: cards, accepted: false, same: false)
        gate.receive(scan); XCTAssertFalse(gate.consumeAutomatic(scan))
        cards[0].confidence = 40
        scan = ScanResult(id: UUID(), candidates: cards, accepted: true, same: false)
        gate.receive(scan); XCTAssertFalse(gate.consumeAutomatic(scan))
    }
    func testEveryScanRemainsSeparateIncludingExactVariants() async throws {
        let container = try store(); let context = container.mainContext
        let list = CardList(name: "Show"); context.insert(list)
        let card = MockScannerProvider.samples(game: "Pokémon", index: 0)[0]
        try CardListService.add(card, to: list, context: context)
        try CardListService.add(card, to: list, context: context)
        var variant = card; variant.identity.condition = "Lightly Played"
        try CardListService.add(variant, to: list, context: context)
        variant = card; variant.identity.language = "Japanese"
        try CardListService.add(variant, to: list, context: context)
        variant = card; variant.identity.printing = "Holofoil"
        try CardListService.add(variant, to: list, context: context)
        try context.save()
        XCTAssertEqual(list.cards.count, 5); XCTAssertEqual(list.quantity, 5)
        XCTAssertTrue(list.cards.allSatisfy { $0.quantity == 1 })
    }
    func testCandidateConfirmationAndPrintingPriceInvalidation() async {
        let model = ScannerViewModel()
        let cards = MockScannerProvider.samples(game: "Pokémon", index: 0)
        XCTAssertFalse(model.confirmed)
        model.choose(cards[1])
        XCTAssertTrue(model.confirmed)
        XCTAssertEqual(model.selected?.identity.productID, cards[1].identity.productID)
        model.changePrinting("Holofoil")
        XCTAssertEqual(model.selected?.identity.printing, "Holofoil")
        XCTAssertNil(model.selected?.marketPrice)
        XCTAssertNil(model.selected?.identity.skuID)
    }
    func testCSVQuotesAndUnknownPrices() async {
        var card = MockScannerProvider.samples(game: "Pokémon", index: 0)[0]
        card.name = "Card, \"Rare\"\nEdition"; card.marketPrice = nil
        let csv = CSVExportService.render([ExportRow(card: card, quantity: 2)])
        XCTAssertTrue(csv.contains("\"Card, \"\"Rare\"\"\nEdition\""))
        XCTAssertTrue(csv.hasSuffix("\"2\",\"\",\"\"\r\n"))
        XCTAssertEqual(CSVExportService.escape("=1+1"), "\"'=1+1\"")
    }
    func testMissingPricesRemainUnknownAndCopiesPreserveQuantities() async throws {
        let container = try store(); let context = container.mainContext
        let list = CardList(name: "Show"); context.insert(list)
        var card = MockScannerProvider.samples(game: "Pokémon", index: 0)[0]; card.marketPrice = nil
        try CardListService.add(card, to: list, context: context)
        try CardListService.add(card, to: list, context: context)
        try context.save()
        XCTAssertEqual(list.unpricedQuantity, 2)
        XCTAssertNil(list.cards[0].snapshot.marketPrice)
        try CardListService.duplicate(list, context: context)
        let all = try context.fetch(FetchDescriptor<CardList>())
        XCTAssertEqual(all.count, 2); XCTAssertTrue(all.allSatisfy { $0.quantity == 2 })
    }
    func testPersistenceAfterClosingStoreAndCascadeDelete() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let config = ModelConfiguration(url: directory.appendingPathComponent("test.store"))
        let schema = Schema([CardList.self, InventoryCard.self, ScanSession.self])
        func write() throws {
            let container = try ModelContainer(for: schema, configurations: [config])
            let context = ModelContext(container)
            let list = CardList(name: "Persistent"); context.insert(list)
            try CardListService.add(MockScannerProvider.samples(game: "Pokémon", index: 0)[0], to: list, context: context)
            try context.save()
        }
        try write()
        let reopened = try ModelContainer(for: schema, configurations: [config])
        let context = ModelContext(reopened)
        let lists = try context.fetch(FetchDescriptor<CardList>())
        XCTAssertEqual(lists.count, 1); XCTAssertEqual(lists[0].quantity, 1)
        context.delete(lists[0]); try context.save()
        XCTAssertEqual(try context.fetchCount(FetchDescriptor<InventoryCard>()), 0)
    }
    func testManualAdditionBlocksLaterConfidentUpdateInSameEpisode() async {
        var gate = RecognitionGate()
        let cards = MockScannerProvider.samples(game: "Pokémon", index: 0)
        var scan = ScanResult(id: UUID(), candidates: cards, accepted: false, same: false)
        gate.receive(scan); gate.markAdded()
        scan.accepted = true
        gate.receive(scan)
        XCTAssertFalse(gate.consumeAutomatic(scan))
    }
    func testBridgePartialFramesPreserveIdentityAndHideClearsState() async throws {
        let candidate = TCGBridgeCandidate(ref: "p:123", name: "Demo", number: "1", set: "Demo", confidence: 62,
            printing: "Normal", skuID: "10", marketPrice: 1.25,
            printings: [CardPrinting(label: "Normal", skuID: "10", marketPrice: 1.25)], requiresPrintingSelection: false)
        var normalizer = TCGBridgeNormalizer()
        var wire = TCGBridgeEnvelope(nonce: "n", kind: "scan", same: false, accepted: false, confidence: 62, candidates: [candidate])
        let first = try XCTUnwrap(normalizer.receive(wire, game: "Pokémon"))
        wire.same = true; wire.candidates = nil; wire.confidence = 96; wire.accepted = true
        let refresh = try XCTUnwrap(normalizer.receive(wire, game: "Pokémon"))
        XCTAssertEqual(refresh.id, first.id); XCTAssertEqual(refresh.candidates[0].name, "Demo")
        XCTAssertEqual(refresh.candidates[0].confidence, 96)
        wire.same = false; wire.candidates = [candidate]
        XCTAssertEqual(try normalizer.receive(wire, game: "Pokémon")?.id, first.id)
        let hidden = try normalizer.receive(TCGBridgeEnvelope(nonce: "n", kind: "hide"), game: "Pokémon")
        XCTAssertEqual(hidden?.visible, false)
        wire.same = true; wire.candidates = nil
        XCTAssertNil(try normalizer.receive(wire, game: "Pokémon"))
    }
    func testBridgeDeliversOnlyBoundedPriceTagJPEGWhenEnabled() throws {
        let candidate = TCGBridgeCandidate(ref: "p:123", name: "Demo", number: "1", set: "Demo", confidence: 96,
            printing: "Normal", printings: [], requiresPrintingSelection: false)
        let jpeg = Data([0xff, 0xd8, 0xff, 0xd9])
        var normalizer = TCGBridgeNormalizer()
        var wire = TCGBridgeEnvelope(nonce: "n", kind: "scan", same: false, accepted: true, confidence: 96,
            candidates: [candidate], priceTagImageBase64: jpeg.base64EncodedString())
        XCTAssertNil(try normalizer.receive(wire, game: "Pokémon")?.priceTagImageData)
        XCTAssertEqual(try normalizer.receive(wire, game: "Pokémon", priceTagCaptureEnabled: true)?.priceTagImageData, jpeg)
        wire.priceTagImageBase64 = String(repeating: "A", count: 170_004)
        XCTAssertNil(try normalizer.receive(wire, game: "Pokémon", priceTagCaptureEnabled: true)?.priceTagImageData)
        wire.priceTagImageBase64 = Data([0, 1, 2, 3]).base64EncodedString()
        XCTAssertNil(try normalizer.receive(wire, game: "Pokémon", priceTagCaptureEnabled: true)?.priceTagImageData)
    }

    func testBridgeRejectsInvalidReferencesAndTooManyCandidates() async throws {
        var normalizer = TCGBridgeNormalizer()
        var candidate = TCGBridgeCandidate(ref: "bad", name: "Demo", number: "", set: "", confidence: 95,
            printing: "Normal", printings: [], requiresPrintingSelection: false)
        var wire = TCGBridgeEnvelope(nonce: "n", kind: "scan", same: false, accepted: true, confidence: 95, candidates: [candidate])
        XCTAssertThrowsError(try normalizer.receive(wire, game: "Pokémon"))
        candidate.ref = "p:123"; wire.candidates = Array(repeating: candidate, count: 6)
        XCTAssertThrowsError(try normalizer.receive(wire, game: "Pokémon"))
    }

    func testBridgeKeepsExactCandidateArtworkAndIgnoresUnusableOptionalArtwork() throws {
        let exact = "https://catalog.example/card-124.png?printing=regular"
        let winner = TCGBridgeCandidate(ref: "t:123", name: "First match", number: "1", set: "Example",
            imageURL: "https://user:private@catalog.example/123.jpg", confidence: 96,
            printing: "Normal", printings: [], requiresPrintingSelection: false)
        let alternate = TCGBridgeCandidate(ref: "ts:124", name: "Second match", number: "2", set: "Example",
            imageURL: exact, confidence: 95, printing: "Normal", printings: [], requiresPrintingSelection: false)
        let wire = TCGBridgeEnvelope(nonce: "n", kind: "scan", same: false, accepted: true,
            confidence: 96, candidates: [winner, alternate])
        var normalizer = TCGBridgeNormalizer()
        let result = try XCTUnwrap(normalizer.receive(wire, game: "Pokémon"))
        XCTAssertEqual(result.candidates.map(\.identity.productID), ["t:123", "ts:124"])
        XCTAssertNil(result.candidates[0].imageURL)
        XCTAssertEqual(result.candidates[1].imageURL?.absoluteString, exact)
    }
    func testPrintingQuotesAndAmbiguityConfirmation() async {
        let model = ScannerViewModel()
        var card = MockScannerProvider.samples(game: "Pokémon", index: 0)[0]
        card.requiresPrintingSelection = true
        card.printingQuotes = [CardPrinting(label: "Holofoil", skuID: "22", marketPrice: 4.5)]
        model.choose(card); XCTAssertFalse(model.confirmed)
        model.changePrinting("Holofoil")
        XCTAssertTrue(model.confirmed); XCTAssertNil(model.selected?.identity.skuID)
        XCTAssertNil(model.selected?.marketPrice, "An old cached printing quote must not masquerade as an online value")
    }
    func testMockProviderSupportsStopAndRestart() async {
        let provider = MockScannerProvider()
        provider.start(game: "Pokémon")
        var first = provider.results.makeAsyncIterator()
        let one = await first.next(); XCTAssertNotNil(one)
        provider.stop()
        provider.start(game: "Magic: The Gathering")
        var second = provider.results.makeAsyncIterator()
        let two = await second.next()
        XCTAssertEqual(two?.candidates.first?.identity.game, "Magic: The Gathering")
        provider.stop()
    }

    func testDiagnosticRotationExportAndDataExclusion() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let suite = "CardShowScanner.Tests." + UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        defaults.set(true, forKey: "diagnosticsEnabled")
        let log = DiagnosticLog(directory: directory, maximumBytes: 2048, defaults: defaults)
        for _ in 0..<100 { log.record("scan.test", ["confidence": "95", "card_name": "PRIVATE_CARD", "reason": "Bearer PRIVATE_TOKEN"]) }
        XCTAssertFalse(log.storageFailed)
        for name in ["current.jsonl", "previous.jsonl"] {
            let data = try Data(contentsOf: directory.appendingPathComponent(name))
            XCTAssertLessThanOrEqual(data.count, 2048)
        }
        let url = try log.export()
        defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
        let text = try String(contentsOf: url, encoding: .utf8)
        XCTAssertFalse(text.contains("PRIVATE_CARD")); XCTAssertFalse(text.contains("PRIVATE_TOKEN"))
        for line in text.split(separator: "\n") { XCTAssertNoThrow(try JSONSerialization.jsonObject(with: Data(line.utf8))) }
        XCTAssertTrue(text.contains("diagnostics.environment"))
        try log.clear()
        XCTAssertFalse(FileManager.default.fileExists(atPath: directory.appendingPathComponent("current.jsonl").path))
    }
    func testDiagnosticsDisabledAndSampledEvents() async throws {
        let suite = "CardShowScanner.Tests." + UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let log = DiagnosticLog(directory: directory, defaults: defaults)
        defaults.set(false, forKey: "diagnosticsEnabled")
        log.record("disabled.event")
        XCTAssertFalse(FileManager.default.fileExists(atPath: directory.path))
        defaults.set(true, forKey: "diagnosticsEnabled")
        for _ in 0..<20 { log.record("scan.sampled", sampleEvery: 60) }
        let lines = try String(contentsOf: directory.appendingPathComponent("current.jsonl"), encoding: .utf8).split(separator: "\n")
        XCTAssertEqual(lines.count, 1)
        log.failure("test.failed", NSError(domain: NSURLErrorDomain, code: -1009, userInfo: [NSLocalizedDescriptionKey: "PRIVATE_URL_TOKEN"]))
        let text = try String(contentsOf: directory.appendingPathComponent("current.jsonl"), encoding: .utf8)
        XCTAssertTrue(text.contains("-1009")); XCTAssertFalse(text.contains("PRIVATE_URL_TOKEN"))
    }

    func testBatchStartIsExplicitAndPreventsSecondActiveSession() async throws {
        let container = try store(), context = container.mainContext
        XCTAssertNil(try SessionService.active(context: context))
        XCTAssertEqual(try context.fetchCount(FetchDescriptor<CardList>()), 0)
        let session = try SessionService.start(game: "Pokémon", context: context)
        let list = try XCTUnwrap(SessionService.list(for: session, context: context))
        XCTAssertTrue(session.isActive); XCTAssertEqual(session.game, "Pokémon")
        XCTAssertTrue(list.name.hasSuffix("Pokémon")); XCTAssertEqual(list.createdAt, session.startedAt)
        XCTAssertThrowsError(try SessionService.start(game: "Pokémon", context: context))
        XCTAssertEqual(try context.fetchCount(FetchDescriptor<CardList>()), 1)
    }
    func testOpeningAndAbandoningDraftScansNeverPersistsEmptyListsOrSessions() throws {
        let container = try store(), context = container.mainContext
        for _ in 0..<4 {
            let draft = try SessionService.prepareDraft(game: "Pokémon")
            XCTAssertFalse(draft.isCommitted)
            XCTAssertNil(draft.session.modelContext); XCTAssertNil(draft.list.modelContext)
            try context.save() // Includes autosave or an unrelated action while the camera is open.
        }
        let reopened = ModelContext(container)
        XCTAssertEqual(try reopened.fetchCount(FetchDescriptor<CardList>()), 0)
        XCTAssertEqual(try reopened.fetchCount(FetchDescriptor<ScanSession>()), 0)
        XCTAssertEqual(try reopened.fetchCount(FetchDescriptor<InventoryCard>()), 0)
        XCTAssertNil(try SessionService.active(context: reopened))
    }

    func testLeftoverDraftPreservesPreferredScannerGameAndHasNoPriceWork() async throws {
        let suite = "LeftoverDraft.Tests." + UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        defaults.set("Magic: The Gathering", forKey: "defaultGame")
        let draft = try SessionService.prepareDraft(game: "Pokémon", rememberGame: false, defaults: defaults)
        XCTAssertEqual(defaults.string(forKey: "defaultGame"), "Magic: The Gathering")
        XCTAssertNil(draft.list.modelContext); XCTAssertFalse(draft.isCommitted)
        let card = MockScannerProvider.samples(game: "Pokémon", index: 0)[0]
        let details = try await StockCountPricing().details(for: card, candidates: [card], forceRefresh: true)
        XCTAssertNil(details.quote); XCTAssertEqual(details.printings, card.printings)
    }

    func testFirstConfirmedDraftCardCreatesOneListAndLaterCardsKeepItsIdentity() throws {
        let container = try store(), context = container.mainContext
        let instant = Date(timeIntervalSince1970: 1_800_000_000)
        let draft = try SessionService.prepareDraft(game: "Pokémon", now: instant)
        let sessionID = draft.session.id, listID = draft.list.id
        let card = MockScannerProvider.samples(game: "Pokémon", index: 0)[0]
        try SessionService.commitDraft(draft, card: card, context: context, recognitionRef: "p:123")
        XCTAssertTrue(draft.isCommitted)
        XCTAssertEqual(draft.session.id, sessionID); XCTAssertEqual(draft.list.id, listID)
        XCTAssertEqual(draft.list.createdAt, instant); XCTAssertEqual(draft.session.startedAt, instant)
        XCTAssertEqual(draft.session.lastConsumedRecognitionRef, "p:123")
        try SessionService.commitDraft(draft, card: card, context: context)
        let reopened = ModelContext(container)
        XCTAssertEqual(try reopened.fetchCount(FetchDescriptor<CardList>()), 1)
        XCTAssertEqual(try reopened.fetchCount(FetchDescriptor<ScanSession>()), 1)
        XCTAssertEqual(try reopened.fetchCount(FetchDescriptor<InventoryCard>()), 2)
        let list = try XCTUnwrap(reopened.fetch(FetchDescriptor<CardList>()).first)
        XCTAssertEqual(list.id, listID); XCTAssertEqual(list.orderedCards.map(\.quantity), [1, 1])
    }

    func testFirstDraftCardCreatesAListWhenPriceIsUnavailableOrKnownZero() throws {
        let prices: [Decimal?] = [nil, 0]
        for price in prices {
            let container = try store(), context = container.mainContext
            let draft = try SessionService.prepareDraft(game: "Pokémon")
            var card = MockScannerProvider.samples(game: "Pokémon", index: 0)[0]
            card.marketPrice = price
            try SessionService.commitDraft(draft, card: card, context: context)
            XCTAssertEqual(try context.fetchCount(FetchDescriptor<CardList>()), 1)
            XCTAssertEqual(draft.list.quantity, 1)
            XCTAssertEqual(draft.list.orderedCards.first?.snapshot.marketPrice, price)
            XCTAssertEqual(draft.session.unpricedQuantity, price == nil ? 1 : 0)
        }
    }

    func testFailedFirstDraftCardLeavesNoSavedListAndKeepsTemplatesForRetry() throws {
        let container = try store(), context = container.mainContext
        let draft = try SessionService.prepareDraft(game: "Pokémon")
        let templateSession = draft.session, templateList = draft.list
        let card = MockScannerProvider.samples(game: "Pokémon", index: 0)[0]
        XCTAssertThrowsError(try SessionService.commitDraft(draft, card: card, context: context, saveCard: { card, session, list, context, _, location in
            try CardListService.add(card, to: list, context: context, inventoryLocation: location); session.record(card)
            throw NSError(domain: "DraftSave", code: 1)
        }))
        XCTAssertFalse(draft.isCommitted)
        XCTAssertTrue(draft.session === templateSession); XCTAssertTrue(draft.list === templateList)
        XCTAssertNil(draft.session.modelContext); XCTAssertNil(draft.list.modelContext)
        XCTAssertEqual(draft.list.quantity, 0); XCTAssertEqual(draft.session.addedQuantity, 0)
        let reopened = ModelContext(container)
        XCTAssertEqual(try reopened.fetchCount(FetchDescriptor<CardList>()), 0)
        XCTAssertEqual(try reopened.fetchCount(FetchDescriptor<ScanSession>()), 0)
        XCTAssertEqual(try reopened.fetchCount(FetchDescriptor<InventoryCard>()), 0)
        try SessionService.commitDraft(draft, card: card, context: context)
        XCTAssertTrue(draft.isCommitted); XCTAssertEqual(draft.list.quantity, 1)
        XCTAssertEqual(try ModelContext(container).fetchCount(FetchDescriptor<CardList>()), 1)
    }

    func testEmptyOrFailedReplacementDraftPreservesPreviousSessionOffersAndUnrelatedList() throws {
        let container = try store(), context = container.mainContext
        let previous = try SessionService.start(game: "Pokémon", context: context)
        let previousList = try XCTUnwrap(SessionService.list(for: previous, context: context))
        let card = MockScannerProvider.samples(game: "Pokémon", index: 0)[0]
        try SessionService.add(card, session: previous, list: previousList, context: context)
        try SessionService.saveOffer(previous, list: previousList, context: context)
        let offers = previous.savedOffersData, originalID = previousList.id
        _ = try SessionService.prepareDraft(game: "Magic: The Gathering") // Abandoned before any card.
        XCTAssertTrue(previous.isActive); XCTAssertNil(previous.completedAt)
        let draft = try SessionService.prepareDraft(game: "Pokémon")
        let unrelated = CardList(name: "Manually created empty list"); context.insert(unrelated)
        XCTAssertThrowsError(try SessionService.commitDraft(draft, card: card, context: context, saveCard: { card, session, list, context, _, location in
            try CardListService.add(card, to: list, context: context, inventoryLocation: location); session.record(card)
            throw NSError(domain: "DraftSave", code: 2)
        }))
        XCTAssertTrue(previous.isActive); XCTAssertNil(previous.completedAt)
        XCTAssertEqual(previous.savedOffersData, offers); XCTAssertEqual(previousList.quantity, 1)
        let reopened = ModelContext(container)
        let savedLists = try reopened.fetch(FetchDescriptor<CardList>())
        XCTAssertEqual(Set(savedLists.map(\.id)), [originalID, unrelated.id])
        XCTAssertEqual(savedLists.first { $0.id == unrelated.id }?.name, "Manually created empty list")
        XCTAssertEqual(try reopened.fetchCount(FetchDescriptor<ScanSession>()), 1)
        XCTAssertEqual(try reopened.fetchCount(FetchDescriptor<InventoryCard>()), 1)
        XCTAssertEqual(try SessionService.active(context: reopened)?.id, previous.id)
        try SessionService.commitDraft(draft, card: card, context: context)
        XCTAssertFalse(previous.isActive); XCTAssertNotNil(previous.completedAt)
        XCTAssertEqual(previous.savedOffersData, offers); XCTAssertEqual(previousList.quantity, 1)
        XCTAssertEqual(try context.fetchCount(FetchDescriptor<CardList>()), 3)
        XCTAssertEqual(try SessionService.active(context: context)?.id, draft.session.id)
    }

    func testWarmScannerUsesPromotedSessionAfterManualFirstCard() async throws {
        let container = try store(), context = container.mainContext
        let draft = try SessionService.prepareDraft(game: "Pokémon")
        let templateSession = draft.session, templateList = draft.list
        let model = ScannerViewModel(provider: TestScannerProvider(), pricing: TestMarketPricing(), quickActionCooldown: .zero)
        model.start(game: "Pokémon", list: templateList, context: context, session: templateSession, draft: draft)
        defer { model.stop() }
        XCTAssertTrue(model.suspendForManualSearch())
        let cards = MockScannerProvider.samples(game: "Pokémon", index: 0)
        try SessionService.commitDraft(draft, card: cards[0], context: context)
        model.resumeAfterManualSearch()
        // The capture stream stayed alive while the first Add promoted the pair.
        model.start(game: "Pokémon", list: draft.list, context: context, session: draft.session, draft: draft)
        model.receive(ScanResult(id: UUID(), candidates: [cards[1]], accepted: true, same: false))
        await waitForIdle(model)
        model.selectAndAdd(cards[1], list: templateList, context: context)
        await waitForIdle(model)
        XCTAssertNil(model.error)
        XCTAssertTrue(model.session === draft.session)
        XCTAssertEqual(draft.list.quantity, 2)
        XCTAssertEqual(draft.session.addedQuantity, 2)
        XCTAssertEqual(templateSession.addedQuantity, 0)
        XCTAssertEqual(try ModelContext(container).fetchCount(FetchDescriptor<InventoryCard>()), 2)
    }

    func testDraftScannerConfirmationPromotesModelAndUndoKeepsItsSavedList() async throws {
        let container = try store(), context = container.mainContext
        let draft = try SessionService.prepareDraft(game: "Pokémon")
        let templateSession = draft.session, templateList = draft.list
        let model = ScannerViewModel(provider: TestScannerProvider(), pricing: TestMarketPricing(), quickActionCooldown: .zero)
        model.start(game: "Pokémon", list: draft.list, context: context, session: draft.session, draft: draft)
        defer { model.stop() }
        model.receive(ScanResult(id: UUID(), candidates: MockScannerProvider.samples(game: "Pokémon", index: 0), accepted: true, same: false))
        for _ in 0..<50 { if !model.priceLoading { break }; await Task.yield() }
        XCTAssertNotNil(model.selected)
        XCTAssertFalse(draft.isCommitted)
        XCTAssertEqual(try context.fetchCount(FetchDescriptor<CardList>()), 0, "Recognition alone must not create a list")
        model.addSelected(list: draft.list, context: context)
        XCTAssertNil(model.error); XCTAssertNil(model.selected)
        XCTAssertTrue(draft.isCommitted); XCTAssertTrue(model.session === draft.session)
        XCTAssertFalse(draft.session === templateSession)
        XCTAssertEqual(model.lastAddedCard, draft.list.orderedCards.first?.snapshot)
        XCTAssertTrue(model.canUndoLastAdd)
        model.addAnotherCopy(list: templateList, context: context)
        XCTAssertNil(model.error); XCTAssertEqual(draft.list.quantity, 2,
            "A retained button closure must use the promoted list, not insert its old template")
        model.undoLastAdd(list: templateList, context: context)
        XCTAssertEqual(draft.list.quantity, 1)
        model.undoLastAdd(list: templateList, context: context)
        XCTAssertEqual(draft.list.quantity, 0); XCTAssertTrue(draft.isCommitted)
        XCTAssertEqual(try ModelContext(container).fetchCount(FetchDescriptor<CardList>()), 1,
                       "A list with an explicitly confirmed card remains saved after Undo")
        XCTAssertEqual(try ModelContext(container).fetchCount(FetchDescriptor<InventoryCard>()), 0)
    }

    func testFinishAndReplacementKeepSeparateListsAndQuantities() async throws {
        let container = try store(), context = container.mainContext
        let original = try SessionService.start(game: "Pokémon", context: context)
        let list = try XCTUnwrap(SessionService.list(for: original, context: context))
        let card = MockScannerProvider.samples(game: "Pokémon", index: 0)[0]
        try SessionService.add(card, session: original, list: list, context: context)
        list.name = "Renamed"; try context.save()
        let replacement = try SessionService.replace(original, game: "Magic: The Gathering", context: context)
        XCTAssertFalse(original.isActive); XCTAssertNotNil(original.completedAt)
        XCTAssertEqual(list.quantity, 1); XCTAssertEqual(original.listID, list.id)
        XCTAssertNotEqual(replacement.listID, original.listID)
        XCTAssertEqual(try context.fetchCount(FetchDescriptor<CardList>()), 2)
        XCTAssertThrowsError(try SessionService.add(card, session: original, list: list, context: context))
        try SessionService.finish(replacement, context: context)
        XCTAssertNil(try SessionService.active(context: context))
    }
    func testInvalidGameReplacementRollsBackAndWrongGameDoesNotAdd() async throws {
        let container = try store(), context = container.mainContext
        let session = try SessionService.start(game: "Pokémon", context: context)
        let list = try XCTUnwrap(SessionService.list(for: session, context: context))
        XCTAssertThrowsError(try SessionService.replace(session, game: "invalid", context: context))
        XCTAssertTrue(session.isActive)
        XCTAssertNil(session.completedAt)
        XCTAssertEqual(try SessionService.active(context: context)?.id, session.id)
        XCTAssertEqual(try context.fetchCount(FetchDescriptor<ScanSession>()), 1)
        XCTAssertEqual(try context.fetchCount(FetchDescriptor<CardList>()), 1)
        XCTAssertThrowsError(try SessionService.add(MockScannerProvider.samples(game: "Yu-Gi-Oh!", index: 0)[0], session: session, list: list, context: context))
        XCTAssertEqual(list.quantity, 0)
    }
    func testBatchReopensWithSameIdentityGameRatesAndSavedCards() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let url = directory.appendingPathComponent("batch.store")
        defer { try? FileManager.default.removeItem(at: directory) }
        let id: UUID
        let listID: UUID?
        do {
            let container = try AppPersistence.open(url: url), context = container.mainContext
            let session = try SessionService.start(game: "Pokémon", context: context)
            id = session.id; listID = session.listID
            let list = try XCTUnwrap(SessionService.list(for: session, context: context))
            try SessionService.add(MockScannerProvider.samples(game: "Pokémon", index: 0)[0], session: session, list: list, context: context)
        }
        let reopened = try AppPersistence.open(url: url), context = reopened.mainContext
        let restored = try XCTUnwrap(SessionService.active(context: context))
        XCTAssertEqual(restored.id, id); XCTAssertEqual(restored.listID, listID); XCTAssertEqual(restored.game, "Pokémon")
        XCTAssertEqual(restored.lastConsumedRecognitionRef, MockScannerProvider.samples(game: "Pokémon", index: 0)[0].identity.productID)
        XCTAssertEqual(try SessionService.list(for: restored, context: context)?.quantity, 1)
        XCTAssertEqual(try context.fetchCount(FetchDescriptor<CardList>()), 1)
    }
    func testOfferPercentagesQuantitiesAndPerCopyOverrides() async {
        let lines = [OfferLine(price: 100, quantity: 2), OfferLine(price: 10, quantity: 3, cashOverride: 1, tradeOverride: 2, maximumOverride: 3)]
        let totals = OfferCalculator.calculate(lines, rates: OfferRates())
        XCTAssertEqual(totals.market, 230); XCTAssertEqual(totals.cash, 143)
        XCTAssertEqual(totals.trade, 166); XCTAssertEqual(totals.maximum, 159)
        XCTAssertEqual(totals.quantity, 5); XCTAssertEqual(totals.grossCashSpread, 87)
    }
    func testUnpricedCopiesExcludedEvenWithOfferOverridesAndZeroIsKnown() async {
        let lines = [OfferLine(price: nil, quantity: 4, cashOverride: 3), OfferLine(price: 0, quantity: 2)]
        let totals = OfferCalculator.calculate(lines, rates: OfferRates())
        XCTAssertEqual(totals.unpricedQuantity, 4); XCTAssertEqual(totals.quantity, 6)
        XCTAssertEqual(totals.market, 0); XCTAssertEqual(totals.cash, 0)
    }
    func testOfferOverrideFeedbackExplainsUnpricedValuesAndTreatsZeroAsKnown() {
        XCTAssertNil(OfferOverrideFeedback.badge(hasOverrides: false, marketPrice: nil))
        XCTAssertNil(OfferOverrideFeedback.explanation(hasOverrides: false, marketPrice: nil))
        XCTAssertEqual(OfferOverrideFeedback.badge(hasOverrides: true, marketPrice: nil), "Not included")
        XCTAssertNotNil(OfferOverrideFeedback.explanation(hasOverrides: true, marketPrice: nil))
        XCTAssertEqual(OfferOverrideFeedback.badge(hasOverrides: true, marketPrice: 0), "Applied")
        XCTAssertNil(OfferOverrideFeedback.explanation(hasOverrides: true, marketPrice: 0))
        XCTAssertEqual(OfferOverrideFeedback.badge(hasOverrides: true, marketPrice: .nan), "Not included")
        XCTAssertEqual(OfferOverrideFeedback.badge(hasOverrides: true, marketPrice: -1), "Not included")
    }
    func testNewOfferOverrideEditsAreCompatibleWithCheckoutCentPrecision() {
        for text in ["0", "0.00", "1.", "1.2", "1.25", "999999999.99", " 12.50 "] {
            XCTAssertNotNil(OfferOverrideInput.parse(text), text)
            XCTAssertEqual(OfferOverrideInput.parse(text), CustomOfferAmount.parse(text), text)
            XCTAssertTrue(OfferOverrideInput.isValidEdit(text, preserving: nil), text)
        }
        for text in ["0.001", "1.230000", "1.123456", "-1", "NaN", "1e3", "1000000000", "1,000", "$3"] {
            XCTAssertNil(OfferOverrideInput.parse(text), text)
            XCTAssertFalse(OfferOverrideInput.isValidEdit(text, preserving: nil), text)
            XCTAssertNil(OfferOverrideInput.storedText(text, preserving: nil), text)
        }
        XCTAssertTrue(OfferOverrideInput.isValidEdit("  ", preserving: "1.234567"))
        XCTAssertNil(OfferOverrideInput.storedText("  ", preserving: "1.234567"))
        XCTAssertEqual(OfferOverrideInput.storedText(" 12.50 ", preserving: nil), "12.5")
    }
    func testUntouchedLegacyOfferOverrideIsKeptWithoutRounding() {
        let original = "0.123456"
        XCTAssertTrue(OfferOverrideInput.isValidEdit(original, preserving: original))
        XCTAssertEqual(OfferOverrideInput.storedText(original, preserving: original), original)
        XCTAssertFalse(OfferOverrideInput.isValidEdit("0.123457", preserving: original))
        XCTAssertTrue(OfferOverrideInput.isValidEdit("0.13", preserving: original))
        XCTAssertEqual(OfferOverrideInput.storedText("0.13", preserving: original), "0.13")
        // Editing another field must not turn a saved fraction into a new
        // rounded offer; an explicit replacement still uses checkout precision.
        XCTAssertEqual(MoneyInput.parse(original), Decimal(string: original))
    }
    func testOfferHeadlinesDistinguishUnknownPricesKnownZeroAndExplicitAmounts() {
        let unknown = OfferCalculator.calculate([OfferLine(price: nil, quantity: 2)], rates: OfferRates())
        XCTAssertTrue(OfferValuePresentation.hasOnlyUnpriced(unknown))
        XCTAssertNil(OfferValuePresentation.amount(unknown.market, totals: unknown))
        XCTAssertEqual(OfferValuePresentation.text(unknown.cash, totals: unknown), "Unavailable")
        XCTAssertEqual(OfferValuePresentation.marketCaption(unknown), "2 cards • prices unavailable")
        XCTAssertEqual(OfferValuePresentation.amount(15, totals: unknown, hasExplicitValue: true), 15)

        let zero = OfferCalculator.calculate([OfferLine(price: 0, quantity: 2)], rates: OfferRates())
        XCTAssertFalse(OfferValuePresentation.hasOnlyUnpriced(zero))
        XCTAssertEqual(OfferValuePresentation.amount(zero.market, totals: zero), 0)
        XCTAssertEqual(OfferValuePresentation.text(zero.cash, totals: zero), Decimal.zero.money)

        let partial = OfferCalculator.calculate([OfferLine(price: 0, quantity: 1), OfferLine(price: nil, quantity: 2)], rates: OfferRates())
        XCTAssertFalse(OfferValuePresentation.hasOnlyUnpriced(partial))
        XCTAssertEqual(OfferValuePresentation.marketCaption(partial), "1 of 3 cards priced")
        XCTAssertEqual(OfferValuePresentation.amount(partial.market, totals: partial), 0)
    }
    func testOfferCurrencyRoundingAndNumericInputValidation() async {
        let totals = OfferCalculator.calculate([OfferLine(price: Decimal(string: "0.05"), quantity: 3)], rates: OfferRates())
        XCTAssertEqual(totals.cash, Decimal(string: "0.11"))
        XCTAssertEqual(totals.trade, Decimal(string: "0.12"))
        XCTAssertEqual(totals.maximum, Decimal(string: "0.11"))
        XCTAssertNil(MoneyInput.parse("10abc")); XCTAssertNil(MoneyInput.parse("-2")); XCTAssertNil(MoneyInput.parse("NaN"))
        XCTAssertFalse(OfferRates(cash: 101).isValid)
    }
    func testGlobalDefaultsDoNotRewriteSessionsOrSavedEstimates() async throws {
        let suite = "BatchTests." + UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        defaults.set(65, forKey: "pricingPercentage")
        let container = try store(), context = container.mainContext
        let batch = try SessionService.start(game: "Pokémon", context: context, defaults: defaults)
        let list = try XCTUnwrap(SessionService.list(for: batch, context: context))
        XCTAssertEqual(batch.rates.cash, 65); XCTAssertEqual(defaults.string(forKey: "defaultGame"), "Pokémon")
        try SessionService.add(MockScannerProvider.samples(game: "Pokémon", index: 0)[0], session: batch, list: list, context: context)
        try SessionService.saveOffer(batch, list: list, context: context)
        let original = try XCTUnwrap(batch.savedOffers().first)
        defaults.set(50, forKey: "cashPercentage")
        list.cards[0].quantity = 10; batch.setRates(OfferRates(cash: 60)); try context.save()
        let saved = try XCTUnwrap(batch.savedOffers().first)
        XCTAssertEqual(saved.totals, original.totals); XCTAssertEqual(saved.rates.cash, 65)
        XCTAssertEqual(saved.lines[0].quantity, 1); XCTAssertEqual(batch.rates.cash, 60)
    }
    func testLegacyUnversionedStoreMigrationPreservesDataWithoutCreatingBatch() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let url = directory.appendingPathComponent("legacy.store")
        defer { try? FileManager.default.removeItem(at: directory) }
        let listID: UUID, historyID: UUID
        do {
            // No versioned container/plan: reproduces the original app's unversioned store.
            let schema = Schema(ScannerSchemaV1.models)
            let config = ModelConfiguration("default", schema: schema, url: url, cloudKitDatabase: .none)
            let container = try ModelContainer(for: schema, configurations: [config]), context = container.mainContext
            let list = ScannerSchemaV1.CardList(name: "Legacy list"); listID = list.id; context.insert(list)
            let data = try JSONEncoder().encode(MockScannerProvider.samples(game: "Pokémon", index: 0)[0])
            let card = ScannerSchemaV1.InventoryCard(data: data, quantity: 3); context.insert(card); list.cards.append(card)
            let history = ScannerSchemaV1.ScanSession(listName: "Legacy list"); historyID = history.id
            history.addedQuantity = 3; history.knownValueText = "3.75"; context.insert(history); try context.save()
        }
        let migrated = try AppPersistence.open(url: url), context = migrated.mainContext
        let lists = try context.fetch(FetchDescriptor<CardList>()), history = try context.fetch(FetchDescriptor<ScanSession>())
        XCTAssertEqual(lists.count, 1); XCTAssertEqual(lists[0].id, listID); XCTAssertEqual(lists[0].quantity, 3)
        XCTAssertEqual(history.count, 1); XCTAssertEqual(history[0].id, historyID); XCTAssertEqual(history[0].knownValue, Decimal(string: "3.75"))
        XCTAssertNil(history[0].listID); XCTAssertFalse(history[0].isActive)
        XCTAssertNil(try SessionService.active(context: context))
        XCTAssertNil(lists[0].cards[0].cashOverrideText)
        XCTAssertNil(lists[0].cards[0].inventoryLocation)
    }
    func testDeletingLinkedListPreservesSessionRecordAndClearsActiveState() async throws {
        let container = try store(), context = container.mainContext
        let batch = try SessionService.start(game: "Pokémon", context: context)
        let list = try XCTUnwrap(SessionService.list(for: batch, context: context))
        let card = MockScannerProvider.samples(game: "Pokémon", index: 0)[0]
        try SessionService.add(card, session: batch, list: list, context: context)
        try SessionService.add(card, session: batch, list: list, context: context)
        try SessionService.saveOffer(batch, list: list, context: context, customCashOffer: 5)
        let savedOffers = batch.savedOffersData
        try SessionService.deleteList(list, context: context)
        XCTAssertNil(batch.listID); XCTAssertFalse(batch.isActive)
        XCTAssertEqual(batch.addedQuantity, 2); XCTAssertNotNil(batch.completedAt)
        XCTAssertEqual(batch.savedOffersData, savedOffers)
        XCTAssertEqual(try batch.savedOffers().first?.lines.count, 2)
        XCTAssertEqual(try context.fetchCount(FetchDescriptor<CardList>()), 0)
        XCTAssertEqual(try context.fetchCount(FetchDescriptor<InventoryCard>()), 0)
        XCTAssertEqual(try context.fetchCount(FetchDescriptor<ScanSession>()), 1)
        XCTAssertNil(try SessionService.active(context: context))
    }
    func testDeletingSavedListStaysDeletedAfterReopeningWithoutChangingOtherListOrOffers() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let url = directory.appendingPathComponent("delete.store")
        func write() throws -> (listID: UUID, batchID: UUID, offers: Data, otherListID: UUID, otherBatchID: UUID) {
            let container = try AppPersistence.open(url: url), context = container.mainContext
            let batch = try SessionService.start(game: "Pokémon", context: context)
            let list = try XCTUnwrap(SessionService.list(for: batch, context: context))
            list.name = "Delete this list"
            var card = MockScannerProvider.samples(game: "Pokémon", index: 0)[0]; card.marketPrice = 20
            try SessionService.add(card, session: batch, list: list, context: context)
            try SessionService.add(card, session: batch, list: list, context: context)
            try SessionService.saveOffer(batch, list: list, context: context, customCashOffer: 25)
            let offers = try XCTUnwrap(batch.savedOffersData)
            try SessionService.finish(batch, context: context)
            let other = try SessionService.start(game: "Pokémon", context: context)
            let otherList = try XCTUnwrap(SessionService.list(for: other, context: context))
            otherList.name = "Keep this list"
            try SessionService.add(card, session: other, list: otherList, context: context)
            return (list.id, batch.id, offers, otherList.id, other.id)
        }
        let expected = try write()
        func delete() throws {
            let container = try AppPersistence.open(url: url), context = container.mainContext
            let list = try XCTUnwrap(context.fetch(FetchDescriptor<CardList>()).first { $0.id == expected.listID })
            XCTAssertEqual(list.quantity, 2)
            try SessionService.deleteList(list, context: context)
            XCTAssertEqual(try context.fetchCount(FetchDescriptor<CardList>()), 1)
            XCTAssertEqual(try context.fetchCount(FetchDescriptor<InventoryCard>()), 1)
        }
        try delete()
        let reopened = try AppPersistence.open(url: url), context = reopened.mainContext
        let lists = try context.fetch(FetchDescriptor<CardList>())
        XCTAssertEqual(lists.count, 1); XCTAssertEqual(lists.first?.id, expected.otherListID)
        XCTAssertEqual(lists.first?.name, "Keep this list"); XCTAssertEqual(lists.first?.quantity, 1)
        XCTAssertEqual(try context.fetchCount(FetchDescriptor<InventoryCard>()), 1)
        let history = try context.fetch(FetchDescriptor<ScanSession>())
        XCTAssertEqual(history.count, 2)
        let deleted = try XCTUnwrap(history.first { $0.id == expected.batchID })
        XCTAssertNil(deleted.listID); XCTAssertFalse(deleted.isActive)
        XCTAssertEqual(deleted.listName, "Delete this list"); XCTAssertEqual(deleted.addedQuantity, 2)
        XCTAssertEqual(deleted.knownValue, 40); XCTAssertEqual(deleted.savedOffersData, expected.offers)
        let saved = try XCTUnwrap(deleted.savedOffers().first)
        XCTAssertEqual(saved.lines.count, 2); XCTAssertEqual(saved.totals.market, 40)
        XCTAssertEqual(saved.customCashOffer, 25)
        XCTAssertEqual(try SessionService.active(context: context)?.id, expected.otherBatchID)
    }

    func testReviewIgnoresNewFramesAndKeepsCondition() async throws {
        let model = ScannerViewModel(provider: TestScannerProvider(), pricing: TestMarketPricing())
        let cards = MockScannerProvider.samples(game: "Pokémon", index: 0)
        let first = ScanResult(id: UUID(), candidates: cards, accepted: true, same: false)
        model.receive(first)
        XCTAssertEqual(model.selected?.identity.condition, "Near Mint")
        model.changeCondition("Lightly Played")
        model.receive(ScanResult(id: UUID(), candidates: Array(cards.reversed()), accepted: true, same: false))
        model.receive(ScanResult(id: UUID(), candidates: [], accepted: false, same: true, visible: false))
        XCTAssertEqual(model.result?.id, first.id)
        XCTAssertEqual(model.selected?.identity.condition, "Lightly Played")
        for _ in 0..<50 { if !model.priceLoading { break }; await Task.yield() }
        XCTAssertEqual(model.selected?.marketPrice, 2)
    }
    func testSaveFailureKeepsReviewAndRetryAddsOnlyOnce() async throws {
        let container = try store(), context = container.mainContext
        let session = try SessionService.start(game: "Pokémon", context: context)
        let list = try XCTUnwrap(SessionService.list(for: session, context: context))
        try SessionService.saveOffer(session, list: list, context: context)
        let savedOffers = session.savedOffersData
        let pendingList = CardList(name: "Keep this pending list")
        context.insert(pendingList)
        let pendingID = pendingList.id
        var fail = true
        let model = ScannerViewModel(provider: TestScannerProvider(), pricing: TestMarketPricing(), saveCard: { card, session, list, context, ref, location in
            if fail {
                try CardListService.add(card, to: list, context: context, inventoryLocation: location)
                session.record(card)
                throw NSError(domain: "TestSave", code: 1)
            }
            try SessionService.add(card, session: session, list: list, context: context, recognitionRef: ref, inventoryLocation: location)
        })
        model.start(game: "Pokémon", list: list, context: context, session: session)
        let scan = ScanResult(id: UUID(), candidates: MockScannerProvider.samples(game: "Pokémon", index: 0), accepted: true, same: false)
        model.receive(scan)
        for _ in 0..<50 { if !model.priceLoading { break }; await Task.yield() }
        model.addSelected(list: list, context: context)
        XCTAssertNotNil(model.error); XCTAssertNotNil(model.selected)
        XCTAssertEqual(list.quantity, 0); XCTAssertNil(session.lastConsumedRecognitionRef)
        XCTAssertEqual(try context.fetchCount(FetchDescriptor<InventoryCard>()), 0)
        XCTAssertEqual(session.addedQuantity, 0); XCTAssertEqual(session.knownValue, 0)
        XCTAssertEqual(session.unpricedQuantity, 0); XCTAssertEqual(session.savedOffersData, savedOffers)
        XCTAssertTrue(try context.fetch(FetchDescriptor<CardList>()).contains { $0.id == pendingID })
        XCTAssertEqual(try ModelContext(container).fetchCount(FetchDescriptor<CardList>()), 1,
                       "The unrelated list remains staged until a successful save")
        fail = false
        model.addSelected(list: list, context: context)
        XCTAssertNil(model.selected); XCTAssertEqual(list.quantity, 1)
        XCTAssertEqual(try context.fetchCount(FetchDescriptor<InventoryCard>()), 1)
        XCTAssertEqual(session.addedQuantity, 1); XCTAssertEqual(session.savedOffersData, savedOffers)
        let reopened = ModelContext(container)
        XCTAssertEqual(try reopened.fetch(FetchDescriptor<CardList>()).first { $0.id == pendingID }?.name,
                       "Keep this pending list")
        model.addSelected(list: list, context: context)
        model.receive(scan)
        XCTAssertEqual(list.quantity, 1); XCTAssertNil(model.selected)
        model.scanNextCard(); model.receive(scan)
        XCTAssertNotNil(model.selected, "An intentional next-card action allows an identical copy")
        model.stop()
    }
    func testOnlinePriceUsesExactPrintingLanguageAndCondition() async throws {
        var card = MockScannerProvider.samples(game: "Pokémon", index: 0)[0]
        card.identity.productID = "p:123"
        let data = Data(#"{"items":{"p:123":{"printings":[{"key":"Normal","label":"Normal","market_price":99,"quotes":{"English|Near Mint":{"market_price":5,"sku_id":10},"English|Lightly Played":{"market_price":2,"sku_id":"11"}}}]}}}"#.utf8)
        XCTAssertEqual(try OnlineMarketPricing.parse(data, for: card), MarketQuote(marketPrice: 5, skuID: "10"))
        card.identity.condition = "Lightly Played"
        XCTAssertEqual(try OnlineMarketPricing.parse(data, for: card), MarketQuote(marketPrice: 2, skuID: "11"))
        card.identity.condition = "Damaged"
        XCTAssertNil(try OnlineMarketPricing.parse(data, for: card))
        card.identity.condition = "Near Mint"; card.identity.printing = "Holofoil"
        XCTAssertNil(try OnlineMarketPricing.parse(data, for: card))
    }
    func testDuplicateScanOrderSurvivesStoreReopenAndCSV() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let url = directory.appendingPathComponent("order.store")
        let cards = MockScannerProvider.samples(game: "Pokémon", index: 0)
        let expected = [cards[0], cards[1], cards[0]]
        do {
            let container = try AppPersistence.open(url: url), context = container.mainContext
            let session = try SessionService.start(game: "Pokémon", context: context)
            let list = try XCTUnwrap(SessionService.list(for: session, context: context))
            for card in expected { try SessionService.add(card, session: session, list: list, context: context) }
        }
        let container = try AppPersistence.open(url: url), context = container.mainContext
        let list = try XCTUnwrap(context.fetch(FetchDescriptor<CardList>()).first)
        XCTAssertEqual(list.orderedCards.map { $0.snapshot.identity }, expected.map(\.identity))
        XCTAssertEqual(list.orderedCards.map(\.quantity), [1, 1, 1])
        let csv = CSVExportService.render(list.orderedCards.map { ExportRow(card: $0.snapshot, quantity: $0.quantity) })
        XCTAssertEqual(csv.components(separatedBy: "\r\n").filter { !$0.isEmpty }.count, 4)
    }
    func testCompletedSessionCanContinueWithoutReplacingList() async throws {
        let container = try store(), context = container.mainContext
        let original = try SessionService.start(game: "Pokémon", context: context)
        let list = try XCTUnwrap(SessionService.list(for: original, context: context))
        try SessionService.finish(original, context: context)
        let other = try SessionService.start(game: "Magic: The Gathering", context: context)
        XCTAssertThrowsError(try SessionService.resume(original, context: context))
        XCTAssertTrue(other.isActive)
        try SessionService.resume(original, context: context, finishingOtherSession: true)
        XCTAssertTrue(original.isActive); XCTAssertFalse(other.isActive)
        XCTAssertEqual(original.listID, list.id)
    }

    func testEditingToSameIdentityNeverMergesAndKeepsScanOrder() async throws {
        let container = try store(), context = container.mainContext
        let list = CardList(name: "Order"); context.insert(list)
        let cards = MockScannerProvider.samples(game: "Pokémon", index: 0)
        for card in [cards[0], cards[1], cards[0]] { try CardListService.add(card, to: list, context: context) }
        try context.save()
        let ids = list.orderedCards.map(\.id), dates = list.orderedCards.map(\.addedAt)
        try CardListService.edit(list.orderedCards[1], card: cards[0], quantity: 1,
                                 cashOverride: nil, tradeOverride: nil, maximumOverride: nil, context: context)
        XCTAssertEqual(list.orderedCards.map(\.id), ids)
        XCTAssertEqual(list.orderedCards.map(\.addedAt), dates)
        XCTAssertEqual(list.orderedCards.map(\.quantity), [1, 1, 1])
        XCTAssertEqual(list.orderedCards.map { $0.snapshot.identity.productID }, Array(repeating: cards[0].identity.productID, count: 3))
    }
    func testContinueStandaloneAndCompletedListPreservesOffersAndLegacyQuantity() async throws {
        let container = try store(), context = container.mainContext
        let list = CardList(name: "Legacy quantity"); context.insert(list)
        let card = MockScannerProvider.samples(game: "Pokémon", index: 0)[0]
        let legacy = try InventoryCard(card: card, quantity: 7); context.insert(legacy); list.cards.append(legacy)
        try context.save()
        let session = try SessionService.continueList(list, game: "Pokémon", context: context)
        try SessionService.saveOffer(session, list: list, context: context)
        let saved = session.savedOffersData, listID = list.id, sessionID = session.id
        try SessionService.finish(session, context: context)
        let other = try SessionService.start(game: "Pokémon", context: context)
        XCTAssertThrowsError(try SessionService.continueList(list, game: "Pokémon", context: context))
        let resumed = try SessionService.continueList(list, game: "Pokémon", context: context, finishingOtherSession: true)
        XCTAssertEqual(resumed.id, sessionID); XCTAssertEqual(resumed.listID, listID)
        XCTAssertEqual(resumed.savedOffersData, saved); XCTAssertFalse(other.isActive)
        try SessionService.add(card, session: resumed, list: list, context: context)
        XCTAssertEqual(list.orderedCards.map(\.quantity), [7, 1])
        XCTAssertEqual(list.orderedCards[0].id, legacy.id)
    }
    func testKnownZeroQuoteAndUnavailableConditionDoNotReuseNM() async throws {
        var card = MockScannerProvider.samples(game: "Pokémon", index: 0)[0]; card.identity.productID = "p:123"
        let data = Data(#"{"items":{"p:123":{"printings":[{"label":"Normal","quotes":{"English|Near Mint":{"market_price":10,"sku_id":100},"English|Damaged":{"market_price":0,"sku_id":101}}}]}}}"#.utf8)
        XCTAssertEqual(try OnlineMarketPricing.parse(data, for: card), MarketQuote(marketPrice: 10, skuID: "100"))
        card.identity.condition = "Damaged"
        XCTAssertEqual(try OnlineMarketPricing.parse(data, for: card), MarketQuote(marketPrice: 0, skuID: "101"))
        card.identity.condition = "Lightly Played"
        XCTAssertNil(try OnlineMarketPricing.parse(data, for: card))
    }
    func testLatePricingResponseCannotOverwriteNewerConditionOrDiscard() async throws {
        let pricing = ControlledPricing()
        let model = ScannerViewModel(provider: TestScannerProvider(), pricing: pricing)
        model.receive(ScanResult(id: UUID(), candidates: MockScannerProvider.samples(game: "Pokémon", index: 0), accepted: true, same: false))
        try await waitForRequests(1, pricing: pricing)
        model.changeCondition("Lightly Played")
        XCTAssertNil(model.selected?.marketPrice); XCTAssertNil(model.selected?.identity.skuID)
        try await waitForRequests(2, pricing: pricing)
        await pricing.resolve(1, with: MarketQuote(marketPrice: 2, skuID: "20"))
        for _ in 0..<100 { if !model.priceLoading { break }; await Task.yield() }
        XCTAssertEqual(model.selected?.marketPrice, 2); XCTAssertEqual(model.selected?.identity.skuID, "20")
        await pricing.resolve(0, with: MarketQuote(marketPrice: 10, skuID: "10"))
        for _ in 0..<10 { await Task.yield() }
        XCTAssertEqual(model.selected?.marketPrice, 2); XCTAssertEqual(model.selected?.identity.skuID, "20")
        model.refreshPrice(); try await waitForRequests(3, pricing: pricing)
        model.scanNextCard()
        await pricing.resolve(2, with: MarketQuote(marketPrice: 30, skuID: "30"))
        for _ in 0..<10 { await Task.yield() }
        XCTAssertNil(model.selected)
    }
    func testOneTapCandidateConfirmationIgnoresDoubleTapsAndOldQuotes() async throws {
        let container = try store(), context = container.mainContext
        let session = try SessionService.start(game: "Pokémon", context: context)
        let list = try XCTUnwrap(SessionService.list(for: session, context: context))
        let pricing = ControlledPricing()
        let model = ScannerViewModel(provider: TestScannerProvider(), pricing: pricing)
        model.start(game: "Pokémon", list: list, context: context, session: session)
        let cards = MockScannerProvider.samples(game: "Pokémon", index: 0)
        model.receive(ScanResult(id: UUID(), candidates: cards, accepted: false, same: false))
        try await waitForRequests(1, pricing: pricing)
        model.selectAndAdd(cards[1], list: list, context: context)
        model.selectAndAdd(cards[0], list: list, context: context)
        try await waitForRequests(2, pricing: pricing)
        XCTAssertTrue(model.selectionInProgress); XCTAssertEqual(list.quantity, 0)
        XCTAssertFalse(model.suspendForPricingConnection(), "Connection must not interrupt an explicit confirmation")
        await pricing.resolve(1, with: MarketQuote(marketPrice: 0, skuID: "22"))
        await waitForIdle(model)
        XCTAssertEqual(list.quantity, 1)
        XCTAssertEqual(list.orderedCards[0].snapshot.identity.productID, cards[1].identity.productID)
        XCTAssertEqual(list.orderedCards[0].snapshot.identity.condition, "Near Mint")
        XCTAssertEqual(list.orderedCards[0].snapshot.marketPrice, 0)
        XCTAssertEqual(list.orderedCards[0].snapshot.identity.skuID, "22")
        await pricing.resolve(0, with: MarketQuote(marketPrice: 999, skuID: "99"))
        for _ in 0..<10 { await Task.yield() }
        model.selectAndAdd(cards[1], list: list, context: context)
        XCTAssertEqual(list.quantity, 1); XCTAssertNil(model.selected)
        model.stop()
    }
    func testDiscardWhileConfirmingCannotSaveAfterLateQuote() async throws {
        let container = try store(), context = container.mainContext
        let session = try SessionService.start(game: "Pokémon", context: context)
        let list = try XCTUnwrap(SessionService.list(for: session, context: context))
        let pricing = ControlledPricing()
        let model = ScannerViewModel(provider: TestScannerProvider(), pricing: pricing)
        model.start(game: "Pokémon", list: list, context: context, session: session)
        let cards = MockScannerProvider.samples(game: "Pokémon", index: 0)
        model.receive(ScanResult(id: UUID(), candidates: cards, accepted: true, same: false))
        try await waitForRequests(1, pricing: pricing)
        model.selectAndAdd(cards[1], list: list, context: context)
        try await waitForRequests(2, pricing: pricing)
        model.scanNextCard()
        await pricing.resolve(1, with: MarketQuote(marketPrice: 2, skuID: "20"))
        await pricing.resolve(0, with: MarketQuote(marketPrice: 10, skuID: "10"))
        for _ in 0..<10 { await Task.yield() }
        XCTAssertEqual(list.quantity, 0); XCTAssertFalse(model.selectionInProgress)
        XCTAssertNil(model.selected); model.stop()
    }
    func testOneTapSaveFailureRetainsEditedPrintingAndConditionForRetry() async throws {
        let container = try store(), context = container.mainContext
        let session = try SessionService.start(game: "Pokémon", context: context)
        let list = try XCTUnwrap(SessionService.list(for: session, context: context))
        var fail = true
        let model = ScannerViewModel(provider: TestScannerProvider(), pricing: TestMarketPricing(), saveCard: { card, session, list, context, ref, location in
            if fail { throw CocoaError(.fileWriteOutOfSpace) }
            try SessionService.add(card, session: session, list: list, context: context, recognitionRef: ref, inventoryLocation: location)
        })
        model.start(game: "Pokémon", list: list, context: context, session: session)
        let cards = MockScannerProvider.samples(game: "Pokémon", index: 0)
        model.receive(ScanResult(id: UUID(), candidates: cards, accepted: true, same: false))
        model.changeCondition("Lightly Played"); model.changePrinting("Holofoil")
        await waitForIdle(model)
        model.selectAndAdd(cards[0], list: list, context: context)
        await waitForIdle(model)
        XCTAssertEqual(list.quantity, 0); XCTAssertNotNil(model.error)
        XCTAssertEqual(model.selected?.identity.printing, "Holofoil")
        XCTAssertEqual(model.selected?.identity.condition, "Lightly Played")
        XCTAssertFalse(model.selectionInProgress)
        fail = false
        model.selectAndAdd(cards[0], list: list, context: context)
        await waitForIdle(model)
        XCTAssertEqual(list.quantity, 1); XCTAssertNil(model.selected)
        XCTAssertEqual(list.orderedCards[0].snapshot.identity.printing, "Holofoil")
        XCTAssertEqual(list.orderedCards[0].snapshot.identity.condition, "Lightly Played")
        model.stop()
    }
    func testConfirmingEditedDraftWithReturnedSKUStillAddsItsFrozenProduct() async throws {
        let container = try store(), context = container.mainContext
        let session = try SessionService.start(game: "Pokémon", context: context)
        let list = try XCTUnwrap(SessionService.list(for: session, context: context))
        let model = ScannerViewModel(provider: TestScannerProvider(), pricing: TestMarketPricing())
        model.start(game: "Pokémon", list: list, context: context, session: session)
        let cards = MockScannerProvider.samples(game: "Pokémon", index: 0)
        model.receive(ScanResult(id: UUID(), candidates: cards, accepted: true, same: false))
        model.changeCondition("Lightly Played"); model.changePrinting("Holofoil")
        await waitForIdle(model)
        let edited = try XCTUnwrap(model.selected)
        XCTAssertNotEqual(edited.id, cards[0].id, "A valid draft changes identity after printing and SKU selection")
        var foreign = edited; foreign.identity.productID = "p:999999999"
        model.selectAndAdd(foreign, list: list, context: context)
        XCTAssertEqual(list.quantity, 0); XCTAssertEqual(model.selected, edited)

        model.selectAndAdd(edited, list: list, context: context)
        await waitForIdle(model)
        XCTAssertEqual(list.quantity, 1)
        let saved = try XCTUnwrap(list.orderedCards.first).snapshot
        XCTAssertEqual(saved.identity.productID, cards[0].identity.productID)
        XCTAssertEqual(saved.identity.printing, "Holofoil")
        XCTAssertEqual(saved.identity.condition, "Lightly Played")
        XCTAssertEqual(saved.identity.skuID, "10"); XCTAssertEqual(saved.marketPrice, 2)
        XCTAssertNil(model.selected); XCTAssertFalse(model.selectionInProgress)
        model.selectAndAdd(edited, list: list, context: context)
        XCTAssertEqual(list.quantity, 1, "A repeated confirmation cannot save the same result twice")
        model.stop()
    }
    func testNextAcceptedCardCanArriveWithoutHideWhileSavedFramesStayBlocked() async throws {
        let container = try store(), context = container.mainContext
        let session = try SessionService.start(game: "Pokémon", context: context)
        let list = try XCTUnwrap(SessionService.list(for: session, context: context))
        let model = ScannerViewModel(provider: TestScannerProvider(), pricing: TestMarketPricing())
        model.start(game: "Pokémon", list: list, context: context, session: session)
        let cards = MockScannerProvider.samples(game: "Pokémon", index: 0)
        let episode = UUID()
        model.receive(ScanResult(id: episode, candidates: [cards[0]], accepted: true, same: false))
        await waitForIdle(model)
        model.selectAndAdd(cards[0], list: list, context: context)
        await waitForIdle(model)
        XCTAssertEqual(list.quantity, 1); XCTAssertTrue(model.waitingForRemoval)

        model.receive(ScanResult(id: episode, candidates: [cards[0]], accepted: true, same: false))
        model.receive(ScanResult(id: UUID(), candidates: [cards[1]], accepted: true, same: true))
        var weakCard = cards[1]; weakCard.confidence = 49
        model.receive(ScanResult(id: UUID(), candidates: [weakCard], accepted: false, same: false))
        XCTAssertNil(model.selected); XCTAssertEqual(list.quantity, 1)
        // The stream buffers only its newest event, so an earlier hide can be
        // coalesced away before this fully settled different-card result arrives.
        model.receive(ScanResult(id: UUID(), candidates: [cards[1]], accepted: true, same: false))
        await waitForIdle(model)
        XCTAssertFalse(model.waitingForRemoval)
        XCTAssertEqual(model.selected?.identity.productID, cards[1].identity.productID)
        XCTAssertEqual(list.quantity, 1, "Recognizing the next card does not confirm it")
        model.selectAndAdd(cards[1], list: list, context: context)
        await waitForIdle(model)
        XCTAssertEqual(list.orderedCards.map { $0.snapshot.identity.productID }, [cards[0].identity.productID, cards[1].identity.productID])
        model.stop()
    }
    func testNextSettledTentativeCardIsReviewedAfterSaveWithoutManualReset() async throws {
        let container = try store(), context = container.mainContext
        let session = try SessionService.start(game: "Pokémon", context: context)
        let list = try XCTUnwrap(SessionService.list(for: session, context: context))
        let model = ScannerViewModel(provider: TestScannerProvider(), pricing: TestMarketPricing())
        model.start(game: "Pokémon", list: list, context: context, session: session)
        defer { model.stop() }
        let cards = MockScannerProvider.samples(game: "Pokémon", index: 0)
        model.receive(ScanResult(id: UUID(), candidates: [cards[0]], accepted: true, same: false))
        await waitForIdle(model)
        model.selectAndAdd(cards[0], list: list, context: context)
        await waitForIdle(model)
        XCTAssertTrue(model.waitingForRemoval)
        // The bridge applies its ordinary longer settling gate to this guess.
        model.receive(ScanResult(id: UUID(), candidates: [cards[1]], accepted: false, same: false))
        await waitForIdle(model)
        XCTAssertFalse(model.waitingForRemoval)
        XCTAssertEqual(model.selected?.identity.productID, cards[1].identity.productID)
        XCTAssertEqual(model.selected?.identity.condition, "Near Mint")
        XCTAssertEqual(list.quantity, 1, "A next-card review still needs explicit confirmation")
    }
    func testSameArtNewEpisodeAfterVerifiedRemovalSurvivesCoalescedHide() async throws {
        let container = try store(), context = container.mainContext
        let session = try SessionService.start(game: "Pokémon", context: context)
        let list = try XCTUnwrap(SessionService.list(for: session, context: context))
        let model = ScannerViewModel(provider: TestScannerProvider(), pricing: TestMarketPricing())
        model.start(game: "Pokémon", list: list, context: context, session: session)
        defer { model.stop() }
        let candidate = TCGBridgeCandidate(ref: "p:123", name: "Same art", number: "1", set: "Demo", confidence: 96,
            printing: "Normal", skuID: "10", marketPrice: 2,
            printings: [CardPrinting(label: "Normal", skuID: "10", marketPrice: 2)], requiresPrintingSelection: false)
        var normalizer = TCGBridgeNormalizer()
        let wire = TCGBridgeEnvelope(nonce: "n", kind: "scan", same: false, accepted: true, confidence: 96, candidates: [candidate])
        let first = try XCTUnwrap(normalizer.receive(wire, game: "Pokémon"))
        model.receive(first); await waitForIdle(model)
        model.selectAndAdd(first.candidates[0], list: list, context: context)
        await waitForIdle(model)
        let repeated = try XCTUnwrap(normalizer.receive(wire, game: "Pokémon"))
        XCTAssertEqual(repeated.id, first.id)
        model.receive(repeated)
        XCTAssertNil(model.selected, "Full repeated frames are not another physical copy")
        // The provider consumes hide, but its newest-only stream replaces it
        // with the following scan before the native consumer is scheduled.
        _ = try normalizer.receive(TCGBridgeEnvelope(nonce: "n", kind: "hide"), game: "Pokémon")
        let next = try XCTUnwrap(normalizer.receive(wire, game: "Pokémon"))
        XCTAssertNotEqual(next.id, first.id)
        model.receive(next); await waitForIdle(model)
        XCTAssertNotNil(model.selected)
        XCTAssertFalse(model.waitingForRemoval)
        XCTAssertEqual(list.quantity, 1)
        model.selectAndAdd(next.candidates[0], list: list, context: context)
        await waitForIdle(model)
        XCTAssertEqual(list.orderedCards.map(\.quantity), [1, 1])
        XCTAssertNotEqual(list.orderedCards[0].id, list.orderedCards[1].id)
    }
    func testAlternativePrintingDropdownKeepsConditionAndOnlyConfirmationSavesExactCapturedQuote() async throws {
        let container = try store(), context = container.mainContext
        let session = try SessionService.start(game: "Pokémon", context: context)
        let list = try XCTUnwrap(SessionService.list(for: session, context: context))
        let model = ScannerViewModel(provider: TestScannerProvider(), pricing: CapturedMarketPricing(data: try quickScanFixture()))
        model.start(game: "Pokémon", list: list, context: context, session: session)
        var cards = Array(MockScannerProvider.samples(game: "Pokémon", index: 0).prefix(2))
        cards[0].identity.productID = "p:87727"; cards[0].name = "Nidoran M"
        cards[1].identity.productID = "p:87718"; cards[1].name = "Nidoran F"
        cards[1].set = "Mysterious Treasures"; cards[1].number = "91/123"
        cards[1].printings = ["Normal"]
        model.receive(ScanResult(id: UUID(), candidates: cards, accepted: false, same: false))
        await waitForIdle(model)
        model.changeCondition("Lightly Played")
        await waitForIdle(model)
        model.changePrinting("Reverse Holofoil", for: cards[1])
        XCTAssertNil(model.selected?.marketPrice); XCTAssertNil(model.selected?.identity.skuID)
        XCTAssertEqual(list.quantity, 0, "Dropdown edits are a draft, never confirmation")
        await waitForIdle(model)
        XCTAssertEqual(model.selected?.identity.productID, "p:87718")
        XCTAssertEqual(model.selected?.identity.condition, "Lightly Played")
        XCTAssertEqual(model.selected?.identity.printing, "Reverse Holofoil")
        XCTAssertEqual(model.selected?.marketPrice, Decimal(string: "1.74"))
        XCTAssertEqual(model.selected?.identity.skuID, "1261659")
        XCTAssertEqual(list.quantity, 0)

        model.selectAndAdd(cards[1], list: list, context: context)
        await waitForIdle(model)
        XCTAssertEqual(list.quantity, 1)
        let saved = try XCTUnwrap(list.orderedCards.first).snapshot
        XCTAssertEqual(saved.identity.productID, "p:87718")
        XCTAssertEqual(saved.identity.condition, "Lightly Played")
        XCTAssertEqual(saved.identity.printing, "Reverse Holofoil")
        XCTAssertEqual(saved.marketPrice, Decimal(string: "1.74"))
        XCTAssertEqual(saved.identity.skuID, "1261659")
        XCTAssertNil(model.selected)
        model.stop()
    }
    func testFirstCatalogLookupPopulatesAlternativePrintingMenuWithoutChangingFrozenCandidates() async throws {
        let data = try quickScanFixture()
        let pricing = OnlineMarketPricing(load: { _ in (status: 200, data: data) })
        let model = ScannerViewModel(provider: TestScannerProvider(), pricing: pricing)
        var cards = Array(MockScannerProvider.samples(game: "Pokémon", index: 0).prefix(2))
        cards[0].identity.productID = "p:87727"; cards[0].name = "Nidoran M"
        cards[1].identity.productID = "p:87718"; cards[1].name = "Nidoran F"
        cards[1].printings = ["Normal"]
        let scan = ScanResult(id: UUID(), candidates: cards, accepted: false, same: false)
        model.receive(scan)
        await waitForIdle(model)

        XCTAssertEqual(Set(model.printings(for: cards[1])), Set(["Normal", "Reverse Holofoil"]),
            "The first batch response supplies every candidate's printing options")
        XCTAssertEqual(model.selected?.identity.productID, cards[0].identity.productID,
            "Loading an alternative's options must not choose or confirm it")
        XCTAssertEqual(model.selected?.identity.printing, "Normal")
        XCTAssertEqual(model.result?.id, scan.id)
        XCTAssertEqual(model.result?.candidates, cards, "The recognized candidate snapshot and order stay frozen")
        XCTAssertFalse(model.selectionInProgress)
        XCTAssertFalse(model.saving)
        XCTAssertNotNil(model.selected)
        model.scanNextCard()
    }
    func testAlternativePrintingDropdownRequestsOneQuoteAndIgnoresInvalidChoices() async throws {
        let pricing = ControlledPricing()
        let model = ScannerViewModel(provider: TestScannerProvider(), pricing: pricing)
        let cards = MockScannerProvider.samples(game: "Pokémon", index: 0)
        model.receive(ScanResult(id: UUID(), candidates: cards, accepted: false, same: false))
        try await waitForRequests(1, pricing: pricing)
        await pricing.resolve(0, with: MarketQuote(marketPrice: 10, skuID: "10"))
        await waitForIdle(model)
        model.changeCondition("Lightly Played")
        try await waitForRequests(2, pricing: pricing)
        await pricing.resolve(1, with: MarketQuote(marketPrice: 2, skuID: "20"))
        await waitForIdle(model)

        model.changePrinting("Reverse Holofoil", for: cards[1])
        XCTAssertNil(model.selected?.marketPrice); XCTAssertNil(model.selected?.identity.skuID)
        XCTAssertEqual(model.selected?.identity.condition, "Lightly Played")
        try await waitForRequests(3, pricing: pricing)
        let draft = try XCTUnwrap(model.selected)
        model.changePrinting("Unsupported Finish", for: cards[1])
        var foreign = cards[1]; foreign.identity.productID = "p:999999999"
        model.changePrinting("Normal", for: foreign)
        XCTAssertEqual(model.selected, draft, "Invalid menu choices cannot replace the frozen candidate draft")
        await pricing.resolve(2, with: MarketQuote(marketPrice: 0, skuID: "30"))
        await waitForIdle(model)
        let requests = await pricing.count
        XCTAssertEqual(requests, 3, "Changing the alternative printing requests its quote once")
        XCTAssertEqual(model.selected?.identity.productID, cards[1].identity.productID)
        XCTAssertEqual(model.selected?.identity.printing, "Reverse Holofoil")
        XCTAssertEqual(model.selected?.identity.condition, "Lightly Played")
        XCTAssertEqual(model.selected?.marketPrice, 0)
        XCTAssertEqual(model.selected?.identity.skuID, "30")
        model.scanNextCard()
    }
    func testPricingFailureDoesNotBlockExplicitCandidateSave() async throws {
        let container = try store(), context = container.mainContext
        let session = try SessionService.start(game: "Pokémon", context: context)
        let list = try XCTUnwrap(SessionService.list(for: session, context: context))
        let model = ScannerViewModel(provider: TestScannerProvider(), pricing: FailingMarketPricing())
        model.start(game: "Pokémon", list: list, context: context, session: session)
        let cards = MockScannerProvider.samples(game: "Pokémon", index: 0)
        model.receive(ScanResult(id: UUID(), candidates: cards, accepted: true, same: false))
        model.selectAndAdd(cards[1], list: list, context: context)
        await waitForIdle(model)
        XCTAssertEqual(list.quantity, 1)
        XCTAssertNil(list.orderedCards[0].snapshot.marketPrice)
        XCTAssertNil(list.orderedCards[0].snapshot.identity.skuID)
        XCTAssertNil(model.selected); XCTAssertFalse(model.selectionInProgress)
        model.stop()
    }
    func testUnresponsivePricingHasDeadlineAndCannotChangeSavedCardLater() async throws {
        let container = try store(), context = container.mainContext
        let session = try SessionService.start(game: "Pokémon", context: context)
        let list = try XCTUnwrap(SessionService.list(for: session, context: context))
        let pricing = ControlledPricing()
        let model = ScannerViewModel(provider: TestScannerProvider(), pricing: pricing, confirmationTimeout: .milliseconds(30))
        model.start(game: "Pokémon", list: list, context: context, session: session)
        let cards = MockScannerProvider.samples(game: "Pokémon", index: 0)
        model.receive(ScanResult(id: UUID(), candidates: cards, accepted: true, same: false))
        try await waitForRequests(1, pricing: pricing)
        model.selectAndAdd(cards[1], list: list, context: context)
        try await waitForRequests(2, pricing: pricing)
        await waitForIdle(model)
        XCTAssertEqual(list.quantity, 1); XCTAssertNil(list.orderedCards[0].snapshot.marketPrice)
        await pricing.resolve(1, with: MarketQuote(marketPrice: 999, skuID: "99"))
        await pricing.resolve(0, with: MarketQuote(marketPrice: 999, skuID: "99"))
        for _ in 0..<10 { await Task.yield() }
        XCTAssertEqual(list.quantity, 1); XCTAssertNil(list.orderedCards[0].snapshot.marketPrice)
        model.stop()
    }
    private func quickScanFixture() throws -> Data {
        let url = try XCTUnwrap(Bundle(for: CardShowScannerTests.self).url(forResource: "quickscan-detail", withExtension: "json", subdirectory: "Fixtures"))
        return try Data(contentsOf: url)
    }
    func testCapturedQuickScanNidoranUsesExactConditionAndPrintingQuotes() async throws {
        let data = try quickScanFixture()
        var card = MockScannerProvider.samples(game: "Pokémon", index: 0)[0]
        card.identity.productID = "p:87718"; card.identity.printing = "Normal"
        XCTAssertEqual(try OnlineMarketPricing.parse(data, for: card), MarketQuote(marketPrice: Decimal(string: "0.28"), skuID: "1193687"))
        card.identity.condition = "Lightly Played"
        XCTAssertEqual(try OnlineMarketPricing.parse(data, for: card), MarketQuote(marketPrice: Decimal(string: "0.27"), skuID: "1201033"))
        card.identity.printing = "Reverse Holofoil"; card.identity.condition = "Near Mint"
        XCTAssertEqual(try OnlineMarketPricing.parse(data, for: card), MarketQuote(marketPrice: Decimal(string: "1.84"), skuID: "1261658"))
    }
    func testCapturedMissingMarketNeverFallsBackToDirectLiveOrOtherPrices() async throws {
        let data = try quickScanFixture()
        var card = MockScannerProvider.samples(game: "Pokémon", index: 0)[0]
        card.identity.productID = "p:86027"; card.identity.printing = "Reverse Holofoil"
        XCTAssertNil(try OnlineMarketPricing.parse(data, for: card), "The newer captured batch does not include Haunter")
        // Haunter's missing NM market quote comes from the user's earlier example,
        // while the bundled HAR fixture contains a different five-card batch.
        let haunter = Data("""
        {"items":{"p:86027":{"market_price":5.97,"printings":[
          {"key":"Normal","quotes":{"English|Near Mint":{"sku_id":1191996,"market_price":5.97}}},
          {"key":"Reverse Holofoil","market_price":null,"direct_price":999.02,"quotes":{
            "English|Near Mint":{"sku_id":1262173,"direct_price":498.98,"gold_price":98.97,"gold2_price":98.99,"live_price":98.97},
            "English|Lightly Played":{"sku_id":1262174,"market_price":39.46}
          }}
        ]}}}
        """.utf8)
        XCTAssertEqual(try OnlineMarketPricing.parse(haunter, for: card), MarketQuote(marketPrice: nil, skuID: "1262173"))
        card.identity.productID = "p:87727"; card.identity.printing = "Normal"; card.identity.condition = "Damaged"
        XCTAssertEqual(try OnlineMarketPricing.parse(data, for: card), MarketQuote(marketPrice: nil, skuID: "1223080"))
        card.identity.printing = "Reverse Holofoil"; card.identity.condition = "Heavily Played"
        XCTAssertEqual(try OnlineMarketPricing.parse(data, for: card), MarketQuote(marketPrice: nil, skuID: "1260711"))
    }
    func testCapturedNidoranAlternativeSavesSelectedCardInsteadOfFirstGuess() async throws {
        let container = try store(), context = container.mainContext
        let session = try SessionService.start(game: "Pokémon", context: context)
        let list = try XCTUnwrap(SessionService.list(for: session, context: context))
        let model = ScannerViewModel(provider: TestScannerProvider(), pricing: CapturedMarketPricing(data: try quickScanFixture()))
        model.start(game: "Pokémon", list: list, context: context, session: session)
        var cards = Array(MockScannerProvider.samples(game: "Pokémon", index: 0).prefix(3))
        for (index, entry) in [("p:84922", "Drapion"), ("p:86027", "Haunter"), ("p:87718", "Nidoran F")].enumerated() {
            cards[index].identity.productID = entry.0; cards[index].name = entry.1
        }
        model.receive(ScanResult(id: UUID(), candidates: cards, accepted: true, same: false))
        XCTAssertEqual(list.quantity, 0)
        model.selectAndAdd(cards[2], list: list, context: context)
        await waitForIdle(model)
        XCTAssertEqual(list.quantity, 1)
        let saved = try XCTUnwrap(list.orderedCards.first).snapshot
        XCTAssertEqual(saved.identity.productID, "p:87718"); XCTAssertEqual(saved.name, "Nidoran F")
        XCTAssertEqual(saved.marketPrice, Decimal(string: "0.28")); XCTAssertEqual(saved.identity.skuID, "1193687")
        model.stop()
    }
    func testPublicPricingAccessFailureRetainsReviewAndRemainsActionable() async throws {
        XCTAssertThrowsError(try OnlineMarketPricing.validate(status: 401)) { error in
            XCTAssertEqual(error as? MarketPricingFailure, .accessRejected(401))
        }
        XCTAssertThrowsError(try OnlineMarketPricing.validate(status: 403))
        let model = ScannerViewModel(provider: TestScannerProvider(), pricing: RejectedPublicPricing())
        model.receive(ScanResult(id: UUID(), candidates: MockScannerProvider.samples(game: "Pokémon", index: 0), accepted: true, same: false))
        await waitForIdle(model)
        XCTAssertTrue(model.priceMessage?.contains("401") == true)
        XCTAssertFalse(model.priceMessage?.lowercased().contains("sign in") == true)
        XCTAssertTrue(model.priceConnectionRequired)
        XCTAssertNotNil(model.selected); XCTAssertNil(model.selected?.marketPrice)
        model.scanNextCard()
        XCTAssertFalse(model.priceConnectionRequired)
    }
    func testConnectionKeepsFrozenCardAndRejectsQuotesFromBeforeTheVisit() async throws {
        let container = try store(), context = container.mainContext
        let session = try SessionService.start(game: "Pokémon", context: context)
        let list = try XCTUnwrap(SessionService.list(for: session, context: context))
        try SessionService.saveOffer(session, list: list, context: context)
        let savedOffers = session.savedOffersData
        let pricing = ControlledPricing()
        let model = ScannerViewModel(provider: TestScannerProvider(), pricing: pricing)
        model.start(game: "Pokémon", list: list, context: context, session: session)
        let scan = ScanResult(id: UUID(), candidates: MockScannerProvider.samples(game: "Pokémon", index: 0), accepted: true, same: false)
        model.receive(scan); try await waitForRequests(1, pricing: pricing)
        model.choose(scan.candidates[1]); try await waitForRequests(2, pricing: pricing)
        model.changeCondition("Lightly Played"); try await waitForRequests(3, pricing: pricing)
        model.changePrinting("Holofoil"); try await waitForRequests(4, pricing: pricing)
        let identity = try XCTUnwrap(model.selected).identity
        XCTAssertTrue(model.suspendForPricingConnection())
        XCTAssertFalse(model.priceLoading)
        for index in 0..<4 { await pricing.resolve(index, with: MarketQuote(marketPrice: 999, skuID: "old")) }
        for _ in 0..<10 { await Task.yield() }
        model.receive(ScanResult(id: UUID(), candidates: MockScannerProvider.samples(game: "Pokémon", index: 2), accepted: true, same: false))
        XCTAssertEqual(model.result?.id, scan.id)
        XCTAssertEqual(model.selected?.identity, identity)
        XCTAssertNil(model.selected?.marketPrice); XCTAssertNil(model.selected?.identity.skuID)
        XCTAssertEqual(model.session?.id, session.id); XCTAssertEqual(session.listID, list.id)
        XCTAssertEqual(session.savedOffersData, savedOffers); XCTAssertEqual(list.quantity, 0)
        model.refreshPrice(); try await waitForRequests(5, pricing: pricing)
        await pricing.resolve(4, with: MarketQuote(marketPrice: 2, skuID: "new"))
        await waitForIdle(model)
        XCTAssertEqual(model.selected?.marketPrice, 2); XCTAssertEqual(model.selected?.identity.skuID, "new")
        XCTAssertEqual(model.selected?.identity.printing, "Holofoil")
        XCTAssertEqual(model.selected?.identity.condition, "Lightly Played")
        model.stop()
    }
    private func waitForIdle(_ model: ScannerViewModel) async {
        for _ in 0..<100 {
            if !model.priceLoading && !model.selectionInProgress { return }
            try? await Task.sleep(for: .milliseconds(10))
        }
        XCTFail("Scanner did not finish the selected card")
    }
    private func waitForRequests(_ count: Int, pricing: ControlledPricing) async throws {
        for _ in 0..<100 {
            let received = await pricing.count
            if received >= count { return }
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTFail("Pricing request did not start"); throw URLError(.timedOut)
    }

}

@MainActor private final class TestScannerProvider: ScannerProvider {
    let label = "Test"
    let results: AsyncStream<ScanResult> = AsyncStream { _ in }
    func start(game: String) {}
    func stop() {}
    func clearCache() async throws {}
}
private struct TestMarketPricing: MarketPricing {
    func quote(for card: CardCandidate) async throws -> MarketQuote? {
        MarketQuote(marketPrice: card.identity.condition == "Near Mint" ? 5 : 2, skuID: "10")
    }
}

private actor ControlledPricing: MarketPricing {
    private var pending: [CheckedContinuation<MarketQuote?, Error>?] = []
    var count: Int { pending.count }
    func quote(for card: CardCandidate) async throws -> MarketQuote? {
        try await withCheckedThrowingContinuation { pending.append($0) }
    }
    func resolve(_ index: Int, with quote: MarketQuote?) {
        let continuation = pending[index]; pending[index] = nil; continuation?.resume(returning: quote)
    }
}

private struct FailingMarketPricing: MarketPricing {
    func quote(for card: CardCandidate) async throws -> MarketQuote? { throw URLError(.badServerResponse) }
}

private struct CapturedMarketPricing: MarketPricing {
    let data: Data
    func quote(for card: CardCandidate) async throws -> MarketQuote? { try OnlineMarketPricing.parse(data, for: card) }
    func details(for card: CardCandidate, candidates: [CardCandidate], forceRefresh: Bool) async throws -> MarketDetails {
        try OnlineMarketPricing.parseDetails(data, for: card)
    }
}
private struct RejectedPublicPricing: MarketPricing {
    func quote(for card: CardCandidate) async throws -> MarketQuote? { throw MarketPricingFailure.accessRejected(401) }
}
