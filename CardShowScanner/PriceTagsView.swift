import SwiftUI
import SwiftData

/// Opening this foreground workspace finds the printer; printing stays explicit.
@MainActor struct PriceTagsView: View {
    @Environment(\.scenePhase) private var scenePhase
    @Environment(\.modelContext) private var context
    @Environment(\.dismiss) private var dismiss
    @State private var finishedSourceBatch = false
    @State private var store: ShowBudgetStore
    @State private var approvals = TagApprovalStore.shared
    @State private var queue = LabelPrintQueue.shared
    @State private var printOrder: LabelPrintReceipt?
    @State private var printer = NiimbotPrinter.shared
    @State private var gamePreferences = InventoryGamePreferences.shared
    @State private var paperPreferences: LabelPaperPreferences
    @State private var batch: BatchRequest?
    @State private var destination: Destination?
    @State private var selectedSourceID: ShowInventorySource.ID?
    @State private var sourceGame: String
    @State private var selectedSourceName: String?
    @State private var selectedInventoryLocation: ShowInventoryLocation?
    private let pinnedInventoryLocation: ShowInventoryLocation?
    private let followsSharedGameSelection: Bool
    private let returnToSource: Bool

    private enum Destination: Hashable { case custom, graded, bulk, queue, printer, lists }

    private struct BatchRequest: Identifiable {
        let id = UUID()
        let mode: InventoryLabelBatchMode
        let inventory: [ShowInventoryItem]
        let inventoryLocation: ShowInventoryLocation
        let sourceID: ShowInventorySource.ID?
        let sourceName: String?
    }

    private var activityState: DiagnosticActivityState {
        DiagnosticActivityState(labelCount: queue.entries.count, pendingCount: queue.pendingCount,
            completedCount: queue.completedCount, failedCount: queue.failedCount,
            uncertainCount: queue.uncertainCount, printerConnected: printer.isConnected,
            rollReading: printer.isReadingRoll)
    }

    init(store: ShowBudgetStore? = nil, paperPreferences: LabelPaperPreferences = .shared,
         initialSourceID: ShowInventorySource.ID? = nil, initialGame: String? = nil, initialSourceName: String? = nil,
         inventoryLocation: ShowInventoryLocation? = nil, returnToSource: Bool = false) {
        let store = store ?? .shared
        self.returnToSource = returnToSource
        pinnedInventoryLocation = inventoryLocation
        let locations = ShowWebsiteLocations.shared
        let location: ShowInventoryLocation
        if let inventoryLocation {
            location = inventoryLocation
        } else {
            let recent = locations.lastBrowsedInventory
            let available = locations.availableLocations
            let fallback = recent ?? available.first ?? .unassigned
            if !store.availableInventorySources(in: fallback).isEmpty {
                location = fallback
            } else {
                location = available.first { !store.availableInventorySources(in: $0).isEmpty } ?? fallback
            }
        }
        _selectedInventoryLocation = State(initialValue: inventoryLocation == nil ? location : nil)
        followsSharedGameSelection = initialGame == nil
        _store = State(initialValue: store)
        _paperPreferences = State(initialValue: paperPreferences)
        _selectedSourceID = State(initialValue: initialSourceID)
        _selectedSourceName = State(initialValue: initialSourceID.flatMap { id in
            InventorySourcePicker.displayNames(store.availableInventorySources(in: location))[id]
        } ?? initialSourceName)
        _sourceGame = State(initialValue: initialGame ?? "")
    }

    private var availableLocations: [ShowInventoryLocation] { ShowWebsiteLocations.shared.availableLocations }
    private var inventoryLocation: ShowInventoryLocation {
        pinnedInventoryLocation ?? selectedInventoryLocation ?? availableLocations.first ?? .legacyDefault
    }
    private var newLabelSummary: String {
        let settings = PriceTagDesignStore.shared
        if settings.error != nil && settings.choice != .builtIn { return "Templates unavailable" }
        if let design = settings.choice.resolve(for: inventoryLocation, in: settings) { return design.name }
        if settings.style == .cardDetails { return settings.style.title }
        let position = paperPreferences.pricePosition.title
        return settings.sellerName.map { $0 + " · " + position } ?? position
    }

    private var inventoryIncluded: Bool { availableLocations.contains(inventoryLocation) }
    private var sourceOptions: [ShowInventorySource] { store.availableInventorySources(in: inventoryLocation) }
    private var sourceInventory: [ShowInventoryItem] {
        inventoryIncluded ? store.availableInventory(forSource: selectedSourceID, location: inventoryLocation) : []
    }
    private var gameSelection: Binding<String> {
        selectedSourceID == nil && followsSharedGameSelection ? $gamePreferences.selectedGame : $sourceGame
    }
    private var gameInventory: [ShowInventoryItem] {
        InventoryGameFilter.filtered(sourceInventory, game: gameSelection.wrappedValue)
    }
    private var hasWaitingBatch: Bool {
        !queue.isLoaded || queue.entries.contains { $0.state != .completed }
    }

