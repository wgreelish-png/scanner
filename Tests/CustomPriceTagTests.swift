import XCTest
@testable import CardShowScanner

@MainActor final class CustomPriceTagTests: XCTestCase {
    private func raster(_ draft: CustomPriceTagDraft) -> LabelRaster {
        LabelRaster(width: draft.paperSize.headDots, height: draft.paperSize.feedDots,
            data: Data(repeating: 0x80, count: 12 * draft.paperSize.feedDots))
    }

    private func inventoryDraft() -> InventoryLabelDraft {
        let card = CardCandidate(identity: .init(game: "Pokémon", productID: "p:42", printing: "Normal"),
            name: "Layout fixture", set: "Set", number: "42", marketPrice: 5, confidence: 100, printings: ["Normal"])
        return InventoryLabelDraft(item: ShowInventoryItem(card: card, quantity: 3, remainingCostCents: 700))
    }

    func testChangingProfileArtworkInvalidatesCustomPreviewAndPreservesQueuedLabel() throws {
        var bytes: Data?
        let queue = LabelPrintQueue(read: { _ in bytes }, write: { data, _ in bytes = data })
        let model = CustomPriceTagModel(queue: queue)
        model.price = "25"
        model.sellerName = "Will"
        model.condition = "Near Mint"
        let first = try XCTUnwrap(model.artworkDraft)
        XCTAssertEqual(first.fields.condition, "NM")
        let preview = try model.previewRaster(for: first)
        XCTAssertTrue(model.prepare())
        let saved = try XCTUnwrap(queue.entries.first)
        XCTAssertEqual(saved.raster, preview)
        model.sellerName = "Mike"
        XCTAssertFalse(model.hasPreparedQueue)
        XCTAssertNotEqual(try model.previewRaster(for: XCTUnwrap(model.artworkDraft)), preview)
        model.style = .cardDetails
        let empty = CustomPriceTagDraft(priceCents: 0, copies: 1, paperSize: .small30x14, style: .cardDetails)
        XCTAssertThrowsError(try InventoryLabelRenderer.renderRaster(empty)) { error in
            XCTAssertTrue(error.localizedDescription.contains("write-in tag"))
        }
        model.cardDescription = "Pikachu"
        model.number = "42"
        let details = try XCTUnwrap(model.artworkDraft)
        XCTAssertNil(details.sellerName)
        XCTAssertEqual(details.style, .cardDetails)
        XCTAssertEqual(details.designedTitle, "Pikachu · 42 · NM")
        XCTAssertNotEqual(try model.previewRaster(for: details), preview)
        XCTAssertEqual(queue.entries.first, saved)
    }

    func testPricePositionPreferencePersistsBothChoicesAcrossReopenWithoutChangingPaperOrMedia() throws {
        let suite = "LabelPricePositionTests." + UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let preferences = LabelPaperPreferences(defaults: defaults)
        XCTAssertEqual(preferences.pricePosition, .right)
        XCTAssertNil(defaults.object(forKey: "niimbotLabelPricePosition"), "Opening an existing app retains its original layout without writing a new choice")
        defaults.set("transparent", forKey: "niimbotPaperMode")
        preferences.select(.small30x15)
        XCTAssertEqual(LabelPricePosition.left.title, "Price Left")
        XCTAssertEqual(LabelPricePosition.right.title, "Price Right")
        for position in LabelPricePosition.allCases {
            preferences.selectPricePosition(position)
            XCTAssertEqual(preferences.pricePosition, position)
            XCTAssertEqual(defaults.string(forKey: "niimbotLabelPricePosition"), position.rawValue)
            let reopened = LabelPaperPreferences(defaults: defaults)
            XCTAssertEqual(reopened.pricePosition, position, "The next print screen and a reopened app must retain the selected side")
            XCTAssertEqual(reopened.size, .small30x15)
            XCTAssertEqual(defaults.string(forKey: "niimbotPaperMode"), "transparent")
        }
    }

