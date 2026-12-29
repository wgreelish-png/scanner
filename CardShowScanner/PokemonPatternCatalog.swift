import Foundation

/// A ball pattern has its own product ID. It is not a finish on the regular
/// product. Keep this small offline index separate from recognition rankings.
enum PokemonPatternCatalog {
    private struct Family: Decodable, Sendable {
        let number: String
        let name: String
        let regular: Int
        let printings: [String]
        let pokeBall: Int
        let masterBall: Int?
    }

    struct Product: Sendable {
        let id: Int
        let name: String
        let number: String
        let label: String
        let printings: [String]
        var ref: String { "p:\(id)" }

        func candidate(game: String) -> CardCandidate {
            CardCandidate(identity: CardIdentity(game: game, productID: ref, printing: printings[0]),
                name: name, set: "SV: White Flare", number: number,
                imageURL: URL(string: "https://cdn.tcgtracking.com/product/\(id)_400w.jpg"),
                confidence: 0, printings: printings)
        }
    }

    static let families: [[Product]] = {
        guard let url = Bundle.main.url(forResource: "WhiteFlarePatterns", withExtension: "json"),
              let data = try? Data(contentsOf: url),
              let rows = try? JSONDecoder().decode([Family].self, from: data) else { return [] }
        var ids = Set<Int>()
        var groups: [[Product]] = []
        for row in rows {
            guard !row.printings.isEmpty, !row.name.isEmpty, !row.number.isEmpty else { return [] }
            var products = [
                Product(id: row.regular, name: row.name, number: row.number, label: "Regular", printings: row.printings),
                Product(id: row.pokeBall, name: "\(row.name) (Poke Ball Pattern)", number: row.number,
                        label: "Poké Ball", printings: ["Holofoil"])
            ]
            if let id = row.masterBall {
                products.append(Product(id: id, name: "\(row.name) (Master Ball Pattern)", number: row.number,
                                        label: "Master Ball", printings: ["Holofoil"]))
            }
            for product in products {
                guard product.id > 0, ids.insert(product.id).inserted else { return [] }
            }
            groups.append(products)
        }
        return groups
    }()

    private static let byProduct: [String: [Product]] = Dictionary(uniqueKeysWithValues: families.flatMap { group in
        group.map { ($0.ref, group) }
    })

    static func label(for reference: String) -> String? {
        byProduct[reference]?.first { $0.ref == reference }?.label
    }

    /// Never infer the set or version from similar artwork, name or card number.
    /// Use the scanner's own tuple whenever it already returned that product.
    static func versions(for scan: ScanResult) -> [CardCandidate] {
        guard !scan.requestedComparison, let lead = scan.candidates.first,
              TCGGameRegistry.scannerKey(for: lead.identity.game) == "tcgp:3",
              let family = byProduct[lead.identity.productID] else { return [] }
        return family.map { product in
            scan.candidates.first { $0.identity.productID == product.ref }
                ?? product.candidate(game: lead.identity.game)
        }
    }
}
