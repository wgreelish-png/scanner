import XCTest
@testable import CardShowScanner

final class NSPCatalogTests: XCTestCase {
    func testHostedCatalogKeysAndOverlapWithLocalGameRegistry() {
        let packs = NSPCatalog.packs
        let hostedKeys = Set(packs.map(\.key))
        let localKeys = Set(TCGGameRegistry.gameKeys.values)
        XCTAssertEqual(packs.count, 60)
        XCTAssertEqual(hostedKeys.count, packs.count)
        XCTAssertEqual(Set(packs.compactMap(\.categoryID)).count, 53)
        XCTAssertEqual(hostedKeys.intersection(localKeys).count, 52)
        XCTAssertEqual(hostedKeys.subtracting(localKeys), [
            "tcgp:94", "tcgt:6", "tcgt:42162", "tcgt:42163", "tcgt:42164", "tcgt:42165", "tcgt:42166", "tcgt:43096"
        ])
        XCTAssertEqual(localKeys.subtracting(hostedKeys), ["tcgp:7", "tcgp:38", "tcgp:55", "tcgp:59", "tcgp:64", "tcgp:84"])

        for pack in packs {
            XCTAssertEqual(pack.id, pack.key)
            XCTAssertEqual(NSPCatalog.pack(key: pack.key), pack)
            XCTAssertEqual(NSPCatalog.pack(forGame: pack.name), pack)
            XCTAssertEqual(pack.localGame, localKeys.contains(pack.key) ? pack.categoryID.flatMap(TCGGameRegistry.name(for:)) : nil)
            if let categoryID = pack.categoryID { XCTAssertEqual(pack.key, "tcgp:\(categoryID)") }
            else { XCTAssertTrue(pack.key.hasPrefix("tcgt:")) }
        }
    }

    func testTrackingOnlyPacksPreserveNamespaceAndHaveNoPublicCategory() throws {
        let names = [
            "tcgt:6": "Pokémon (Chinese)", "tcgt:42162": "My Little Pony", "tcgt:42163": "KPop Demon Hunters",
            "tcgt:42164": "Naruto", "tcgt:42165": "Demon Slayer", "tcgt:42166": "tokidoki", "tcgt:43096": "Winx Club"
        ]
        for (key, name) in names {
            let pack = try XCTUnwrap(NSPCatalog.pack(key: key))
            XCTAssertEqual(pack.name, name)
            XCTAssertNil(pack.categoryID)
            XCTAssertNil(pack.localGame)
            XCTAssertNil(NSPCatalog.pack(key: key.replacingOccurrences(of: "tcgt:", with: "tcgp:")))
        }
        XCTAssertEqual(TCGGameRegistry.scannerKey(for: "My Little Pony CCG"), "tcgp:38")
        XCTAssertNil(NSPCatalog.pack(forGame: "My Little Pony CCG"))
        XCTAssertEqual(NSPCatalog.pack(forGame: "pokemon (chinese)")?.key, "tcgt:6")
        for malformed in ["42162", "6", "TCGT:6", "tcgt:06", "tcgp:003", "tcgp:3 "] {
            XCTAssertNil(NSPCatalog.pack(key: malformed))
        }
    }

    func testProviderNamesAndLocalAliasesCanDiffer() throws {
        XCTAssertEqual(NSPCatalog.pack(forGame: "MTG")?.key, "tcgp:1")
        XCTAssertEqual(NSPCatalog.pack(forGame: "Pokemon Japan")?.name, "Pokémon Japan")
        let fleshAndBlood = try XCTUnwrap(NSPCatalog.pack(forGame: "Flesh and Blood TCG"))
        XCTAssertEqual(fleshAndBlood.name, "Flesh and Blood")
        XCTAssertEqual(fleshAndBlood.localGame, "Flesh and Blood TCG")

        let ikorr = try XCTUnwrap(NSPCatalog.pack(forGame: "Rush of Ikorr"))
        XCTAssertEqual(ikorr.key, "tcgp:94")
        XCTAssertEqual(ikorr.categoryID, 94)
        XCTAssertNil(ikorr.localGame)
        XCTAssertNil(NSPCatalog.pack(forGame: "unknown game"))
    }
}