    func testUnknownPricePositionPreferenceUsesRightWithoutRewritingUntilExplicitSelection() throws {
        let suite = "UnknownLabelPricePositionTests." + UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        for raw in ["unsupported-position", "", "LEFT"] {
            defaults.set(raw, forKey: "niimbotLabelPricePosition")
            let preferences = LabelPaperPreferences(defaults: defaults)
            XCTAssertEqual(preferences.pricePosition, .right)
            XCTAssertEqual(defaults.string(forKey: "niimbotLabelPricePosition"), raw)
            XCTAssertEqual(LabelPaperPreferences(defaults: defaults).pricePosition, .right)
            preferences.selectPricePosition(.left)
            XCTAssertEqual(LabelPaperPreferences(defaults: defaults).pricePosition, .left)
            XCTAssertEqual(defaults.string(forKey: "niimbotLabelPricePosition"), "left")
        }
    }

    func testInjectedPricePositionPreferencesStayIsolatedFromAnotherSuite() throws {
        let firstSuite = "FirstLabelPositionTests." + UUID().uuidString
        let secondSuite = "SecondLabelPositionTests." + UUID().uuidString
        let first = try XCTUnwrap(UserDefaults(suiteName: firstSuite))
        let second = try XCTUnwrap(UserDefaults(suiteName: secondSuite))
        defer {
            first.removePersistentDomain(forName: firstSuite)
            second.removePersistentDomain(forName: secondSuite)
        }
        let firstPreferences = LabelPaperPreferences(defaults: first)
        firstPreferences.selectPricePosition(.left)
        XCTAssertEqual(LabelPaperPreferences(defaults: first).pricePosition, .left)
        XCTAssertEqual(LabelPaperPreferences(defaults: second).pricePosition, .right)
        XCTAssertNil(second.object(forKey: "niimbotLabelPricePosition"))
    }

    func testInventoryDraftCodablePreservesEachPositionAndDefaultsOnlyTheMissingLegacyField() throws {
        var draft = inventoryDraft()
        draft.askingPriceText = "17"
        draft.copies = 3
        draft.style = .cardDetails
        draft.paperSize = .large50x14
        draft.isManualOverride = true
        for position in LabelPricePosition.allCases {
            draft.pricePosition = position
            let data = try JSONEncoder().encode(draft)
            XCTAssertEqual(try JSONDecoder().decode(InventoryLabelDraft.self, from: data), draft)
        }
        // JSONSerialization bridges edited fixture numbers through Double.
        // Keep the exact 2.34 Codable check above; use binary-exact 2.5 here so
        // that helper cannot alter the cost while testing missing legacy keys.
        draft.profitInputs.acquisitionCost = Decimal(string: "2.5")
        var object = try XCTUnwrap(JSONSerialization.jsonObject(with: JSONEncoder().encode(draft)) as? [String: Any])
        object.removeValue(forKey: "pricePosition")
        let legacyData = try JSONSerialization.data(withJSONObject: object)
        var expected = draft
        expected.pricePosition = .right
        XCTAssertEqual(try JSONDecoder().decode(InventoryLabelDraft.self, from: legacyData), expected,
                       "Every legacy price, quantity, category, cost and metadata field must remain exact")

        for key in ["copies", "style", "paperSize", "isBulk", "isManualOverride"] {
            var missingRequired = object
            missingRequired.removeValue(forKey: key)
            XCTAssertThrowsError(try JSONDecoder().decode(InventoryLabelDraft.self,
                from: JSONSerialization.data(withJSONObject: missingRequired)), "Existing required field: " + key)
        }
        let invalidPositions: [Any] = ["upside-down", NSNull(), 123]
        for invalid in invalidPositions {
            var malformed = object
            malformed["pricePosition"] = invalid
            XCTAssertThrowsError(try JSONDecoder().decode(InventoryLabelDraft.self,
                from: JSONSerialization.data(withJSONObject: malformed)))
        }
        var withoutMarket = object
        withoutMarket.removeValue(forKey: "marketValue")
        expected.marketValue = nil
        XCTAssertEqual(try JSONDecoder().decode(InventoryLabelDraft.self,
            from: JSONSerialization.data(withJSONObject: withoutMarket)), expected,
                       "The existing optional market field stays optional")
    }

