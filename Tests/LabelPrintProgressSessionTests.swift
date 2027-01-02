import XCTest
@testable import CardShowScanner

@MainActor final class LabelPrintProgressSessionTests: XCTestCase {
    private func entries(_ count: Int) throws -> [LabelQueueEntry] {
        let paper = InventoryLabelSize.small30x14
        let raster = LabelRaster(width: 96, height: paper.feedDots,
            data: Data(repeating: 0x80, count: paper.feedDots * 12))
        return try (1...count).map { copy in
            try LabelQueueEntry(customPriceCents: 500, raster: raster, copyNumber: copy, paperSize: paper)
        }
    }

    private func savedListCopies(_ count: Int) throws -> [LabelQueueEntry] {
        let card = CardCandidate(identity: .init(game: "Pokémon", productID: "p:2", printing: "Holofoil", condition: "Lightly Played"),
            name: "Blastoise", set: "Base Set 2", number: "002/130", marketPrice: 12,
            imageURL: URL(string: "https://example.com/card.jpg?token=private"), confidence: 100, printings: ["Holofoil"])
        var draft = InventoryLabelDraft(savedRowID: UUID(), card: card)
        draft.copies = count
        draft.askingPriceText = "17"
        let raster = try InventoryLabelRenderer.renderRaster(draft)
        return try (1...count).map { try LabelQueueEntry(savedListDraft: draft, raster: raster, copyNumber: $0) }
    }