    private var queueButton: some View {
        Button {
            DiagnosticLog.shared.activity(.action, screen: .priceTags, action: .openQueue, state: activityState)
            destination = .queue
        } label: {
            HStack {
                Label(!hasWaitingBatch ? "Saved Print Queue" :
                      !queue.isLoaded || queue.uncertainCount > 0 ? "Check Previous Batch" : "Resume Saved Batch",
                      systemImage: "tray.full")
                Spacer()
                Text(queueStatus).foregroundStyle(.secondary).monospacedDigit()
            }.frame(minHeight: 44).contentShape(Rectangle())
        }.accessibilityValue(queueStatus)
            .accessibilityIdentifier("priceTags.queue")
    }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 14) {
                if hasWaitingBatch {
                    queueButton.padding(.horizontal)
                        .background(Color.accentColor.opacity(0.09), in: RoundedRectangle(cornerRadius: 14))
                }
                if let last = queue.printReceipts.first { lastOrderButton(last) }
                if pinnedInventoryLocation == nil { quickTags }
                inventoryScope
                batchActions
                if pinnedInventoryLocation != nil && !returnToSource { quickTags }
                if !store.isLoaded || !approvals.isLoaded {
                    VStack(alignment: .leading, spacing: 10) {
                        Text(store.error ?? approvals.error ?? "Saved pricing data is unavailable.")
                            .font(.footnote).foregroundStyle(.orange)
                        Button("Reload Saved Data") { store.reload(); approvals.reload() }
                    }
                } else if !inventoryIncluded {
                    ContentUnavailableView("Inventory excluded", systemImage: "shippingbox",
                        description: Text("Include this inventory in Settings to print its price tags."))
                } else if gameInventory.isEmpty {
                    ContentUnavailableView("No available cards", systemImage: "shippingbox",
                        description: Text(gameSelection.wrappedValue.isEmpty
                            ? "Choose a source with available stock, or add cards to Show Inventory."
                            : "Choose All Games or another game in this source."))
                }
                if selectedSourceID == nil {
                    finishedScanHistoryLink
                    rescanResultsLink
                }
                printerStatus
                VStack(spacing: 0) {
                    if !hasWaitingBatch {
                        queueButton
                        Divider().padding(.vertical, 8)
                    }
                    Button {
                        DiagnosticLog.shared.activity(.action, screen: .priceTags, action: .openPrinterSettings, state: activityState)
                        destination = .printer
                    } label: {
                        HStack {
                            Label("Printer Settings", systemImage: "printer")
                            Spacer()
                            Image(systemName: "chevron.right").font(.caption).foregroundStyle(.secondary)
                        }
                    }.accessibilityIdentifier("priceTags.printer")
                }
                .font(.subheadline.weight(.semibold)).padding(18)
                .background(Color(uiColor: .secondarySystemGroupedBackground), in: RoundedRectangle(cornerRadius: 18))
            }.padding(16)
        }
        .background(Color(uiColor: .systemGroupedBackground))
        .navigationTitle("Price Tags").navigationBarTitleDisplayMode(.inline)
        .quickFeedback(.labels, screen: "Price Tags")
        .toolbar {
            ToolbarItem(placement: .topBarTrailing) {
                ClearLabelPrintQueueButton(identifier: "priceTags.clearQueue", activityScreen: .priceTags,
                                           inventoryLocation: pinnedInventoryLocation)
            }
        }
        .sheet(item: $printOrder) { order in
            NavigationStack {
                LabelPrintReceiptView(queue: queue, initial: order, showsHistory: true) { printOrder = nil }
            }
        }
        .sheet(item: $batch, onDismiss: {
            if finishedSourceBatch { finishedSourceBatch = false; dismiss() }
        }) { request in
            InventoryLabelFlowView(inventory: request.inventory,
                marketQuotes: TagPricingContext.currentQuotes(inventory: request.inventory, context: context,
                    location: request.inventoryLocation, store: store),
                mode: request.mode, inventoryStore: store,
                inventoryLocation: request.inventoryLocation, sourceID: request.sourceID, sourceName: request.sourceName,
                ignoreGameFilter: true,
                paperPreferences: paperPreferences, onPrintingCompleted: finishPrinting)
        }
        .navigationDestination(item: $destination) { route in
            switch route {
            case .lists:
                PriceTagListPicker(store: store)
            case .custom:
                CustomPriceTagView(paperPreferences: paperPreferences, inventoryLocation: inventoryLocation,
                                   onPrintingCompleted: finishPrinting)
            case .graded:
                CustomPriceTagView(graded: .manual, paperPreferences: paperPreferences, inventoryLocation: inventoryLocation,
                                   onPrintingCompleted: finishPrinting)
            case .bulk:
                CustomPriceTagView(isBulk: true, paperPreferences: paperPreferences, inventoryLocation: inventoryLocation,
                                   onPrintingCompleted: finishPrinting)
            case .queue:
                LabelPrintQueueView(onPrintingCompleted: finishPrinting)
            case .printer:
                LabelPrinterSettingsView(inventoryLocation: inventoryLocation, onPrintingCompleted: finishPrinting)
            }
        }
        .onAppear {
            DiagnosticLog.shared.activity(.screen, screen: .priceTags, state: activityState)
            printer.startPriceTagsConnection()
        }
        .onDisappear { DiagnosticLog.shared.activity(.exit, screen: .priceTags, state: activityState) }
        .onChange(of: scenePhase) { _, phase in
            if phase == .active { printer.startPriceTagsConnection() }
        }
    }

    private func finishPrinting() {
        DiagnosticLog.shared.activity(.outcome, screen: .priceTags, action: .finish, state: activityState)
        if returnToSource {
            if batch != nil {
                finishedSourceBatch = true
            } else if let selectedSourceID, !queue.entries.isEmpty,
                      queue.entries.allSatisfy({ $0.inventorySourceID == selectedSourceID && $0.stockLocation == inventoryLocation }) {
                // Resuming this source's saved queue skips the editor sheet.
                dismiss()
                return
            }
        }
        batch = nil
        destination = nil
    }

    private var inventoryPicker: some View {
        Picker("Inventory", selection: Binding(get: { inventoryLocation }, set: { next in
            guard availableLocations.contains(next), next != inventoryLocation else { return }
            selectedInventoryLocation = next
            selectedSourceID = nil; selectedSourceName = nil; sourceGame = ""
        })) {
            if !inventoryIncluded { Text(inventoryLocation.title).tag(inventoryLocation).disabled(true) }
            ForEach(availableLocations) { location in Text(location.title).tag(location) }
        }
        .pickerStyle(.menu)
        .disabled(queue.isPrinting || batch != nil)
        .accessibilityValue(inventoryLocation.title)
        .accessibilityIdentifier("priceTags.inventoryPicker")
    }

    private var queueStatus: String {
        guard queue.isLoaded else { return "Needs attention" }
        if queue.uncertainCount > 0 { return "Check \(queue.uncertainCount)" }
        return queue.entries.filter { $0.state != .completed }.count.formatted()
    }

    private func lastOrderButton(_ last: LabelPrintReceipt) -> some View {
        Button { printOrder = last } label: {
            HStack {
                Label("Last Print Order", systemImage: "checklist")
                Spacer()
                if last.confirmed.isEmpty {
                    Text("Unconfirmed").foregroundStyle(.orange)
                } else {
                    Text("\(last.applied.count)/\(last.confirmed.count) applied")
                        .monospacedDigit().foregroundStyle(.secondary)
                }
                Image(systemName: "chevron.right").font(.caption)
            }.frame(minHeight: 44).contentShape(Rectangle())
        }
        .font(.subheadline.weight(.semibold))
        .accessibilityIdentifier("priceTags.lastPrintOrder")
    }

    private var quickTags: some View {
        HStack(alignment: .top, spacing: 10) {
            if pinnedInventoryLocation == nil {
                Button { destination = .lists } label: {
                    VStack(spacing: 7) {
                        Image(systemName: "list.bullet.rectangle").font(.title3)
                        Text("Lists").font(.subheadline.weight(.semibold))
                    }.frame(maxWidth: .infinity, minHeight: 56).padding(.vertical, 7)
                        .background(Color.accentColor.opacity(0.10), in: RoundedRectangle(cornerRadius: 14))
                }.accessibilityLabel("Print From List").accessibilityIdentifier("priceTags.lists")
            }
            quickTag(.custom, "Custom", symbol: "square.and.pencil", identifier: "priceTags.custom")
            quickTag(.graded, "Graded", symbol: "medal", identifier: "priceTags.graded")
            quickTag(.bulk, "2 for $1", symbol: "tray.2", identifier: "priceTags.bulk")
        }
    }

    private func quickTag(_ route: Destination, _ title: String, symbol: String, identifier: String) -> some View {
        Button {
            DiagnosticLog.shared.activity(.action, screen: .priceTags, action: route == .bulk ? .openBulk : .openCustom,
                state: activityState)
            destination = route
        } label: {
            VStack(spacing: 7) {
                Image(systemName: symbol).font(.title3)
                Text(title).font(.subheadline.weight(.semibold)).multilineTextAlignment(.center)
            }
            .frame(maxWidth: .infinity, minHeight: 56).padding(.vertical, 7)
            .background(Color.accentColor.opacity(0.10), in: RoundedRectangle(cornerRadius: 14))
        }.accessibilityIdentifier(identifier)
    }

    private var inventoryScope: some View {
        VStack(spacing: 0) {
            HStack {
                if pinnedInventoryLocation == nil, !availableLocations.isEmpty {
                    inventoryPicker
                } else {
                    Text(inventoryLocation.title).font(.headline)
                        .accessibilityIdentifier("priceTags.inventoryLocation")
                }
                Spacer()
                Text("\(gameInventory.reduce(0) { $0 + $1.quantity }.formatted()) cards")
                    .font(.subheadline.monospacedDigit()).foregroundStyle(.secondary)
            }.padding(.horizontal, 16).frame(minHeight: 46)
            Divider().padding(.leading, 16)
            InventorySourcePicker(sources: sourceOptions, selection: Binding(get: { selectedSourceID }, set: { id in
                selectedSourceID = id
                selectedSourceName = id.flatMap { InventorySourcePicker.displayNames(sourceOptions)[$0] }
                sourceGame = ""
            }), unavailableName: selectedSourceName, identifier: "priceTags.source", allTitle: "All Sources")
                .disabled(returnToSource)
            Divider().padding(.leading, 16)
            gamePicker
        }
        .background(Color(uiColor: .secondarySystemGroupedBackground), in: RoundedRectangle(cornerRadius: 18))
    }

    private var batchActions: some View {
        // Compute stock coverage once. All counts and buttons use the same
        // location, source, game, and confirmed copies as the editor.
        let stock = gameInventory
        let counts = InventoryLabelBatch.requirements(mode: .priceChanged, inventory: stock,
            inventoryStore: store, sourceID: selectedSourceID, inventoryLocation: inventoryLocation,
            approvals: approvals, queueEntries: queue.entries)
        func count(_ mode: InventoryLabelBatchMode) -> Int? {
            guard approvals.isLoaded else { return nil }
            return InventoryLabelBatch.selectedCopies(mode: mode, inventory: stock, store: approvals,
                scannedLabels: counts.scannedLabels, unprintedCopies: counts.unprintedCopies,
                changedCopies: counts.changedCopies).values.reduce(0, +)
        }
        return VStack(spacing: 0) {
            batchButton(.custom, title: "Choose Cards", subtitle: "Search and select individual copies",
                symbol: "checklist", count: nil, identifier: "priceTags.chooseCards")
            Divider().padding(.leading, 64)
            batchButton(.unprinted, title: "Missing Tags", subtitle: "No printed or readable price on file",
                symbol: "tag", count: count(.unprinted))
            Divider().padding(.leading, 64)
            batchButton(.changedOnly, title: "Changed Prices Only", subtitle: "Replace existing stickers with a different price",
                symbol: "arrow.triangle.2.circlepath", count: count(.changedOnly))
            Divider().padding(.leading, 64)
            batchButton(.priceChanged, title: "New & Changed Prices", subtitle: "New prices and replacements. Check unreadable scans under Missing Tags.",
                symbol: "tag.circle", count: count(.priceChanged))
            Divider().padding(.leading, 64)
            batchButton(.all, title: "All Cards", subtitle: "Include reprints of current tags",
                symbol: "square.stack.3d.up.fill", count: stock.reduce(0) { $0 + $1.quantity })
        }
        .background(Color(uiColor: .secondarySystemGroupedBackground), in: RoundedRectangle(cornerRadius: 18))
    }

    @ViewBuilder private var finishedScanHistoryLink: some View {
        if !store.finishedInventoryScans(in: inventoryLocation).isEmpty {
            NavigationLink {
                FinishedInventoryScanHistoryView(store: store, paperPreferences: paperPreferences, inventoryLocation: inventoryLocation)
            } label: {
                routeLabel(title: "Finished Scans", subtitle: "View saved sticker counts and preview replacement labels.",
                    symbol: "clock.arrow.circlepath", count: nil)
            }.buttonStyle(.plain).accessibilityIdentifier("priceTags.finishedScans")
        }
    }

    @ViewBuilder private var rescanResultsLink: some View {
        if store.hasInventoryTagResults(in: inventoryLocation) {
            let hasRescan = store.book.rescanTagReport(in: inventoryLocation) != nil
            NavigationLink {
                RescanTagResultsView(store: store, paperPreferences: paperPreferences, inventoryLocation: inventoryLocation)
            } label: {
                routeLabel(title: hasRescan ? "Latest Rescan Tags" : "Scanned Price Tags",
                    subtitle: hasRescan ? "See which tags to keep, replace, or check." : "Check the stickers read while adding stock.",
                    symbol: "viewfinder", count: nil)
            }.buttonStyle(.plain).accessibilityIdentifier("priceTags.rescanResults")
        }
    }

    private var gamePicker: some View {
        HStack {
            Text("Game").font(.subheadline.weight(.semibold))
            Spacer()
            Picker("Game", selection: gameSelection) {
                Text("All Games").tag("")
                ForEach(InventoryGameFilter.games(in: sourceInventory, including: gameSelection.wrappedValue), id: \.self) { game in
                    Text(InventoryGameFilter.title(for: game)).tag(game)
                }
            }
            .pickerStyle(.menu).labelsHidden()
            .accessibilityLabel("Game")
            .accessibilityValue(gameSelection.wrappedValue.isEmpty
                ? "All Games" : InventoryGameFilter.title(for: gameSelection.wrappedValue))
            .accessibilityIdentifier("priceTags.game")
        }
        .padding(.horizontal, 16).padding(.vertical, 10)
        .background(Color(uiColor: .secondarySystemGroupedBackground), in: RoundedRectangle(cornerRadius: 18))
    }

    private var printerStatus: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Label(printer.isConnected ? "\(printer.modelName) connected" : "Label printer",
                      systemImage: printer.isConnected ? "checkmark.circle.fill" : "printer")
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(printer.isConnected ? Color.green : Color.primary)
                    .accessibilityIdentifier("priceTags.printerConnection")
                Spacer()
                if printer.isScanning { ProgressView().accessibilityLabel("Searching for printer") }
            }
            Text(printer.status).font(.footnote).foregroundStyle(.secondary)
                .accessibilityIdentifier("priceTags.printerStatus")
            LabelRollEstimateView(printer: printer, pendingLabels: queue.pendingCount, identifier: "priceTags.roll")
            if let error = printer.error {
                Text(error).font(.footnote).foregroundStyle(.orange)
                    .accessibilityIdentifier("priceTags.printerError")
            }
            if !printer.isConnected {
                ForEach(printer.devices) { device in
                    Button {
                        DiagnosticLog.shared.activity(.action, screen: .priceTags, action: .connectPrinter, state: activityState)
                        printer.connect(device.id)
                    } label: {
                        Label(device.name, systemImage: "printer")
                    }
                    .disabled(printer.isPrinting || printer.isConfiguringPaper)
                    .accessibilityIdentifier("priceTags.printerDevice." + device.id.uuidString)
                }
                if !printer.isScanning {
                    Button("Search for Printer") {
                        DiagnosticLog.shared.activity(.action, screen: .priceTags, action: .searchPrinter, state: activityState)
                        printer.startSearch()
                    }
                        .disabled(printer.isPrinting || printer.isConfiguringPaper)
                        .accessibilityIdentifier("priceTags.printerSearch")
                }
            }
            Text(paperPreferences.detectedProduct == nil
                 ? "Last used: \(paperPreferences.size.title) · Check the loaded roll"
                 : "Detected from roll: \(paperPreferences.size.title) · \(paperPreferences.detectedProduct?.paperType == 5 ? "Transparent" : "Gap")")
                .font(.caption).foregroundStyle(.secondary)
                .accessibilityIdentifier("priceTags.paperSize")
            Text("New labels: \(newLabelSummary)")
                .font(.caption).foregroundStyle(.secondary)
                .accessibilityIdentifier("priceTags.pricePosition")
        }
        .padding(16)
        .background(Color(uiColor: .secondarySystemGroupedBackground), in: RoundedRectangle(cornerRadius: 18))
    }

    private func batchButton(_ mode: InventoryLabelBatchMode, title: String, subtitle: String,
                             symbol: String, count: Int?, identifier: String? = nil) -> some View {
        Button {
            guard inventoryIncluded else { return }
            DiagnosticLog.shared.activity(.action, screen: .priceTags,
                action: mode == .all ? .selectAll : .selectCards, state: activityState)
            batch = BatchRequest(mode: mode, inventory: gameInventory, inventoryLocation: inventoryLocation, sourceID: selectedSourceID,
                sourceName: selectedSourceID.flatMap { InventorySourcePicker.displayNames(sourceOptions)[$0] } ?? selectedSourceName)
        } label: {
            routeLabel(title: title, subtitle: subtitle, symbol: symbol, count: count)
        }
        .buttonStyle(.plain)
        .disabled(!inventoryIncluded || !store.isLoaded || !approvals.isLoaded || gameInventory.isEmpty || count == 0)
        .accessibilityIdentifier(identifier ?? "priceTags." + (mode == .priceChanged ? "changed" : mode.rawValue))
    }

    private func routeLabel(title: String, subtitle: String, symbol: String, count: Int?) -> some View {
        HStack(spacing: 14) {
            Image(systemName: symbol).font(.title3.weight(.semibold)).foregroundStyle(.tint)
                .frame(width: 38, height: 38)
                .background(Color.accentColor.opacity(0.1), in: RoundedRectangle(cornerRadius: 13))
            VStack(alignment: .leading, spacing: 5) {
                HStack {
                    Text(title).font(.headline)
                    Spacer(minLength: 4)
                    if let count { Text(count.formatted()).font(.subheadline.monospacedDigit()).foregroundStyle(.secondary) }
                }
                Text(subtitle).font(.caption).foregroundStyle(.secondary)
            }
            Image(systemName: "chevron.right").font(.caption.weight(.semibold)).foregroundStyle(.tertiary)
        }
        .foregroundStyle(.primary).padding(.horizontal, 14).padding(.vertical, 10).frame(maxWidth: .infinity, alignment: .leading)
        .background(Color(uiColor: .secondarySystemGroupedBackground), in: RoundedRectangle(cornerRadius: 20))
        .contentShape(RoundedRectangle(cornerRadius: 20))
    }

}