    func testChangingPricePositionInvalidatesPreparedCustomOrBulkDraftWithoutChangingQueuedArtifacts() throws {
        for isBulk in [false, true] {
            var bytes: Data?
            var writes = 0
            var rendered: [CustomPriceTagDraft] = []
            let queue = LabelPrintQueue(read: { _ in bytes }, write: { data, _ in bytes = data; writes += 1 })
            let model = CustomPriceTagModel(queue: queue, pricePosition: .right, render: { draft in
                rendered.append(draft)
                return LabelRaster(width: draft.paperSize.headDots, height: draft.paperSize.feedDots,
                    data: Data(repeating: draft.pricePosition == .left ? 0x40 : 0x80, count: 12 * draft.paperSize.feedDots))
            })
            model.isBulk = isBulk
            model.price = isBulk ? "" : "5"
            model.copies = "2"
            XCTAssertEqual(model.draft?.pricePosition, .right)
            XCTAssertTrue(model.prepare())
            let queued = queue.entries, savedBytes = bytes
            XCTAssertTrue(model.hasPreparedQueue)
            model.pricePosition = .left
            XCTAssertEqual(model.draft?.pricePosition, .left)
            XCTAssertFalse(model.hasPreparedQueue)
            XCTAssertFalse(model.prepare(), "Changing the next label cannot replace an existing saved queue")
            XCTAssertEqual(queue.entries, queued)
            XCTAssertEqual(bytes, savedBytes)
            XCTAssertEqual(writes, 1)
            XCTAssertEqual(rendered.count, 1)
            model.pricePosition = .right
            XCTAssertTrue(model.hasPreparedQueue)
            XCTAssertTrue(model.prepare())
            XCTAssertEqual(writes, 1)

            model.pricePosition = .left
            try queue.clear()
            XCTAssertTrue(model.prepare())
            XCTAssertEqual(rendered.map(\.pricePosition), [.right, .left])
            XCTAssertTrue(queue.entries.allSatisfy { $0.raster.data.first == 0x40 && $0.priceCents == (isBulk ? 0 : 500) })
            XCTAssertTrue(queued.allSatisfy { $0.raster.data.first == 0x80 })
            XCTAssertFalse(queue.isPrinting)
        }
    }

    func testManualGradedStickerPreservesTheCardAndGradeInPrintOrderWithoutChangingTheLogo() throws {
        var bytes: Data?
        let queue = LabelPrintQueue(read: { _ in bytes }, write: { data, _ in bytes = data })
        let model = CustomPriceTagModel(queue: queue, graded: .manual)
        model.price = "225"
        XCTAssertNil(model.draft)
        model.cardDescription = "Blastoise Base Set 2 002/130"
        XCTAssertNil(model.draft)
        XCTAssertNil(model.soldListingsURL)
        model.grade = "PSA 8"
        XCTAssertTrue(model.prepare())
        let entry = try XCTUnwrap(queue.entries.first)
        XCTAssertEqual(entry.source, .custom)
        XCTAssertEqual(entry.isGraded, true)
        XCTAssertEqual(entry.cardName, "Blastoise Base Set 2 002/130 · PSA 8")
        XCTAssertNil(entry.inventoryID)
        XCTAssertNil(entry.pricingRevisionID)
        let ordinary = CustomPriceTagDraft(priceCents: 22_500, copies: 1, paperSize: entry.paperSize)
        XCTAssertEqual(entry.raster, try InventoryLabelRenderer.renderRaster(ordinary))
        let restored = LabelPrintQueue(read: { _ in bytes }, write: { _, _ in XCTFail("Opening never prints") })
        var copy = try XCTUnwrap(restored.entries.first)
        XCTAssertEqual(copy, entry)
        copy.state = .completed
        let order = try XCTUnwrap(LabelPrintReceipt(id: UUID(), entries: [copy], requestedIDs: [copy.id]))
        XCTAssertEqual(order.confirmed.first?.cardName, entry.cardName)
        model.grade = "PSA 9"
        XCTAssertFalse(model.hasPreparedQueue)
        XCTAssertTrue(model.prepare(replacingUnprinted: true))
        XCTAssertEqual(queue.entries.first?.cardName, "Blastoise Base Set 2 002/130 · PSA 9")
        XCTAssertNotEqual(queue.entries.first?.id, entry.id)
        XCTAssertFalse(queue.isPrinting)
    }