    private func queue(_ rows: [LabelQueueEntry], storage providedStorage: ProgressQueueStorage? = nil) throws -> LabelPrintQueue {
        let bytes = try JSONEncoder().encode(ProgressQueueDocument(version: 1, entries: rows))
        let storage = providedStorage ?? ProgressQueueStorage(bytes: bytes)
        storage.bytes = bytes
        return LabelPrintQueue(url: FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString),
            read: { _ in storage.bytes }, write: { data, _ in
                if storage.failsWrites { throw ProgressStorageFailure.injected }
                storage.bytes = data
            })
    }

    private func waitForFinalAcknowledgement(_ sender: ProgressGatedSender) async {
        for _ in 0..<100 where !sender.isWaiting { await Task.yield() }
        XCTAssertTrue(sender.isWaiting)
    }

    func testDraftReplacementRequiresApprovalOfTheExactUnsentCopies() throws {
        var rows = try entries(2)
        rows[0].state = .failed
        rows[0].lastIssue = .notConnected
        let queue = try queue(rows)
        let controller = LabelDirectPrintController()
        var preparations = 0
        controller.prepare(queue: queue) { preparations += 1 }
        XCTAssertEqual(preparations, 0)
        XCTAssertEqual(controller.replacement?.count, 2)
        controller.replacement = nil // Keep Draft
        XCTAssertEqual(queue.entries, rows)
        controller.prepare(queue: queue) { preparations += 1 }
        let stale = try XCTUnwrap(controller.replacement)
        controller.replacement = nil
        try queue.retry(ids: [rows[0].id])
        XCTAssertFalse(stale.confirm(queue: queue), "The same IDs in different states are a new draft")
        XCTAssertEqual(preparations, 0)
        controller.prepare(queue: queue) { preparations += 1 }
        let approved = try XCTUnwrap(controller.replacement)
        controller.replacement = nil
        XCTAssertTrue(approved.confirm(queue: queue))
        XCTAssertFalse(approved.confirm(queue: queue), "Repeated callbacks cannot print twice")
        XCTAssertEqual(preparations, 1)
        XCTAssertEqual(queue.pendingCount, 2)
    }

    func testNoExtraTapForEmptyOrCompletedQueueAndNoReplacementOfUnconfirmedOutput() async throws {
        let queue = try queue([])
        let controller = LabelDirectPrintController()
        var preparations = 0
        controller.prepare(queue: queue) { preparations += 1 }
        XCTAssertNil(controller.replacement)
        XCTAssertEqual(preparations, 1)
        try queue.replace(with: savedListCopies(2))
        let printer = ProgressImmediateSender()
        await queue.start(using: printer)
        let receipt = try XCTUnwrap(queue.currentPrintReceipt)
        controller.prepare(queue: queue) { preparations += 1 }
        XCTAssertNil(controller.replacement)
        XCTAssertEqual(preparations, 2)
        try queue.replaceForNewBatch(with: savedListCopies(2))
        XCTAssertEqual(queue.printReceipts.first?.id, receipt.id)
        let interrupted = ProgressImmediateSender()
        interrupted.uncertainAt = 1
        await queue.start(using: interrupted)
        XCTAssertEqual(queue.uncertainCount, 1)
        controller.prepare(queue: queue) { preparations += 1 }
        XCTAssertNil(controller.replacement)
        XCTAssertEqual(preparations, 2)
        XCTAssertEqual(interrupted.sends, 1)
    }

    func testDeferredPrintRejectsReorderingEvenIfAllLabelIDsAreUnchanged() async throws {
        // Mark opposite scan positions so the second tap would change the strip.
        let rows = try savedListCopies(2)
        let queue = try queue([rows[0].withScanPosition(1), rows[1].withScanPosition(0)])
        let sender = ProgressImmediateSender()
        let session = LabelPrintProgressSession()
        XCTAssertTrue(session.start(queue: queue, using: sender, deferUntilPresented: true))
        try queue.reorderPending(using: .scanOrder)
        XCTAssertEqual(queue.entries.map(\.id), [rows[1].id, rows[0].id])
        session.presentationDidAppear()
        await session.waitUntilFinished()
        XCTAssertEqual(sender.sends, 0)
        XCTAssertEqual(queue.pendingCount, 2)
        XCTAssertTrue(session.issue?.contains("queue changed") == true)
        session.close()
        XCTAssertTrue(session.start(queue: queue, using: sender))
        await session.waitUntilFinished()
        XCTAssertEqual(session.receipt?.confirmed.map(\.id), [rows[1].id, rows[0].id])
        XCTAssertTrue(session.isPresented)
        XCTAssertFalse(try session.completePresentation(queue: queue))
        session.close()
        XCTAssertTrue(try session.completePresentation(queue: queue))
        XCTAssertFalse(try session.completePresentation(queue: queue))
        XCTAssertEqual(sender.sends, 2)
    }

    func testDirectEditorRetainsOwnershipUntilDismissalCleanupFinishes() async throws {
        let first = try queue(entries(1)), next = try queue(entries(1))
        let sender = ProgressGatedSender(), later = ProgressImmediateSender()
        let controller = LabelDirectPrintController()
        XCTAssertTrue(controller.start(queue: first, using: sender))
        XCTAssertTrue(controller.isBusy)
        controller.progress.presentationDidAppear()
        await waitForFinalAcknowledgement(sender)
        XCTAssertFalse(try controller.completePresentation(queue: first))
        XCTAssertTrue(controller.isBusy, "A visible progress sheet still owns the editor")
        sender.finish(); await controller.progress.waitUntilFinished()
        XCTAssertFalse(controller.progress.isPresented)
        XCTAssertTrue(controller.isBusy, "Final ACK starts dismissal, not another editor job")
        XCTAssertFalse(controller.start(queue: next, using: later))
        XCTAssertEqual(later.sends, 0)
        XCTAssertTrue(try controller.completePresentation(queue: first))
        XCTAssertFalse(controller.isBusy); XCTAssertTrue(first.entries.isEmpty)
        XCTAssertTrue(controller.start(queue: next, using: later))
        controller.progress.presentationDidAppear()
        await controller.progress.waitUntilFinished()
        XCTAssertEqual(later.sends, 1)
        XCTAssertTrue(try controller.completePresentation(queue: next))
    }

    func testStopAfterPresentationBeforeDispatchSendsNoLabels() async throws {
        let queue = try queue(entries(1)), sender = ProgressImmediateSender(), session = LabelPrintProgressSession()
        XCTAssertTrue(session.start(queue: queue, using: sender, deferUntilPresented: true))
        session.presentationDidAppear()
        session.stop(queue: queue, using: sender)
        await session.waitUntilFinished()
        XCTAssertEqual(sender.sends, 0)
        XCTAssertEqual(queue.pendingCount, 1); XCTAssertEqual(queue.uncertainCount, 0)
        XCTAssertFalse(session.isRunning); XCTAssertFalse(session.didSucceed)
    }

    func testStaleRunCancellationCannotStopANewerJobEvenWhenLabelIDsAreReused() async throws {
        let rows = try entries(1), queue = try queue(rows), first = ProgressGatedSender()
        var oldRun: UUID?, currentRun: UUID?
        let oldTask = Task { @MainActor in await queue.start(using: first, onStarted: { oldRun = $0 }) }
        await waitForFinalAcknowledgement(first)
        let oldID = try XCTUnwrap(oldRun)
        first.finish(); await oldTask.value
        var rejectedCallback = false
        await queue.start(using: first, onStarted: { _ in rejectedCallback = true })
        XCTAssertFalse(rejectedCallback, "A rejected start cannot claim a queue generation")
        try queue.replace(with: rows)
        let current = ProgressGatedSender(holdsPhysicalProof: true)
        let currentTask = Task { @MainActor in await queue.start(using: current, onStarted: { currentRun = $0 }) }
        for _ in 0..<100 where !current.isWaitingForPhysicalProof { await Task.yield() }
        XCTAssertTrue(current.isWaitingForPhysicalProof)
        let currentID = try XCTUnwrap(currentRun)
        XCTAssertNotEqual(oldID, currentID)
        queue.stop(using: first, runID: oldID)
        XCTAssertEqual(current.cancels, 0, "An old owner cannot cancel a reused label ID in a new job")
        XCTAssertTrue(queue.isPrinting)
        queue.stop(using: current, runID: currentID)
        await currentTask.value
        XCTAssertEqual(current.cancels, 1); XCTAssertEqual(queue.uncertainCount, 1)
    }

    func testAllPhysicalCopiesCanBeConfirmedWhileProgressStillWaitsForFinalJobAcknowledgement() async throws {
        let queue = try queue(entries(2)), sender = ProgressGatedSender(), session = LabelPrintProgressSession()
        XCTAssertTrue(session.start(queue: queue, using: sender))
        await waitForFinalAcknowledgement(sender)
        XCTAssertEqual(session.completed(in: queue.entries), 2)
        XCTAssertEqual(session.total, 2)
        XCTAssertEqual(session.status(in: queue.entries, printerStatus: "Uploading"), "Finishing print job…")
        XCTAssertTrue(queue.isPrinting)
        XCTAssertTrue(session.isRunning)
        XCTAssertTrue(session.isPresented)
        XCTAssertFalse(session.didSucceed, "The last physical receipt cannot dismiss the sheet before PrintEnd completes")
        sender.finish()
        await session.waitUntilFinished()
        XCTAssertFalse(queue.isPrinting)
        XCTAssertTrue(queue.lastRunCompletedSuccessfully)
        XCTAssertTrue(session.didSucceed)
        XCTAssertFalse(session.isPresented)
        XCTAssertEqual(queue.entries.count, 2, "Successful navigation preserves all completion receipts")
    }

    func testCustomCompletionClearsOnlyAfterFinalAcknowledgementAndPresentationDismissal() async throws {
        let queue = try queue(entries(2)), sender = ProgressGatedSender(), session = LabelPrintProgressSession()
        session.start(queue: queue, using: sender)
        await waitForFinalAcknowledgement(sender)
        XCTAssertFalse(try session.completePresentation(queue: queue))
        XCTAssertEqual(queue.completedCount, 2, "A full counter alone cannot clear labels")
        sender.finish()
        await session.waitUntilFinished()
        XCTAssertEqual(session.completed(in: queue.entries), 2, "The final counter stays visible until progress dismisses")
        XCTAssertTrue(try session.completePresentation(queue: queue))
        XCTAssertTrue(queue.entries.isEmpty)
        queue.reload()
        XCTAssertTrue(queue.entries.isEmpty, "Successful custom cleanup must survive relaunch")
        XCTAssertFalse(try session.completePresentation(queue: queue), "Repeated sheet dismissal cannot repeat cleanup or navigation")
    }

    func testSuccessfulMixedJobRetiresOnlyItsCustomCopiesAndKeepsInventoryAndUnrelatedReceipts() async throws {
        let card = CardCandidate(identity: .init(game: "Pokémon", productID: "p:1", printing: "Normal"),
            name: "Inventory proof", set: "Fixture", number: "1", marketPrice: 5, confidence: 100, printings: ["Normal"])
        var draft = InventoryLabelDraft(item: .init(card: card, quantity: 2))
        draft.copies = 2
        draft.askingPriceText = "9"
        let custom = try entries(1)[0]
        let inventory = try LabelQueueEntry(draft: draft, raster: custom.raster, copyNumber: 1)
        let duplicate = try LabelQueueEntry(draft: draft, raster: custom.raster, copyNumber: 2)
        var priorReceipt = try entries(1)[0]
        priorReceipt.state = .completed
        let queue = try queue([priorReceipt, custom, inventory, duplicate]), sender = ProgressGatedSender()
        try queue.reorderPending(using: .priceDescending)
        let session = LabelPrintProgressSession()
        session.start(queue: queue, using: sender)
        await waitForFinalAcknowledgement(sender)
        XCTAssertNil(session.receipt)
        XCTAssertTrue(queue.printReceipts.isEmpty)
        sender.finish(); await session.waitUntilFinished()
        let receipt = try XCTUnwrap(session.receipt)
        XCTAssertEqual(receipt.total, 3)
        XCTAssertEqual(receipt.confirmed.map(\.id), [inventory.id, duplicate.id, custom.id])
        XCTAssertEqual(receipt.confirmed.map(\.copyNumber), [1, 2, 1])
        XCTAssertEqual(receipt.confirmed.map(\.priceText), [inventory.priceText, duplicate.priceText, custom.priceText])
        XCTAssertEqual(receipt.confirmed.first?.cardDetails?.set, "Fixture")
        XCTAssertEqual(receipt.confirmed.first?.location, ShowInventoryLocation.legacyDefault.title)
        XCTAssertNil(receipt.confirmed.last?.location)
        XCTAssertTrue(session.isPresented)
        XCTAssertFalse(try session.completePresentation(queue: queue))
        let retained = queue.entries.filter { $0.id != custom.id }
        session.close()
        XCTAssertTrue(try session.completePresentation(queue: queue))
        XCTAssertEqual(queue.entries, retained, "Inventory proof and custom receipts from an earlier job are unrelated")
        XCTAssertEqual(queue.entries.map(\.id), [priorReceipt.id, inventory.id, duplicate.id])
        XCTAssertTrue(queue.entries.allSatisfy { $0.state == .completed })
    }

    func testSavedListReceiptAndAppliedCopySurviveQueueCleanupAndRelaunch() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let url = directory.appendingPathComponent("queue.json")
        let queue = LabelPrintQueue(url: url), rows = try savedListCopies(2)
        try queue.replace(with: rows)
        let session = LabelPrintProgressSession(), sender = ProgressImmediateSender()
        session.start(queue: queue, using: sender)
        await session.waitUntilFinished()
        let receipt = try XCTUnwrap(session.receipt)
        XCTAssertTrue(session.isPresented)
        queue.toggleApplied(entryID: rows[1].id, receiptID: receipt.id)
        session.close()
        XCTAssertTrue(try session.completePresentation(queue: queue))
        let reopened = LabelPrintQueue(url: url)
        XCTAssertTrue(reopened.entries.isEmpty)
        let saved = try XCTUnwrap(reopened.printReceipts.first)
        XCTAssertEqual(saved.id, receipt.id)
        XCTAssertEqual(saved.confirmed.map(\.id), rows.map(\.id))
        XCTAssertEqual(saved.applied, [rows[1].id])
        XCTAssertEqual(saved.nextUnappliedID, rows[0].id)
        reopened.toggleApplied(entryID: rows[0].id, receiptID: saved.id)
        XCTAssertNil(try XCTUnwrap(reopened.printReceipts.first).nextUnappliedID)
        reopened.toggleApplied(entryID: rows[1].id, receiptID: saved.id)
        let undone = try XCTUnwrap(reopened.printReceipts.first)
        XCTAssertEqual(undone.nextUnappliedID, rows[1].id)
        XCTAssertEqual(undone.confirmed, saved.confirmed)
        let stickers = reopened.artwork(for: saved)
        XCTAssertEqual(stickers[rows[0].id]?.raster, rows[0].raster)
        XCTAssertEqual(stickers[rows[1].id]?.raster, rows[1].raster)
        let row = try XCTUnwrap(saved.confirmed.first)
        XCTAssertEqual(row.cardName, "Blastoise")
        XCTAssertEqual(row.priceText, rows[0].priceText)
        let details = try XCTUnwrap(row.cardDetails)
        XCTAssertEqual(details.set, "Base Set 2")
        XCTAssertEqual(details.number, "002/130")
        XCTAssertEqual(details.printing, "Holofoil")
        XCTAssertEqual(details.condition, "LP")
        XCTAssertNil(details.imageURL)
        XCTAssertEqual(sender.sends, 2)
    }

    func testPrintedBitmapHistoryStaysBoundedAndMissingArtNeverRequeuesLabels() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let url = directory.appendingPathComponent("queue.json")
        let queue = LabelPrintQueue(url: url), printer = ProgressImmediateSender()
        for _ in 1...7 {
            try queue.replaceForNewBatch(with: savedListCopies(1))
            await queue.start(using: printer)
        }
        try queue.clear()
        let files = try FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)
            .filter { $0.pathExtension == "labels" }
        XCTAssertEqual(files.count, 5)
        let current = try XCTUnwrap(queue.printReceipts.first)
        let file = try XCTUnwrap(files.first { $0.lastPathComponent.contains(current.id.uuidString) })
        try Data("damaged".utf8).write(to: file)
        let restored = LabelPrintQueue(url: url)
        XCTAssertEqual(restored.printReceipts.count, 5)
        XCTAssertEqual(restored.printReceipts.first, current)
        XCTAssertTrue(restored.artwork(for: current).isEmpty)
        XCTAssertEqual(restored.artwork(for: try XCTUnwrap(restored.printReceipts.last)).count, 1)
        XCTAssertFalse(restored.canStart)
        XCTAssertEqual(printer.sends, 7)
    }

    func testInterruptedReceiptSeparatesUncertainFromPendingAndRetryUsesOnlyRemainingCopies() async throws {
        let rows = try savedListCopies(3), queue = try queue(rows)
        let sender = ProgressImmediateSender(), session = LabelPrintProgressSession()
        sender.uncertainAt = 2
        session.start(queue: queue, using: sender)
        await session.waitUntilFinished()
        let first = try XCTUnwrap(session.receipt)
        XCTAssertEqual(first.total, 3)
        XCTAssertEqual(first.confirmed.map(\.id), [rows[0].id])
        XCTAssertEqual(first.uncertain.map(\.id), [rows[1].id])
        XCTAssertEqual(Set(queue.artwork(for: first).keys), [rows[0].id])
        XCTAssertEqual(queue.pendingCount, 1)
        queue.toggleApplied(entryID: rows[1].id, receiptID: first.id)
        XCTAssertTrue(try XCTUnwrap(queue.printReceipts.first).applied.isEmpty)
        session.close()
        try queue.retry(ids: [rows[1].id], acknowledgeUncertain: true)
        session.start(queue: queue, using: sender)
        await session.waitUntilFinished()
        let retry = try XCTUnwrap(session.receipt)
        XCTAssertNotEqual(first.id, retry.id)
        XCTAssertEqual(retry.confirmed.map(\.id), [rows[1].id, rows[2].id])
        XCTAssertTrue(retry.uncertain.isEmpty)
        XCTAssertEqual(queue.printReceipts.map(\.id), [retry.id, first.id])
        XCTAssertEqual(sender.sends, 4)
    }

    func testPrintOrderSaveFailureNeverMakesConfirmedTagsEligibleForReplay() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let url = directory.appendingPathComponent("queue.json")
        try FileManager.default.createDirectory(at: url.appendingPathExtension("print-order.json"),
                                                withIntermediateDirectories: true)
        let queue = LabelPrintQueue(url: url), sender = ProgressImmediateSender()
        try queue.replace(with: savedListCopies(1))
        await queue.start(using: sender)
        XCTAssertTrue(queue.receiptSaveFailed)
        XCTAssertEqual(queue.printReceipts.first?.confirmed.count, 1)
        XCTAssertTrue(queue.lastRunCompletedSuccessfully)
        XCTAssertNil(queue.error)
        let reopened = LabelPrintQueue(url: url)
        XCTAssertEqual(reopened.completedCount, 1)
        XCTAssertFalse(reopened.canStart)
        await reopened.start(using: sender)
        XCTAssertEqual(sender.sends, 1)
    }

    func testBulkAndWriteInCustomLabelsClearAfterConfirmedCompletionWithoutApprovalProof() async throws {
        let sample = try entries(1)[0]
        for bulk in [false, true] {
            let entry = try LabelQueueEntry(customPriceCents: 0, raster: sample.raster, copyNumber: 1,
                paperSize: sample.paperSize, isBulk: bulk)
            let queue = try queue([entry]), sender = ProgressImmediateSender(), session = LabelPrintProgressSession()
            session.start(queue: queue, using: sender); await session.waitUntilFinished()
            XCTAssertTrue(session.didSucceed)
            XCTAssertEqual(queue.completedCount, 1)
            XCTAssertTrue(try session.completePresentation(queue: queue))
            XCTAssertTrue(queue.entries.isEmpty)
        }
    }

    func testStaleSuccessfulPresentationCannotClearAReplacementQueue() async throws {
        let queue = try queue(entries(1)), sender = ProgressImmediateSender(), session = LabelPrintProgressSession()
        session.start(queue: queue, using: sender); await session.waitUntilFinished()
        let replacement = try entries(2)
        try queue.replace(with: replacement)
        XCTAssertThrowsError(try session.completePresentation(queue: queue)) {
            XCTAssertEqual($0 as? LabelPrintQueueFailure, .invalidSelection)
        }
        XCTAssertEqual(queue.entries, replacement)
        XCTAssertEqual(sender.sends, 1, "Cleanup never sends another label")
    }

    func testCustomCleanupSaveFailureKeepsConfirmedReceiptsAndAllowsReviewWithoutPrintingAgain() async throws {
        let storage = ProgressQueueStorage(bytes: nil)
        let queue = try queue(entries(1), storage: storage), sender = ProgressImmediateSender()
        let session = LabelPrintProgressSession()
        session.start(queue: queue, using: sender); await session.waitUntilFinished()
        let completed = queue.entries, saved = storage.bytes
        storage.failsWrites = true
        XCTAssertThrowsError(try session.completePresentation(queue: queue)) {
            XCTAssertEqual($0 as? LabelPrintQueueFailure, .saveFailed)
        }
        XCTAssertEqual(queue.entries, completed)
        XCTAssertEqual(storage.bytes, saved)
        XCTAssertFalse(queue.isLoaded)
        XCTAssertNotNil(session.issue)
        XCTAssertEqual(sender.sends, 1)
        storage.failsWrites = false; queue.reload()
        XCTAssertTrue(try session.completePresentation(queue: queue))
        XCTAssertTrue(queue.entries.isEmpty)
        XCTAssertEqual(sender.sends, 1)
    }

    func testParentStopAtTheFullCounterCannotBeMistakenForSuccessfulCompletion() async throws {
        let queue = try queue(entries(1)), sender = ProgressGatedSender(), session = LabelPrintProgressSession()
        session.start(queue: queue, using: sender)
        await waitForFinalAcknowledgement(sender)
        queue.stop(using: sender)
        sender.finish()
        await session.waitUntilFinished()
        XCTAssertEqual(session.completed(in: queue.entries), 1)
        XCTAssertFalse(queue.lastRunCompletedSuccessfully)
        XCTAssertFalse(session.didSucceed)
        XCTAssertTrue(session.isPresented, "A stopped job stays available for review even when buffered output completed")
        XCTAssertNotNil(session.issue)
        let kept = queue.entries
        XCTAssertFalse(try session.completePresentation(queue: queue))
        XCTAssertEqual(queue.entries, kept, "An interrupted custom job must remain reviewable")
        XCTAssertEqual(sender.cancels, 1)
        session.close()
        XCTAssertFalse(session.isPresented)
    }

    func testFailedJobKeepsProgressOpenForExplicitQueueReview() async throws {
        let queue = try queue(entries(1)), sender = ProgressGatedSender(failsBeforeProof: true)
        let session = LabelPrintProgressSession()
        session.start(queue: queue, using: sender)
        await session.waitUntilFinished()
        XCTAssertFalse(session.didSucceed)
        XCTAssertFalse(session.isRunning)
        XCTAssertTrue(session.isPresented)
        XCTAssertEqual(session.completed(in: queue.entries), 0)
        XCTAssertEqual(queue.uncertainCount, 1)
        XCTAssertNotNil(session.issue)
        let kept = queue.entries
        XCTAssertFalse(try session.completePresentation(queue: queue))
        XCTAssertEqual(queue.entries, kept, "Uncertain custom labels are never auto-cleared")
    }

    func testFinalAcknowledgementFailureKeepsReviewOpenAfterEveryPhysicalCopyWasConfirmed() async throws {
        let queue = try queue(entries(1)), sender = ProgressGatedSender(finalOutcome: .uncertain(.writeFailed))
        let session = LabelPrintProgressSession()
        session.start(queue: queue, using: sender)
        await waitForFinalAcknowledgement(sender)
        XCTAssertEqual(session.completed(in: queue.entries), 1)
        sender.finish()
        await session.waitUntilFinished()
        XCTAssertFalse(queue.lastRunCompletedSuccessfully)
        XCTAssertFalse(session.didSucceed)
        XCTAssertFalse(session.isRunning)
        XCTAssertTrue(session.isPresented)
        XCTAssertNotNil(session.issue)
        XCTAssertEqual(queue.completedCount, 1, "Failed final acknowledgement must preserve physical completion receipts")
    }

    func testInactiveAppCannotAutoNavigateWhenTheJobReturns() async throws {
        let queue = try queue(entries(1)), sender = ProgressGatedSender(), session = LabelPrintProgressSession()
        session.start(queue: queue, using: sender, canFinish: { false })
        await waitForFinalAcknowledgement(sender)
        sender.finish()
        await session.waitUntilFinished()
        XCTAssertTrue(queue.lastRunCompletedSuccessfully)
        XCTAssertFalse(session.didSucceed)
        XCTAssertFalse(session.isRunning)
        XCTAssertTrue(session.isPresented)
        XCTAssertNotNil(session.issue)
    }

    func testProgressOnlyCountsPendingCopiesFromThisExplicitJob() async throws {
        var rows = try entries(3)
        rows[0].state = .completed
        let queue = try queue(rows), sender = ProgressGatedSender(), session = LabelPrintProgressSession()
        session.start(queue: queue, using: sender)
        await waitForFinalAcknowledgement(sender)
        XCTAssertEqual(queue.completedCount, 3)
        XCTAssertEqual(session.total, 2)
        XCTAssertEqual(session.completed(in: queue.entries), 2)
        XCTAssertFalse(session.requestedIDs.contains(rows[0].id))
        sender.finish()
        await session.waitUntilFinished()
        XCTAssertTrue(session.didSucceed)
    }

    func testAcceptedUploadCannotAdvanceConfirmedPrintedCountOrDismissProgress() async throws {
        let queue = try queue(entries(3)), sender = ProgressGatedSender(holdsPhysicalProof: true)
        let session = LabelPrintProgressSession()
        session.start(queue: queue, using: sender)
        for _ in 0..<100 where !sender.isWaitingForPhysicalProof { await Task.yield() }
        XCTAssertTrue(sender.isWaitingForPhysicalProof)
        XCTAssertEqual(sender.uploadProgress?.fraction, 1)
        XCTAssertEqual(session.total, 3)
        XCTAssertEqual(session.completed(in: queue.entries), 0)
        XCTAssertTrue(queue.entries.allSatisfy { $0.state == .sending })
        XCTAssertTrue(session.isPresented)
        XCTAssertFalse(session.didSucceed)
        sender.confirmPhysicalCopies()
        await waitForFinalAcknowledgement(sender)
        XCTAssertEqual(session.completed(in: queue.entries), 3)
        XCTAssertNil(sender.uploadProgress)
        XCTAssertTrue(session.isPresented, "Physical confirmation still waits for final job acknowledgement")
        XCTAssertFalse(session.didSucceed)
        sender.finish()
        await session.waitUntilFinished()
        XCTAssertTrue(session.didSucceed)
        XCTAssertFalse(session.isPresented)
    }

    func testOpeningAnAlreadyCompletedQueueDoesNotPresentOrAutoNavigate() throws {
        var rows = try entries(1)
        rows[0].state = .completed
        let queue = try queue(rows), sender = ProgressImmediateSender(), session = LabelPrintProgressSession()
        XCTAssertFalse(session.start(queue: queue, using: sender))
        XCTAssertFalse(session.isPresented)
        XCTAssertFalse(session.didSucceed)
        XCTAssertEqual(sender.sends, 0)
        XCTAssertEqual(queue.entries, rows)
    }

    func testEvenASynchronousSenderWaitsUntilTheProgressSheetAppears() async throws {
        let queue = try queue(entries(1)), sender = ProgressImmediateSender(), session = LabelPrintProgressSession()
        XCTAssertTrue(session.start(queue: queue, using: sender, deferUntilPresented: true))
        let requested = session.requestedIDs
        XCTAssertFalse(session.start(queue: queue, using: sender, deferUntilPresented: true),
                       "A second Print tap must not replace or duplicate an outstanding presentation intent")
        XCTAssertEqual(session.requestedIDs, requested)
        for _ in 0..<3 { await Task.yield() }
        XCTAssertTrue(session.isPresented)
        XCTAssertTrue(session.isRunning)
        XCTAssertEqual(sender.sends, 0, "Success cannot happen before SwiftUI has established the progress presentation")
        session.presentationDidAppear()
        session.presentationDidAppear()
        await session.waitUntilFinished()
        XCTAssertEqual(sender.sends, 1, "Repeated appearance never starts a second print")
        XCTAssertTrue(session.didSucceed)
        XCTAssertFalse(session.isPresented)
    }

    func testBackgroundOrPauseBeforePresentationCancelsTheIntentWithoutSendingOnReturn() async throws {
        let queue = try queue(entries(1)), sender = ProgressImmediateSender(), session = LabelPrintProgressSession()
        let original = queue.entries
        session.start(queue: queue, using: sender, deferUntilPresented: true)
        session.stop(queue: queue, using: sender)
        session.presentationDidAppear()
        await session.waitUntilFinished()
        XCTAssertEqual(sender.sends, 0)
        XCTAssertFalse(session.didSucceed)
        XCTAssertFalse(session.isRunning)
        XCTAssertTrue(session.isPresented)
        XCTAssertEqual(queue.entries, original)
        XCTAssertFalse(queue.isPrinting)
    }

    func testChangedQueueBeforePresentationCannotPrintADifferentBatch() async throws {
        let queue = try queue(entries(1)), sender = ProgressImmediateSender(), session = LabelPrintProgressSession()
        session.start(queue: queue, using: sender, deferUntilPresented: true)
        try queue.clear()
        session.presentationDidAppear()
        await session.waitUntilFinished()
        XCTAssertEqual(sender.sends, 0)
        XCTAssertFalse(session.didSucceed)
        XCTAssertFalse(session.isRunning)
        XCTAssertTrue(session.isPresented)
        XCTAssertTrue(session.issue?.contains("queue changed") == true)
    }
}