struct InventorySourcePicker: View {
    let sources: [ShowInventorySource]
    @Binding var selection: ShowInventorySource.ID?
    var unavailableName: String? = nil
    let identifier: String
    var label = "Source"
    var allTitle = "All Working Inventory"

    private var selectedName: String {
        guard let selection else { return allTitle }
        return Self.displayNames(sources)[selection] ?? unavailableName ?? "Selected Source"
    }

    static func displayNames(_ sources: [ShowInventorySource]) -> [ShowInventorySource.ID: String] {
        let groups = Dictionary(grouping: sources) { $0.name.folding(options: [.caseInsensitive, .diacriticInsensitive], locale: .current) }
        let names = sources.map { source in
            let key = source.name.folding(options: [.caseInsensitive, .diacriticInsensitive], locale: .current)
            guard (groups[key]?.count ?? 0) > 1 else { return (source.id, source.name) }
            let details = [source.recordedAt?.formatted(date: .abbreviated, time: .shortened),
                "\(source.quantity.formatted()) cards"].compactMap { $0 }
            return (source.id, ([source.name] + details).joined(separator: " · "))
        }
        let counts = Dictionary(grouping: names, by: { $0.1 })
        return Dictionary(uniqueKeysWithValues: names.map { id, name in
            guard (counts[name]?.count ?? 0) > 1 else { return (id, name) }
            let suffix: String
            switch id {
            case .list(let uuid), .transaction(let uuid): suffix = String(uuid.uuidString.prefix(8))
            case .website(let id): suffix = "Location \(id)"
            case .namedWebsite(let location, let id): suffix = "\(location.title) · \(id)"
            case .unattributed: suffix = "Other Stock"
            }
            return (id, name + " · " + suffix)
        })
    }

