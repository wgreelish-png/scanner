#if DEBUG
import SwiftUI
import SwiftData

/// Explicit UI-test screen; it owns an isolated store and synthetic card values.
/// Opening this fixture never starts capture or uses a production account.
@MainActor struct ReviewPresentationFixtureScreen: View {
    @State private var fixture: ReviewPresentationFixtureStore

    init() {
        _fixture = State(initialValue: ReviewPresentationFixtureStore())
    }

    var body: some View {
        NavigationStack {
            CardListView(list: fixture.list, session: fixture.session, missingPricesModel: fixture.missingPrices)
        }.modelContainer(fixture.container)
    }
}

@MainActor private final class ReviewPresentationFixtureStore {
    let container: ModelContainer
    let list: CardList
    let session: ScanSession
    let missingPrices = MissingListPricesModel(pricing: ReviewMissingPriceFixturePricing())

    init() {
        container = try! ModelContainer(for: CardList.self, InventoryCard.self, ScanSession.self,
            configurations: ModelConfiguration(isStoredInMemoryOnly: true))
        list = CardList(name: "Synthetic review fixture")
        session = ScanSession(listName: list.name)
        session.listID = list.id; session.game = "Pokémon"; session.statusRaw = "active"
        session.setRates(OfferRates(cash: 70, trade: 80, maximum: 75))
        let context = container.mainContext
        context.insert(list); context.insert(session)
        let count = ProcessInfo.processInfo.arguments.contains("--uitest-long-review") ? 80 : 2
        let recoveringPrices = ProcessInfo.processInfo.arguments.contains("--uitest-missing-prices")
        for index in 1...count {
            let card = CardCandidate(identity: CardIdentity(game: "Pokémon", productID: "mock:review:\(index)", printing: "Normal"),
                name: "Synthetic card \(index)", set: "Synthetic test set", number: String(index),
                marketPrice: recoveringPrices ? (index == 1 ? nil : 0) : (index == 1 ? 25 : index == 2 ? 15 : 0),
                confidence: 100, printings: ["Normal"])
            try! CardListService.add(card, to: list, context: context)
            session.record(card)
        }
        try! context.save()
    }
}

private struct ReviewMissingPriceFixturePricing: MarketPricing {
    func quote(for card: CardCandidate) async throws -> MarketQuote? {
        try Task.checkCancellation()
        return MarketQuote(marketPrice: 17, skuID: "fixture-recovered")
    }
}

/// Exercises both manual-add sheets against the real save path without network.
@MainActor struct ManualCardAddFixtureScreen: View {
    @State private var fixture = ManualCardAddFixtureStore()
    @State private var showingSearch = false
    @State private var savedRows = 0

    var body: some View {
        NavigationStack {
            List {
                Text("Cards: \(fixture.list.quantity)").accessibilityIdentifier("manualAdd.quantity")
                Text("Saved rows: \(savedRows)").accessibilityIdentifier("manualAdd.savedRows")
                Button("Search & Add") { showingSearch = true }
                    .accessibilityIdentifier("manualAdd.open")
                ForEach(fixture.list.orderedCards) { row in
                    Text(row.snapshot.name).accessibilityIdentifier("manualAdd.card")
                }
            }.navigationTitle("Manual Add Fixture")
                .sheet(isPresented: $showingSearch) {
                    ManualCardSearchView(list: fixture.list, game: "Pokémon", allowsGameChange: false,
                        catalog: ManualAddFixtureCatalog(), pricing: ManualAddFixturePricing())
                }
                .onChange(of: showingSearch) { _, presented in
                    if !presented { savedRows = fixture.savedRowCount() }
                }
        }.modelContainer(fixture.container)
    }
}

@MainActor private final class ManualCardAddFixtureStore {
    let container: ModelContainer
    let list: CardList

    init() {
        container = try! ModelContainer(for: CardList.self, InventoryCard.self, ScanSession.self,
            configurations: ModelConfiguration(isStoredInMemoryOnly: true))
        container.mainContext.autosaveEnabled = false
        list = CardList(name: "Manual add fixture")
        container.mainContext.insert(list)
        try! container.mainContext.save()
    }