    func testSoldListingSearchEscapesUserTextAndSendsOnlyTheRequestedSearch() throws {
        let queue = LabelPrintQueue(read: { _ in nil }, write: { _, _ in XCTFail("Searching never prepares labels") })
        let tag = CustomPriceTagModel(queue: queue, graded: .manual)
        tag.cardDescription = "Pokémon + B&W #5/10?x=y&LH_Sold=0"
        tag.grade = "CGC 9.5"
        tag.price = "538"
        let url = try XCTUnwrap(tag.soldListingsURL)
        let components = try XCTUnwrap(URLComponents(url: url, resolvingAgainstBaseURL: false))
        XCTAssertEqual(components.scheme, "https")
        XCTAssertEqual(components.host, "www.ebay.com")
        XCTAssertEqual(components.path, "/sch/i.html")
        XCTAssertNil(components.fragment)
        XCTAssertTrue(url.absoluteString.contains("%2B"))
        XCTAssertEqual(components.queryItems, [
            URLQueryItem(name: "_nkw", value: tag.cardDescription + " CGC 9.5"),
            URLQueryItem(name: "LH_Sold", value: "1"),
            URLQueryItem(name: "LH_Complete", value: "1")
        ])
        tag.grade = "   "
        XCTAssertNil(tag.soldListingsURL)
        XCTAssertNil(tag.draft)
    }

    func testEditorNeverReusesItsOwnPartiallyPrintedOrUncertainQueue() throws {
        struct SavedJob: Encodable {
            let version = 1
            let entries: [LabelQueueEntry]
        }
        var bytes: Data?
        let queue = LabelPrintQueue(read: { _ in bytes }, write: { data, _ in bytes = data })
        let model = CustomPriceTagModel(queue: queue, render: raster)
        model.price = "26"
        model.copies = "2"
        XCTAssertTrue(model.prepare())
        let original = queue.entries
        for state in [LabelQueueState.completed, .uncertain, .failed] {
            var next = original
            next[0].state = state
            next[0].lastIssue = state == .completed ? nil : .writeFailed
            bytes = try JSONEncoder().encode(SavedJob(entries: next))
            queue.reload()
            XCTAssertTrue(queue.isLoaded)
            XCTAssertFalse(model.hasPreparedQueue)
            if state == .failed {
                XCTAssertTrue(model.prepare(replacingUnprinted: true))
                XCTAssertEqual(queue.pendingCount, 2)
                XCTAssertNotEqual(queue.entries.first?.id, original.first?.id)
            } else {
                XCTAssertFalse(model.prepare(replacingUnprinted: true))
                XCTAssertEqual(queue.entries, next)
            }
        }
    }

    func testManualDraftAcceptsZeroAndWholeDollarsWithoutInventoryOrMarket() throws {
        for price in [Int64(0), 100, 500, 11_000] {
            let draft = CustomPriceTagDraft(priceCents: price, copies: 3, paperSize: .small30x14)
            XCTAssertNoThrow(try draft.validate())
            XCTAssertEqual(draft.priceText, price == 0 ? "" : StickerPrice.individual(price).displayText)
            XCTAssertEqual(draft.isBlankPrice, price == 0)
        }
        for price in [Int64(-100), 50, 599] {
            XCTAssertThrowsError(try CustomPriceTagDraft(priceCents: price, copies: 1, paperSize: .small30x14).validate())
        }
        for copies in [0, 101] {
            XCTAssertThrowsError(try CustomPriceTagDraft(priceCents: 500, copies: copies, paperSize: .small30x14).validate())
        }
    }

    func testExplicitCustomZeroPreparesWriteInLabelsWhileEmptyInputAndDealRemainDistinct() throws {
        var bytes: Data?
        let queue = LabelPrintQueue(read: { _ in bytes }, write: { data, _ in bytes = data })
        let model = CustomPriceTagModel(queue: queue, render: raster)
        XCTAssertNil(model.draft, "Opening an empty custom form does not silently select a write-in label")
        model.price = "0"
        let blank = try XCTUnwrap(model.draft)
        XCTAssertTrue(blank.isBlankPrice)
        XCTAssertEqual(blank.priceText, "")
        XCTAssertEqual(blank.priceDescription, "Blank price · write in")
        XCTAssertTrue(model.prepare())
        let entry = try XCTUnwrap(queue.entries.first)
        XCTAssertEqual(entry.blankPrice, true)
        XCTAssertNil(entry.stickerTag)
        XCTAssertNil(entry.pricingRevisionID)
        XCTAssertEqual(entry.priceText, "Blank price · write in")
        XCTAssertFalse(queue.isPrinting)

        try queue.clear()
        model.isBulk = true
        XCTAssertFalse(try XCTUnwrap(model.draft).isBlankPrice)
        XCTAssertEqual(model.draft?.priceText, StickerPrice.twoForOne.displayText)
        XCTAssertTrue(model.prepare())
        XCTAssertEqual(queue.entries.first?.stickerTag, .twoForOne)
        XCTAssertNotEqual(queue.entries.first?.blankPrice, true)
    }