    var body: some View {
        let names = Self.displayNames(sources)
        HStack {
            Text(label).font(.subheadline.weight(.semibold))
            Spacer()
            Picker(label, selection: $selection) {
                Text(allTitle).tag(nil as ShowInventorySource.ID?)
                ForEach(sources) { source in Text(names[source.id] ?? source.name).tag(Optional(source.id)) }
                if let selection, !sources.contains(where: { $0.id == selection }) {
                    Text(selectedName).tag(Optional(selection))
                }
            }
            .pickerStyle(.menu).labelsHidden()
            .accessibilityLabel(label).accessibilityValue(selectedName)
            .accessibilityIdentifier(identifier)
        }
        .padding(.horizontal, 16).padding(.vertical, 10)
        .background(Color(uiColor: .secondarySystemGroupedBackground), in: RoundedRectangle(cornerRadius: 18))
    }
}

/// The price-tag shortcut includes untransferred personal lists and
/// completed scans. A transferred list supplies only surviving inventory
/// copies at the chosen location, never its original full list quantity.
@MainActor private struct PriceTagListPicker: View {
    let store: ShowBudgetStore
    @Query(sort: \CardList.createdAt, order: .reverse) private var lists: [CardList]
    @State private var search = ""

    private func matches(_ name: String) -> Bool {
        let query = search.trimmingCharacters(in: .whitespacesAndNewlines)
        return query.isEmpty || name.localizedCaseInsensitiveContains(query)
    }