    func savedRowCount() -> Int {
        // A fresh context verifies that Add committed, rather than only appending
        // an unsaved row to the relationship visible in the presenting screen.
        (try? ModelContext(container).fetchCount(FetchDescriptor<InventoryCard>())) ?? -1
    }
}

private struct ManualAddFixtureCatalog: CardCatalogSearching {
    func search(_ query: String, game: String, limit: Int) async throws -> [CardCandidate] {
        try Task.checkCancellation()
        guard !query.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return [] }
        return [CardCandidate(identity: CardIdentity(game: "Pokémon", productID: "mock:manual-add:1", printing: "Normal"),
            name: "Synthetic manual card", set: "Synthetic test set", number: "1", confidence: 100, printings: ["Normal"])]
    }
}

private struct ManualAddFixturePricing: MarketPricing {
    func quote(for card: CardCandidate) async throws -> MarketQuote? {
        try Task.checkCancellation()
        return MarketQuote(marketPrice: 12, skuID: "manual-add-1")
    }
}

/// Exercises the scanner's recent-card drawer without camera or timer races.
@MainActor struct ScannerRecentCardsFixtureScreen: View {
    @State private var fixture = ScannerRecentCardsFixtureStore()

    var body: some View {
        NavigationStack {
            if let stock = fixture.reopenedReviewStore {
                CardListView(list: fixture.list, session: fixture.session, transactionStore: stock)
            } else {
                ScannerView(session: fixture.session, list: fixture.list, model: fixture.model,
                            websiteLocations: fixture.websiteLocations)
            }
        }.modelContainer(fixture.container)
    }
}

@MainActor private final class ScannerRecentCardsFixtureStore {
    let container: ModelContainer
    let list: CardList
    let session: ScanSession
    let model: ScannerViewModel
    let reopenedReviewStore: ShowBudgetStore?
    let websiteLocations: ShowWebsiteLocations?