    func testPreparationIsIdempotentAndRestoresExactStandaloneCopiesWithoutPrinting() throws {
        var bytes: Data?
        var writes = 0
        let queue = LabelPrintQueue(read: { _ in bytes }, write: { data, _ in bytes = data; writes += 1 })
        let model = CustomPriceTagModel(queue: queue, render: raster)
        model.price = "5"; model.copies = "3"; model.paperSize = .medium40x12
        XCTAssertTrue(model.prepare())
        let original = queue.entries
        XCTAssertEqual(original.count, 3)
        XCTAssertTrue(original.allSatisfy { $0.source == .custom && $0.inventoryID == nil && $0.pricingRevisionID == nil })
        XCTAssertEqual(original.map(\.copyNumber), [1, 2, 3])
        XCTAssertTrue(original.allSatisfy { $0.priceCents == 500 && $0.paperSize == .medium40x12 && $0.state == .pending })
        XCTAssertFalse(queue.isPrinting)
        XCTAssertTrue(model.prepare())
        XCTAssertEqual(writes, 1)
        XCTAssertEqual(queue.entries, original)
        let reopened = LabelPrintQueue(read: { _ in bytes }, write: { _, _ in XCTFail("Opening never writes or prints") })
        XCTAssertEqual(reopened.entries, original)
        XCTAssertFalse(reopened.isPrinting)
        model.price = "7"
        XCTAssertFalse(model.prepare(), "A changed draft cannot overwrite saved queue progress")
        XCTAssertEqual(queue.entries, original)
    }

    func testFailedSaveRetainsInputsAndAllowsExplicitRetryAfterReload() {
        var bytes: Data?, fail = true
        let queue = LabelPrintQueue(read: { _ in bytes }, write: { data, _ in
            if fail { throw CocoaError(.fileWriteOutOfSpace) }
            bytes = data
        })
        let model = CustomPriceTagModel(queue: queue, render: raster)
        model.price = "9"; model.copies = "2"
        XCTAssertFalse(model.prepare())
        XCTAssertEqual(model.price, "9")
        XCTAssertEqual(model.copies, "2")
        XCTAssertFalse(model.hasPreparedQueue)
        XCTAssertTrue(queue.entries.isEmpty)
        fail = false
        queue.reload()
        XCTAssertTrue(model.prepare())
        XCTAssertEqual(queue.entries.count, 2)
        XCTAssertNil(model.error)
    }

    func testInvalidInputDoesNotRenderOrSave() {
        let queue = LabelPrintQueue(read: { _ in nil }, write: { _, _ in XCTFail("Invalid input cannot save") })
        let model = CustomPriceTagModel(queue: queue, render: { _ in
            XCTFail("Invalid input cannot render")
            throw InventoryLabelFailure.invalidPrice
        })
        for (price, copies) in [("", "1"), ("5.50", "1"), ("5", "101"), ("5", "-1")] {
            model.price = price; model.copies = copies
            XCTAssertNil(model.draft)
            XCTAssertFalse(model.prepare())
        }
        XCTAssertTrue(queue.entries.isEmpty)
    }

