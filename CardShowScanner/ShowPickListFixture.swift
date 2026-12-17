#if DEBUG
import Foundation

@MainActor enum ShowPickListFixture {
    static func makeDependencies() -> (store: ShowPickListStore, provider: any ShowPickInventoryProviding)? {
        let arguments = ProcessInfo.processInfo.arguments
        let idPrefix = "--show-transactions-fixture-id="
        guard arguments.contains("--show-pick-list-fixture"),
              arguments.contains("--show-transactions-ui-fixture"),
              let argument = arguments.first(where: { $0.hasPrefix(idPrefix) }),
              let id = UUID(uuidString: String(argument.dropFirst(idPrefix.count))) else { return nil }
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("ShowTransactionsFixture-" + id.uuidString, isDirectory: true)
            .appendingPathComponent("PickLists", isDirectory: true)
        return (ShowPickListStore(directory: directory),
                ShowPickListFixtureProvider(offline: arguments.contains("--show-pick-list-offline"),
                                            guidedRun: arguments.contains("--show-pick-list-guided-fixture")))
    }
}

@MainActor private struct ShowPickListFixtureProvider: ShowPickInventoryProviding {
    let offline: Bool
    let guidedRun: Bool

    private let sources = [
        CardShowInventoryLocation(id: 8401, name: "Cabinet A"),
        CardShowInventoryLocation(id: 8402, name: "Reserve B"),
        CardShowInventoryLocation(id: 8403, name: "Shelf C"),
        CardShowInventoryLocation(id: 8404, name: "Card Show")
    ]

    func locations() async throws -> [CardShowInventoryLocation] {
        if offline { throw CardShowInventoryFailure.networkUnavailable }
        return sources
    }

    func fetchPickInventory(progress: @escaping @MainActor (Int, Int) -> Void) async throws -> [CardShowInventorySnapshot] {
        if offline { throw CardShowInventoryFailure.networkUnavailable }

        func row(_ id: Int, _ product: String, _ name: String, _ price: Decimal?, _ quantity: Int,
                 game: String = "Pokémon", set: String = "Frontier", condition: String = "Near Mint") -> CardShowInventoryRow {
            let identity = CardIdentity(game: game, productID: product, skuID: "9" + product, printing: "Normal",
                                        condition: condition)
            let candidate = CardCandidate(identity: identity, name: name, set: set, number: product,
                                          marketPrice: price, confidence: 100, printings: ["Normal"])
            return .init(inventoryID: id, card: candidate, quantity: quantity)
        }

        let cabinet = row(11, "411", "Trail Scout", 5, 3)
        let reserve = row(11, "411", "Trail Scout", 10, 2)
        let shelf = row(15, "415", "Festival Guide", 7, 1, game: "Magic: The Gathering")
        let batches: [[CardShowInventoryRow]]
        if guidedRun {
            batches = [[cabinet], [reserve], [shelf], []]
        } else {
            batches = [
                [cabinet, row(12, "412", "Below minimum", 4, 1), row(13, "413", "Another set", 7, 1, set: "Summit"),
                 row(17, "417", "Worn Trail Map", 6, 1, condition: "Lightly Played")],
                [reserve, row(14, "414", "Above maximum", 11, 1)],
                [shelf, row(16, "416", "Unpriced card", nil, 4, condition: "Damaged")],
                []
            ]
        }
        let timestamp = Date(timeIntervalSince1970: 1_700_000_000)
        progress(0, sources.count)
        return zip(sources, batches).enumerated().map { index, pair in
            progress(index + 1, sources.count)
            return CardShowInventorySnapshot(location: pair.0, rows: pair.1, fetchedAt: timestamp, activeLocations: sources)
        }
    }

    func cancel() {}
}
#endif