    private struct LocationLists: Identifiable {
        let id: ShowInventoryLocation
        let sources: [ShowInventorySource]
    }

    private var locations: [LocationLists] {
        ShowWebsiteLocations.shared.availableLocations.compactMap { location in
            let sources = store.availableInventorySources(in: location).filter { source in
                guard case .list = source.id else { return false }
                return source.quantity > 0 && matches(source.name)
            }
            return sources.isEmpty ? nil : LocationLists(id: location, sources: sources)
        }
    }

    var body: some View {
        let personal = lists.filter { !($0.isCardShowInventory) && matches($0.name) &&
            SavedListLabelSource.forList($0, store: store) == .standalone }
        let groups = locations
        return List {
            if !store.isLoaded {
                Text(store.error ?? "Inventory unavailable.")
                Button("Reload Inventory") { store.reload() }
            } else if personal.isEmpty && groups.isEmpty {
                if search.isEmpty {
                    ContentUnavailableView("No printable lists", systemImage: "list.bullet.rectangle",
                        description: Text("Scan a list or add cards to inventory to prepare labels."))
                } else {
                    ContentUnavailableView.search(text: search)
                }
            } else {
                if !personal.isEmpty {
                    Section("Outside inventory") {
                        ForEach(personal) { list in
                            NavigationLink {
                                SavedListPriceTagsView(list: list, store: store)
                            } label: {
                                row(list.name, date: list.createdAt, count: list.quantity)
                            }.accessibilityIdentifier("priceTags.list." + list.id.uuidString)
                        }
                    }
                }
                ForEach(groups) { group in
                    Section(group.id.title) {
                        let names = InventorySourcePicker.displayNames(group.sources)
                        ForEach(group.sources) { source in
                            let title = names[source.id] ?? source.name
                            NavigationLink {
                                PriceTagsView(store: store, initialSourceID: source.id, initialGame: "",
                                    initialSourceName: title, inventoryLocation: group.id, returnToSource: true)
                            } label: {
                                row(title, date: source.recordedAt, count: source.quantity)
                            }
                        }
                    }
                }
            }
        }
        .navigationTitle("Print From List").navigationBarTitleDisplayMode(.inline)
        .searchable(text: $search, placement: .navigationBarDrawer(displayMode: .always), prompt: "List or scan name")
    }

    private func row(_ title: String, date: Date?, count: Int) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(title).font(.headline)
            HStack {
                Text(count == 1 ? "1 card" : "\(count.formatted()) cards")
                if let date { Text(date.formatted(date: .abbreviated, time: .shortened)) }
            }.font(.caption).foregroundStyle(.secondary)
        }
    }
}

@MainActor private struct FinishedInventoryScanHistoryView: View {
    let store: ShowBudgetStore
    let paperPreferences: LabelPaperPreferences
    let inventoryLocation: ShowInventoryLocation

    var body: some View {
        List(store.finishedInventoryScans(in: inventoryLocation)) { scan in
            NavigationLink {
                FinishedInventoryScanSummaryView(store: store, operationID: scan.id, paperPreferences: paperPreferences,
                                                 inventoryLocation: inventoryLocation)
            } label: {
                VStack(alignment: .leading, spacing: 4) {
                    Text(scan.name).font(.headline)
                    Text(scan.recordedAt.formatted(date: .abbreviated, time: .shortened))
                        .font(.caption).foregroundStyle(.secondary)
                    Text(scan.mode == .replace ? "\(scan.totalCopies.formatted()) cards counted"
                         : "\(scan.totalCopies.formatted()) cards added")
                        .font(.caption).foregroundStyle(.secondary)
                }
            }.accessibilityIdentifier("priceTags.finishedScans.\(scan.id.uuidString)")
        }
        .navigationTitle("Finished Scans")
        .navigationBarTitleDisplayMode(.inline)
        .accessibilityIdentifier("priceTags.finishedScans.list")
    }
}

@MainActor struct FinishedInventoryScanSummaryView: View {
    let store: ShowBudgetStore
    let operationID: UUID
    let paperPreferences: LabelPaperPreferences
    let inventoryLocation: ShowInventoryLocation
    let onClose: (() -> Void)?