    init() {
        let prefix = "--scanner-destination-fixture-id="
        let arguments = ProcessInfo.processInfo.arguments
        if let argument = arguments.first(where: { $0.hasPrefix(prefix) }),
           let id = UUID(uuidString: String(argument.dropFirst(prefix.count))) {
            let directory = FileManager.default.temporaryDirectory
                .appendingPathComponent("ScannerDestinations-" + id.uuidString, isDirectory: true)
            try! FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            let schema = Schema([CardList.self, InventoryCard.self, ScanSession.self])
            container = try! ModelContainer(for: schema, configurations: [ModelConfiguration(url: directory.appendingPathComponent("list.store"))])
            let context = container.mainContext
            if let savedList = try! context.fetch(FetchDescriptor<CardList>()).first,
               let savedSession = try! context.fetch(FetchDescriptor<ScanSession>()).first(where: { $0.listID == savedList.id }) {
                list = savedList
                session = savedSession
            } else {
                list = CardList(name: "Scanner destinations")
                session = ScanSession(listName: list.name)
                session.listID = list.id
                session.game = "Pokémon"
                session.statusRaw = "active"
                context.insert(list)
                context.insert(session)
                try! context.save()
            }
            let defaults = UserDefaults(suiteName: "ScannerDestinations-" + id.uuidString)!
            model = ScannerViewModel(provider: ScannerTopMatchesFixtureProvider(), pricing: ScannerTopMatchesFixturePricing(),
                                     conditionDefaults: defaults, inventoryLocationDefaults: defaults)
            model.paused = true
            reopenedReviewStore = arguments.contains("--scanner-destinations-open-list")
                ? ShowBudgetStore(url: directory.appendingPathComponent("inventory.json")) : nil
            if arguments.contains("--scanner-arbitrary-destination") {
                let registry = ShowWebsiteLocations(defaults: defaults)
                let ledger = ShowBudgetStore(read: { _ in nil }, write: { _, _ in })
                for destination in [CardShowInventoryLocation(id: 7701, name: "Cabinet"),
                                    .init(id: 7702, name: "Trading Table"), .init(id: 7703, name: "Display Wall")] {
                    try! registry.setIncluded(true, destination: destination, store: ledger)
                }
                websiteLocations = registry
            } else { websiteLocations = nil }
            return
        }
        reopenedReviewStore = nil
        websiteLocations = nil
        container = try! ModelContainer(for: CardList.self, InventoryCard.self, ScanSession.self,
            configurations: ModelConfiguration(isStoredInMemoryOnly: true))
        list = CardList(name: "Scanner recent-card fixture")
        session = ScanSession(listName: list.name)
        session.listID = list.id; session.game = "Pokémon"; session.statusRaw = "active"
        let context = container.mainContext
        context.insert(list); context.insert(session)
        if arguments.contains("--scanner-photo-layout-fixture") {
            try! context.save()
            let provider = TCGTrackingScannerProvider()
            provider.usesPhotoLayoutFixture = true
            provider.missNextPhotoFixture = arguments.contains("--uitest-photo-no-match")
            if let replay = ProcessInfo.processInfo.environment["POKEDEN_SINGLE_PHOTO_REPLAY"] {
                provider.singlePhotoFixture = Result { try ScannerPhotoLayoutFixture.SinglePhoto(Data(replay.utf8)) }
            }
            // The match tile and preview use the same local photograph. Never
            // request catalog artwork for the test product ID.
            let artwork = (try? provider.singlePhotoFixture?.get().jpeg) ?? Data()
            model = ScannerViewModel(provider: provider, pricing: ScannerTopMatchesFixturePricing(),
                                     matchArtwork: ScannerMatchArtworkCache { _ in artwork })
            return
        }
        if arguments.contains("--scanner-top-matches-fixture") {
            try! context.save()
            let conditionFlow = ProcessInfo.processInfo.arguments.contains("--scanner-preferred-condition-fixture")
            let defaults = conditionFlow ? UserDefaults(suiteName: "ScannerConditionFixture-" + UUID().uuidString)! : .standard
            model = ScannerViewModel(provider: ScannerTopMatchesFixtureProvider(), pricing: ScannerTopMatchesFixturePricing(),
                                     conditionDefaults: defaults, matchArtwork: ScannerMatchArtworkCache { _ in Data() })
            // Starting each fixture recognition from the Resume button avoids
            // a timer that might open the review while its grade menu is used.
            model.paused = conditionFlow
            return
        }
        let duplicateCopy = ProcessInfo.processInfo.arguments.contains("--scanner-recents-duplicate-copy")
        for index in 1...3 {
            let cardIndex = duplicateCopy && index == 2 ? 1 : index
            let card = CardCandidate(identity: CardIdentity(game: "Pokémon", productID: "mock:scanner-recent:\(cardIndex)", printing: "Normal"),
                name: "Synthetic scan \(cardIndex)", set: "Synthetic scan set", number: String(cardIndex),
                marketPrice: Decimal(cardIndex * 10), confidence: 100, printings: ["Normal"])
            let row = try! InventoryCard(card: card)
            row.id = UUID(uuidString: "20000000-0000-0000-0000-00000000000\(index)")!
            row.addedAt = Date(timeIntervalSince1970: 1_800_000_000 + Double(index))
            context.insert(row); list.cards.append(row); session.record(card)
        }
        try! context.save()
        model = ScannerViewModel(provider: MockScannerProvider())
        model.paused = true
    }
}

/// Supplies document content and recognition for the real scanner presentation
/// on a simulator without a camera. The provider still owns review and framing.
@MainActor enum ScannerPhotoLayoutFixture {
    /// One recorded scan from a test page, without the page's navigation
    /// state. Each shutter press starts a new recognition episode.
    struct SinglePhoto {
        private let scan: TCGBridgeEnvelope
        let jpeg: Data

