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
        XCTAssertFalse(detection.needsVariantReview)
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

    func testTiedProductsStayReviewableEvenWithoutPrintings() throws {
        let selectedPack = try pack()
        let top: [[String: Any]] = (100...104).map { id in
            ["product_id": id, "name": "Example", "set": "Set \(id)", "number": "007",
             "d": Double(id - 100) * 0.25, "confidence": id <= 101 ? 97 : 60,
             "printing": NSNull(), "sku_id": 999, "nm_market": 45]
        }
        let row: [String: Any] = [
            "accepted": true, "confidence": 97, "name": "Example", "set": "Set 100",
            "best": top[0], "top": top,
            "printing": ["state": "single", "label": "Holofoil"]
        ]
        let result = try XCTUnwrap(NSPRecognition.decode(response([row]), pack: selectedPack, maxCards: 1).first)
        XCTAssertTrue(result.accepted)
        XCTAssertTrue(result.hasConfidenceTie)
        XCTAssertTrue(result.needsVariantReview)
        XCTAssertFalse(try XCTUnwrap(result.matches.first).hasAmbiguousPrinting)
        XCTAssertEqual(result.matches.map(\.productID), [100, 101, 102, 103, 104])
        let suggestions = result.matches.compactMap { $0.reviewSuggestion(game: "Pokémon", pack: selectedPack) }
        XCTAssertEqual(suggestions.map(\.identity.productID), ["p:100", "p:101", "p:102", "p:103", "p:104"])
        XCTAssertEqual(suggestions.map(\.identity.printing), ["Holofoil", "", "", "", ""])
        XCTAssertTrue(suggestions.allSatisfy { $0.number == "007" && $0.requiresPrintingSelection == true })
        XCTAssertTrue(suggestions.allSatisfy { $0.marketPrice == nil && $0.identity.skuID == nil && $0.printingQuotes == nil })
        let alternative = try XCTUnwrap(result.matches.dropFirst().first)
        XCTAssertEqual(alternative.distance, 0.25)
        XCTAssertTrue(alternative.printings.isEmpty)
        XCTAssertNil(alternative.candidate(game: "Pokémon", pack: selectedPack))
        XCTAssertNil(alternative.reviewSuggestion(game: "Magic: The Gathering", pack: selectedPack))
        XCTAssertNil(try alternative.reviewSuggestion(game: "Magic: The Gathering", pack: pack("tcgp:1")))
    }

    func testAmbiguousStateRequiresReviewEvenWithOneFinishAndNoTie() throws {
        var row = card()
        row["best"] = ["product_id": 633018, "printing_state": "ambiguous"] as [String: Any]
        row["printing"] = ["label": "Holofoil", "options": [["label": "Holofoil"]]] as [String: Any]
        let result = try XCTUnwrap(NSPRecognition.decode(response([row]), pack: pack(), maxCards: 1).first)
        XCTAssertEqual(result.matches.first?.printings, ["Holofoil"])
        XCTAssertEqual(result.matches.first?.printingState, "ambiguous")
        XCTAssertFalse(result.hasConfidenceTie)
        XCTAssertTrue(result.needsVariantReview)
    }

    func testOptionsAndPriceKeysDoNotImplyDetectedFinishOrCrossProducts() throws {
        let selectedPack = try pack()
        var row = card()
        let options: [[String: Any]] = [
            ["label": " Normal ", "product_id": 633018, "market_price": 50],
            ["label": "normal"], ["label": "Other product", "product_id": 2],
            ["label": "Other set", "group_id": 1], ["label": "Other game", "category_id": 1],
            ["label": "Unknown\nlabel"], ["label": "Holofoil"]
        ]
        row["printing"] = ["options": options]
        row["printing_prices"] = ["Foreign": ["product_id": 1], "Other": ["category_id": 2]]
        let match = try XCTUnwrap(NSPRecognition.decode(response([row]), pack: selectedPack, maxCards: 1).first?.matches.first)
        XCTAssertTrue(match.hasAmbiguousPrinting)
        XCTAssertNil(match.candidate(game: "Pokémon", pack: selectedPack))
        let review = try XCTUnwrap(match.reviewSuggestion(game: "Pokémon", pack: selectedPack))
        XCTAssertEqual(review.identity.printing, "")
        XCTAssertEqual(review.printings, ["Normal", "Holofoil", "Reverse Holofoil"])
        XCTAssertNil(review.marketPrice)
        XCTAssertNil(review.printingQuotes)
        XCTAssertNil(review.identity.skuID)
    }

    func testConflictingLabelsDoNotSilentlySelectAFinish() throws {
        var row = card()
        row["best"] = ["product_id": 633018, "printing": ["label": "Normal"]] as [String: Any]
        let match = try XCTUnwrap(NSPRecognition.decode(response([row]), pack: pack(), maxCards: 1).first?.matches.first)
        XCTAssertNil(match.printing)
        XCTAssertTrue(match.hasAmbiguousPrinting)
        XCTAssertEqual(match.printings, ["Holofoil", "Normal"])
    }

    // Synthetic 3 × 5 page with the two product ties and 60 unlabelled
    // alternatives observed in the browser. This does not assert v1 parity.
    func testFullPageKeepsAllFiveSuggestionsPerPocketAndFlagsOnlyTies() throws {
        let game = try pack()
        var cards: [[String: Any]] = []
        for position in 0..<15 {
            let product = 1000 + 10 * position
            let x = position % 5 * 100, y = position / 5 * 140
            var lead = card(productID: product)
            lead["quad"] = [[x, y], [x + 98, y], [x + 98, y + 138], [x, y + 138]]
            var ranked: [[String: Any]] = []
            for rank in 0..<5 {
                let tied = rank == 1 && (position == 2 || position == 11)
                ranked.append(["product_id": product + rank, "name": "Card \(position)", "set": "Example",
                               "confidence": tied ? 97 : 97 - rank])
            }
            lead["top"] = ranked
            cards.append(lead)
        }
        let envelope: [String: Any] = ["ok": true, "game": game.key, "w": 500, "h": 420, "cards": cards]
        let data = try JSONSerialization.data(withJSONObject: envelope)
        let page = try NSPRecognition.decode(data, pack: game, maxCards: 20)
        XCTAssertEqual(Set(page.map(\.id)).count, 15)
        XCTAssertTrue(page.allSatisfy { $0.outline != nil && $0.matches.count == 5 })
        XCTAssertEqual(page.filter(\.needsVariantReview).count, 2)
        let options = page.flatMap(\.matches).compactMap { $0.reviewSuggestion(game: "Pokémon", pack: game) }
        XCTAssertEqual(options.count, 75)
        XCTAssertEqual(options.filter { $0.identity.printing.isEmpty }.count, 60)
        XCTAssertTrue(options.allSatisfy { $0.identity.skuID == nil && $0.marketPrice == nil })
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

    func testOutlineNeedsExplicitDimensionsAndDoesNotChangePocketOrder() throws {
        let row = card()
        var badQuad = card(productID: 101)
        badQuad["quad"] = [[0, 0], [9999, 0], [0, 100], [80, 100]]
        let payload: [String: Any] = [
            "ok": true, "game": "tcgp:3", "w": 896, "h": 1200, "cards": [row, badQuad]
        ]
        let data = try JSONSerialization.data(withJSONObject: payload)
        let detections = try NSPRecognition.decode(data, pack: pack(), maxCards: 2)
        XCTAssertEqual(detections.compactMap { $0.matches.first?.productID }, [633018, 101])
        let outline = try XCTUnwrap(detections.first?.outline)
        XCTAssertEqual(outline.points.first?.x, 0.125)
        XCTAssertNil(detections.last?.outline)
        XCTAssertNil(try NSPRecognition.decode(response([row]), pack: pack(), maxCards: 1).first?.outline)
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
        XCTAssertNil(chineseMatch.reviewSuggestion(game: hosted.name, pack: hosted))
        XCTAssertNil(chineseMatch.reviewSuggestion(game: "Pokémon", pack: selectedPack))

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