    init(store: ShowBudgetStore, operationID: UUID, paperPreferences: LabelPaperPreferences = .shared,
         inventoryLocation: ShowInventoryLocation? = nil, onClose: (() -> Void)? = nil) {
        self.store = store
        self.operationID = operationID
        self.paperPreferences = paperPreferences
        self.inventoryLocation = inventoryLocation ?? .legacyDefault
        self.onClose = onClose
    }

    var body: some View {
        RescanTagResultsView(store: store, paperPreferences: paperPreferences,
            inventoryLocation: inventoryLocation, summaryOperationID: operationID, onClose: onClose)
    }
}

@MainActor struct RescanTagResultsView: View {
    let store: ShowBudgetStore
    let paperPreferences: LabelPaperPreferences
    private let inventoryLocation: ShowInventoryLocation
    private let summaryOperationID: UUID?
    private let onClose: (() -> Void)?
    @State private var approvals = TagApprovalStore.shared
    @State private var queue = LabelPrintQueue.shared
    @State private var preview: Preview?

    private enum Preview: Identifiable {
        case market(Set<UUID>)
        case earlierRescan(InventoryLabelRescanBatch)

        var id: String {
            switch self {
            case .market: return "market"
            case .earlierRescan: return "earlierRescan"
            }
        }
    }

    private struct Row: Identifiable {
        let item: ShowInventoryItem
        let keep: Int
        let replace: Int
        let review: Int
        let result: ShowRescanTagRow
        let comparisonAvailable: Bool
        var showsDetectedTags = true
        var earlierReplacement: InventoryLabelRescanBatch.Replacement? = nil

        var id: UUID { item.id }
        var usesMarketComparison: Bool { result.marketReads != nil }
    }

    init(store: ShowBudgetStore, paperPreferences: LabelPaperPreferences,
         inventoryLocation: ShowInventoryLocation? = nil, summaryOperationID: UUID? = nil,
         onClose: (() -> Void)? = nil) {
        self.store = store
        self.paperPreferences = paperPreferences
        self.inventoryLocation = inventoryLocation ?? .legacyDefault
        self.summaryOperationID = summaryOperationID
        self.onClose = onClose
    }

    var body: some View {
        let summary = summaryOperationID.flatMap { id in store.finishedInventoryScans(in: inventoryLocation).first { $0.id == id } }
        let results = summaryOperationID.map { id in store.inventoryTagResults(in: inventoryLocation).filter { $0.operationID == id } }
            ?? store.latestInventoryTagResults(in: inventoryLocation)
        let rows = resultRows(results)
        let marketRows = rows.filter { $0.usesMarketComparison && $0.replace > 0 }
        let marketCount = marketRows.reduce(0) { $0 + $1.replace }
        let hasRescan = store.book.rescanTagReport(in: inventoryLocation) != nil
        let earlierReplacements: [UUID: InventoryLabelRescanBatch.Replacement] = Dictionary(uniqueKeysWithValues: rows.compactMap { row in
            row.earlierReplacement.map { (row.id, $0) }
        })
        let pendingCount = marketCount + earlierReplacements.values.reduce(0) { $0 + $1.copies }
        List {
            if summaryOperationID != nil {
                if let summary {
                    scanSummary(summary, pendingCount: pendingCount)
                    if rows.contains(where: { $0.review > 0 }) {
                        resultSection("Check these cards", rows: rows, count: \.review)
                    }
                } else {
                    ContentUnavailableView("Scan summary unavailable", systemImage: "viewfinder")
                }
            } else if rows.isEmpty {
                ContentUnavailableView("No scanned price tags", systemImage: "viewfinder")
            } else {
                if hasRescan || rows.contains(where: \.usesMarketComparison) {
                    resultSection("Keep Existing Tags", rows: rows, count: \.keep)
                    resultSection("Replace Tags", rows: rows, count: \.replace)
                }
                resultSection("Check Tags", rows: rows, count: \.review)
            }
            if !approvals.isLoaded && results.contains(where: { $0.row.replace > 0 }) {
                Section {
                    Text("Reload saved prices to preview replacement labels.")
                    Button("Reload Saved Prices") { approvals.reload() }
                }
            }
        }
        .navigationTitle(summaryOperationID != nil ? "Finished Scan" : (hasRescan ? "Latest Rescan Tags" : "Scanned Price Tags"))
        .navigationBarTitleDisplayMode(.inline)
        .accessibilityIdentifier(summaryOperationID == nil ? "priceTags.rescanResultsList" : "priceTags.finishedScanSummary")
        .toolbar {
            if let onClose {
                ToolbarItem(placement: .topBarTrailing) {
                    Button("Close", action: onClose)
                        .accessibilityIdentifier("priceTags.finishedScanSummary.close")
                }
            }
        }
        .safeAreaInset(edge: .bottom, spacing: 0) {
            previewActions(marketIDs: Set(marketRows.map(\.id)), marketCount: marketCount,
                earlierReplacements: earlierReplacements)
        }
        .sheet(item: $preview) { selection in
            switch selection {
            case let .market(ids):
                InventoryLabelFlowView(inventory: replacementInventory(matching: ids), mode: .priceChanged,
                    inventoryStore: store, inventoryLocation: inventoryLocation,
                    ignoreGameFilter: true, paperPreferences: paperPreferences,
                    onPrintingCompleted: { preview = nil })
            case let .earlierRescan(batch):
                InventoryLabelFlowView(inventory: store.inventory(in: inventoryLocation), mode: .all, inventoryStore: store,
                    inventoryLocation: inventoryLocation,
                    rescanBatch: batch, paperPreferences: paperPreferences, onPrintingCompleted: { preview = nil })
            }
        }
    }