        init(_ data: Data) throws {
            guard data.count <= 95_000 else { throw BridgeFailure.invalidPayload }
            let reply = try JSONDecoder().decode(TCGBridgeEnvelope.self, from: data)
            guard reply.kind == "scan", reply.nonce == "binder-replay", reply.same == false,
                  reply.comparisonID == nil, reply.priceTagImageBase64 == nil,
                  reply.candidates?.count == 1, let score = reply.confidence, score >= 50,
                  let encoded = reply.capturedImageBase64, encoded.utf8.count <= 80_000,
                  let image = Data(base64Encoded: encoded), BinderOutline.imageAspect(image) != nil
            else { throw BridgeFailure.invalidPayload }
            scan = reply
            jpeg = image
        }

        func match(game: String) throws -> ScanResult {
            var normalizer = TCGBridgeNormalizer()
            guard let result = try normalizer.receive(scan, game: game) else { throw BridgeFailure.invalidPayload }
            return result
        }

        var previewHTML: String {
            """
            <!doctype html><html><head>
            <meta name="viewport" content="width=device-width, initial-scale=1">
            <style>
              body { margin:0; overflow:hidden; background:radial-gradient(ellipse at 50% 42%,#425762,#1b2831); }
              /* Leave the lens selector and the collapsed controls clear on short phones. */
              main { height:82vh; display:grid; place-items:center; }
              img { height:min(40vh, calc(100vh - 440px)); max-width:68vw; object-fit:contain;
                    border-radius:1vh; box-shadow:0 6px 18px #0007; }
            </style></head><body>
            <main><img alt="Single card preview" src="data:image/jpeg;base64,\(jpeg.base64EncodedString())"></main>
            </body></html>
            """
        }
    }

    static let previewHTML = """
        <!doctype html><html><head>
        <meta name="viewport" content="width=device-width, initial-scale=1">
        </head><body style="margin:0;background:#284659;color:white">
        <main aria-label="Photo preview"><p>Photo preview</p></main>
        </body></html>
        """

    static func binderPage(game: String) -> ScanResult {
        func pocket(_ index: Int) -> ScanResult {
            let candidate = CardCandidate(identity: .init(game: game, productID: "p:\(88000 + index)", printing: "Normal"),
                name: "Binder card \(index)", set: "Photo test set", number: "\(index)",
                marketPrice: nil, confidence: 98, printings: ["Normal"])
            var result = ScanResult(id: UUID(), candidates: [candidate], accepted: true, same: false)
            result.binderIndex = index
            result.binderCount = 2
            let thumbnail = UIGraphicsImageRenderer(size: CGSize(width: 60, height: 84)).image { context in
                (index == 1 ? UIColor.systemBlue : UIColor.systemOrange).setFill()
                context.fill(CGRect(x: 0, y: 0, width: 60, height: 84))
            }
            result.capturedImageData = thumbnail.jpegData(compressionQuality: 0.8)
            return result
        }
        var first = pocket(1)
        let preview = UIGraphicsImageRenderer(size: CGSize(width: 132, height: 84)).image { context in
            UIColor.systemBlue.setFill()
            context.fill(CGRect(x: 0, y: 0, width: 60, height: 84))
            UIColor.systemOrange.setFill()
            context.fill(CGRect(x: 72, y: 0, width: 60, height: 84))
        }
        first.binderPreview = preview.jpegData(compressionQuality: 0.8)
        first.binderOutline = BinderOutline.parse(points: [[0,0],[60,0],[60,84],[0,84]], width: 132, height: 84)
        var second = pocket(2)
        second.binderOutline = BinderOutline.parse(points: [[72,0],[132,0],[132,84],[72,84]], width: 132, height: 84)
        first.binderRemainder = [second]
        return first
    }

    static func match(game: String) -> ScanResult {
        let card = CardCandidate(identity: .init(game: game, productID: "mock:photo-layout", printing: "Normal"),
            name: "Photo test card", set: "Photo test set", number: "1", marketPrice: nil,
            confidence: 100, printings: ["Normal"])
        return ScanResult(id: UUID(), candidates: [card], accepted: true, same: false)
    }
}

@MainActor private final class ScannerTopMatchesFixtureProvider: ScannerProvider {
    let label = "Scanner top matches fixture"
    private(set) var results = AsyncStream<ScanResult> { $0.finish() }

