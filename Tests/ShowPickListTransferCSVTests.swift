import XCTest
@testable import CardShowScanner

final class ShowPickListTransferCSVTests: XCTestCase {
    private let destination = CardShowInventoryLocation(id: 99, name: "Show Case")

    private func target(location: Int, name: String, id: Int = 627, picked: Int,
                        cardName: String = "Starlight", sku: String? = "002510") -> ShowPickListTarget {
        let card = CardCandidate(identity: .init(game: "Pokémon", productID: "p:481", skuID: sku,
            printing: "Reverse Holofoil", language: "Japanese", condition: "Lightly Played"),
            name: cardName, set: "Night Sky", number: "13/101", marketPrice: 5, confidence: 100, printings: ["Reverse Holofoil"])
        let row = CardShowInventoryRow(inventoryID: id, card: card, quantity: 7)
        return .init(stock: .init(location: .init(id: location, name: name), row: row), plannedQuantity: 5, pickedQuantity: picked)
    }

    private func temporaryDirectory() throws -> URL {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: false)
        return url
    }

    private func csvText(_ file: ShowPickListTransferFile) throws -> String {
        try withExtendedLifetime(file) { try String(contentsOf: file.url, encoding: .utf8) }
    }

    func testExportsPickedCopiesFromEachExactLocationWithoutCollapsingInventoryRows() throws {
        let id = try XCTUnwrap(UUID(uuidString: "10000000-0000-0000-0000-000000000001"))
        let list = try ShowPickList(id: id, name: "Weekend", targets: [
            target(location: 41, name: "Show Case", picked: 2),
            target(location: 42, name: "Show Case", picked: 3),
            target(location: destination.id, name: "Former Show Case Name", picked: 1),
            target(location: 42, name: "Show Case", id: 628, picked: 0, cardName: "Unpicked", sku: nil)
        ])
        let export = try ShowPickListTransferCSV.write(list: list, destination: destination)
        XCTAssertEqual(export.destination, destination)
        XCTAssertEqual(export.filename, "Pick-List-10000000-Manual-Transfer-to-99.csv")
        XCTAssertEqual(export.rowCount, 2)
        XCTAssertEqual(export.pickedQuantity, 5)
        XCTAssertEqual(export.alreadyAtDestinationQuantity, 1)
        XCTAssertEqual(list.targets.map(\.pickedQuantity), [2, 3, 1, 0])

        let rows = try csvText(export).components(separatedBy: "\r\n")
        XCTAssertEqual(rows.count, 4)
        XCTAssertTrue(rows[0].hasPrefix("Manifest Type,Pick List ID,Pick List Name,From Website Location ID,"))
        XCTAssertTrue(rows[0].hasSuffix("Picked Copies To Move"))
        let prefix = "\"Manual transfer\",\"\(id.uuidString)\",\"Weekend\","
        let stock = "\"Show Case\",\"99\",\"Show Case\",\"627\",\"002510\",\"p:481\",\"Pokémon\",\"Starlight\",\"Night Sky\",\"13/101\",\"Reverse Holofoil\",\"Lightly Played\",\"Japanese\","
        XCTAssertEqual(rows[1], prefix + "\"41\"," + stock + "\"2\"")
        XCTAssertEqual(rows[2], prefix + "\"42\"," + stock + "\"3\"")
        XCTAssertTrue(rows[3].isEmpty)
    }

    func testQuotesSpecialCharactersAndNeutralizesSpreadsheetFormulas() throws {
        let unsafeCard = " \u{200B}＝1+1,\r\n\"Name\""
        let unsafeLocation = "@Source, \"Shelf\""
        let unsafeDestination = CardShowInventoryLocation(id: 77, name: "+Destination")
        let list = try ShowPickList(name: "=2+2", targets: [
            target(location: 41, name: unsafeLocation, picked: 1, cardName: unsafeCard)
        ])
        let text = try csvText(ShowPickListTransferCSV.write(list: list, destination: unsafeDestination))
        XCTAssertTrue(text.contains("\"'=2+2\""))
        XCTAssertTrue(text.contains("\"'@Source, \"\"Shelf\"\"\""))
        XCTAssertTrue(text.contains("\"'+Destination\""))
        XCTAssertTrue(text.contains("\"' \u{200B}＝1+1,\r\n\"\"Name\"\"\""))
    }

    func testLegacyRowsWithMissingOrUnusableSKUsKeepTheirWebsiteRowIdentifiers() throws {
        let list = try ShowPickList(name: "Legacy", targets: [
            target(location: 41, name: "Back Shelf", id: 627, picked: 1, sku: nil),
            target(location: 41, name: "Back Shelf", id: 628, picked: 2, sku: "unknown")
        ])
        XCTAssertNil(list.destination)
        let export = try ShowPickListTransferCSV.write(list: list, destination: destination)
        let text = try csvText(export)
        XCTAssertEqual(export.rowCount, 2)
        XCTAssertEqual(export.pickedQuantity, 3)
        XCTAssertTrue(text.contains("\"41\",\"Back Shelf\",\"99\",\"Show Case\",\"627\",\"\",\"p:481\""))
        XCTAssertTrue(text.contains("\"41\",\"Back Shelf\",\"99\",\"Show Case\",\"628\",\"\",\"p:481\""))
    }

    func testSavedDestinationAllowsSameIDRenameAndRejectsDifferentIDWithSameName() throws {
        let list = try ShowPickList(name: "Weekend", targets: [target(location: 3, name: "Source", picked: 1)],
                                    destination: destination)
        let renamed = CardShowInventoryLocation(id: destination.id, name: "New Name")
        let export = try ShowPickListTransferCSV.write(list: list, destination: renamed)
        XCTAssertTrue(try csvText(export).contains("\"99\",\"New Name\""))
        XCTAssertEqual(list.destination?.name, "Show Case")
        XCTAssertThrowsError(try ShowPickListTransferCSV.write(list: list, destination: .init(id: 91, name: destination.name))) {
            XCTAssertEqual($0 as? ShowPickListTransferCSV.Failure, .destinationChanged)
        }
    }

    @MainActor func testFinishedRunGeneratesItsTransferFromPersistedOutcomesIncludingCorrections() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = ShowPickListStore(directory: directory)
        let first = target(location: 41, name: "Box A", picked: 0)
        let second = target(location: 42, name: "Box B", picked: 0)
        let list = try await store.create(name: "Weekend", targets: [first, second], destination: destination)
        try store.startPicking(listID: list.id, expectedRevision: store.revision(for: list.id))
        try store.setProgress(.init(pickedQuantity: 2, disposition: .missing), listID: list.id,
                              rowID: first.id, expected: first.progress, nextCursor: second.id)
        let skipped = ShowPickListProgress(pickedQuantity: 0, disposition: .skipped)
        try store.setProgress(skipped, listID: list.id, rowID: second.id, expected: second.progress)
        try store.finishPicking(listID: list.id, expectedRevision: store.revision(for: list.id))

        let reopened = ShowPickListStore(directory: directory)
        try await reopened.open(listID: list.id)
        func manifest() throws -> ShowPickListTransferFile {
            let saved = try XCTUnwrap(reopened.list(id: list.id))
            let destination = try XCTUnwrap(saved.destination)
            return try ShowPickListTransferCSV.write(list: saved, destination: destination, temporaryRoot: directory)
        }
        let initial = try manifest()
        XCTAssertEqual(initial.pickedQuantity, 2)
        XCTAssertEqual(initial.rowCount, 1)
        let initialText = try csvText(initial)
        XCTAssertTrue(initialText.contains("\"41\",\"Box A\",\"99\",\"Show Case\""))
        XCTAssertFalse(initialText.contains("Box B"))

        try reopened.reopenPicking(listID: list.id, expectedRevision: reopened.revision(for: list.id))
        try reopened.setProgress(.init(pickedQuantity: 1, disposition: .skipped), listID: list.id,
                                 rowID: second.id, expected: skipped)
        try reopened.finishPicking(listID: list.id, expectedRevision: reopened.revision(for: list.id))
        let corrected = try manifest()
        XCTAssertEqual(corrected.pickedQuantity, 3)
        XCTAssertEqual(corrected.rowCount, 2)
        XCTAssertTrue(try csvText(corrected).contains("\"42\",\"Box B\",\"99\",\"Show Case\""))
        XCTAssertEqual(try csvText(initial), initialText)
        XCTAssertEqual(reopened.summary(for: list.id)?.missingQuantity, 3)
        XCTAssertEqual(reopened.summary(for: list.id)?.skippedQuantity, 4)
    }

    func testStreamedFileHasExactCSVBytesAcrossBufferFlushesAndOwnsItsTemporaryDirectory() throws {
        let root = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let padding = String(repeating: "x", count: 300)
        let rows = (1...515).map { id in
            target(location: 41, name: "Box A", id: id, picked: 1, cardName: "@ポケモン, \"\(id)\"\r\n" + padding)
        }
        let list = try ShowPickList(name: "Weekend", targets: rows, destination: destination)
        let expectedHeader = "Manifest Type,Pick List ID,Pick List Name,From Website Location ID,From Website Location,"
            + "To Website Location ID,To Website Location,Source Website Inventory Row ID,Exact TCGplayer SKU,"
            + "Catalog Product Reference,Card Game,Card Name,Card Set,Collector Number,Card Printing,"
            + "Card Condition,Card Language,Picked Copies To Move\r\n"
        let expectedRows = rows.map { row in
            "\"Manual transfer\",\"\(list.id.uuidString)\",\"Weekend\",\"41\",\"Box A\",\"99\",\"Show Case\",\"\(row.stock.inventoryID)\","
            + "\"002510\",\"p:481\",\"Pokémon\",\"'@ポケモン, \"\"\(row.stock.inventoryID)\"\"\r\n\(padding)\","
            + "\"Night Sky\",\"13/101\",\"Reverse Holofoil\",\"Lightly Played\",\"Japanese\",\"1\"\r\n"
        }
        let directory: URL
        do {
            let file = try ShowPickListTransferCSV.write(list: list, destination: destination, temporaryRoot: root)
            directory = file.url.deletingLastPathComponent()
            let bytes = try withExtendedLifetime(file) { try Data(contentsOf: file.url) }
            XCTAssertGreaterThan(bytes.count, 128 * 1_024)
            XCTAssertTrue(bytes == Data((expectedHeader + expectedRows.joined()).utf8), "The UTF-8 CSV bytes changed across buffer boundaries")
            XCTAssertEqual(file.rowCount, rows.count)
            XCTAssertEqual(file.pickedQuantity, rows.count)
        }
        XCTAssertFalse(FileManager.default.fileExists(atPath: directory.path))
    }

    @MainActor func testCancelledPartialWriteAndFailedManifestRemoveTheirTemporaryFiles() async throws {
        let root = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let manager = FileManager.default
        let rows = (1...515).map { id in
            target(location: 41, name: "Box A", id: id, picked: 1, cardName: String(repeating: "x", count: 400))
        }
        let destination = self.destination
        let list = try ShowPickList(name: "Weekend", targets: rows, destination: destination)
        var sawPartialFile = false
        let write = Task {
            try ShowPickListTransferCSV.write(list: list, destination: destination, temporaryRoot: root, checkCancellation: {
                if let directory = try manager.contentsOfDirectory(at: root, includingPropertiesForKeys: nil).first,
                   let file = try manager.contentsOfDirectory(at: directory, includingPropertiesForKeys: [.fileSizeKey]).first,
                   let size = try file.resourceValues(forKeys: [.fileSizeKey]).fileSize, size > 0 {
                    sawPartialFile = true
                    withUnsafeCurrentTask { $0?.cancel() }
                }
                try Task.checkCancellation()
            })
        }
        do {
            _ = try await write.value
            XCTFail("Cancellation should prevent publishing a partial CSV")
        } catch {
            XCTAssertTrue(error is CancellationError)
        }
        XCTAssertTrue(sawPartialFile)
        XCTAssertTrue(try manager.contentsOfDirectory(atPath: root.path).isEmpty)

        let allAtDestination = try ShowPickList(name: "Legacy list", targets: [
            target(location: destination.id, name: destination.name, picked: 1)
        ], destination: destination)
        XCTAssertThrowsError(try ShowPickListTransferCSV.write(list: allAtDestination, destination: destination, temporaryRoot: root)) {
            XCTAssertEqual($0 as? ShowPickListTransferCSV.Failure, .alreadyAtDestination)
        }
        XCTAssertTrue(try manager.contentsOfDirectory(atPath: root.path).isEmpty)
    }

    func testNoFileForInvalidDestinationOrNothingToMove() throws {
        func assertFailure(_ expected: ShowPickListTransferCSV.Failure, for rows: [ShowPickListTarget],
                           destination: CardShowInventoryLocation? = nil, file: StaticString = #filePath, line: UInt = #line) throws {
            let list = try ShowPickList(name: "Weekend", targets: rows)
            XCTAssertThrowsError(try ShowPickListTransferCSV.write(list: list, destination: destination ?? self.destination), file: file, line: line) {
                XCTAssertEqual($0 as? ShowPickListTransferCSV.Failure, expected, file: file, line: line)
            }
        }
        try assertFailure(.invalidDestination, for: [target(location: 3, name: "Source", picked: 1)],
                          destination: .init(id: 0, name: "Show Case"))
        try assertFailure(.noPickedCards, for: [target(location: 3, name: "Source", picked: 0)])
        try assertFailure(.alreadyAtDestination, for: [target(location: 99, name: "Renamed later", picked: 1)])
    }

    @MainActor func testCancelledTransferStopsBeforeCheckingForPickedCopies() async throws {
        let list = try ShowPickList(name: "Weekend", targets: [target(location: 3, name: "Source", picked: 0)])
        let destination = self.destination
        let cancelled = Task { try ShowPickListTransferCSV.write(list: list, destination: destination) }
        cancelled.cancel()
        do {
            _ = try await cancelled.value
            XCTFail("Cancellation must prevent generating a transfer manifest")
        } catch {
            XCTAssertTrue(error is CancellationError)
        }
    }
}