    func testStandaloneRasterUsesTheSamePriceOnlyOutputForEveryPaper() throws {
        let card = CardCandidate(identity: .init(game: "Pokémon", productID: "p:42", printing: "Normal"),
            name: "Different metadata", set: "Set", number: "42", marketPrice: 5, confidence: 100, printings: ["Normal"])
        for paper in InventoryLabelSize.allCases {
            var inventory = InventoryLabelDraft(item: ShowInventoryItem(card: card, quantity: 1))
            inventory.askingPriceText = "5"; inventory.style = .priceOnly; inventory.paperSize = paper
            let custom = CustomPriceTagDraft(priceCents: 500, copies: 1, paperSize: paper)
            let rendered = try InventoryLabelRenderer.render(custom)
            XCTAssertEqual(rendered.raster, try InventoryLabelRenderer.render(inventory).raster)
            XCTAssertEqual(rendered.raster.width, paper.headDots)
            XCTAssertEqual(rendered.raster.height, paper.feedDots)
        }
    }

    func testNewDealUsesTheBundleTotalForPreviewQueueAndPrintOrderOnly() throws {
        var bytes: Data?
        let queue = LabelPrintQueue(read: { _ in bytes }, write: { data, _ in bytes = data })
        let model = CustomPriceTagModel(queue: queue)
        model.price = "19"
        model.copies = "2"
        model.kind = .promotion
        model.promotionQuantity = "3"
        model.promotionPrice = "5"
        let original = try XCTUnwrap(model.artworkDraft)
        XCTAssertEqual(original.priceText, "3 for $5")
        let branded = try model.previewRaster(for: original)
        XCTAssertNotEqual(branded, try InventoryLabelRenderer.renderRaster(
            CustomPriceTagDraft(priceCents: 500, copies: 1, paperSize: original.paperSize)))
        model.design = .deal()
        let design = try XCTUnwrap(model.artworkDraft)
        XCTAssertEqual(design.designContent.price, "3 for $5")
        let preview = try model.previewRaster(for: design)
        XCTAssertNotEqual(branded, preview)
        XCTAssertTrue(model.prepare())
        XCTAssertEqual(queue.entries.count, 2, "Deal quantity must not multiply the sticker count")
        for entry in queue.entries {
            XCTAssertEqual(entry.priceText, "3 for $5")
            XCTAssertEqual(entry.raster, preview)
            XCTAssertEqual(entry.promotionQuantity, 3)
            XCTAssertEqual(entry.styleTitle, design.design?.name)
            XCTAssertNil(entry.inventoryID)
            XCTAssertNil(entry.pricingRevisionID)
            XCTAssertNil(entry.stickerTag)
            XCTAssertNil(TagPricingContext.printingIssue(for: entry))
        }
        model.promotionQuantity = "4"
        XCTAssertFalse(model.hasPreparedQueue)
        XCTAssertFalse(model.prepare(), "The saved job must not change without confirmation")
        XCTAssertNotEqual(try model.previewRaster(for: XCTUnwrap(model.artworkDraft)), preview)
        model.kind = .individual
        XCTAssertEqual(model.draft?.priceText, "$19")
        model.isBulk = true
        XCTAssertEqual(model.draft?.priceText, "2 for $1")
        XCTAssertNil(model.draft?.promotionQuantity)
        let loaded = LabelPrintQueue(read: { _ in bytes }, write: { _, _ in XCTFail("Opening a saved job must not rewrite it") })
        XCTAssertEqual(loaded.entries, queue.entries)
        var completed = loaded.entries
        for i in completed.indices { completed[i].state = .completed }
        let receipt = try XCTUnwrap(LabelPrintReceipt(id: UUID(), entries: completed, requestedIDs: Set(completed.map(\.id))))
        XCTAssertEqual(receipt.confirmed.map(\.priceText), ["3 for $5", "3 for $5"])
    }

    func testCustomDealRejectsInvalidInputsAndCannotBecomeAnInventoryOrSavedListProof() throws {
        let queue = LabelPrintQueue(read: { _ in nil }, write: { _, _ in XCTFail("Unexpected queue save") })
        let model = CustomPriceTagModel(queue: queue, render: raster)
        model.kind = .promotion
        for (quantity, total) in [("", "5"), ("1", "5"), ("3", "0"), ("3", "4.50"), ("1000", "5"), ("3", "-1")] {
            model.promotionQuantity = quantity
            model.promotionPrice = total
            XCTAssertNil(model.artworkDraft)
            XCTAssertFalse(model.prepare())
        }
        let draft = inventoryDraft()
        let bits = try InventoryLabelRenderer.renderRaster(draft)
        for entry in [try LabelQueueEntry(draft: draft, raster: bits, copyNumber: 1),
                      try LabelQueueEntry(savedListDraft: draft, raster: bits, copyNumber: 1)] {
            var encoded = try XCTUnwrap(JSONSerialization.jsonObject(with: JSONEncoder().encode(entry)) as? [String: Any])
            encoded["promotionQuantity"] = 3
            let data = try JSONSerialization.data(withJSONObject: encoded)
            let invalid = try JSONDecoder().decode(LabelQueueEntry.self, from: data)
            XCTAssertThrowsError(try invalid.validate())
        }
        XCTAssertThrowsError(try LabelQueueEntry(customPriceCents: 500, raster: bits, copyNumber: 1,
            paperSize: draft.paperSize, gradedCardName: "PSA 8", promotionQuantity: 3))
    }