    func start(game: String) {
        let candidates = matches(game: game)
        results = AsyncStream { stream in
            stream.yield(ScanResult(id: UUID(), candidates: candidates, accepted: true, same: false))
            stream.finish()
        }
    }

    private func matches(game: String) -> [CardCandidate] {
        if ProcessInfo.processInfo.arguments.contains("--scanner-white-flare-fixture") {
            // Only the regular product is recognized. The picker must supply the patterns.
            return [CardCandidate(identity: .init(game: game, productID: "p:642164", printing: "Normal"),
                name: "Mienfoo", set: "SV: White Flare", number: "052/086", confidence: 96,
                printings: ["Normal", "Reverse Holofoil"])]
        }
        let metadata = [("Alpha Set", "101/200"), ("Beta Set", "201/250"), ("Gamma Set", "003/300")]
        return metadata.enumerated().map { index, details in
            CardCandidate(identity: .init(game: game, productID: "mock:compare:\(index + 1)", printing: "Normal"),
                name: "Comparable card", set: details.0, number: details.1, marketPrice: nil,
                confidence: Double(96 - index * 12), printings: ["Normal", "Holofoil", "Reverse Holofoil"])
        }
    }

    func stop() {}
    func clearCache() async throws {}
}

private struct ScannerTopMatchesFixturePricing: MarketPricing {
    func quote(for card: CardCandidate) async throws -> MarketQuote? {
        MarketQuote(marketPrice: card.identity.productID == "mock:compare:2" ? 7 : 11, skuID: nil)
    }
}

/// Runs the real five-tab shell against synthetic, in-memory lists. Its source
/// marker is acknowledged so merely visiting Show cannot seed financial stock.
@MainActor struct PersistentNavigationFixtureScreen: View {
    @State private var fixture = PersistentNavigationFixtureStore()

    // Keep the real tab stack, draft promotion and resume routes. Each tap on
    // Resume supplies a single result without a camera or a network request.
    static func scannerModel() -> ScannerViewModel {
        let model = ScannerViewModel(provider: ScannerTopMatchesFixtureProvider(),
                                     pricing: ScannerTopMatchesFixturePricing())
        model.paused = true
        return model
    }

    var body: some View {
        HomeView().modelContainer(fixture.container)
    }
}

@MainActor private final class PersistentNavigationFixtureStore {
    let container: ModelContainer

    init() {
        container = try! ModelContainer(for: CardList.self, InventoryCard.self, ScanSession.self,
            configurations: ModelConfiguration(isStoredInMemoryOnly: true))
        let context = container.mainContext
        context.autosaveEnabled = false
        let editable = CardList(name: "Navigation Test List")
        context.insert(editable)
        let editableCard = CardCandidate(identity: CardIdentity(game: "Pokémon", productID: "mock:navigation:editable", printing: "Normal"),
            name: "Navigation Draft Card", set: "Synthetic navigation set", number: "1", marketPrice: 25,
            confidence: 100, printings: ["Normal"])
        let editableRow = try! InventoryCard(card: editableCard)
        editableRow.id = UUID(uuidString: "10000000-0000-0000-0000-000000000001")!
        context.insert(editableRow); editable.cards.append(editableRow)

        let imported = CardList(name: "Card Show")
        context.insert(imported)
        let importedCard = CardCandidate(identity: CardIdentity(game: "Pokémon", productID: "mock:navigation:imported", printing: "Holofoil"),
            name: "Navigation Imported Card", set: "Synthetic navigation set", number: "2", marketPrice: 10,
            confidence: 100, printings: ["Holofoil"])
        let importedRow = try! InventoryCard(card: importedCard, quantity: 2)
        importedRow.id = UUID(uuidString: "10000000-0000-0000-0000-000000000002")!
        importedRow.sourceInventoryID = 9_001
        context.insert(importedRow); imported.cards.append(importedRow)
        imported.inventorySourceData = try! JSONEncoder().encode(CardShowInventoryLink(locationID: 9_001,
            locationName: "Card Show", refreshedAt: Date(timeIntervalSince1970: 1_800_000_000),
            version: 2, syncID: UUID(), pendingWorkingSync: false))
        try! context.save()
    }
}
#endif
