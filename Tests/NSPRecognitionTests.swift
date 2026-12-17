import XCTest
@testable import CardShowScanner

final class NSPRecognitionTests: XCTestCase {
    private func pack(_ key: String = "tcgp:3") throws -> NSPPack {
        try XCTUnwrap(NSPCatalog.pack(key: key))
    }

    private func response(_ cards: [Any], game: String = "tcgp:3") throws -> Data {
        try JSONSerialization.data(withJSONObject: ["ok": true, "game": game, "cards": cards])
    }

    private func card(productID: Int = 633018, categoryID: Int = 3) -> [String: Any] {
        let best: [String: Any] = [
            "product_id": productID, "category_id": categoryID, "group_id": 24269, "price": 24.85,
            "printing_prices": ["Holofoil": ["nm": 24.85, "mp": 19.40], "Reverse Holofoil": ["nm": 26.10]],
        ]
        return [
            "accepted": true, "confidence": 97, "product_id": productID,
            "name": "Ethan's Ho-Oh ex - 230/182", "set": "SV10: Destined Rivals",
            "printing": ["label": "Holofoil", "state": "detected"],
            "quad": [[112, 84], [784, 88], [778, 1021], [106, 1017]],
            "best": best,
        ]
    }

    func testDocumentedRecognitionUsesOuterDisplayFieldsAndKeepsNativeReviewManual() throws {
        let selectedPack = try pack()
        var row = card()
        row["number"] = "Must not reach the candidate"
        row["image_url"] = "https://example.test/forged.jpg"
        row["sku_id"] = 1234
        let detections = try NSPRecognition.decode(response([row]), pack: selectedPack, maxCards: 1)
        let detection = try XCTUnwrap(detections.first)
        XCTAssertTrue(detection.accepted)
        XCTAssertEqual(detection.confidence, 97)
        let match = try XCTUnwrap(detection.matches.first)
        XCTAssertEqual(match.productID, 633018)
        XCTAssertEqual(match.groupID, 24269)
        XCTAssertEqual(match.name, "Ethan's Ho-Oh ex - 230/182")
        XCTAssertEqual(match.set, "SV10: Destined Rivals")
        XCTAssertEqual(match.printing, "Holofoil")
        XCTAssertEqual(match.printingState, "detected")
        XCTAssertEqual(match.printings, ["Holofoil", "Reverse Holofoil"])

        let candidate = try XCTUnwrap(match.candidate(game: "Pokémon", pack: selectedPack))
        XCTAssertEqual(candidate.identity.productID, "p:633018")
        XCTAssertEqual(candidate.identity.printing, "Holofoil")
        XCTAssertEqual(candidate.printings, match.printings)
        XCTAssertEqual(candidate.requiresPrintingSelection, true)
        XCTAssertEqual(candidate.number, "")
        XCTAssertNil(candidate.identity.skuID)
        XCTAssertNil(candidate.marketPrice)
        XCTAssertNil(candidate.imageURL)
        XCTAssertNil(candidate.printingQuotes)
    }

    func testCompatibleAlternativesPreserveRankAndRejectMismatchedCategories() throws {
        var row = card()
        row["top"] = [
            "schema was not documented",
            ["product_id": 633018, "name": "Duplicate lead", "set": "Different display label"] as [String: Any],
            ["product_id": 610801, "name": "Foreign game", "set": "Foreign set", "category_id": 68] as [String: Any],
            ["product_id": 633019, "name": "Ethan's Ho-Oh ex", "set": "SV10: Destined Rivals", "category_id": 3,
             "printing": ["label": "Holofoil"], "confidence": 64] as [String: Any],
            ["best": ["product_id": 633020, "category_id": 3, "name": "Other printing", "set": "Promo Cards"] as [String: Any]],
        ] as [Any]
        let detection = try XCTUnwrap(NSPRecognition.decode(response([row]), pack: pack(), maxCards: 1).first)
        XCTAssertEqual(detection.matches.map(\.productID), [633018, 633019, 633020])
        XCTAssertEqual(detection.matches.map(\.confidence), [97, 64, nil])
        XCTAssertEqual(detection.matches.last?.set, "Promo Cards")
        XCTAssertEqual(detection.matches.first?.name, "Ethan's Ho-Oh ex - 230/182")
    }