    func testGradedTemplateUsesSeparateCardAndGradeAndChangingEitherInvalidatesArtwork() throws {
        var bytes: Data?
        let queue = LabelPrintQueue(read: { _ in bytes }, write: { data, _ in bytes = data })
        let model = CustomPriceTagModel(queue: queue, graded: .manual)
        model.cardDescription = "Blastoise"
        model.grade = "PSA 8"
        model.price = "225"
        model.design = .graded()
        let draft = try XCTUnwrap(model.draft)
        XCTAssertEqual(draft.designContent.name, "Blastoise")
        XCTAssertEqual(draft.designContent.grade, "PSA 8")
        let raster = try model.previewRaster(for: draft.artworkDraft)
        XCTAssertTrue(model.prepare())
        let entry = try XCTUnwrap(queue.entries.first)
        XCTAssertEqual(entry.cardName, "Blastoise · PSA 8")
        XCTAssertEqual(entry.raster, raster)
        model.grade = "PSA 9"
        XCTAssertFalse(model.hasPreparedQueue)
        let newGrade = try model.previewRaster(for: XCTUnwrap(model.artworkDraft))
        XCTAssertNotEqual(newGrade, raster)
        model.cardDescription = "Pikachu"
        XCTAssertNotEqual(try model.previewRaster(for: XCTUnwrap(model.artworkDraft)), newGrade)
        XCTAssertEqual(queue.entries.first, entry)
    }

    func testManualGradedSearchAndPrintOrderUseOnlyActiveCardFields() throws {
        let queue = LabelPrintQueue(read: { _ in nil }, write: { _, _ in })
        let model = CustomPriceTagModel(queue: queue, graded: .manual, render: raster)
        model.price = "225"
        model.grade = "PSA 8"
        model.design = .details()
        model.setName = " Base Set 2 "
        model.number = "002/130"
        model.condition = "NM"
        XCTAssertNil(model.soldListingsURL, "Set and number alone cannot identify a graded card")
        model.cardDescription = "Blastoise"
        XCTAssertEqual(try soldQuery(model), "Blastoise Base Set 2 002/130 PSA 8")
        XCTAssertTrue(model.prepare())
        XCTAssertEqual(queue.entries.first?.cardName, "Blastoise Base Set 2 002/130 · PSA 8")
        model.design?.elements.removeAll { $0.kind == .set }
        XCTAssertEqual(try soldQuery(model), "Blastoise 002/130 PSA 8")
        XCTAssertEqual(model.gradedCardName, "Blastoise 002/130 · PSA 8")
        model.design = .graded()
        XCTAssertEqual(try soldQuery(model), "Blastoise PSA 8")
        XCTAssertEqual(model.gradedCardName, "Blastoise · PSA 8")
        XCTAssertEqual(queue.entries.first?.cardName, "Blastoise Base Set 2 002/130 · PSA 8")
    }