    @ViewBuilder private func scanSummary(_ scan: ShowInventoryFinishedScan, pendingCount: Int) -> some View {
        Section {
            Text(scan.name).font(.headline)
            Text(scan.recordedAt.formatted(date: .abbreviated, time: .shortened))
                .font(.caption).foregroundStyle(.secondary)
            LabeledContent("Cards in this scan", value: scan.totalCopies.formatted())
                .accessibilityIdentifier("priceTags.finishedScanSummary.copies")
            LabeledContent(scan.mode == .add ? "Added to" : "Replaced inventory in", value: scan.location.title)
                .accessibilityIdentifier("priceTags.finishedScanSummary.action")
            BinderPagesLink(rows: store.scanSourceRows(for: scan.sourceID), sourceID: scan.sourceID)
            if scan.mode == .replace {
                CountResolutionHistoryView(store: store, sourceID: scan.sourceID, location: scan.location)
            }
            if onClose != nil {
                let total = store.inventory(in: scan.location).reduce(0) { $0 + $1.quantity }
                LabeledContent("Now in this location", value: total.formatted())
                    .accessibilityIdentifier("priceTags.finishedScanSummary.total")
            }
        }
        if (scan.mode == .add ? onClose != nil : store.lastInventoryRescanID(in: inventoryLocation) == scan.id),
           ShowWebsiteLocations.shared.includedDestinations[inventoryLocation] != nil {
            Section {
                NavigationLink {
                    ShowInventoryExportView(store: store, pendingQuantity: nil, inventoryLocation: inventoryLocation,
                                            format: .tcgTracking, initialMode: scan.mode == .replace ? .allStock : nil)
                } label: { Label("Export for TCGTracking", systemImage: "square.and.arrow.up") }
                    .accessibilityIdentifier("postShow.exportInventory")
            } footer: {
                Text("Export current stock for this location. Adding the full CSV to existing website stock can duplicate cards.")
            }
        }
        Section("Price tags at finish") {
            if let tags = scan.tags, tags.unchecked != scan.totalCopies {
                LabeledContent("Keep existing tag", value: tags.keep.formatted())
                    .accessibilityIdentifier("priceTags.finishedScanSummary.keep")
                LabeledContent("Needs replacement", value: tags.replace.formatted())
                    .accessibilityIdentifier("priceTags.finishedScanSummary.replace")
                LabeledContent("Check manually", value: tags.review.formatted())
                    .accessibilityIdentifier("priceTags.finishedScanSummary.review")
                if tags.unchecked > 0 {
                    LabeledContent("Unchecked", value: tags.unchecked.formatted())
                        .accessibilityIdentifier("priceTags.finishedScanSummary.unchecked")
                }
            } else if scan.tags != nil {
                Text("Price tags were skipped for this scan.")
                    .foregroundStyle(.secondary)
                    .accessibilityIdentifier("priceTags.finishedScanSummary.unchecked")
            } else {
                Text("Sticker totals aren’t available for this scan.").foregroundStyle(.secondary)
            }
        }
        if approvals.isLoaded, scan.tags.map({ $0.replace > 0 }) == true {
            Section {
                LabeledContent("Replacement labels available now", value: pendingCount.formatted())
                    .accessibilityIdentifier("priceTags.finishedScanSummary.pending")
            }
        }
    }

    @ViewBuilder private func previewActions(marketIDs: Set<UUID>, marketCount: Int,
                                              earlierReplacements: [UUID: InventoryLabelRescanBatch.Replacement]) -> some View {
        let earlierCount = earlierReplacements.values.reduce(0) { $0 + $1.copies }
        if ShowWebsiteLocations.shared.availableLocations.contains(inventoryLocation), marketCount > 0 || earlierCount > 0 {
            VStack(spacing: 8) {
                if marketCount > 0 {
                    Button {
                        preview = .market(marketIDs)
                    } label: {
                        Text("Preview \(marketCount.formatted()) Replacement Labels")
                            .frame(maxWidth: .infinity)
                    }
                    .buttonStyle(.borderedProminent)
                    .disabled(!approvals.isLoaded)
                    .accessibilityIdentifier("priceTags.previewRescanReplacements")
                }
                if let rescanID = store.lastInventoryRescanID(in: inventoryLocation), earlierCount > 0 {
                    Button {
                        preview = .earlierRescan(.init(id: rescanID, replacements: earlierReplacements))
                    } label: {
                        Text(marketCount > 0 ? "Preview \(earlierCount.formatted()) Earlier Rescan Labels"
                            : "Preview \(earlierCount.formatted()) Replacement Labels")
                            .frame(maxWidth: .infinity)
                    }
                    .buttonStyle(.bordered)
                    .accessibilityIdentifier(marketCount == 0 ? "priceTags.previewRescanReplacements"
                        : "priceTags.previewEarlierRescanReplacements")
                }
            }
            .controlSize(.large)
            .padding().background(.bar)
        }
    }

    private func replacementInventory(matching ids: Set<UUID>) -> [ShowInventoryItem] {
        let inventory = store.inventory(in: inventoryLocation).filter { ids.contains($0.id) }
        let planned = InventoryLabelBatch.scannedLabels(inventory: inventory, results: store.inventoryTagResults(in: inventoryLocation),
            approvals: approvals, queueEntries: queue.entries, restockedLots: store.restockedLotsAfterTagCheck(in: inventoryLocation))
        return inventory.filter { item in
            guard let plan = planned[item.id], plan.pendingCopies > 0 else { return false }
            return summaryOperationID.map { $0 == plan.result.operationID } ?? true
        }
    }

    @ViewBuilder private func resultSection(_ title: String, rows: [Row], count: KeyPath<Row, Int>) -> some View {
        let matches = rows.filter { $0[keyPath: count] > 0 }
        Section {
            if matches.isEmpty { Text("None").foregroundStyle(.secondary) }
            ForEach(matches) { row in
                LabeledContent {
                    Text(row[keyPath: count].formatted()).monospacedDigit()
                } label: {
                    VStack(alignment: .leading) {
                        Text(row.item.card.name)
                        Text([row.item.card.set, row.item.card.number, row.item.card.identity.printing,
                              row.item.card.identity.condition, row.item.card.identity.language]
                            .filter { !$0.isEmpty }.joined(separator: " · "))
                            .font(.caption).foregroundStyle(.secondary)
                        if let detectedTags = detectedTagText(for: row, in: count) {
                            if count == \.replace && row.replace < row.result.replace {
                                Text("Originally detected \(detectedTags)")
                                    .font(.caption).foregroundStyle(.secondary)
                            } else {
                                Text("Detected \(detectedTags)")
                                    .font(.caption).foregroundStyle(.secondary)
                            }
                        }
                    }
                }
            }
        } header: {
            Text(title)
        } footer: {
            if count == \.review {
                Text("Check unclear stickers, cards without a market quote, and any stock changes.")
            }
        }
    }