    func testPhysicalDuplicatesKeepDistinctIDsAndCardLimit() throws {
        let row = card()
        let detections = try NSPRecognition.decode(response([row, row, row]), pack: pack(), maxCards: 2)
        XCTAssertEqual(detections.count, 2)
        XCTAssertEqual(Set(detections.map(\.id)).count, 2)
        XCTAssertEqual(detections.map { $0.matches.first?.productID }, [633018, 633018])
        XCTAssertTrue(try NSPRecognition.decode(response([]), pack: pack(), maxCards: 20).isEmpty)
        XCTAssertThrowsError(try NSPRecognition.decode(response([]), pack: pack(), maxCards: 21)) {
            XCTAssertEqual($0 as? NSPRecognitionFailure, .invalidLimit)
        }
    }

    func testMismatchedPackAndConflictingLeadIdentitiesAreRejected() throws {
        let selectedPack = try pack()
        XCTAssertThrowsError(try NSPRecognition.decode(response([card()], game: "tcgp:68"), pack: selectedPack, maxCards: 1)) {
            XCTAssertEqual($0 as? NSPRecognitionFailure, .unexpectedGame)
        }
        var conflictingProduct = card()
        conflictingProduct["best"] = ["product_id": 1, "category_id": 3]
        var conflictingGroup = card()
        conflictingGroup["group_id"] = 2
        var numericBoolean = card()
        numericBoolean["product_id"] = true
        var fractionalProduct = card()
        fractionalProduct["product_id"] = 633018.25
        var unknownConfidence = card(productID: 633019)
        unknownConfidence["accepted"] = 1
        unknownConfidence["confidence"] = true
        let cards = [conflictingProduct, conflictingGroup, numericBoolean, fractionalProduct, card(categoryID: 68), unknownConfidence]
        let detections = try NSPRecognition.decode(response(cards), pack: selectedPack, maxCards: 20)
        XCTAssertEqual(detections.map { $0.matches.first?.productID }, [633019])
        XCTAssertFalse(try XCTUnwrap(detections.first).accepted)
        XCTAssertNil(detections.first?.confidence)
    }

    func testUnknownFinishAndHostedOnlyPacksCannotBecomeNativeInventoryCandidates() throws {
        let selectedPack = try pack()
        var missingPrint = card()
        missingPrint.removeValue(forKey: "printing")
        missingPrint["top"] = ["product_id": 633019, "name": "Unknown top shape"] as [String: Any]
        let unverified = try XCTUnwrap(NSPRecognition.decode(response([missingPrint]), pack: selectedPack, maxCards: 1).first?.matches.first)
        XCTAssertNil(unverified.printing)
        XCTAssertEqual(unverified.printings, ["Holofoil", "Reverse Holofoil"])
        XCTAssertNil(unverified.candidate(game: "Pokémon", pack: selectedPack))

        let known = try XCTUnwrap(NSPRecognition.decode(response([card()]), pack: selectedPack, maxCards: 1).first?.matches.first)
        XCTAssertNil(known.candidate(game: "One Piece Card Game", pack: selectedPack))

        let hosted = try pack("tcgt:6")
        var hostedCard = card()
        hostedCard["best"] = ["product_id": 633018, "group_id": 24269]
        let chineseMatch = try XCTUnwrap(NSPRecognition.decode(response([hostedCard], game: hosted.key), pack: hosted, maxCards: 1).first?.matches.first)
        XCTAssertEqual(chineseMatch.productID, known.productID)
        XCTAssertNil(chineseMatch.candidate(game: hosted.name, pack: hosted))
        XCTAssertNil(chineseMatch.candidate(game: "Pokémon", pack: selectedPack))

        let newer = try pack("tcgp:94")
        let newerMatch = try XCTUnwrap(NSPRecognition.decode(response([card(categoryID: 94)], game: newer.key), pack: newer, maxCards: 1).first?.matches.first)
        XCTAssertNil(newerMatch.candidate(game: newer.name, pack: newer))
    }

    func testMalformedResponsesUseSanitizedErrors() throws {
        let selectedPack = try pack()
        for input in ["{", "{\"ok\":1,\"game\":\"tcgp:3\",\"cards\":[]}",
                      "{\"ok\":false,\"message\":\"raw provider details\"}"] {
            XCTAssertThrowsError(try NSPRecognition.decode(Data(input.utf8), pack: selectedPack, maxCards: 1)) {
                XCTAssertEqual($0 as? NSPRecognitionFailure, .invalidResponse)
                XCTAssertEqual($0.localizedDescription, "Hosted NSP returned an unreadable scan response.")
            }
        }
    }
}