    func testResearchSearchAndPrintOrderKeepTheOriginalCardExactlyOnce() throws {
        let card = CardCandidate(identity: .init(game: "Pokémon", productID: "p:42464", printing: "Holofoil"),
            name: "Blastoise", set: "Base Set 2", number: "002/130", marketPrice: 5, confidence: 100, printings: ["Holofoil"])
        let research = ResearchModel(card: card, provider: ConfiguredResearchProvider(), grader: "PSA", grade: "8")
        let context = GradedTagContext(research: research)
        let queue = LabelPrintQueue(read: { _ in nil }, write: { _, _ in })
        let model = CustomPriceTagModel(queue: queue, graded: context, render: raster)
        model.price = "225"
        model.design = .details()
        XCTAssertEqual(context.card, "Blastoise Base Set 2 002/130")
        XCTAssertEqual(try soldQuery(model), context.card + " PSA 8")
        XCTAssertEqual(model.draft?.designContent.name, card.name)
        XCTAssertEqual(model.draft?.designContent.set, card.set)
        XCTAssertEqual(model.draft?.designContent.number, card.number)
        XCTAssertTrue(model.prepare())
        XCTAssertEqual(queue.entries.first?.cardName, context.card + " · PSA 8 · " + context.variant)
        model.design = .graded()
        XCTAssertEqual(try soldQuery(model), context.card + " PSA 8")
        XCTAssertEqual(model.gradedCardName, queue.entries.first?.cardName)
    }

    private func soldQuery(_ model: CustomPriceTagModel) throws -> String {
        let url = try XCTUnwrap(model.soldListingsURL)
        let components = try XCTUnwrap(URLComponents(url: url, resolvingAgainstBaseURL: false))
        return try XCTUnwrap(components.queryItems?.first { $0.name == "_nkw" }?.value)
    }

    func testFailedTemplateLoadRequiresExplicitBuiltInChoiceEvenWithCachedDesign() throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: url) }
        let store = PriceTagDesignStore(url: url)
        let queue = LabelPrintQueue(read: { _ in nil }, write: { _, _ in XCTFail("No printing expected") })
        let model = CustomPriceTagModel(queue: queue)
        let design = PriceTagDesign.deal()
        try store.save(design)
        try store.setDefault(design.id)
        model.design = design
        XCTAssertTrue(model.designIsReady(for: .automatic, location: nil, in: store))
        try Data([0xFF]).write(to: url)
        store.reload()
        XCTAssertNotNil(store.error)
        XCTAssertFalse(model.designIsReady(for: .automatic, location: nil, in: store))
        XCTAssertFalse(model.designIsReady(for: .template(design.id), location: nil, in: store))
        XCTAssertFalse(model.designIsReady(for: .builtIn, location: nil, in: store))
        model.design = nil
        let cold = PriceTagDesignStore(url: url)
        XCTAssertFalse(model.designIsReady(for: .automatic, location: nil, in: cold))
        XCTAssertTrue(model.designIsReady(for: .builtIn, location: nil, in: cold))
    }

    func testTemplateMetadataAndArtworkSurviveReorderingAndReloadWithoutTheTemplate() throws {
        var bytes: Data?
        let queue = LabelPrintQueue(read: { _ in bytes }, write: { data, _ in bytes = data })
        var draft = inventoryDraft()
        let original = try LabelQueueEntry(draft: draft, raster: InventoryLabelRenderer.renderRaster(draft), copyNumber: 1)
        XCTAssertNil(original.designName)
        XCTAssertEqual(original.styleTitle, draft.style.title)
        draft.design = .branded()
        draft.design?.name = "Table A"
        let bits = try InventoryLabelRenderer.renderRaster(draft)
        let stock = try LabelQueueEntry(draft: draft, raster: bits, copyNumber: 1)
        let list = try LabelQueueEntry(savedListDraft: draft, raster: bits, copyNumber: 1)
        try queue.replace(with: [list.withScanPosition(1), original.withScanPosition(2), stock.withScanPosition(0)])
        try queue.reorderPending(using: .scanOrder)
        XCTAssertEqual(queue.entries.map(\.id), [stock.id, list.id, original.id])
        draft.design?.name = "Table B"
        let restored = LabelPrintQueue(read: { _ in bytes }, write: { _, _ in XCTFail("Unexpected save") })
        XCTAssertEqual(restored.entries, queue.entries)
        XCTAssertEqual(restored.entries.map(\.styleTitle), ["Table A", "Table A", draft.style.title])
        XCTAssertEqual(restored.entries.first?.raster, bits)
        for invalid in ["", " ", "name\nbreak", String(repeating: "a", count: 49)] {
            XCTAssertThrowsError(try LabelQueueEntry(customPriceCents: 500, raster: bits, copyNumber: 1,
                paperSize: draft.paperSize, designName: invalid))
        }
    }
}
