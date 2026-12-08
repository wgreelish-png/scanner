import Foundation

/// A review file for paired, manual moves in TCGTracking. The columns are
/// deliberately different from the website's single-destination stock import.
enum ShowPickListTransferCSV {
    enum Failure: LocalizedError, Equatable {
        case invalidDestination, destinationChanged, noPickedCards, alreadyAtDestination

        var errorDescription: String? {
            switch self {
            case .invalidDestination: "Choose a verified TCGTracking destination."
            case .destinationChanged: "The destination differs from this pick list’s saved location. Review the pick list before exporting."
            case .noPickedCards: "Mark at least one copy picked to create a transfer manifest."
            case .alreadyAtDestination: "All picked copies are recorded at the selected destination."
            }
        }
    }

    static func write(list: ShowPickList, destination: CardShowInventoryLocation,
                      temporaryRoot: URL = FileManager.default.temporaryDirectory,
                      checkCancellation: () throws -> Void = { try Task.checkCancellation() }) throws -> ShowPickListTransferFile {
        try checkCancellation()
        try validate(list: list, destination: destination)
        let manager = FileManager.default
        let directory = temporaryRoot.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try manager.createDirectory(at: directory, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        var finished = false
        defer { if !finished { try? manager.removeItem(at: directory) } }

        let url = directory.appendingPathComponent(filename(list: list, destination: destination))
        guard manager.createFile(atPath: url.path, contents: nil, attributes: [.posixPermissions: 0o600]) else {
            throw CocoaError(.fileWriteUnknown)
        }
        let handle = try FileHandle(forWritingTo: url)
        let bufferSize = 64 * 1_024
        var buffer = Data()
        buffer.reserveCapacity(bufferSize)
        func flush() throws {
            guard !buffer.isEmpty else { return }
            try checkCancellation()
            try handle.write(contentsOf: buffer)
            buffer.removeAll(keepingCapacity: true)
        }
        let counts: (rows: Int, moving: Int, alreadyThere: Int)
        do {
            counts = try render(list: list, destination: destination, checkCancellation: checkCancellation) { line in
                buffer.append(contentsOf: line.utf8)
                if buffer.count >= bufferSize { try flush() }
            }
            try flush()
            try handle.close()
        } catch {
            try? handle.close()
            throw error
        }
        try checkCancellation()
        finished = true
        return ShowPickListTransferFile(url: url, destination: destination, rowCount: counts.rows,
                                        pickedQuantity: counts.moving, alreadyAtDestinationQuantity: counts.alreadyThere)
    }

    private static func validate(list: ShowPickList, destination: CardShowInventoryLocation) throws {
        guard destination.id > 0, CardShowInventoryDecoder.isValidLocationName(destination.name) else {
            throw Failure.invalidDestination
        }
        if let saved = list.destination, saved.id != destination.id { throw Failure.destinationChanged }
        guard list.pickedQuantity > 0 else { throw Failure.noPickedCards }
    }

    private static func filename(list: ShowPickList, destination: CardShowInventoryLocation) -> String {
        "Pick-List-\(list.id.uuidString.prefix(8))-Manual-Transfer-to-\(destination.id).csv"
    }

    private static func render(list: ShowPickList, destination: CardShowInventoryLocation, checkCancellation: () throws -> Void,
                               append: (String) throws -> Void) throws -> (rows: Int, moving: Int, alreadyThere: Int) {
        let header = ["Manifest Type", "Pick List ID", "Pick List Name", "From Website Location ID", "From Website Location",
                      "To Website Location ID", "To Website Location", "Source Website Inventory Row ID", "Exact TCGplayer SKU",
                      "Catalog Product Reference", "Card Game", "Card Name", "Card Set", "Collector Number", "Card Printing",
                      "Card Condition", "Card Language", "Picked Copies To Move"]
        try append(header.joined(separator: ",") + "\r\n")
        let listID = list.id.uuidString
        let destinationID = String(destination.id)
        var rows = 0, moving = 0, alreadyThere = 0
        for (index, target) in list.targets.enumerated() {
            if index.isMultiple(of: 256) { try checkCancellation() }
            guard target.pickedQuantity > 0 else { continue }
            let stock = target.stock
            if stock.location.id == destination.id {
                alreadyThere += target.pickedQuantity
                continue
            }
            let card = stock.card, identity = card.identity
            let sku = LeftoverStockReconciliation.validSKU(identity.skuID) ?? ""
            let fields = ["Manual transfer", listID, list.name, String(stock.location.id), stock.location.name,
                          destinationID, destination.name, String(stock.inventoryID), sku, identity.productID,
                          identity.game, card.name, card.set, card.number, identity.printing, identity.condition,
                          identity.language, String(target.pickedQuantity)]
            try append(fields.map(Self.escape).joined(separator: ",") + "\r\n")
            rows += 1
            moving += target.pickedQuantity
        }
        try checkCancellation()
        guard rows > 0 else { throw Failure.alreadyAtDestination }
        return (rows, moving, alreadyThere)
    }

    private static let formulaPrefixes = Set("=+-@＝＋－＠".unicodeScalars)

    private static func escape(_ value: String) -> String {
        // Spreadsheet importers can strip whitespace and format characters
        // before deciding whether a cell contains a formula.
        let significant = value.unicodeScalars.first {
            !CharacterSet.whitespacesAndNewlines.contains($0) && $0.properties.generalCategory != .format
        }
        return CSVExportService.escape(significant.map(formulaPrefixes.contains) == true ? "'" + value : value)
    }
}

/// Retain the finished file until the save or share controller completes.
final class ShowPickListTransferFile: Identifiable, Sendable {
    let url: URL
    let destination: CardShowInventoryLocation
    let rowCount: Int
    let pickedQuantity: Int
    let alreadyAtDestinationQuantity: Int

    var id: URL { url }
    var filename: String { url.lastPathComponent }

    fileprivate init(url: URL, destination: CardShowInventoryLocation, rowCount: Int, pickedQuantity: Int,
                     alreadyAtDestinationQuantity: Int) {
        self.url = url
        self.destination = destination
        self.rowCount = rowCount
        self.pickedQuantity = pickedQuantity
        self.alreadyAtDestinationQuantity = alreadyAtDestinationQuantity
    }

    deinit { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
}