    private func resultRows(_ results: [ShowInventoryTagResult]) -> [Row] {
        let currentInventory = store.inventory(in: inventoryLocation)
        let inventory = Dictionary(uniqueKeysWithValues: currentInventory.map { ($0.id, $0) })
        let earlierPrinted = store.lastInventoryRescanID(in: inventoryLocation).map {
            approvals.completedRescanReplacements(rescanID: $0, queueEntries: queue.entries)
        } ?? [:]
        let scanned = InventoryLabelBatch.scannedLabels(inventory: currentInventory,
            results: results, approvals: approvals, queueEntries: queue.entries, restockedLots: store.restockedLotsAfterTagCheck(in: inventoryLocation))
        return results.compactMap { entry -> Row? in
            let row = entry.row
            guard row.checkedQuantity > 0, let item = inventory[row.inventoryID], item.quantity > 0 else { return nil }
            let reviewQuantity = row.uncheckedCopies == nil ? item.quantity : min(item.quantity, row.checkedQuantity)
            let review = Row(item: item, keep: 0, replace: 0, review: reviewQuantity, result: row, comparisonAvailable: false)
            if let planned = scanned[item.id] {
                return Row(item: item, keep: planned.keepCopies, replace: planned.pendingCopies, review: planned.reviewCopies,
                    result: row, comparisonAvailable: planned.comparisonAvailable)
            }
            if row.marketReads != nil, let printedAt = approvals.record(for: item.id)?.lastPrintedAt,
               printedAt >= entry.recordedAt {
                return Row(item: item, keep: min(item.quantity, row.checkedQuantity), replace: 0, review: 0,
                    result: row, comparisonAvailable: true, showsDetectedTags: false)
            }
            guard approvals.isLoaded, let tag = row.approvedTag,
                  row.marketReads == nil,
                  item.quantity == row.stockQuantity,
                  approvals.record(for: item.id)?.approvedTag == tag else { return review }
            let pending = max(0, row.replace - earlierPrinted[item.id, default: 0])
            let replacement = pending > 0
                ? InventoryLabelRescanBatch.Replacement(copies: pending, stockQuantity: item.quantity, tag: tag) : nil
            return Row(item: item, keep: row.keep, replace: pending, review: row.review, result: row,
                comparisonAvailable: true, earlierReplacement: replacement)
        }.sorted { left, right in
            let names = left.item.card.name.localizedStandardCompare(right.item.card.name)
            return names == .orderedSame ? left.id.uuidString < right.id.uuidString : names == .orderedAscending
        }
    }

    private func detectedTagText(for row: Row, in count: KeyPath<Row, Int>) -> String? {
        guard row.showsDetectedTags else { return nil }
        let tags: [ShowRescanDetectedTag]
        if count == \.keep { tags = row.result.matchingStickers }
        else if count == \.replace { tags = row.result.replacementStickers }
        else { tags = row.comparisonAvailable ? row.result.reviewStickers : row.result.detectedTags ?? [] }
        guard !tags.isEmpty else { return nil }
        if row.item.quantity != row.result.stockQuantity, count != \.review {
            guard tags.count == 1, let tag = tags.first else { return nil }
            return "\(tag.tag.displayText) × \(row[keyPath: count].formatted())"
        }
        return tags.map { "\($0.tag.displayText) × \($0.copies.formatted())" }.joined(separator: ", ")
    }
}

/// The same foreground action is available throughout label preparation.
/// It removes saved print work without changing inventory or sticker prices.
@MainActor struct ClearLabelPrintQueueButton: View {
    let identifier: String
    let activityScreen: DiagnosticActivityScreen
    let inventoryLocation: ShowInventoryLocation?
    @State private var queue = LabelPrintQueue.shared
    @State private var printer = NiimbotPrinter.shared
    @State private var confirming = false
    @State private var failure: String?

    init(identifier: String = "labels.clearQueue", activityScreen: DiagnosticActivityScreen = .labelQueue,
         inventoryLocation: ShowInventoryLocation? = nil) {
        self.identifier = identifier; self.activityScreen = activityScreen
        self.inventoryLocation = inventoryLocation
    }

    private var busy: Bool { queue.isPrinting || printer.isPrinting || printer.isConfiguringPaper }
    private var empty: Bool { queue.isLoaded && queue.entries.isEmpty }

    var body: some View {
        Button {
            DiagnosticLog.shared.activity(.action, screen: activityScreen, action: .clearQueue)
            confirming = true
        } label: {
            Label("Clear Print Queue", systemImage: "trash")
        }
        .disabled(busy || empty || !queue.belongsToInventory(inventoryLocation))
        .accessibilityIdentifier(identifier)
        .confirmationDialog("Clear the print queue?", isPresented: $confirming, titleVisibility: .visible) {
            Button("Clear Print Queue", role: .destructive) { clearQueue() }
                .accessibilityIdentifier(identifier + ".confirm")
            Button("Cancel", role: .cancel) {
                DiagnosticLog.shared.activity(.action, screen: activityScreen, action: .cancel)
            }
                .accessibilityIdentifier(identifier + ".cancel")
        } message: {
            Text(confirmationMessage)
        }
        .alert("Unable to Clear Print Queue", isPresented: Binding(get: { failure != nil }, set: {
            if !$0 { failure = nil }
        })) {
            Button("OK", role: .cancel) { failure = nil }
        } message: { Text(failure ?? "") }
    }

    private var confirmationMessage: String {
        let message = queue.isLoaded
            ? "This removes all \(queue.entries.count.formatted()) saved labels and their print progress. Inventory and sticker prices stay unchanged."
            : "This discards the unreadable saved print queue. Inventory and sticker prices stay unchanged."
        return queue.uncertainCount > 0 || !queue.isLoaded
            ? message + " Check any uncertain physical labels before preparing another batch."
            : message
    }

    private func clearQueue() {
        var succeeded = false
        defer {
            DiagnosticLog.shared.activity(.outcome, screen: activityScreen, action: .clearQueue,
                state: DiagnosticActivityState(labelCount: queue.entries.count, pendingCount: queue.pendingCount,
                    completedCount: queue.completedCount, failedCount: queue.failedCount,
                    uncertainCount: queue.uncertainCount, succeeded: succeeded))
        }
        do {
            guard !busy, queue.belongsToInventory(inventoryLocation) else { throw LabelPrinterIssue.printerBusy }
            if queue.isLoaded { try queue.clear() }
            else { try queue.discardSavedQueue() }
            succeeded = true
        } catch { failure = error.localizedDescription }
    }
}