private struct ProgressQueueDocument: Codable { let version: Int; let entries: [LabelQueueEntry] }
@MainActor private final class ProgressQueueStorage {
    var bytes: Data?
    var failsWrites = false
    init(bytes: Data?) { self.bytes = bytes }
}
private enum ProgressStorageFailure: Error { case injected }

@MainActor private final class ProgressImmediateSender: LabelPrinterSending {
    var sends = 0
    var uncertainAt: Int?
    func printLabel(_ raster: LabelRaster) async -> LabelSendOutcome {
        sends += 1
        return sends == uncertainAt ? .uncertain(.writeFailed) : .completed
    }
    func cancelPrinting() {}
}

@MainActor private final class ProgressGatedSender: LabelContinuousPrinterSending {
    let failsBeforeProof: Bool
    let finalOutcome: LabelSendOutcome
    let holdsPhysicalProof: Bool
    var cancels = 0
    private(set) var uploadProgress: NiimbotUploadProgress?
    private var continuation: CheckedContinuation<Void, Never>?
    private var proofContinuation: CheckedContinuation<Bool, Never>?
    var isWaiting: Bool { continuation != nil }
    var isWaitingForPhysicalProof: Bool { proofContinuation != nil }
    init(failsBeforeProof: Bool = false, finalOutcome: LabelSendOutcome = .completed, holdsPhysicalProof: Bool = false) {
        self.failsBeforeProof = failsBeforeProof
        self.finalOutcome = finalOutcome
        self.holdsPhysicalProof = holdsPhysicalProof
    }
    func printLabel(_ raster: LabelRaster) async -> LabelSendOutcome { .notSent(.unsupportedResponse) }
    func cancelPrinting() {
        cancels += 1
        let waiting = proofContinuation; proofContinuation = nil
        waiting?.resume(returning: false)
    }
    func confirmPhysicalCopies() {
        let waiting = proofContinuation; proofContinuation = nil
        waiting?.resume(returning: true)
    }
    func finish() { let waiting = continuation; continuation = nil; waiting?.resume() }

    func printContinuously(_ rasters: [LabelRaster],
                           beforePages: @escaping @MainActor ([Int]) async throws -> Void,
                           afterPages: @escaping @MainActor ([Int]) async throws -> Void) async -> LabelSendOutcome {
        do {
            let pages = Array(rasters.indices)
            try await beforePages(pages)
            if holdsPhysicalProof {
                uploadProgress = NiimbotUploadProgress(pages: 0..<rasters.count, completedRequests: 4, totalRequests: 4)
                let confirmed = await withCheckedContinuation { proofContinuation = $0 }
                uploadProgress = nil
                guard confirmed, !Task.isCancelled else { return .uncertain(.cancelled) }
            }
            if failsBeforeProof { return .uncertain(.writeFailed) }
            try await afterPages(pages)
            await withCheckedContinuation { continuation = $0 }
            return finalOutcome
        } catch { return .notSent(.writeFailed) }
    }
}
