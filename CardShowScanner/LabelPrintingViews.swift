import SwiftUI
import UIKit
import Observation

/// Normal label editors start one explicit job and present progress directly.
/// Saved queue/retry UI remains available for inspection or interrupted output.
@MainActor @Observable final class LabelDirectPrintController {
    let progress = LabelPrintProgressSession()
    private(set) var isBusy = false

    /// An editor can replace a wholly unsent batch without first emptying the
    /// queue. Bind consent to the exact pending and failed copies it showed.
    @MainActor final class DraftReplacement {
        private let entries: [LabelQueueEntry]
        private var action: (@MainActor () -> Void)?
        var count: Int { entries.count }

        init(entries: [LabelQueueEntry], action: @escaping @MainActor () -> Void) {
            self.entries = entries
            self.action = action
        }

        func confirm(queue: LabelPrintQueue) -> Bool {
            defer { action = nil }
            guard let action, queue.hasUnsentDraft, queue.entries == entries else { return false }
            action()
            return true
        }
    }

    var replacement: DraftReplacement?

    func prepare(queue: LabelPrintQueue, _ action: @escaping @MainActor () -> Void) {
        guard !isBusy, replacement == nil, queue.canPrepareNewBatch else { return }
        if queue.hasUnsentDraft {
            replacement = DraftReplacement(entries: queue.entries, action: action)
        } else {
            action()
        }
    }
    #if DEBUG
    @ObservationIgnored let fixture = LabelPrintProgressFixture.configured()
    #endif

    var usesFixturePrinter: Bool {
        #if DEBUG
        fixture != nil
        #else
        false
        #endif
    }

    func printerReady(_ printer: NiimbotPrinter) -> Bool {
        (printer.isConnected || usesFixturePrinter) && !printer.isPrinting && !printer.isConfiguringPaper
            && UIApplication.shared.applicationState == .active
    }

    @discardableResult func start(queue: LabelPrintQueue, printer: NiimbotPrinter) -> Bool {
        guard !isBusy, printerReady(printer),
              LabelStockCompatibility.issue(for: queue.entries.filter { $0.state == .pending }.map(\.paperSize),
                  detected: LabelPaperPreferences.shared.detectedProduct) == nil else { return false }
        let sender: any LabelPrinterSending
        #if DEBUG
        if let fixture { sender = fixture }
        else { sender = printer.senderForCurrentPaperMode() }
        #else
        sender = printer.senderForCurrentPaperMode()
        #endif
        return start(queue: queue, using: sender,
            canFinish: { UIApplication.shared.applicationState == .active })
    }

    @discardableResult func start(queue: LabelPrintQueue, using sender: any LabelPrinterSending,
                                 canFinish: @escaping @MainActor () -> Bool = { true }) -> Bool {
        guard !isBusy else { return false }
        guard progress.start(queue: queue, using: sender, deferUntilPresented: true, canFinish: canFinish) else { return false }
        isBusy = true
        return true
    }

    /// Keep ownership through sheet dismissal, not only through the final ACK.
    /// An editor cannot replace receipts before this cleanup has completed.
    @discardableResult func completePresentation(queue: LabelPrintQueue) throws -> Bool {
        guard isBusy, !progress.isPresented, !progress.isRunning else { return false }
        defer { isBusy = false }
        return try progress.completePresentation(queue: queue)
    }
}

/// Editors can review the existing job in place, even when its labels belong
/// to a different inventory. Stock validation still runs on the queue itself.
@MainActor struct LabelQueueNotice: View {
    let queue: LabelPrintQueue
    let identifier: String
    let review: () -> Void

    @ViewBuilder var body: some View {
        if queue.isPrinting {
            Section { ProgressView("Finishing the current print job…") }
        } else if !queue.isLoaded || queue.entries.contains(where: { $0.state != .completed }) {
            Section {
                Text(message).font(.footnote)
                    .foregroundStyle(queue.canPrepareNewBatch ? Color.secondary : Color.orange)
                Button(queue.hasUnsentDraft ? "Resume Saved Batch" : "Review Saved Queue", action: review)
                    .accessibilityIdentifier(identifier)
                if !queue.isLoaded {
                    Button("Reload Saved Queue") { queue.reload() }.accessibilityIdentifier("labels.reloadQueue")
                }
            } header: {
                Text(queue.canPrepareNewBatch ? "Unsent draft" : "Check previous batch")
            }
        }
    }

    private var message: String {
        if !queue.isLoaded { return queue.error ?? "Reload the saved queue before printing." }
        if queue.canPrepareNewBatch {
            return queue.entries.count == 1
                ? "One unsent label is saved. Resume it or confirm a replacement."
                : "\(queue.entries.count) unsent labels are saved. Resume them or confirm a replacement."
        }
        if queue.uncertainCount > 0 {
            return queue.uncertainCount == 1
                ? "Check the unconfirmed label against the printed strip before retrying."
                : "Check \(queue.uncertainCount) unconfirmed labels against the printed strip before retrying."
        }
        return "\(queue.completedCount) of \(queue.entries.count) printed. Review the remaining labels before starting a new batch."
    }
}

@MainActor struct LabelEditorPrinterStatus: View {
    let controller: LabelDirectPrintController
    let printer: NiimbotPrinter

    @ViewBuilder var body: some View {
        if !printer.isConnected && !controller.usesFixturePrinter {
            Section("Printer") {
                Label {
                    VStack(alignment: .leading, spacing: 4) {
                        Text("No printer connected")
                        Text(printer.isScanning ? "Searching for D110 or D110-M…" : printer.status)
                            .font(.subheadline).foregroundStyle(.secondary)
                    }
                } icon: {
                    Image(systemName: "printer")
                }
            }
        }
    }
}

/// Connection is independent of queue preparation. Always require a fresh Print tap.
@MainActor struct ConnectLabelPrinterButton: View {
    let identifier: String
    @State private var showing = false
    private var printer: NiimbotPrinter { .shared }

    var body: some View {
        Button("Connect printer", systemImage: "link") { showing = true }
            .buttonStyle(.borderedProminent)
            .accessibilityIdentifier(identifier)
            .sheet(isPresented: $showing) {
                NavigationStack {
                    Form { LabelPrinterConnectionSection(printer: printer) }
                        .navigationTitle("Connect printer")
                        .navigationBarTitleDisplayMode(.inline)
                        .toolbar {
                            ToolbarItem(placement: .confirmationAction) {
                                Button("Done") { showing = false }
                                    .accessibilityIdentifier("labelPrinter.closeConnection")
                            }
                        }
                }
                .onAppear { printer.startPriceTagsConnection() }
            }
    }
}

@MainActor struct LabelDirectPrintPresentation: ViewModifier {
    let controller: LabelDirectPrintController
    let queue: LabelPrintQueue
    let printer: NiimbotPrinter
    let onSuccess: () -> Void
    let onReview: () -> Void
    @Environment(\.scenePhase) private var scenePhase
    @State private var error: String?

    func body(content: Content) -> some View {
        content
            .background(LabelPrintOwnerLifetime {
                controller.replacement = nil
                controller.progress.stop(queue: queue, using: printer)
            }.frame(width: 0, height: 0).accessibilityHidden(true))
            .sheet(isPresented: Binding(get: { controller.progress.isPresented }, set: { visible in
                if !visible { controller.progress.close() }
            }), onDismiss: finish) {
                #if DEBUG
                LabelPrintProgressView(progress: controller.progress, queue: queue, printer: printer, fixture: controller.fixture)
                #else
                LabelPrintProgressView(progress: controller.progress, queue: queue, printer: printer)
                #endif
            }
            .onChange(of: scenePhase) { _, phase in
                if phase == .background { controller.replacement = nil }
                if phase != .active { controller.progress.stop(queue: queue, using: printer) }
            }
            .confirmationDialog("Replace unsent labels?", isPresented: Binding(
                get: { controller.replacement != nil }, set: { if !$0 { controller.replacement = nil } }),
                titleVisibility: .visible, presenting: controller.replacement) { request in
                Button("Replace Draft", role: .destructive) {
                    controller.replacement = nil
                    guard scenePhase == .active, !controller.isBusy, request.confirm(queue: queue) else {
                        error = "The saved batch changed. Review it before continuing."
                        return
                    }
                }.accessibilityIdentifier("labels.replaceDraft")
                Button("Keep Draft", role: .cancel) { controller.replacement = nil }
                    .accessibilityIdentifier("labels.keepDraft")
            } message: { request in
                Text(request.count == 1
                     ? "The new batch will replace one unsent label."
                     : "The new batch will replace \(request.count) unsent labels.")
            }
            .alert("Print completion", isPresented: Binding(get: { error != nil }, set: { if !$0 { error = nil } })) {
                Button("Review Queue") { error = nil; onReview() }
            } message: { Text(error ?? "") }
    }

    private func finish() {
        let progress = controller.progress
        DiagnosticLog.shared.activity(.outcome, screen: .labelProgress, action: .finish,
            state: .init(labelCount: progress.total, pendingCount: queue.pendingCount,
                completedCount: progress.completed(in: queue.entries), failedCount: queue.failedCount,
                uncertainCount: queue.uncertainCount, succeeded: progress.didSucceed))
        do {
            if try controller.completePresentation(queue: queue) { onSuccess() }
            else if !progress.didSucceed { onReview() }
        } catch { self.error = error.localizedDescription }
    }
}

/// A covering sheet may hide its presenter without ending its print session.
/// Dismantling this mounted view identifies an actual removed owner instead.
@MainActor private struct LabelPrintOwnerLifetime: UIViewRepresentable {
    let onRemoval: () -> Void
    final class Coordinator {
        var onRemoval: () -> Void
        init(_ onRemoval: @escaping () -> Void) { self.onRemoval = onRemoval }
    }
    func makeCoordinator() -> Coordinator { Coordinator(onRemoval) }
    func makeUIView(context: Context) -> UIView {
        let view = UIView(frame: .zero); view.isUserInteractionEnabled = false
        return view
    }
    func updateUIView(_ view: UIView, context: Context) { context.coordinator.onRemoval = onRemoval }
    static func dismantleUIView(_ view: UIView, coordinator: Coordinator) { coordinator.onRemoval() }
}

/// Printer settings also reflect the connection started from Price Tags.
@MainActor struct LabelPrinterSettingsView: View {
    private let onPrintingCompleted: (() -> Void)?
    private let inventoryLocation: ShowInventoryLocation?
    @Environment(\.scenePhase) private var scenePhase
    @State private var queue = LabelPrintQueue.shared
    @State private var printer = NiimbotPrinter.shared

    init(inventoryLocation: ShowInventoryLocation? = nil, onPrintingCompleted: (() -> Void)? = nil) {
        self.inventoryLocation = inventoryLocation
        self.onPrintingCompleted = onPrintingCompleted
    }

    var body: some View {
        Form {
            LabelPrinterConnectionSection(printer: printer)
            Section("Labels") {
                NavigationLink { LabelPrintQueueView(inventoryLocation: inventoryLocation, onPrintingCompleted: onPrintingCompleted) } label: {
                    LabeledContent("Saved print queue", value: queue.belongsToInventory(inventoryLocation)
                        ? queue.entries.filter { $0.state != .completed }.count.formatted() : "Other inventory")
                }.accessibilityIdentifier("labelPrinter.queue")
                Text("Create labels from Show → Price Tags. Asking prices and label copies are local drafts; printing never changes stock, costs, sales, or budgets.")
                    .font(.footnote).foregroundStyle(.secondary)
            }
            Section {
                Text("Supports NIIMBOT D110 and D110-M. Charge the printer, load matching labels and close its lid. Price Tags searches automatically; use Search to try again. Check one test label before printing a batch.")
                    .font(.footnote).foregroundStyle(.secondary)
                    .accessibilityIdentifier("labelPrinter.hardwareNote")
                DisclosureGroup("Printer protocol credits") {
                    Text(NiimbotProtocol.thirdPartyNotice)
                        .font(.footnote).textSelection(.enabled)
                }
                DisclosureGroup("Label typeface credits") {
                    if let data = NSDataAsset(name: "PokeDenWordmarkNotice")?.data {
                        Text(String(decoding: data, as: UTF8.self)).font(.footnote).textSelection(.enabled)
                    }
                }
            }
        }
        .navigationTitle("Label Printer").navigationBarTitleDisplayMode(.inline)
        .quickFeedback(.labels, screen: "Label Printer")
        .toolbar {
            ToolbarItem(placement: .topBarTrailing) {
                ClearLabelPrintQueueButton(identifier: "labelPrinter.clearQueue", activityScreen: .printerSettings,
                                           inventoryLocation: inventoryLocation)
            }
        }
        .onAppear { DiagnosticLog.shared.activity(.screen, screen: .printerSettings) }
        .onChange(of: scenePhase) { _, phase in
            if phase != .active && queue.belongsToInventory(inventoryLocation) { queue.stop(using: printer) }
        }
        .onDisappear {
            DiagnosticLog.shared.activity(.exit, screen: .printerSettings)
            if printer.isConfiguringPaper || !printer.isConnected { printer.stop() }
        }
    }
}

@MainActor private struct LabelPrinterConnectionSection: View {
    let printer: NiimbotPrinter
    var rollIdentifier = "labelPrinter.roll"
    @State private var queue = LabelPrintQueue.shared
    @State private var paperPreferences = LabelPaperPreferences.shared
    private var paperBusy: Bool { queue.isPrinting || printer.isPrinting || printer.isConfiguringPaper }
    private var activityScreen: DiagnosticActivityScreen {
        rollIdentifier.hasPrefix("labelQueue.") ? .labelQueue : .printerSettings
    }

    @ViewBuilder var body: some View {
        Section {
            Label(printer.isConnected ? "\(printer.modelName) connected" : "Printer not connected",
                  systemImage: printer.isConnected ? "checkmark.circle.fill" : "printer")
                .foregroundStyle(printer.isConnected ? Color.green : Color.primary)
                .accessibilityIdentifier("labelPrinter.connection")
            Text(printer.status).font(.footnote).foregroundStyle(.secondary)
                .accessibilityIdentifier("labelPrinter.status")
            LabelRollEstimateView(printer: printer, pendingLabels: queue.pendingCount, identifier: rollIdentifier)
            if let error = printer.error {
                Text(error).font(.footnote).foregroundStyle(.orange)
                    .accessibilityIdentifier("labelPrinter.error")
            }
            if printer.isConnected {
                Button("Disconnect", role: .destructive) { printer.disconnect() }
                    .disabled(paperBusy).accessibilityIdentifier("labelPrinter.disconnect")
            } else {
                Button {
                    DiagnosticLog.shared.activity(.action, screen: activityScreen, action: .searchPrinter)
                    printer.startSearch()
                } label: {
                    HStack {
                        Text(printer.isScanning ? "Search Again" : "Search for D110 / D110-M")
                        Spacer()
                        if printer.isScanning { ProgressView() }
                    }
                }.disabled(paperBusy).accessibilityIdentifier("labelPrinter.search")
                ForEach(printer.devices) { device in
                    Button {
                        DiagnosticLog.shared.activity(.action, screen: activityScreen, action: .connectPrinter)
                        printer.connect(device.id)
                    } label: {
                        Label(device.name, systemImage: "printer")
                    }.disabled(paperBusy).accessibilityIdentifier("labelPrinter.device." + device.id.uuidString)
                }
            }
        } header: { Text("Bluetooth printer") } footer: {
            VStack(alignment: .leading, spacing: 6) {
                if printer.isConnected {
                    Text(printer.supportsContinuousPrinting ? "Continuous batch ready" : "Verified per-label printing")
                        .accessibilityIdentifier("labelPrinter.printingMethod")
                }
                Text("Disconnect the printer in other apps before searching. Allow Bluetooth access and keep this app open while connecting and printing.")
            }
        }
        Section {
            LabeledContent(paperPreferences.detectedProduct == nil ? "Last used label size" : "Detected from roll",
                           value: paperPreferences.size.title)
                .accessibilityIdentifier("labelPrinter.paperSize")
            Picker("Paper type", selection: Binding(get: { printer.paperMode }, set: { mode in
                guard !paperBusy else { return }
                printer.selectPaperMode(mode)
            })) {
                ForEach(NiimbotPaperMode.allCases) { mode in Text(mode.title).tag(mode) }
            }.pickerStyle(.segmented).disabled(paperBusy || paperPreferences.detectedProduct != nil)
                .accessibilityIdentifier("labelPrinter.paperMode")
            Button("Apply Paper Type") {
                guard !paperBusy else { return }
                printer.applyPaperMode()
            }.frame(minHeight: 44).disabled(!printer.isConnected || paperBusy)
                .accessibilityIdentifier("labelPrinter.applyPaperMode")
            Button("Read Printer Setting") {
                guard !paperBusy else { return }
                printer.readPaperMode()
            }.frame(minHeight: 44).disabled(!printer.isConnected || paperBusy)
                .accessibilityIdentifier("labelPrinter.readPaperMode")
            if printer.isConfiguringPaper { ProgressView().accessibilityLabel("Updating paper setting") }
            if let status = printer.paperModeStatus {
                Text(status).font(.footnote).foregroundStyle(.secondary)
                    .accessibilityIdentifier("labelPrinter.paperModeStatus")
            }
        } header: { Text("Paper type") } footer: {
            Text(paperPreferences.detectedProduct == nil
                 ? "Choose Gap for standard labels separated by gaps, or Transparent for clear labels. The choice is applied when printing. Read Printer Setting reads the configured type. A recognized roll sets the label measurements automatically; otherwise check the remembered size matches the loaded roll."
                 : "The roll chip sets the label size and paper type. New designs use those measurements within the printer's 12 mm head. Saved labels keep their prepared measurements.")
        }
        Section {
            LabelPricePositionPicker(selection: Binding(get: { paperPreferences.pricePosition }, set: {
                paperPreferences.selectPricePosition($0)
            }), identifier: "labelPrinter.pricePosition")
                .disabled(paperBusy)
        } header: { Text("PokéDen label layout") } footer: {
            Text("Applies to newly prepared PokéDen price labels. The saved print queue stays unchanged.")
        }
    }
}

/// The estimate changes presentation only; it never decides whether a queue can print.
struct LabelRollEstimatePresentation {
    let estimate: NiimbotRollEstimate?
    let freshness: NiimbotRollEstimateFreshness
    let isReading: Bool
    let pendingLabels: Int
    let status: String?

    init(estimate: NiimbotRollEstimate?, freshness: NiimbotRollEstimateFreshness, isReading: Bool,
         pendingLabels: Int, status: String? = nil) {
        self.estimate = estimate; self.freshness = freshness; self.isReading = isReading
        self.pendingLabels = pendingLabels; self.status = status
    }

    private var displayedEstimate: NiimbotRollEstimate? {
        switch freshness {
        case .fresh, .stale: return estimate
        case .unknown, .unavailable: return nil
        }
    }

    var title: String {
        if isReading { return "Estimated labels remaining: Checking…" }
        guard let displayedEstimate else { return "Estimated labels remaining: Unknown" }
        let value = displayedEstimate.remainingLabels.formatted()
        if case .stale = freshness { return "Estimated labels remaining: \(value) (stale)" }
        return "Estimated labels remaining: \(value)"
    }

    var detail: String? {
        if isReading { return status ?? "Reading the printer's roll counter…" }
        guard let displayedEstimate else { return status }
        let counts = "\(displayedEstimate.usedLabels.formatted()) used of \(displayedEstimate.totalLabels.formatted()) reported."
        if case .stale = freshness {
            return [status, "Last report: \(counts)"].compactMap { $0 }.joined(separator: " ")
        }
        return "\(counts) Counter estimate; actual labels can differ."
    }

    var warning: String? {
        guard !isReading, case .fresh = freshness, let estimate,
              pendingLabels > estimate.remainingLabels else { return nil }
        return "The \(pendingLabels.formatted()) queued labels may exceed this roll estimate."
    }
}

@MainActor struct LabelRollEstimateView: View {
    let printer: NiimbotPrinter
    var pendingLabels = 0
    let identifier: String
    @State private var queue = LabelPrintQueue.shared
    @State private var paperPreferences = LabelPaperPreferences.shared

    init(printer: NiimbotPrinter, pendingLabels: Int = 0, identifier: String) {
        self.printer = printer; self.pendingLabels = pendingLabels; self.identifier = identifier
    }

    var body: some View {
        let presentation = LabelRollEstimatePresentation(estimate: printer.rollEstimate,
            freshness: printer.rollEstimateFreshness, isReading: printer.isReadingRoll,
            pendingLabels: pendingLabels, status: printer.rollEstimateStatus)
        VStack(alignment: .leading, spacing: 5) {
            HStack(spacing: 8) {
                Text(presentation.title).font(.footnote.weight(.semibold))
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .accessibilityIdentifier(identifier + ".estimate")
                Button {
                    guard printer.canRefreshRollEstimate, !queue.isPrinting else { return }
                    printer.refreshRollEstimate()
                } label: {
                    Group {
                        if printer.isReadingRoll { ProgressView().controlSize(.small) }
                        else { Image(systemName: "arrow.clockwise") }
                    }.frame(minWidth: 44, minHeight: 44)
                }.buttonStyle(.borderless)
                    .disabled(!printer.canRefreshRollEstimate || queue.isPrinting)
                    .accessibilityLabel("Refresh roll")
                    .accessibilityIdentifier(identifier + ".refresh")
            }
            Text(presentation.detail ?? "Connect the printer to read its roll counter.")
                .font(.caption).foregroundStyle(.secondary)
                .accessibilityIdentifier(identifier + ".context")
            if paperPreferences.detectedProduct != nil {
                LabeledContent("Detected label size", value: paperPreferences.size.title)
                    .font(.caption)
                    .accessibilityIdentifier(identifier + ".detectedSize")
            }
            if paperPreferences.detectedProduct == nil, let status = printer.rollProductStatus {
                Text(status).font(.caption).foregroundStyle(.secondary)
                    .accessibilityIdentifier(identifier + ".productStatus")
            }
            if let warning = presentation.warning {
                Text(warning).font(.caption).foregroundStyle(.orange)
                    .accessibilityIdentifier(identifier + ".warning")
            }
        }
    }
}

@MainActor struct LabelPricePositionPicker: View {
    @Binding var selection: LabelPricePosition
    let identifier: String

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("Price position").font(.subheadline)
            Picker("Price position", selection: $selection) {
                ForEach(LabelPricePosition.allCases) { position in Text(position.title).tag(position) }
            }.pickerStyle(.segmented).labelsHidden().accessibilityIdentifier(identifier)
        }
    }
}

private enum InventoryLabelStep: Hashable { case review, queue }

struct InventoryLabelRescanBatch: Identifiable {
    struct Replacement {
        let copies: Int
        let stockQuantity: Int
        let tag: StickerPrice
    }

    let id: UUID
    let replacements: [UUID: Replacement]
}

private struct LabelSelectionButtonStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View { configuration.label }
}

/// The editor and optional preview share the same selection. Deselecting a
/// row preserves its price and copy edits for the lifetime of this batch.
@MainActor @Observable private final class InventoryLabelFlowDrafts {
    var values: [InventoryLabelDraft]
    var deselected: [UUID: InventoryLabelDraft] = [:]
    init(_ values: [InventoryLabelDraft]) { self.values = values }
}

/// The sheet owns navigation. All values copied here remain independent of stock.
@MainActor struct InventoryLabelFlowView: View {
    let inventory: [ShowInventoryItem]
    let marketQuotes: [UUID: TagMarketQuote]
    let mode: InventoryLabelBatchMode
    private let inventoryStore: ShowBudgetStore
    private let inventoryLocation: ShowInventoryLocation
    private let rescanBatch: InventoryLabelRescanBatch?
    private let sourceID: ShowInventorySource.ID?
    private let sourceName: String?
    private let scopedQuantities: [UUID: Int]
    private let copyLimits: [UUID: Int]
    private let scannedLabels: [UUID: InventoryScannedLabelPlan]
    private let onPrintingCompleted: (() -> Void)?
    @Environment(\.dismiss) private var dismiss
    @Environment(\.scenePhase) private var scenePhase
    @State private var path: [InventoryLabelStep]
    @State private var search = ""
    @State private var inventoryRescanID: UUID?
    @State private var stockVersions: [UUID: Int]
    @State private var selectedStock: Result<SelectedInventoryLabelBatch, Error>?
    @State private var preparedSelectionEntryIDs: Set<UUID> = []
    @State private var selectedIDs: Set<UUID>
    @State private var draftState: InventoryLabelFlowDrafts
    private var style: InventoryLabelStyle { PriceTagDesignStore.shared.style }
    private var designChoice: PriceTagDesignChoice { PriceTagDesignStore.shared.choice }
    @State private var paper: InventoryLabelSize
    @State private var pricePosition: LabelPricePosition
    @State private var paperPreferences: LabelPaperPreferences
    private let scanOrder: InventoryLabelScanOrder
    @State private var printOrder: LabelPrintOrder = .scanOrder
    @State private var editing: InventoryLabelDraft?
    @State private var queue = LabelPrintQueue.shared
    @State private var printer = NiimbotPrinter.shared
    @State private var approvals = TagApprovalStore.shared
    @State private var error: String?
    @State private var preparationNotice: String?
    @State private var keepExistingStickerIDs: Set<UUID> = []
    @State private var reviewingSavedQueue = false
    @State private var preparing = false
    @State private var printing = LabelDirectPrintController()
    @State private var expandedReviewIDs: Set<Int> = []
    @State private var showingLayout = false
    @State private var showingBatchPriceEditor = false

    init(selectedQuantities: [ShowInventorySelectionKey: Int], inventoryStore: ShowBudgetStore? = nil,
         sourceID: ShowInventorySource.ID? = nil, sourceName: String? = nil,
         expectedStockVersions: [ShowInventorySelectionKey: Int]? = nil,
         marketQuotes: [UUID: TagMarketQuote] = [:],
         paperPreferences: LabelPaperPreferences = .shared, onPrintingCompleted: (() -> Void)? = nil) {
        self.init(inventory: [], marketQuotes: marketQuotes, mode: .custom, inventoryStore: inventoryStore ?? .shared,
                  sourceID: sourceID, sourceName: sourceName, ignoreGameFilter: true,
                  paperPreferences: paperPreferences, onPrintingCompleted: onPrintingCompleted,
                  selectedQuantities: selectedQuantities, expectedStockVersions: expectedStockVersions)
    }

    init(inventory: [ShowInventoryItem], initialInventoryID: UUID? = nil,
         marketQuotes: [UUID: TagMarketQuote] = [:], mode: InventoryLabelBatchMode = .custom,
         inventoryStore: ShowBudgetStore? = nil, inventoryLocation: ShowInventoryLocation = .legacyDefault,
         rescanBatch: InventoryLabelRescanBatch? = nil,
         sourceID: ShowInventorySource.ID? = nil, sourceName: String? = nil,
         ignoreGameFilter: Bool = false,
         paperPreferences: LabelPaperPreferences = .shared, onPrintingCompleted: (() -> Void)? = nil) {
        self.init(inventory: inventory, initialInventoryID: initialInventoryID, marketQuotes: marketQuotes, mode: mode,
                  inventoryStore: inventoryStore ?? .shared, inventoryLocation: inventoryLocation, rescanBatch: rescanBatch,
                  sourceID: sourceID, sourceName: sourceName, ignoreGameFilter: ignoreGameFilter,
                  paperPreferences: paperPreferences, onPrintingCompleted: onPrintingCompleted,
                  selectedQuantities: nil, expectedStockVersions: nil)
    }

    private init(inventory: [ShowInventoryItem], initialInventoryID: UUID? = nil,
                 marketQuotes: [UUID: TagMarketQuote], mode: InventoryLabelBatchMode,
                 inventoryStore: ShowBudgetStore, inventoryLocation: ShowInventoryLocation = .legacyDefault,
                 rescanBatch: InventoryLabelRescanBatch? = nil, sourceID: ShowInventorySource.ID?, sourceName: String?,
                 ignoreGameFilter: Bool, paperPreferences: LabelPaperPreferences, onPrintingCompleted: (() -> Void)?,
                 selectedQuantities: [ShowInventorySelectionKey: Int]?, expectedStockVersions: [ShowInventorySelectionKey: Int]?) {
        let stockSelection: Result<SelectedInventoryLabelBatch, Error>? = selectedQuantities.map { quantities in
            Result { try SelectedInventoryLabelBatch(quantities: quantities, stock: inventoryStore, sourceID: sourceID,
                includedLocations: Set(ShowWebsiteLocations.shared.availableLocations), expectedStockVersions: expectedStockVersions) }
        }
        let exactStock: SelectedInventoryLabelBatch? = try? stockSelection?.get()
        let savedGame = InventoryGamePreferences.shared.selectedGame
        let liveInventory = selectedQuantities == nil ? inventoryStore.availableInventory(forSource: sourceID, location: inventoryLocation) : []
        let eligibleIDs = Set(inventory.map(\.id))
        let eligibleInventory = liveInventory.filter { eligibleIDs.contains($0.id) }
        let explicitItem = eligibleInventory.first { $0.id == initialInventoryID && $0.quantity > 0 }
        let game = explicitItem.map {
            InventoryGameFilter.matches($0, game: savedGame) ? savedGame
                : InventoryGameFilter.canonicalGame($0.card.identity.game)
        } ?? savedGame
        // Capture the chosen game's stock before selecting drafts or copies.
        // An explicit card action stays available even with a different saved filter.
        let scopedInventory: [ShowInventoryItem]
        if selectedQuantities != nil {
            scopedInventory = exactStock?.inventory ?? []
        } else if let rescanBatch {
            scopedInventory = eligibleInventory.filter { rescanBatch.replacements[$0.id] != nil }
        } else if ignoreGameFilter {
            scopedInventory = eligibleInventory
        } else {
            scopedInventory = InventoryGameFilter.filtered(eligibleInventory, game: game)
        }
        self.inventory = scopedInventory
        self.marketQuotes = marketQuotes
        self.mode = mode
        self.inventoryStore = inventoryStore
        self.inventoryLocation = inventoryLocation
        self.rescanBatch = rescanBatch
        self.sourceID = sourceID
        self.sourceName = sourceName
        let quantities = Dictionary(uniqueKeysWithValues: scopedInventory.map { ($0.id, $0.quantity) })
        scopedQuantities = quantities
        let requirements = InventoryLabelBatch.requirements(mode: mode, inventory: scopedInventory,
            inventoryStore: inventoryStore, sourceID: sourceID, inventoryLocation: inventoryLocation,
            approvals: .shared, queueEntries: LabelPrintQueue.shared.entries)
        scannedLabels = requirements.scannedLabels
        scanOrder = InventoryLabelScanOrder(stock: inventoryStore, sourceID: sourceID,
            locations: exactStock?.locations ?? [inventoryLocation], mode: mode, scannedLabels: requirements.scannedLabels)
        self.onPrintingCompleted = onPrintingCompleted
        _selectedStock = State(initialValue: stockSelection)
        _inventoryRescanID = State(initialValue: rescanBatch?.id ?? inventoryStore.lastInventoryRescanID(in: inventoryLocation))
        _stockVersions = State(initialValue: Dictionary(uniqueKeysWithValues: scopedInventory.map {
            ($0.id, inventoryStore.labelStockVersion(for: $0.id, location: inventoryLocation).index)
        }))
        _paperPreferences = State(initialValue: paperPreferences)
        _paper = State(initialValue: paperPreferences.size)
        _pricePosition = State(initialValue: paperPreferences.pricePosition)
        let initial = scopedInventory.first { $0.id == initialInventoryID && $0.quantity > 0 }
        let batchDrafts = InventoryLabelBatch.drafts(mode: mode, inventory: scopedInventory,
            marketQuotes: marketQuotes, store: .shared, scannedLabels: requirements.scannedLabels,
            unprintedCopies: requirements.unprintedCopies, changedCopies: requirements.changedCopies)
        if mode.limitsCopies {
            copyLimits = Dictionary(uniqueKeysWithValues: batchDrafts.map { ($0.id, $0.copies) })
        } else if let rescanBatch {
            copyLimits = rescanBatch.replacements.mapValues(\.copies)
        } else {
            copyLimits = quantities
        }
        var initialDrafts: [InventoryLabelDraft]
        if let exactStock {
            initialDrafts = exactStock.inventory.map { InventoryLabelBatch.draft(for: $0, mode: .custom, marketQuotes: marketQuotes, store: .shared) }
        } else {
            initialDrafts = initial.map {
                [InventoryLabelBatch.draft(for: $0, mode: .custom, marketQuotes: marketQuotes, store: .shared)]
            } ?? batchDrafts
        }
        for index in initialDrafts.indices {
            if let replacement = rescanBatch?.replacements[initialDrafts[index].id] {
                initialDrafts[index].copies = min(initialDrafts[index].copies, replacement.copies)
            }
            initialDrafts[index].style = PriceTagDesignStore.shared.style
            initialDrafts[index].paperSize = paperPreferences.size
            initialDrafts[index].pricePosition = paperPreferences.pricePosition
        }
        _selectedIDs = State(initialValue: Set(initialDrafts.map(\.id)))
        _draftState = State(initialValue: InventoryLabelFlowDrafts(initialDrafts))
        _path = State(initialValue: [])
    }

    private var drafts: [InventoryLabelDraft] {
        get { draftState.values }
        nonmutating set { draftState.values = newValue }
    }

    private var exactStock: SelectedInventoryLabelBatch? { try? selectedStock?.get() }
    private var queueInventoryLocation: ShowInventoryLocation? {
        guard selectedStock != nil else { return inventoryLocation }
        guard let locations = exactStock?.locations, locations.count == 1 else { return nil }
        return locations.first
    }
    private var layouts: InventoryTagLayouts {
        InventoryTagLayouts(choice: designChoice, location: inventoryLocation, selected: exactStock, store: .shared)
    }
    private var layoutLocations: Set<ShowInventoryLocation> {
        guard let exactStock else { return [inventoryLocation] }
        let active = Set(selectedIDs.flatMap { id in
            exactStock.allocations[id]?.map { $0.key.location } ?? []
        })
        return active.isEmpty ? Set(exactStock.locations) : active
    }
    private var usesBuiltInStyle: Bool {
        layoutLocations.contains { designChoice.resolve(for: $0) == nil }
    }
    private var batchStyleTitle: String {
        let titles = layoutLocations.map { designChoice.resolve(for: $0)?.name ?? style.title }
        return Set(titles).count > 1 ? "By location" : titles.first ?? style.title
    }

    private var isPreparedBatch: Bool {
        !preparedSelectionEntryIDs.isEmpty && !queue.entries.isEmpty &&
            queue.entries.allSatisfy { preparedSelectionEntryIDs.contains($0.id) }
    }
    private var canManageQueue: Bool { selectedStock == nil || isPreparedBatch }

    private func copies(for draft: InventoryLabelDraft) -> Int { exactStock?.copies(for: draft.id) ?? draft.copies }

    @ViewBuilder private func selectedLocations(for draft: InventoryLabelDraft) -> some View {
        if let parts = exactStock?.allocations[draft.id] {
            Text(parts.map { "\($0.key.location.title) × \($0.copies.formatted())" }.joined(separator: " · "))
                .font(.caption).foregroundStyle(.secondary)
                .accessibilityIdentifier("labels.selectedLocations." + draft.id.uuidString)
        }
    }

    private var available: [ShowInventoryItem] {
        scanOrder.orderedInventory(inventory.filter { $0.quantity > 0 && (copyLimits[$0.id] ?? 0) > 0 })
    }
    private var filtered: [ShowInventoryItem] {
        isFiltering ? available.filter { LabelBatchSelection.matches($0.card, search: search) } : available
    }
    private var reviewRuns: [InventoryLabelScanOrder.Run] {
        printOrder.orderedRuns(scanOrder.runs(drafts, copies: copies(for:)))
    }
    private var orderedDrafts: [InventoryLabelDraft] {
        guard scanOrder.hasRecount else { return printOrder.orderedDrafts(drafts) }
        // Edit once per lot even when the review shows separate physical rows.
        var seen: Set<UUID> = []
        return reviewRuns.compactMap { seen.insert($0.draft.id).inserted ? $0.draft : nil }
    }
    private var printableDrafts: [InventoryLabelDraft] {
        orderedDrafts.filter { draft in
            if scannedLabels[draft.id] != nil { return draft.tag != nil && !draft.isBlankPrice }
            return InventoryLabelBatch.shouldPrint(draft, approval: approvals.record(for: draft.id),
                reprintAll: true, keepExisting: keepExistingStickerIDs.contains(draft.id) && canKeepExistingSticker(for: draft))
        }
    }
    private var limitsAutomaticBatch: Bool { mode.limitsCopies }

    @ViewBuilder private var selectedSourceSection: some View {
        Section {
            if let exactStock {
                ForEach(exactStock.locations) { location in
                    let total = exactStock.allocations.values.joined().filter { $0.key.location == location && selectedIDs.contains($0.key.lotID) }
                        .reduce(0) { $0 + $1.copies }
                    LabeledContent(location.title, value: "\(total.formatted()) \(total == 1 ? "label" : "labels")")
                        .accessibilityIdentifier("labels.selectedInventory." + location.rawValue)
                }
            } else if selectedStock == nil {
                LabeledContent("Inventory", value: inventoryLocation.title)
                    .accessibilityIdentifier("labels.inventoryLocation")
            }
            if let sourceName {
                LabeledContent("Source", value: sourceName).accessibilityIdentifier("labels.source")
            }
        }
    }
    private var canPrepareNewQueue: Bool {
        queue.canPrepareNewBatch && !printer.isReadingRoll
    }
    private var labelCount: Int { printableDrafts.reduce(0) { $0 + copies(for: $1) } }
    private var bulkCount: Int { printableDrafts.filter(\.isBulk).reduce(0) { $0 + copies(for: $1) } }
    private var validation: String? {
        if designChoice != .builtIn, let issue = PriceTagDesignStore.shared.error { return issue }
        if let selectedStock {
            do {
                let selection = try selectedStock.get()
                try selection.validateCurrent(stock: inventoryStore, includedLocations: Set(ShowWebsiteLocations.shared.availableLocations))
                guard !drafts.isEmpty, Set(drafts.map(\.id)) == selectedIDs,
                      selectedIDs.isSubset(of: Set(selection.allocations.keys)), drafts.count == selectedIDs.count else {
                    throw SelectedInventoryLabelFailure.changed
                }
            } catch { return error.localizedDescription }
        } else if let scopedInventoryIssue { return scopedInventoryIssue }
        guard approvals.isLoaded else { return approvals.error ?? "Reload saved label data before continuing." }
        if let draft = drafts.first(where: { !$0.isBulk && !$0.isBlankPrice && $0.tag == nil }) {
            return "Use a whole-dollar asking price for \(draft.cardName), or leave it blank for a write-in price."
        }
        if drafts.contains(where: { !(1...InventoryLabelDraft.maximumCopies).contains($0.copies) }) {
            return "Choose 1–100 labels per card. Matched stock quantities have not been reduced automatically."
        }
        if labelCount > LabelPrintQueue.maximumLabels {
            return "This batch has \(labelCount.formatted()) labels. Reduce copies or select fewer cards to stay within 250 labels."
        }
        return nil
    }

    private var scopedInventoryIssue: String? {
        guard ShowWebsiteLocations.shared.availableLocations.contains(inventoryLocation) else {
            return "This inventory is excluded. Include it in Settings before preparing labels."
        }
        guard inventoryRescanID == inventoryStore.lastInventoryRescanID(in: inventoryLocation) else {
            return "Local stock was rescanned. Reopen Price Tags to select cards from current stock."
        }
        guard !drafts.isEmpty else { return "Select at least one card." }
        guard approvals.isLoaded else { return approvals.error ?? "Reload saved label data before continuing." }
        do {
            let draftIDs = Set(drafts.map(\.id))
            let currentInventory = inventoryStore.availableInventory(forSource: sourceID, location: inventoryLocation)
                .filter { draftIDs.contains($0.id) }
            let currentItems = Dictionary(uniqueKeysWithValues: currentInventory.map { ($0.id, $0) })
            let capturedItems = Dictionary(uniqueKeysWithValues: inventory.filter { draftIDs.contains($0.id) }.map { ($0.id, $0) })
            let current = InventoryLabelBatch.requirements(mode: mode, inventory: currentInventory,
                inventoryStore: inventoryStore, sourceID: sourceID, inventoryLocation: inventoryLocation,
                approvals: approvals, queueEntries: queue.entries)
            let eligibleCounts = InventoryLabelBatch.selectedCopies(mode: mode, inventory: currentInventory,
                store: approvals, scannedLabels: current.scannedLabels, unprintedCopies: current.unprintedCopies,
                changedCopies: current.changedCopies)
            for draft in drafts {
                guard inventoryStore.isLoaded, let item = currentItems[draft.id],
                      item.quantity == scopedQuantities[draft.id],
                      item.card.identity == capturedItems[draft.id]?.card.identity,
                      stockVersions[draft.id] == inventoryStore.labelStockVersion(for: draft.id, location: inventoryLocation).index,
                      draft.copies <= (copyLimits[draft.id] ?? 0) else {
                    return "The available cards or copies changed. Reopen Price Tags to review this batch."
                }
                if let planned = scannedLabels[draft.id] {
                    guard let eligible = current.scannedLabels[draft.id], eligible.result == planned.result,
                          eligible.stockQuantity == planned.stockQuantity, draft.copies <= eligible.pendingCopies else {
                        return "Scanned replacement quantities changed. Reopen Price Tags to review them."
                    }
                    if draft.isBlankPrice { return "Choose a replacement price for \(draft.cardName)." }
                } else if limitsAutomaticBatch {
                    guard draft.copies <= (eligibleCounts[draft.id] ?? 0) else {
                        return "The labels needed for this batch changed. Reopen Price Tags to review the remaining copies."
                    }
                }
            }
        }
        if let rescanBatch {
            let quantities = Dictionary(uniqueKeysWithValues: inventoryStore.inventory(in: inventoryLocation).map { ($0.id, $0.quantity) })
            for draft in drafts {
                guard inventoryStore.isLoaded, let replacement = rescanBatch.replacements[draft.id],
                      draft.tag == replacement.tag, !draft.isBlankPrice,
                      approvals.record(for: draft.id)?.approvedTag == replacement.tag,
                      quantities[draft.id] == replacement.stockQuantity,
                      draft.copies <= replacement.copies else {
                    return "Stock or saved prices changed. Reopen Latest Rescan Tags to choose replacements."
                }
            }
        }
        return nil
    }

    private var activityScreen: DiagnosticActivityScreen {
        switch path.last {
        case .review: .labelReview
        case .queue: .labelQueue
        case nil: .labelDetails
        }
    }
    private var activityState: DiagnosticActivityState {
        let blocked: DiagnosticActivityBlockReason = selectedIDs.isEmpty ? .noSelection
            : preparing ? .preparing
            : !queue.isLoaded ? .queueUnavailable
            : queue.isPrinting || printing.isBusy ? .printerBusy
            : printer.isReadingRoll ? .rollReading
            : !queue.canPrepareNewBatch ? .unfinishedQueue
            : validation != nil ? .invalidInput
            : !printing.printerReady(printer) ? .printerDisconnected : .ready
        return DiagnosticActivityState(selectedCount: selectedIDs.count, labelCount: labelCount,
            pendingCount: queue.pendingCount, completedCount: queue.completedCount,
            failedCount: queue.failedCount, uncertainCount: queue.uncertainCount,
            isPreparing: preparing, canProceed: blocked == .ready,
            printerConnected: printer.isConnected, rollReading: printer.isReadingRoll, blockReason: blocked)
    }

    var body: some View {
        NavigationStack(path: $path) {
            configuration
                .toolbar { closeToolbar }
                .navigationDestination(for: InventoryLabelStep.self) { step in
                    Group {
                        switch step {
                        case .review: review
                        case .queue:
                            LabelPrintQueueView(inventoryLocation: queueInventoryLocation, onPrintingCompleted: {
                                if let onPrintingCompleted { onPrintingCompleted() }
                                else { dismiss() }
                            })
                        }
                    }
                    .toolbar { closeToolbar }
                }
        }
        .sheet(item: $editing) { draft in
            InventoryLabelEditor(draft: draft, paperPreferences: paperPreferences, allowsPriceEdits: rescanBatch == nil,
                copyLimit: copyLimits[draft.id], inventoryLocation: queueInventoryLocation,
                fixedCopyCount: exactStock?.copies(for: draft.id)) { updated in
                if let index = drafts.firstIndex(where: { $0.id == updated.id }) {
                    var current = updated
                    current.design = nil
                    current.sellerName = nil
                    current.style = style
                    current.paperSize = paperPreferences.size
                    current.pricePosition = paperPreferences.pricePosition
                    drafts[index] = current
                    keepExistingStickerIDs.remove(updated.id)
                    resetPreparationNotice()
                }
            }
        }
        .sheet(isPresented: $showingBatchPriceEditor) {
            LabelBatchPriceEditor(cardCount: drafts.filter { !$0.isBulk }.count) { cents in
                for index in drafts.indices where !drafts[index].isBulk {
                    drafts[index].askingPriceText = InventoryLabelDraft.inputText(cents)
                    drafts[index].isManualOverride = true
                }
                keepExistingStickerIDs.removeAll()
                resetPreparationNotice()
            }
        }
        .alert("Label preparation", isPresented: Binding(get: { error != nil }, set: { if !$0 { error = nil } })) {
            Button("OK", role: .cancel) { error = nil }
        } message: { Text(error ?? "") }
        .sheet(isPresented: $reviewingSavedQueue) {
            NavigationStack {
                LabelPrintQueueView(onPrintingCompleted: { reviewingSavedQueue = false })
                    .toolbar {
                        ToolbarItem(placement: .cancellationAction) {
                            Button("Back to Batch") { reviewingSavedQueue = false }
                        }
                    }
            }
        }
        .onChange(of: scenePhase) { _, phase in
            if phase != .active { stopPrinting() }
        }
        .onAppear {
            if !printing.usesFixturePrinter { printer.startPriceTagsConnection() }
            updatePaperSize(paperPreferences.size)
            updatePricePosition(paperPreferences.pricePosition)
            if activityScreen != .labelQueue {
                DiagnosticLog.shared.activity(.screen, screen: activityScreen, state: activityState)
            }
        }
        .onChange(of: path) { previous, current in
            // Queue owns its Print readiness; this owner describes preparation.
            guard activityScreen != .labelQueue else { return }
            if current.count < previous.count {
                DiagnosticLog.shared.activity(.action, screen: activityScreen, action: .back, state: activityState)
            }
            DiagnosticLog.shared.activity(.screen, screen: activityScreen, state: activityState)
        }
        .onChange(of: activityState) { _, state in
            if activityScreen != .labelQueue {
                DiagnosticLog.shared.activity(.state, screen: activityScreen, state: state)
            }
        }
        .onChange(of: paperPreferences.size) { _, size in updatePaperSize(size) }
        .onChange(of: paperPreferences.pricePosition) { _, position in updatePricePosition(position) }
        .onDisappear {
            if activityScreen != .labelQueue {
                DiagnosticLog.shared.activity(.exit, screen: activityScreen, state: activityState)
            }
            if !printing.progress.isPresented { stopPrinting() }
            if printer.isConfiguringPaper || !printer.isConnected { printer.stop() }
        }
        .modifier(LabelDirectPrintPresentation(controller: printing, queue: queue, printer: printer,
            onSuccess: { if let onPrintingCompleted { onPrintingCompleted() } else { dismiss() } },
            onReview: { if path.last != .queue { path.append(.queue) } }))
    }

    @ToolbarContentBuilder private var closeToolbar: some ToolbarContent {
        ToolbarItem(placement: .topBarTrailing) {
            Button("Close") {
                DiagnosticLog.shared.activity(.action, screen: activityScreen, action: .close,
                    state: activityScreen == .labelQueue ? .init() : activityState)
                endEditing(); stopPrinting(); dismiss()
            }
                .accessibilityIdentifier("labels.close")
        }
    }

    private var isFiltering: Bool { !search.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }

    private var selectionSummary: LabelBatchSelection {
        LabelBatchSelection(drafts: drafts, visibleIDs: isFiltering ? Set(filtered.map(\.id)) : selectedIDs,
                            copies: copies(for:))
    }

    private var configuration: some View {
        let matches = filtered
        // A lot can span locations or contain copies added after the last
        // approval. Show only prices known for this source and location.
        let previous: [UUID: String] = queueInventoryLocation.map { location in
            InventoryLabelBatch.lastPrintedTexts(in: inventoryStore, location: location, sourceID: sourceID,
                items: inventory, approvals: approvals, queueEntries: queue.entries)
        } ?? [:]
        let selected = Dictionary(uniqueKeysWithValues: drafts.map { ($0.id, $0) })
        let summary = selectionSummary
        let issue = validation
        return List {
            savedQueueSection
            labelDataSection
            preparationNoticeSection
            if !isFiltering {
                selectedSourceSection
                layoutSection
            }
            Section {
                LabelSelectionControls(totalCopies: summary.totalCopies, visibleCopies: summary.visibleCopies,
                    resultCount: matches.count, filtered: isFiltering, identifier: "labels",
                    selectOnly: { changeSelection(to: Set(matches.map(\.id))) },
                    clear: { changeSelection(to: []) })
                if matches.isEmpty {
                    if isFiltering { ContentUnavailableView.search(text: search) }
                    else {
                        ContentUnavailableView("No eligible cards", systemImage: "tag",
                            description: Text("Check the inventory, source and game for this batch."))
                    }
                }
                ForEach(matches) { item in
                    selectionRow(item, draft: selected[item.id], lastPrinted: previous[item.id])
                }
            } header: {
                HStack {
                    Text(rescanBatch != nil ? "Replacements" : selectedStock == nil ? mode.title : "Inventory")
                    Spacer()
                    Text("\(selectedIDs.count.formatted()) cards selected")
                        .accessibilityIdentifier("labels.selectedCount")
                }
            }
            if let issue, !drafts.isEmpty || selectedStock != nil && exactStock == nil {
                Section {
                    Label(issue, systemImage: "exclamationmark.triangle")
                        .font(.footnote).foregroundStyle(.orange)
                        .accessibilityIdentifier("labels.validation")
                }
            }
            LabelEditorPrinterStatus(controller: printing, printer: printer)
        }
        .accessibilityIdentifier("labels.configuration")
        .navigationTitle("Price Tags").navigationBarTitleDisplayMode(.inline)
        .quickFeedback(.labels, screen: "Price Tags")
        .searchable(text: $search, placement: .navigationBarDrawer(displayMode: .always),
                    prompt: "Name, set, number or condition")
        .scrollDismissesKeyboard(.interactively)
        .onSubmit(of: .search) { endEditing() }
        .toolbar {
            ToolbarItemGroup(placement: .keyboard) {
                Spacer()
                Button("Done") { endEditing() }.fixedSize().frame(minWidth: 64, minHeight: 44)
                    .accessibilityIdentifier("labels.selection.keyboardDone")
            }
        }
        .onChange(of: style) { _, value in
            DiagnosticLog.shared.activity(.action, screen: .labelDetails, action: .changeLayout, state: activityState)
            for index in drafts.indices { drafts[index].style = value }
        }
        .safeAreaInset(edge: .bottom, spacing: 0) {
            batchFooter(summary, issue: issue)
        }
    }

    private func batchFooter(_ summary: LabelBatchSelection, issue: String?) -> some View {
        let valid = issue == nil && summary.canSubmit && !printing.isBusy
        return VStack(spacing: 0) {
            if isFiltering {
                HStack {
                    if summary.hiddenCopies > 0 {
                        Text("Show all or select only the results to print.").font(.caption)
                    }
                    Spacer()
                    Button("Show All") { search = ""; endEditing() }
                        .accessibilityIdentifier("labels.showAll")
                }.padding(.horizontal)
            }
            if labelCount > LabelPrintQueue.maximumLabels {
                Text("Select \(labelCount - LabelPrintQueue.maximumLabels) fewer copies for this batch.")
                    .font(.footnote).foregroundStyle(.orange)
            }
            LabelBatchFooter(identifier: "labels", count: labelCount,
                canPrepare: valid && canPrepareNewQueue,
                printerConnected: printer.isConnected || printing.usesFixturePrinter, printerReady: printing.printerReady(printer),
                preparing: preparing, preview: {
                    guard validation == nil, selectionSummary.canSubmit else { return }
                    endEditing()
                    DiagnosticLog.shared.activity(.action, screen: .labelDetails, action: .reviewDetails, state: activityState)
                    path.append(.review)
                }, save: { requestPreparation(direct: false) }, printNow: { requestPreparation(direct: true) },
                canPreview: valid, saveChoicesOnly: labelCount == 0 && valid)
        }.background(.bar)
    }

    @ViewBuilder private var layoutSection: some View {
        Section {
            if let draft = printableDrafts.first {
                HStack(spacing: 12) {
                    InventoryLabelPreview(draft: layouts.configured(draft))
                        .frame(maxWidth: 145, maxHeight: 82)
                    VStack(alignment: .leading, spacing: 3) {
                        Text(draft.cardName).font(.subheadline.bold()).lineLimit(2)
                        Text(paper.title)
                        if !PriceTagDesignStore.shared.designs.isEmpty { Text(batchStyleTitle) }
                        Text(printOrder.title)
                    }.font(.caption).foregroundStyle(.secondary)
                }
            }
            // Keep the disclosure button's identifier off the individual controls.
            Button { showingLayout.toggle() } label: {
                HStack {
                    Text("Label layout & copies")
                    Spacer()
                    Image(systemName: showingLayout ? "chevron.down" : "chevron.right")
                        .font(.footnote.bold()).foregroundStyle(Color.accentColor).accessibilityHidden(true)
                }.contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityValue(showingLayout ? "Expanded" : "Collapsed")
            .accessibilityIdentifier("labels.layout")
            if showingLayout { layoutControls }
            if bulkCount > 0 {
                Text("\(bulkCount.formatted()) labels at 2 for $1 included in the total.")
                    .font(.caption).accessibilityIdentifier("labels.bulkCount")
            }
            if drafts.contains(where: { $0.isBlankPrice && scannedLabels[$0.id] == nil }) {
                Text("Blank prices leave room to write on the sticker.")
                    .font(.caption).foregroundStyle(.secondary)
                    .accessibilityIdentifier("labels.writeInPrices")
            }
        }
    }

    private func selectionRow(_ item: ShowInventoryItem, draft: InventoryLabelDraft?, lastPrinted: String?) -> some View {
        let included = draft != nil
        return HStack(spacing: 10) {
            Button {
                var next = selectedIDs
                if included { next.remove(item.id) } else { next.insert(item.id) }
                changeSelection(to: next)
            } label: {
                HStack(spacing: 10) {
                    Image(systemName: included ? "checkmark.circle.fill" : "circle")
                        .font(.title2).foregroundStyle(included ? Color.accentColor : Color.secondary)
                    LabelInventoryThumbnail(url: item.card.imageURL)
                    VStack(alignment: .leading, spacing: 4) {
                        Text(item.card.name).font(.subheadline.weight(.semibold)).foregroundStyle(.primary)
                        Text([item.card.set, item.card.number, item.card.identity.printing,
                              InventoryLabelDraft.shortCondition(item.card.identity.condition)]
                            .filter { !$0.isEmpty }.joined(separator: " · "))
                            .font(.caption).foregroundStyle(.secondary)
                        if let draft {
                            selectedLocations(for: draft)
                            if keepExistingStickerIDs.contains(item.id) {
                                Text("Keep existing sticker").font(.caption).foregroundStyle(.secondary)
                            }
                        } else {
                            Text("\(labelQuantity(for: item).formatted()) available")
                                .font(.caption).foregroundStyle(.secondary)
                        }
                        if let lastPrinted {
                            Text("Last printed \(lastPrinted)").font(.caption).foregroundStyle(.secondary)
                        }
                    }.frame(maxWidth: .infinity, alignment: .leading)
                }.contentShape(Rectangle())
            }
            .buttonStyle(LabelSelectionButtonStyle())
            .accessibilityLabel("\(item.card.name), \(labelQuantity(for: item)) available")
            .accessibilityAddTraits(included ? .isSelected : [])
            .accessibilityIdentifier("labels.select." + item.id.uuidString)
            if let draft {
                Button {
                    DiagnosticLog.shared.activity(.action, screen: activityScreen, action: .editLabel, state: activityState)
                    editing = layouts.configured(draft)
                } label: {
                    VStack(alignment: .trailing, spacing: 4) {
                        Text(draft.priceDescription)
                            .foregroundStyle(!draft.isBlankPrice && draft.tag == nil ? Color.orange : Color.primary)
                            .font(.subheadline.bold())
                        HStack(spacing: 4) {
                            Text("\(copies(for: draft).formatted()) ×")
                            Image(systemName: "pencil")
                        }.font(.caption)
                    }.frame(minHeight: 44)
                }.buttonStyle(.borderless)
                    .accessibilityLabel("Edit \(draft.cardName), \(draft.priceDescription), \(copies(for: draft)) copies")
                    .accessibilityIdentifier("labels.edit." + draft.id.uuidString)
            }
        }
    }

    @ViewBuilder private var layoutControls: some View {
        PriceTagDesignPicker(location: layoutLocations.first,
                             multipleLocations: layoutLocations.count > 1)
        if usesBuiltInStyle {
            PriceTagStylePicker(identifier: "labels.style")
        }
        Picker("Physical paper", selection: Binding(get: { paperPreferences.size }, set: { size in
            DiagnosticLog.shared.activity(.action, screen: .labelDetails, action: .changePaper, state: activityState)
            paperPreferences.select(size)
            updatePaperSize(paperPreferences.size)
        })) {
            ForEach(paperPreferences.availableSizes) { value in
                Text(value.title).tag(value).accessibilityIdentifier("labels.paper." + value.rawValue)
            }
        }.disabled(paperPreferences.detectedProduct != nil)
            .accessibilityIdentifier("labels.paper")
        printOrderPicker(identifier: "labels.sortOrder")
        if selectedStock == nil {
            Button(rescanBatch != nil || limitsAutomaticBatch ? "Match Label Quantities" : "Match Stock Quantities") {
                matchQuantities()
            }.disabled(drafts.isEmpty).accessibilityIdentifier("labels.matchQuantities")
            Button("Use One Label per Card") {
                for index in drafts.indices { drafts[index].copies = 1 }
                resetPreparationNotice()
            }.disabled(drafts.isEmpty).accessibilityIdentifier("labels.oneEach")
        }
        if usesBuiltInStyle && style == .priceOnly {
            LabelPricePositionPicker(selection: Binding(get: { pricePosition }, set: { position in
                DiagnosticLog.shared.activity(.action, screen: .labelDetails, action: .changeLayout, state: activityState)
                updatePricePosition(position)
                paperPreferences.selectPricePosition(position)
            }), identifier: "labels.pricePosition")
        }
        Text(printer.isReadingRoll ? "Reading label measurements…" : paperPreferences.detectedProduct != nil
             ? "Detected from roll. The design uses these measurements within the printer's 12 mm head. Your price-side preference is remembered."
             : (usesBuiltInStyle && style == .priceOnly
                ? "Style, paper and price position are saved for new labels. Check the loaded roll."
                : "Check that the saved paper size matches the loaded roll."))
            .font(.caption).foregroundStyle(.secondary)
            .accessibilityIdentifier("labels.paperSource")
        if selectedStock == nil {
            Text(copyInstructions).font(.caption).foregroundStyle(.secondary)
        }
        if mode == .custom {
            Button("Set Same Price for Selected Cards") { showingBatchPriceEditor = true }
                .disabled(drafts.allSatisfy(\.isBulk))
                .accessibilityIdentifier("labels.setBatchPrice")
            Text("Applies to selected whole-dollar labels. Cards priced 2 for $1 keep their deal.")
                .font(.caption).foregroundStyle(.secondary)
        }
    }

    private func updatePaperSize(_ size: InventoryLabelSize) {
        paper = size
        for index in drafts.indices { drafts[index].paperSize = size }
    }

    private var copyInstructions: String {
        if rescanBatch != nil {
            return "One label per replacement copy is selected. Maximum 100 per entry and 250 labels per batch."
        }
        if limitsAutomaticBatch {
            return "Review the eligible copies for each card. You can choose fewer cards or lower the copy count before printing."
        }
        if mode == .custom {
            return "Custom batches start with one copy per entry. Match Stock Quantities makes one label per physical card, including 2 for $1 cards. Maximum 100 per entry and 250 labels per batch."
        }
        return "One label per available physical copy is selected automatically, including 2 for $1 cards. Use One Label per Card to make one per inventory entry. Maximum 100 per entry and 250 labels per batch."
    }

    private var reviewInstructions: String {
        if selectedStock != nil { return "Review the selected cards and copy counts for each inventory before printing." }
        if rescanBatch != nil { return "This batch includes replacement copies from the latest rescan." }
        switch mode {
        case .changedOnly:
            return "Only price changes and scanned replacements are included. Copies missing a tag are excluded."
        case .priceChanged:
            return "Includes new prices and scanned replacements. Check unreadable scan results separately under Missing Tags."
        case .unprinted:
            return "No readable or printed tag is recorded for these copies. Check cards with unreadable stickers before printing."
        case .all, .custom:
            return "This batch can include reprints. Review the card and copy counts before printing."
        }
    }

    private func updatePricePosition(_ position: LabelPricePosition) {
        pricePosition = position
        for index in drafts.indices { drafts[index].pricePosition = position }
    }

    @ViewBuilder private var preparationNoticeSection: some View {
        if let preparationNotice {
            Section {
                Text(preparationNotice).font(.footnote).foregroundStyle(.green)
                    .accessibilityIdentifier("labels.preparationNotice")
            }
        }
    }

    private func requestPreparation(direct: Bool) {
        guard selectionSummary.canSubmit, !printing.isBusy, !preparing, validation == nil, canPrepareNewQueue,
              !direct || printing.printerReady(printer) else { return }
        endEditing()
        if labelCount == 0 {
            // Saving confirmed existing stickers creates no print job.
            _ = prepareQueue()
            return
        }
        printing.prepare(queue: queue) {
            guard !direct || printing.printerReady(printer) else { return }
            if direct {
                DiagnosticLog.shared.activity(.action, screen: activityScreen, action: .printLabels, state: activityState)
            }
            if prepareQueue(showQueue: !direct), direct, !printing.start(queue: queue, printer: printer) {
                path.append(.queue)
            }
        }
    }

    private var prepareButton: some View {
        Button(labelCount > 0 ? "Save Batch" : "Save Choices") { requestPreparation(direct: false) }
            .buttonStyle(.bordered).controlSize(.large)
            .disabled(preparing || validation != nil || !canPrepareNewQueue || printing.isBusy)
            .accessibilityIdentifier("labels.prepare")
    }

    @ViewBuilder private var reviewPrintAction: some View {
        if !printer.isConnected && !printing.usesFixturePrinter && labelCount > 0 {
            ConnectLabelPrinterButton(identifier: "labels.connectPrinter").controlSize(.large)
        } else {
            printButton
        }
    }

    private var printButton: some View {
        Button(labelCount == 1 ? "Print 1 Label" : "Print \(labelCount.formatted()) Labels") {
            requestPreparation(direct: true)
        }
        .buttonStyle(.borderedProminent).controlSize(.large)
        .disabled(labelCount == 0 || preparing || validation != nil || !canPrepareNewQueue
                  || !printing.printerReady(printer) || printing.isBusy)
        .accessibilityIdentifier("labels.print")
    }

    private func printOrderPicker(identifier: String) -> some View {
        Picker("Print order", selection: Binding(get: { printOrder }, set: { order in
            DiagnosticLog.shared.activity(.action, screen: activityScreen, action: .changeLayout, state: activityState)
            printOrder = order
        })) {
            ForEach(LabelPrintOrder.allCases) { order in
                Text(order.title).tag(order)
            }
        }.pickerStyle(.menu)
            .disabled(preparing || queue.isPrinting)
            .accessibilityIdentifier(identifier)
    }

    private var review: some View {
        List {
            savedQueueSection
            labelDataSection
            preparationNoticeSection
            selectedSourceSection
            Section("Review before preparing") {
                LabeledContent("Total labels", value: labelCount.formatted())
                    .accessibilityIdentifier("labels.reviewCount")
                if bulkCount > 0 {
                    LabeledContent("2 for $1 labels · included in total", value: bulkCount.formatted())
                        .accessibilityIdentifier("labels.reviewBulkCount")
                }
                LabeledContent("Paper", value: paper.title)
                LabeledContent("Style", value: batchStyleTitle)
                if usesBuiltInStyle && style == .priceOnly { LabeledContent("Price position", value: pricePosition.title) }
                printOrderPicker(identifier: "labels.review.sortOrder")
                Text(reviewInstructions)
                    .font(.footnote).foregroundStyle(.secondary)
            }
            let runs = reviewRuns
            ForEach(runs) { run in
                let draft = run.draft
                if runs.count > 1 {
                    DisclosureGroup(isExpanded: Binding(get: { expandedReviewIDs.contains(run.id) }, set: {
                        if $0 { expandedReviewIDs.insert(run.id) } else { expandedReviewIDs.remove(run.id) }
                    })) {
                        reviewDetails(draft, summaryVisible: true)
                    } label: { reviewSummary(draft, count: run.count) }
                    .accessibilityIdentifier("labels.expandReview." + draft.id.uuidString)
                } else {
                    Section { reviewDetails(draft) } header: { Text(draft.cardName) }
                }
            }
            if let validation {
                Section { Text(validation).font(.footnote).foregroundStyle(.orange) }
            }
            LabelEditorPrinterStatus(controller: printing, printer: printer)
        }
        .accessibilityIdentifier("labels.review")
        .navigationTitle("Review Labels").navigationBarTitleDisplayMode(.inline)
        .quickFeedback(.labels, screen: "Review Labels")
        .toolbar {
            ToolbarItem(placement: .topBarLeading) {
                if canManageQueue {
                    ClearLabelPrintQueueButton(activityScreen: .labelReview, inventoryLocation: queueInventoryLocation)
                }
            }
        }
        .safeAreaInset(edge: .bottom, spacing: 0) {
            LabelActionBar {
                Text("\(labelCount.formatted()) labels · \(paper.title)").font(.caption)
                ViewThatFits(in: .horizontal) {
                    HStack(spacing: 12) { prepareButton.fixedSize(); reviewPrintAction.fixedSize() }
                    VStack { prepareButton; reviewPrintAction }
                }
            }
        }
    }

    private func reviewSummary(_ draft: InventoryLabelDraft, count: Int) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(alignment: .firstTextBaseline) {
                Text(draft.cardName).font(.subheadline.weight(.semibold)).foregroundStyle(.primary)
                Spacer(minLength: 8)
                Text(draft.priceDescription).font(.subheadline.bold())
                    .foregroundStyle(!draft.isBlankPrice && draft.tag == nil ? Color.orange : Color.primary)
                    .accessibilityIdentifier("labels.review.price." + draft.id.uuidString)
            }
            HStack {
                Text(draft.condition)
                Text("·")
                Text("\(count.formatted()) copies")
                    .accessibilityIdentifier("labels.review.copies." + draft.id.uuidString)
            }.font(.caption).foregroundStyle(.secondary)
            selectedLocations(for: draft)
        }.padding(.vertical, 4)
    }

    @ViewBuilder private func reviewDetails(_ draft: InventoryLabelDraft, summaryVisible: Bool = false) -> some View {
        let scopes = layouts.locations(for: draft)
        ForEach(scopes) { scope in
            let label = layouts.configured(draft, at: scope)
            if scopes.count > 1 { LabeledContent(scope.title, value: label.styleTitle) }
            InventoryLabelPreview(draft: label)
        }
        if !summaryVisible {
            LabeledContent("Asking price", value: draft.priceDescription)
                .accessibilityIdentifier("labels.review.price." + draft.id.uuidString)
            LabeledContent("Condition", value: draft.condition)
            LabeledContent("Copies", value: copies(for: draft).formatted())
                .accessibilityIdentifier("labels.review.copies." + draft.id.uuidString)
            selectedLocations(for: draft)
        }
        if rescanBatch != nil || scannedLabels[draft.id] != nil {
            Label("Selected for replacement during rescan", systemImage: "printer")
                .font(.footnote).foregroundStyle(.secondary)
        } else if mode == .all {
            Label("Print All includes this tag, even if already labeled.", systemImage: "printer")
                .font(.footnote).foregroundStyle(.secondary)
        } else if canKeepExistingSticker(for: draft) {
            Toggle("Keep Existing Sticker", isOn: keepExistingStickerBinding(for: draft.id))
                .accessibilityIdentifier("labels.keepExistingSticker." + draft.id.uuidString)
            Text("Confirm you checked the physical \(draft.priceText ?? "") sticker and already have the labels you need. This records it as labeled and skips printing.")
                .font(.caption).foregroundStyle(.secondary)
        }
        if selectedStock == nil || !draft.isBulk {
            Button(selectedStock != nil ? "Edit Price" : draft.isBulk || rescanBatch != nil ? "Edit Copies" : "Edit Price or Copies") {
                DiagnosticLog.shared.activity(.action, screen: activityScreen, action: .editLabel, state: activityState)
                editing = layouts.configured(draft)
            }
            .accessibilityIdentifier("labels.reviewEdit." + draft.id.uuidString)
        }
    }

    @ViewBuilder private var labelDataSection: some View {
        if !approvals.isLoaded {
            Section("Saved label data unavailable") {
                Text(approvals.error ?? "Saved label data is unavailable.")
                    .font(.footnote).foregroundStyle(.orange)
                Button("Reload Saved Label Data") { approvals.reload() }
                    .accessibilityIdentifier("labels.reloadApprovals")
            }
        }
    }

    @ViewBuilder private var savedQueueSection: some View {
        LabelQueueNotice(queue: queue, identifier: "labels.reviewSavedQueue") {
            // A batch from this editor must finish through the same return path
            // as direct printing. An unrelated queue leaves these edits intact.
            if isPreparedBatch || (sourceID != nil && selectedStock == nil && !queue.entries.isEmpty &&
                queue.entries.allSatisfy({ $0.inventorySourceID == sourceID && $0.stockLocation == inventoryLocation })) {
                path.append(.queue)
            } else {
                reviewingSavedQueue = true
            }
        }
        if printer.isReadingRoll { Section { ProgressView("Reading label measurements…") } }
    }

    private func changeSelection(to next: Set<UUID>) {
        guard !preparing, !printing.isBusy else { return }
        let visibleStock = available
        let selection = next.intersection(visibleStock.map(\.id))
        expandedReviewIDs.removeAll()
        let previous = Dictionary(uniqueKeysWithValues: drafts.map { ($0.id, $0) })
        for (id, draft) in previous where !selection.contains(id) {
            draftState.deselected[id] = draft
        }
        selectedIDs = selection
        drafts = visibleStock.filter { selection.contains($0.id) }.map { item in
            var draft = previous[item.id] ?? draftState.deselected.removeValue(forKey: item.id)
                ?? InventoryLabelBatch.draft(for: item, mode: mode, marketQuotes: marketQuotes, store: approvals,
                                             scannedLabel: scannedLabels[item.id])
            if rescanBatch != nil || limitsAutomaticBatch {
                draft.copies = min(draft.copies, labelQuantity(for: item))
            }
            draft.style = style
            draft.paperSize = paper
            draft.pricePosition = pricePosition
            return draft
        }
        keepExistingStickerIDs.formIntersection(selection)
        resetPreparationNotice()
        DiagnosticLog.shared.activity(.action, screen: .labelSelection,
            action: selection.isEmpty ? .clearSelection : .selectCards, state: activityState)
    }
    private func matchQuantities() {
        let quantities = Dictionary(uniqueKeysWithValues: available.map { ($0.id, labelQuantity(for: $0)) })
        for index in drafts.indices { drafts[index].copies = quantities[drafts[index].id] ?? 1 }
        resetPreparationNotice()
    }
    private func labelQuantity(for item: ShowInventoryItem) -> Int {
        copyLimits[item.id] ?? 0
    }
    private func resetPreparationNotice() { preparationNotice = nil }
    private func canKeepExistingSticker(for draft: InventoryLabelDraft) -> Bool {
        guard selectedStock == nil, !draft.isBlankPrice, let tag = draft.tag,
              draft.copies == inventoryStore.availableInventoryQuantity(forLotID: draft.id, source: nil) else { return false }
        return approvals.record(for: draft.id).map { $0.approvedTag == tag } ?? true
    }
    private func keepExistingStickerBinding(for id: UUID) -> Binding<Bool> {
        Binding(get: { keepExistingStickerIDs.contains(id) }, set: { keep in
            if keep { keepExistingStickerIDs.insert(id) }
            else { keepExistingStickerIDs.remove(id) }
            resetPreparationNotice()
        })
    }
    @discardableResult private func prepareQueue(showQueue: Bool = true) -> Bool {
        let preparingScreen = activityScreen
        DiagnosticLog.shared.activity(.action, screen: preparingScreen, action: .prepareLabels, state: activityState)
        updatePaperSize(paperPreferences.size)
        updatePricePosition(paperPreferences.pricePosition)
        guard validation == nil, approvals.isLoaded, selectionSummary.canSubmit,
              Set(drafts.map(\.id)) == selectedIDs, canPrepareNewQueue, !preparing else { return false }
        preparing = true
        var metrics = LabelPreparationMetrics()
        var preparationPhase = LabelPreparationMetrics.Phase.failed
        var requestedCopies = 0
        defer {
            preparing = false
            metrics.record(kind: .inventory, stage: .queue, phase: preparationPhase, total: requestedCopies)
            DiagnosticLog.shared.activity(.outcome, screen: preparingScreen, action: .prepareLabels,
                state: DiagnosticActivityState(selectedCount: selectedIDs.count, labelCount: requestedCopies,
                    pendingCount: queue.pendingCount, completedCount: queue.completedCount,
                    failedCount: queue.failedCount, uncertainCount: queue.uncertainCount,
                    succeeded: preparationPhase == .completed))
        }
        var pricesSaved = false
        do {
            keepExistingStickerIDs = Set(drafts.filter { keepExistingStickerIDs.contains($0.id) && canKeepExistingSticker(for: $0) }.map(\.id))
            let draftsToPrint = printableDrafts
            requestedCopies = draftsToPrint.reduce(0) { $0 + copies(for: $1) }
            let layout = layouts
            let artwork = try layout.prepare(draftsToPrint, metrics: &metrics)
            if rescanBatch == nil {
                let scanOperations = selectedStock == nil
                    ? Dictionary(uniqueKeysWithValues: inventoryStore.inventoryTagResults(in: inventoryLocation).map {
                        ($0.row.inventoryID, $0.operationID)
                    }) : [:]
                let requests = try drafts.filter { !$0.isBlankPrice }.map { draft -> TagApprovalRequest in
                    guard let tag = draft.tag else { throw InventoryLabelFailure.invalidPrice }
                    let partial = copies(for: draft) < inventoryStore.availableInventoryQuantity(forLotID: draft.id, source: nil)
                    return TagApprovalRequest(id: draft.id, approvedTag: tag, currentMarket: draft.marketValue,
                        isManualOverride: draft.isManualOverride,
                        scanOperationID: mode == .unprinted || partial ? scanOperations[draft.id] : scannedLabels[draft.id]?.result.operationID)
                }
                keepExistingStickerIDs.formIntersection(Set(requests.map(\.id)))
                if !requests.isEmpty {
                    try metrics.measure(.approvalSave) {
                        try approvals.prepareForPrinting(requests, keepingExistingStickerIDs: keepExistingStickerIDs,
                                                        stock: inventoryStore)
                    }
                    pricesSaved = true
                }
            }
            guard !draftsToPrint.isEmpty else {
                preparationNotice = "Label choices saved. No labels need printing."
                preparationPhase = .completed
                return false
            }
            var entries: [LabelQueueEntry] = []
            let selectedPrintBases = exactStock?.ordinaryPrintBases(stock: inventoryStore, approvals: approvals, queueEntries: queue.entries) ?? [:]
            let ordinaryQuantities = Dictionary(uniqueKeysWithValues: draftsToPrint.compactMap { draft in
                scopedQuantities[draft.id].map { (draft.id, $0) }
            })
            let ordinary = selectedStock == nil ? approvals.ordinaryPrintBases(in: inventoryStore, scopeID: sourceID,
                scopedQuantities: ordinaryQuantities, mode: mode, queueEntries: queue.entries, location: inventoryLocation) : [:]
            for item in draftsToPrint {
                if let exactStock {
                    let revision = item.isBlankPrice ? nil : approvals.record(for: item.id)?.priceRevisionID
                    let selectedEntries = try exactStock.queueEntries(for: item, pricingRevisionID: revision, bases: selectedPrintBases) { key in
                        guard let raster = artwork[key] else { throw SelectedInventoryLabelFailure.changed }
                        return (layout.configured(item, at: key.location), raster)
                    }
                    entries.append(contentsOf: selectedEntries)
                    for _ in selectedEntries.dropFirst(layout.locations(for: item).count) { metrics.reusedRaster() }
                    continue
                }
                let draft = layout.configured(item)
                let key = ShowInventorySelectionKey(lotID: draft.id, location: inventoryLocation)
                guard let raster = artwork[key] else { throw LabelPrintQueueFailure.invalidEntry }
                for copy in 1...draft.copies {
                    entries.append(try LabelQueueEntry(draft: draft, raster: raster, copyNumber: copy,
                        pricingRevisionID: draft.isBlankPrice ? nil : approvals.record(for: draft.id)?.priceRevisionID,
                        inventoryRescanID: inventoryRescanID, isRescanReplacement: rescanBatch == nil ? nil : true,
                        showScanOperationID: scannedLabels[draft.id]?.result.operationID,
                        showScanStockQuantity: scannedLabels[draft.id]?.stockQuantity,
                        ordinaryPrint: rescanBatch == nil && scannedLabels[draft.id] == nil ? ordinary[draft.id] : nil,
                        inventorySourceID: sourceID, inventorySourceQuantity: sourceID == nil ? nil : scopedQuantities[draft.id],
                        inventoryLocation: inventoryLocation, inventoryStockVersion: stockVersions[draft.id]))
                    if copy > 1 { metrics.reusedRaster() }
                }
            }
            let printingIDs = Set(draftsToPrint.map(\.id))
            let runs = scanOrder.runs(drafts.filter { printingIDs.contains($0.id) }, copies: copies(for:))
            let prepared = printOrder.prepare(try scanOrder.entries(entries, runs: runs))
            try metrics.measure(.queueSave) { try queue.replaceForNewBatch(with: prepared) }
            preparedSelectionEntryIDs = Set(entries.map(\.id))
            preparationPhase = .completed
            if showQueue { path.append(.queue) }
            return true
        } catch {
            self.error = pricesSaved
                ? "Label choices were saved, but the labels could not be prepared. Review the issue and try again. \(error.localizedDescription)"
                : error.localizedDescription
            return false
        }
    }
    private func stopPrinting() {
        if canManageQueue && queue.belongsToInventory(queueInventoryLocation) { queue.stop(using: printer) }
    }
    private func endEditing() {
        UIApplication.shared.sendAction(#selector(UIResponder.resignFirstResponder), to: nil, from: nil, for: nil)
    }
}

/// Text edits stay in this small sheet and reach the parent only on Save.
@MainActor private struct InventoryLabelEditor: View {
    let draft: InventoryLabelDraft
    let onSave: (InventoryLabelDraft) -> Void
    private let allowsPriceEdits: Bool
    private let maximumCopies: Int
    private let inventoryLocation: ShowInventoryLocation?
    private let fixedCopyCount: Int?
    @Environment(\.dismiss) private var dismiss
    @State private var price: String
    @State private var copies: String
    @State private var bitmap: InventoryLabelBitmap?
    @State private var previewError: String?
    @State private var previewPrice: String?
    @State private var previewDraft: InventoryLabelDraft?
    @State private var paperPreferences: LabelPaperPreferences
    @FocusState private var focus: Field?
    private enum Field { case price, copies }

    init(draft: InventoryLabelDraft, paperPreferences: LabelPaperPreferences,
         allowsPriceEdits: Bool = true, copyLimit: Int? = nil, inventoryLocation: ShowInventoryLocation? = nil,
         fixedCopyCount: Int? = nil,
         onSave: @escaping (InventoryLabelDraft) -> Void) {
        self.draft = draft; self.onSave = onSave
        self.allowsPriceEdits = allowsPriceEdits
        self.inventoryLocation = inventoryLocation
        self.fixedCopyCount = fixedCopyCount
        maximumCopies = min(copyLimit ?? InventoryLabelDraft.maximumCopies, InventoryLabelDraft.maximumCopies)
        _paperPreferences = State(initialValue: paperPreferences)
        _price = State(initialValue: draft.priceCents.map { String($0 / 100) } ?? draft.askingPriceText)
        _copies = State(initialValue: String(draft.copies))
    }
    private var edited: InventoryLabelDraft {
        var value = draft
        value.askingPriceText = price
        if fixedCopyCount == nil { value.copies = Int(copies) ?? 0 }
        value.paperSize = paperPreferences.size
        value.pricePosition = paperPreferences.pricePosition
        if !value.isBulk, ShowBudgetMoney.parse(price) != draft.priceCents {
            value.isManualOverride = true
        }
        return value
    }
    private var issue: String? {
        if !edited.isBulk && !edited.isBlankPrice {
            guard edited.priceCents != nil else { return "Use whole dollars, or leave the price blank to write it in." }
            guard edited.tag != nil else { return "Individual tags use whole dollars. Remove cents before saving." }
        }
        guard fixedCopyCount != nil || (edited.copies >= 1 && edited.copies <= maximumCopies) else {
            return maximumCopies == InventoryLabelDraft.maximumCopies
                ? "Enter 1–100 copies. The requested count has not been reduced."
                : "Enter a copy count from 1 to \(maximumCopies)."
        }
        return nil
    }
    private var activityState: DiagnosticActivityState {
        DiagnosticActivityState(previewReady: bitmap != nil && previewDraft == edited,
            canProceed: issue == nil, blockReason: issue == nil ? .ready : .invalidInput)
    }

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    Text(draft.cardName).font(.headline)
                    Text([draft.cardNumber, draft.condition].filter { !$0.isEmpty }.joined(separator: " · "))
                        .font(.subheadline).foregroundStyle(.secondary)
                    LabeledContent("Paper", value: edited.paperSize.title)
                    if let design = draft.design { LabeledContent("Template", value: design.name) }
                    if draft.usesPricePosition { LabeledContent("Price position", value: edited.pricePosition.title) }
                    if inventoryLocation == nil {
                        Text("This example shows the first location. Review the full batch to see each location’s label.")
                            .font(.footnote).foregroundStyle(.secondary)
                    }
                }
                Section("Label price") {
                    if edited.isBulk {
                        Label("2 for $1 category", systemImage: "tray.2")
                        Text("Each selected copy receives a 2 for $1 price tag. The saved deal stays unchanged.")
                            .font(.caption).foregroundStyle(.secondary)
                    } else if allowsPriceEdits {
                        HStack {
                            Text("$").foregroundStyle(.secondary)
                            TextField("Write-in price", text: $price).keyboardType(.decimalPad)
                                .focused($focus, equals: .price).accessibilityIdentifier("labels.editor.price")
                        }
                        Text("Use whole dollars. Leave blank or enter 0 to keep the price area empty for writing in. Inventory prices stay unchanged.")
                            .font(.caption).foregroundStyle(.secondary)
                    } else {
                        Text(draft.priceDescription).accessibilityIdentifier("labels.editor.savedPrice")
                    }
                }
                Section("Copies") {
                    if let fixedCopyCount {
                        LabeledContent("Selected in Show Inventory", value: fixedCopyCount.formatted())
                            .accessibilityIdentifier("labels.editor.fixedCopies")
                    } else {
                        TextField("1–\(maximumCopies)", text: $copies).keyboardType(.numberPad)
                            .focused($focus, equals: .copies).accessibilityIdentifier("labels.editor.copies")
                    }
                }
                if let issue {
                    Section { Text(issue).font(.footnote).foregroundStyle(.orange) }
                        .accessibilityIdentifier("labels.editor.validation")
                }
                Section("Actual print preview") {
                    if let bitmap, let previewDraft,
                       previewDraft.paperSize == edited.paperSize,
                       previewDraft.pricePosition == edited.pricePosition {
                        LabelBitmapImage(image: bitmap.previewImage,
                            description: (previewDraft ?? edited).previewDescription)
                    }
                    else { Text(previewError ?? "Update the preview to see this label.").foregroundStyle(.secondary) }
                    Button("Update Preview") {
                        DiagnosticLog.shared.activity(.action, screen: .labelEditor, action: .previewLabel, state: activityState)
                        focus = nil; updatePreview()
                    }
                        .disabled(issue != nil).accessibilityIdentifier("labels.editor.preview")
                    if allowsPriceEdits, previewPrice != price {
                        Text("Update the preview to see your edited price.").font(.caption).foregroundStyle(.secondary)
                    }
                }
            }
            .navigationTitle("Edit Label").navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarLeading) {
                    Button("Cancel") {
                        DiagnosticLog.shared.activity(.action, screen: .labelEditor, action: .cancel)
                        dismiss()
                    }.accessibilityIdentifier("labels.editor.cancel")
                }
                ToolbarItem(placement: .topBarTrailing) {
                    if fixedCopyCount == nil {
                        ClearLabelPrintQueueButton(identifier: "labels.editor.clearQueue", activityScreen: .labelEditor,
                                                   inventoryLocation: inventoryLocation)
                    }
                }
                ToolbarItemGroup(placement: .keyboard) {
                    Spacer()
                    Button("Done") { focus = nil }.accessibilityIdentifier("labels.editor.keyboardDone")
                }
            }
            .safeAreaInset(edge: .bottom, spacing: 0) {
                LabelActionBar {
                    Text(edited.paperSize.title).font(.caption)
                    Button("Save Label") {
                        DiagnosticLog.shared.activity(.action, screen: .labelEditor, action: .saveChanges,
                            state: activityState)
                        focus = nil
                        do {
                            try edited.validate()
                            _ = try InventoryLabelRenderer.render(edited)
                            onSave(edited)
                            DiagnosticLog.shared.activity(.outcome, screen: .labelEditor, action: .saveChanges,
                                state: DiagnosticActivityState(succeeded: true))
                            dismiss()
                        } catch {
                            bitmap = nil; previewError = error.localizedDescription
                            DiagnosticLog.shared.activity(.outcome, screen: .labelEditor, action: .saveChanges,
                                state: DiagnosticActivityState(succeeded: false))
                        }
                    }.buttonStyle(.borderedProminent).disabled(issue != nil)
                        .accessibilityIdentifier("labels.editor.save")
                }
            }
            .onAppear {
                DiagnosticLog.shared.activity(.screen, screen: .labelEditor)
                updatePreview()
            }
            .onDisappear { DiagnosticLog.shared.activity(.exit, screen: .labelEditor) }
            .onChange(of: activityState) { _, state in
                DiagnosticLog.shared.activity(.state, screen: .labelEditor, state: state)
            }
            .onChange(of: paperPreferences.size) { _, _ in updatePreview() }
            .onChange(of: paperPreferences.pricePosition) { _, _ in updatePreview() }
            .onChange(of: price) { _, text in if text.count > 40 { price = String(text.prefix(40)) } }
            .onChange(of: copies) { _, text in if text.count > 10 { copies = String(text.prefix(10)) } }
        }
        .accessibilityIdentifier("labels.editor")
    }

    private func updatePreview() {
        do {
            bitmap = try InventoryLabelRenderer.render(edited)
            previewError = nil; previewPrice = price; previewDraft = edited
        } catch { bitmap = nil; previewError = error.localizedDescription }
        DiagnosticLog.shared.activity(.state, screen: .labelEditor,
            state: activityState)
    }
}

@MainActor struct InventoryLabelPreview: View {
    let draft: InventoryLabelDraft
    @State private var image: UIImage?
    @State private var error: String?
    @State private var renderedDraft: InventoryLabelDraft?

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            if let image, renderedDraft == draft {
                LabelBitmapImage(image: image, description: draft.previewDescription)
            }
            else {
                Text(renderedDraft == draft ? (error ?? "Preparing preview…") : "Preparing preview…")
                    .font(.footnote).foregroundStyle(.secondary)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .task(id: draft) {
            guard !Task.isCancelled, renderedDraft != draft || image == nil else { return }
            DiagnosticLog.shared.activity(.state, screen: .labelPreview,
                state: DiagnosticActivityState(previewReady: false))
            render(draft)
        }
    }

    private func render(_ requestedDraft: InventoryLabelDraft) {
        do { image = try InventoryLabelRenderer.render(requestedDraft).previewImage; error = nil }
        catch { image = nil; self.error = error.localizedDescription }
        renderedDraft = requestedDraft
        DiagnosticLog.shared.activity(.state, screen: .labelPreview,
            state: DiagnosticActivityState(previewReady: image != nil))
    }
}

private struct LabelBitmapImage: View {
    let image: UIImage
    var description = ""
    var body: some View {
        // Scale the exact decoded printer bits smoothly on Retina displays.
        // This affects presentation only; the queued raster remains one bit/dot.
        Image(uiImage: image).resizable().interpolation(.high).scaledToFit()
            .padding(12).frame(maxWidth: .infinity)
            .background(.white, in: RoundedRectangle(cornerRadius: 8))
            .overlay(RoundedRectangle(cornerRadius: 8).stroke(Color.gray.opacity(0.35)))
            .accessibilityLabel("Bitmap of the label sent to the printer")
            .accessibilityValue(description)
            .accessibilityIdentifier("labels.bitmapPreview")
    }
}

/// Artwork uses an already-cached response or local file, never a network fetch.
private struct LabelInventoryThumbnail: View {
    let url: URL?
    @AppStorage(CardImageQuality.defaultsKey) private var storedQuality = CardImageQuality.defaultValue.rawValue
    private var image: UIImage? {
        guard let url else { return nil }
        if url.isFileURL, let data = try? Data(contentsOf: url) { return UIImage(data: data) }
        let quality = CardImageQuality(rawValue: storedQuality) ?? .defaultValue
        // Prefer the chosen rendition when already cached; retain the original
        // fallback without starting any artwork download from a print screen.
        for cachedURL in [quality.imageURL(url, context: .thumbnail), url].compactMap({ $0 }) {
            if let response = URLCache.shared.cachedResponse(for: URLRequest(url: cachedURL)),
               let image = UIImage(data: response.data) { return image }
        }
        return nil
    }
    var body: some View {
        Group {
            if let image { Image(uiImage: image).resizable().scaledToFit() }
            else { Image(systemName: "rectangle.portrait").font(.title2).foregroundStyle(.secondary) }
        }.frame(width: 42, height: 60).accessibilityHidden(true)
    }
}

private struct LabelActionBar<Content: View>: View {
    @ViewBuilder let content: () -> Content
    var body: some View {
        HStack(spacing: 12) { content() }
            .frame(maxWidth: .infinity, alignment: .trailing)
            .padding(.horizontal, 16).padding(.vertical, 12)
            .background(.bar)
    }
}

/// A durable receipt for every copy; returning to this view never starts a job.
@MainActor struct LabelPrintQueueView: View {
    @Environment(\.scenePhase) private var scenePhase
    @Environment(\.dismiss) private var dismiss
    @State private var queue = LabelPrintQueue.shared
    @State private var stock = ShowBudgetStore.shared
    @State private var printer = NiimbotPrinter.shared
    @State private var paperPreferences = LabelPaperPreferences.shared
    @State private var selected: Set<UUID> = []
    @State private var showingRetry = false
    @State private var acknowledged = false
    @State private var showingDiscard = false
    @State private var actionError: String?
    @State private var previewEntry: LabelQueueEntry?
    @State private var printOrder: LabelPrintReceipt?
    @State private var progress = LabelPrintProgressSession()
    private let inventoryLocation: ShowInventoryLocation?
    private let onPrintingCompleted: (() -> Void)?
    #if DEBUG
    @State private var fixture: LabelPrintProgressFixture?
    #endif

    init(inventoryLocation: ShowInventoryLocation? = nil, onPrintingCompleted: (() -> Void)? = nil) {
        self.inventoryLocation = inventoryLocation
        self.onPrintingCompleted = onPrintingCompleted
        #if DEBUG
        _fixture = State(initialValue: LabelPrintProgressFixture.configured())
        #endif
    }

    private var selectedUncertain: Bool {
        queue.entries.contains { selected.contains($0.id) && $0.state == .uncertain }
    }
    private var hasRetryable: Bool { queue.entries.contains { $0.state.isRetryable } }
    private var paperTitles: String {
        Set(queue.entries.map { $0.paperSize.title }).sorted().joined(separator: ", ")
    }
    private var styleTitles: String {
        Set(queue.entries.map { $0.styleTitle }).sorted().joined(separator: ", ")
    }
    private var queuedSourceID: ShowInventorySource.ID? {
        guard let sourceID = queue.entries.first?.inventorySourceID,
              queue.entries.allSatisfy({ $0.inventorySourceID == sourceID }) else { return nil }
        return sourceID
    }
    private var queuedInventoryLocation: ShowInventoryLocation? {
        guard let location = queue.entries.compactMap(\.stockLocation).first, queue.belongsToInventory(location) else { return nil }
        return location
    }
    private var queueMatchesInventory: Bool { queue.belongsToInventory(inventoryLocation) }
    private var queueInventoriesIncluded: Bool {
        let included = Set(ShowWebsiteLocations.shared.availableLocations)
        return queue.entries.allSatisfy { entry in
            entry.state == .completed || (entry.stockLocation.map(included.contains) ?? true)
        }
    }
    private func sourceName(for id: ShowInventorySource.ID) -> String {
        InventorySourcePicker.displayNames(stock.availableInventorySources)[id] ?? "Selected Source"
    }
    private var stockIssue: String? {
        LabelStockCompatibility.issue(for: queue.entries.filter { $0.state == .pending }.map(\.paperSize),
                                      detected: paperPreferences.detectedProduct)
    }
    private var activityState: DiagnosticActivityState {
        let blocked: DiagnosticActivityBlockReason = !queue.isLoaded ? .queueUnavailable
            : queue.isPrinting || progress.isRunning || printer.isConfiguringPaper ? .printerBusy
            : !printer.isConnected && !usesFixturePrinter ? .printerDisconnected
            : stockIssue != nil ? .stockMismatch
            : scenePhase != .active || !queueInventoriesIncluded ? .notActive
            : !queue.canStart ? .noSelection : .ready
        return DiagnosticActivityState(selectedCount: selected.count, labelCount: queue.entries.count,
            pendingCount: queue.pendingCount, completedCount: queue.completedCount,
            failedCount: queue.failedCount, uncertainCount: queue.uncertainCount,
            canProceed: blocked == .ready, printerConnected: printer.isConnected,
            rollReading: printer.isReadingRoll, blockReason: blocked)
    }

    var body: some View {
        List {
            if !queueMatchesInventory {
                ContentUnavailableView("Queue for another inventory", systemImage: "printer",
                    description: Text("Open that inventory’s Price Tags to review its saved queue."))
                    .accessibilityIdentifier("labelQueue.otherInventory")
            } else if !queue.isLoaded {
                Section("Saved queue unavailable") {
                    Text(queue.error ?? "The saved queue could not be opened.").font(.footnote).foregroundStyle(.orange)
                    Button("Reload Saved Queue") { queue.reload() }.accessibilityIdentifier("labelQueue.reload")
                    Button("Discard Saved Queue", role: .destructive) { showingDiscard = true }
                        .accessibilityIdentifier("labelQueue.discardSaved")
                }
            } else {
                summary
                if queue.entries.isEmpty {
                    Section("Label roll") {
                        LabelRollEstimateView(printer: printer, identifier: "labelQueue.roll")
                    }
                    Section {
                        ContentUnavailableView("No queued labels", systemImage: "printer",
                            description: Text("Select cards in Show Inventory to prepare a label batch."))
                    }
                } else {
                    LabelPrinterConnectionSection(printer: printer, rollIdentifier: "labelQueue.roll")
                    if let error = queue.error {
                        Section { Text(error).font(.footnote).foregroundStyle(.orange) }
                            .accessibilityIdentifier("labelQueue.error")
                    }
                    if hasRetryable {
                        Section {
                            Text("Select only labels that need another copy. The printer may finish labels already buffered after pausing. Check every uncertain label before retrying. Completed copies cannot be retried.")
                                .font(.footnote).foregroundStyle(.secondary)
                            Button("Retry Selected (\(selected.count))") {
                                DiagnosticLog.shared.activity(.action, screen: .labelQueue, action: .retryLabels, state: activityState)
                                if selectedUncertain { acknowledged = false; showingRetry = true }
                                else { retrySelected() }
                            }.disabled(selected.isEmpty || queue.isPrinting || !queueInventoriesIncluded)
                                .accessibilityIdentifier("labelQueue.retrySelected")
                        } header: { Text("Manual retry") }
                    }
                    Section("Labels & completion receipts") {
                        ForEach(queue.entries) { entry in queueRow(entry) }
                    }
                    Section {
                        Button("Clear Completed Receipts") {
                            DiagnosticLog.shared.activity(.action, screen: .labelQueue, action: .clearCompleted, state: activityState)
                            perform { try queue.clearCompleted() }
                        }.disabled(queue.completedCount == 0 || queue.isPrinting)
                            .accessibilityIdentifier("labelQueue.clearCompleted")
                        Button("Discard Entire Queue", role: .destructive) { showingDiscard = true }
                            .disabled(queue.isPrinting).accessibilityIdentifier("labelQueue.discard")
                    } footer: {
                        Text("Queue actions never change inventory quantities, card values, sales, or budgets.")
                    }
                }
            }
        }
        .accessibilityIdentifier("labelQueue.screen")
        .navigationTitle("Label Print Queue").navigationBarTitleDisplayMode(.inline)
        .quickFeedback(.labels, screen: "Label Print Queue")
        .toolbar {
            ToolbarItem(placement: .topBarTrailing) {
                ClearLabelPrintQueueButton(identifier: "labelQueue.clearQueue", inventoryLocation: inventoryLocation)
            }
        }
        .safeAreaInset(edge: .bottom, spacing: 0) {
            if queueMatchesInventory { printControls }
        }
        .onAppear { DiagnosticLog.shared.activity(.screen, screen: .labelQueue, state: activityState) }
        .onChange(of: activityState) { _, state in
            DiagnosticLog.shared.activity(.state, screen: .labelQueue, state: state)
        }
        .sheet(isPresented: Binding(get: { progress.isPresented }, set: { visible in
            if !visible { progress.close() }
        }), onDismiss: finishProgressPresentation) { progressScreen }
        .sheet(isPresented: $showingRetry) { retryConfirmation }
        .sheet(item: $printOrder) { receipt in
            NavigationStack {
                LabelPrintReceiptView(queue: queue, initial: receipt, showsHistory: true) { printOrder = nil }
            }
        }
        .sheet(item: $previewEntry) { entry in
            NavigationStack {
                List {
                    Section(entry.cardName) {
                        QueuedLabelPreview(raster: entry.raster, paper: entry.paperSize)
                        LabeledContent("Asking price", value: entry.priceText)
                        LabeledContent("Copy", value: entry.copyDescription)
                        LabeledContent("Status", value: entry.state.title)
                        if let location = entry.stockLocation {
                            LabeledContent("Inventory", value: location.title)
                                .accessibilityIdentifier("labelQueue.preview.inventoryLocation")
                        }
                        if let sourceID = entry.inventorySourceID {
                            LabeledContent("Source", value: sourceName(for: sourceID))
                                .accessibilityIdentifier("labelQueue.preview.source")
                        }
                        LabeledContent("Paper", value: entry.paperSize.title)
                        LabeledContent("Style", value: entry.styleTitle)
                    }
                }.navigationTitle("Queued Label").navigationBarTitleDisplayMode(.inline)
                    .onAppear { DiagnosticLog.shared.activity(.screen, screen: .labelPreview,
                        state: DiagnosticActivityState(labelCount: 1, previewReady: true)) }
                    .onDisappear { DiagnosticLog.shared.activity(.exit, screen: .labelPreview) }
                    .toolbar {
                        ToolbarItem(placement: .topBarLeading) {
                            ClearLabelPrintQueueButton(identifier: "labelQueue.preview.clearQueue", activityScreen: .labelPreview,
                                                       inventoryLocation: inventoryLocation)
                        }
                        ToolbarItem(placement: .topBarTrailing) { Button("Done") { previewEntry = nil } }
                    }
            }
        }
        .alert("Discard label queue?", isPresented: $showingDiscard) {
            Button("Discard Queue", role: .destructive) {
                perform {
                    if queue.isLoaded { try queue.clear() } else { try queue.discardSavedQueue() }
                    selected = []
                }
            }
            Button("Keep Queue", role: .cancel) {}
        } message: {
            Text("This removes saved labels and completion receipts. After stopping, the printer may finish labels already buffered. Check uncertain physical labels first. Inventory and financial records are unaffected.")
        }
        .alert("Label queue", isPresented: Binding(get: { actionError != nil }, set: { if !$0 { actionError = nil } })) {
            Button("OK", role: .cancel) { actionError = nil }
        } message: { Text(actionError ?? "") }
        .onChange(of: scenePhase) { _, phase in
            guard queueMatchesInventory else { return }
            if phase != .active {
                progress.stop(queue: queue, using: printer)
                queue.stop(using: printer)
            }
        }
        .onChange(of: queue.entries.map(\.id)) { _, ids in
            selected.formIntersection(ids)
            if selected.isEmpty { showingRetry = false }
            if let previewEntry, !ids.contains(previewEntry.id) { self.previewEntry = nil }
        }
        .onChange(of: queueInventoriesIncluded) { _, included in
            guard !included else { return }
            showingRetry = false
            if queueMatchesInventory, queue.isPrinting { queue.stop(using: printer) }
        }
        .onDisappear {
            DiagnosticLog.shared.activity(.exit, screen: .labelQueue, state: activityState)
            if queueMatchesInventory, !progress.isPresented {
                queue.stop(using: printer)
            }
            if !printer.isConnected { printer.stop() }
        }
    }

    private var summary: some View {
        Section {
            if !queue.isPrinting, let receipt = queue.currentPrintReceipt {
                Button {
                    printOrder = receipt
                } label: {
                    Label("View Print Order", systemImage: "list.number")
                }.accessibilityIdentifier("labelQueue.printOrder")
            }
            LabeledContent("Labels", value: queue.entries.count.formatted())
                .accessibilityIdentifier("labelQueue.totalCount")
            if !queue.entries.isEmpty {
                LabeledContent("Paper", value: paperTitles).accessibilityIdentifier("labelQueue.paper")
                LabeledContent("Style", value: styleTitles).accessibilityIdentifier("labelQueue.style")
                if let queuedInventoryLocation {
                    LabeledContent("Inventory", value: queuedInventoryLocation.title)
                        .accessibilityIdentifier("labelQueue.inventoryLocation")
                } else {
                    let counts = Dictionary(grouping: queue.entries.compactMap(\.stockLocation), by: { $0 }).mapValues(\.count)
                    ForEach(counts.keys.inDisplayOrder) { location in
                        LabeledContent(location.title, value: counts[location, default: 0].formatted())
                            .accessibilityIdentifier("labelQueue.inventory." + location.rawValue)
                    }
                }
                if let queuedSourceID {
                    LabeledContent("Source", value: sourceName(for: queuedSourceID))
                        .accessibilityIdentifier("labelQueue.source")
                }
            }
            LabeledContent("Completed", value: queue.completedCount.formatted())
                .accessibilityIdentifier("labelQueue.completedCount")
            LabeledContent("Queued", value: queue.pendingCount.formatted())
            if queue.entries.count > 1 {
                Menu {
                    ForEach(LabelPrintOrder.allCases) { order in
                        if order != .scanOrder || queue.entries.allSatisfy({ $0.scanPosition != nil }) {
                            Button(order.title) { perform { try queue.reorderPending(using: order) } }
                        }
                    }
                } label: {
                    Label("Sort Labels", systemImage: "arrow.up.arrow.down")
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .contentShape(Rectangle())
                }.disabled(!queue.canReorder)
                    .accessibilityIdentifier("labelQueue.sortOrder")
            }
            if queue.failedCount > 0 { LabeledContent("Not printed", value: queue.failedCount.formatted()) }
            if queue.uncertainCount > 0 { LabeledContent("Check label", value: queue.uncertainCount.formatted()).foregroundStyle(.orange) }
            Text("Your batch stays saved when you leave. Only queued copies print when you tap Print. Confirmed copies stay off the next strip.")
                .font(.caption).foregroundStyle(.secondary)
        } header: { Text(queue.isPrinting ? "Printing in order" : "Review saved queue") }
    }

    private func queueRow(_ entry: LabelQueueEntry) -> some View {
        HStack(alignment: .center, spacing: 12) {
            if entry.state.isRetryable {
                Button {
                    if selected.contains(entry.id) { selected.remove(entry.id) } else { selected.insert(entry.id) }
                } label: {
                    Image(systemName: selected.contains(entry.id) ? "checkmark.circle.fill" : "circle")
                        .font(.title2).frame(minWidth: 36, minHeight: 44)
                }.buttonStyle(.plain).disabled(queue.isPrinting)
                    .accessibilityLabel("Select \(entry.cardName), copy \(entry.copyDescription), for retry")
                    .accessibilityAddTraits(selected.contains(entry.id) ? .isSelected : [])
                    .accessibilityIdentifier("labelQueue.select." + entry.id.uuidString)
            } else {
                Image(systemName: entry.state == .completed ? "checkmark.circle.fill" : (entry.state == .sending ? "printer.fill" : "clock"))
                    .foregroundStyle(entry.state == .completed ? Color.green : Color.secondary)
                    .frame(width: 36).accessibilityHidden(true)
            }
            Button { previewEntry = entry } label: {
                VStack(alignment: .leading, spacing: 5) {
                    Text(entry.cardName).font(.subheadline.weight(.semibold)).foregroundStyle(.primary)
                    Text("\(entry.priceText) · Copy \(entry.copyDescription) · \(entry.paperSize.title)")
                        .font(.caption).foregroundStyle(.secondary)
                    if queuedInventoryLocation == nil, let location = entry.stockLocation {
                        Text(location.title).font(.caption).foregroundStyle(.secondary)
                            .accessibilityIdentifier("labelQueue.entry.inventory." + entry.id.uuidString)
                    }
                    Text(entry.styleTitle)
                        .font(.caption).foregroundStyle(.secondary)
                    if entry.savedListRowID != nil, entry.savedListProof == nil, entry.state != .completed {
                        Text("Saved snapshot. Printing won’t update current list prices.")
                            .font(.caption).foregroundStyle(.orange)
                    }
                    Text(entry.state.title).font(.caption.weight(.semibold))
                        .foregroundStyle(entry.state == .uncertain ? Color.orange : Color.secondary)
                    if let issue = entry.lastIssue { Text(issue.localizedDescription).font(.caption).foregroundStyle(.orange) }
                }.frame(maxWidth: .infinity, alignment: .leading).contentShape(Rectangle())
            }.buttonStyle(.plain).accessibilityIdentifier("labelQueue.entry." + entry.id.uuidString)
        }.padding(.vertical, 4)
    }

    private var printControls: some View {
        LabelActionBar {
            VStack(alignment: .leading, spacing: 8) {
                HStack(spacing: 12) {
                    VStack(alignment: .leading, spacing: 4) {
                        Text("\(queue.completedCount)/\(queue.entries.count) completed").font(.caption).monospacedDigit()
                            .accessibilityIdentifier("labelQueue.progress")
                        Text("Paper type: \(printer.paperMode.title)").font(.caption).foregroundStyle(.secondary)
                            .accessibilityIdentifier("labelQueue.paperMode")
                        if queue.isPrinting {
                            ProgressView(value: Double(queue.completedCount), total: Double(max(1, queue.entries.count)))
                                .accessibilityLabel("Print progress")
                        }
                    }.frame(maxWidth: .infinity, alignment: .leading)
                    if queue.isPrinting {
                        Button("Pause Printing", role: .destructive) {
                            DiagnosticLog.shared.activity(.action, screen: .labelQueue, action: .pausePrinting, state: activityState)
                            queue.stop(using: printer)
                        }
                            .buttonStyle(.borderedProminent).accessibilityIdentifier("labelQueue.pause")
                    } else {
                        Button(queue.completedCount > 0 && queue.pendingCount > 0
                               ? "Print \(queue.pendingCount) Remaining" : "Print Queued Labels") {
                            DiagnosticLog.shared.activity(.action, screen: .labelQueue, action: .printLabels, state: activityState)
                            guard queueMatchesInventory, queueInventoriesIncluded, !printer.isConfiguringPaper, stockIssue == nil else { return }
                            progress.start(queue: queue, using: printSender(), deferUntilPresented: true,
                                canFinish: { UIApplication.shared.applicationState == .active })
                        }.buttonStyle(.borderedProminent)
                            .disabled(!queue.canStart || !queueInventoriesIncluded || progress.isRunning || (!printer.isConnected && !usesFixturePrinter) || printer.isConfiguringPaper
                                      || stockIssue != nil || scenePhase != .active)
                            .accessibilityIdentifier("labelQueue.print")
                    }
                }
                if !queue.entries.isEmpty {
                    Text(printHelp).font(.caption).foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                        .accessibilityIdentifier("labelQueue.printHelp")
                }
            }
        }
    }

    private var usesFixturePrinter: Bool {
        #if DEBUG
        fixture != nil
        #else
        false
        #endif
    }

    private func printSender() -> any LabelPrinterSending {
        #if DEBUG
        if let fixture { return fixture }
        #endif
        return printer.senderForCurrentPaperMode()
    }

    private func finishProgressPresentation() {
        DiagnosticLog.shared.activity(.outcome, screen: .labelProgress, action: .finish,
            state: DiagnosticActivityState(labelCount: progress.total,
                pendingCount: queue.pendingCount, completedCount: progress.completed(in: queue.entries),
                failedCount: queue.failedCount, uncertainCount: queue.uncertainCount,
                canProceed: progress.didSucceed, succeeded: progress.didSucceed))
        guard progress.didSucceed, !queue.isPrinting else { return }
        do {
            guard try progress.completePresentation(queue: queue) else { return }
        } catch {
            actionError = error.localizedDescription
            DiagnosticLog.shared.activity(.outcome, screen: .labelQueue, action: .finish,
                state: DiagnosticActivityState(labelCount: queue.entries.count,
                    pendingCount: queue.pendingCount, completedCount: queue.completedCount,
                    failedCount: queue.failedCount, uncertainCount: queue.uncertainCount, succeeded: false))
            return
        }
        DiagnosticLog.shared.activity(.outcome, screen: .labelQueue, action: .finish,
            state: DiagnosticActivityState(labelCount: queue.entries.count,
                pendingCount: queue.pendingCount, completedCount: queue.completedCount,
                failedCount: queue.failedCount, uncertainCount: queue.uncertainCount, succeeded: true))
        if let onPrintingCompleted { onPrintingCompleted() }
        else { dismiss() }
    }

    private var progressScreen: some View {
        #if DEBUG
        LabelPrintProgressView(progress: progress, queue: queue, printer: printer, fixture: fixture)
        #else
        LabelPrintProgressView(progress: progress, queue: queue, printer: printer)
        #endif
    }

    private var printHelp: String {
        if queue.isPrinting {
            return "Pausing stops new labels. The printer may finish labels already buffered. Check uncertain labels before retrying."
        }
        if queue.uncertainCount > 0 {
            return "Check unconfirmed labels against the strip. Only selected, acknowledged retries can print again."
        }
        if queue.failedCount > 0 {
            return "Select any failed labels you still need and tap Retry Selected. Print sends only queued copies."
        }
        if !queue.entries.isEmpty && queue.completedCount == queue.entries.count {
            return "All labels printed. You can prepare your next batch without clearing these receipts."
        }
        if !queueInventoriesIncluded { return "Include the queued inventory in Settings before printing its labels." }
        if let stockIssue { return stockIssue }
        if printer.supportsContinuousPrinting {
            return "D110-M batches keep the printer supplied; identical consecutive labels use the printer’s copy count."
        }
        return printer.isConnected
            ? "Each label is confirmed before the next one prints."
            : "Connect your printer to print the saved queue."
    }

    private var retryConfirmation: some View {
        NavigationStack {
            Form {
                Section {
                    Text("Some selected labels may already have printed. The printer may also finish labels already buffered after stopping. Inspect the output and every selected Check label copy. Retry only copies you still need.")
                    Toggle("I checked the printed labels", isOn: $acknowledged)
                        .accessibilityIdentifier("labelQueue.acknowledgeUncertain")
                }
            }.navigationTitle("Check Before Retrying").navigationBarTitleDisplayMode(.inline)
                .toolbar {
                    ToolbarItem(placement: .topBarLeading) { Button("Cancel") { showingRetry = false } }
                    ToolbarItem(placement: .topBarTrailing) {
                        ClearLabelPrintQueueButton(identifier: "labelQueue.retry.clearQueue", inventoryLocation: inventoryLocation)
                    }
                }
                .safeAreaInset(edge: .bottom, spacing: 0) {
                    LabelActionBar {
                        Button("Requeue Selected Labels") { retrySelected(); showingRetry = false }
                            .buttonStyle(.borderedProminent).disabled(!acknowledged || selected.isEmpty || !queueInventoriesIncluded)
                            .accessibilityIdentifier("labelQueue.confirmRetry")
                    }
                }
        }
    }
    private func retrySelected() {
        guard queueInventoriesIncluded else { return }
        perform { try queue.retry(ids: selected, acknowledgeUncertain: acknowledged); selected = [] }
    }
    private func perform(_ action: () throws -> Void) {
        guard queueMatchesInventory else { return }
        do { try action() } catch { actionError = error.localizedDescription }
    }
}

/// Each row represents one physical label. Marking a sticker applied never
/// removes or renumbers it, even when several cards share a price.
@MainActor struct LabelPrintReceiptView: View {
    let queue: LabelPrintQueue
    let initial: LabelPrintReceipt
    var issue: String? = nil
    var showsHistory = false
    let onClose: () -> Void
    @State private var selectedID: UUID?
    @Environment(\.dynamicTypeSize) private var typeSize
    @State private var stickers: [UUID: LabelPrintReceipt.Artwork] = [:]

    private var receipt: LabelPrintReceipt {
        queue.printReceipts.first { $0.id == (selectedID ?? initial.id) } ?? initial
    }

    var body: some View {
        let current = receipt
        List {
            Section {
                VStack(alignment: .leading, spacing: 6) {
                    let counts = current.confirmed.count
                    let applied = current.applied.count
                    let layout = typeSize.isAccessibilitySize
                        ? AnyLayout(VStackLayout(alignment: .leading, spacing: 10))
                        : AnyLayout(HStackLayout(alignment: .top, spacing: 16))
                    layout {
                        progressCount("Printed", counts, of: current.total, id: "labelProgress.count")
                        progressCount("Applied", applied, of: counts, id: "labelReceipt.applied")
                    }
                    if counts > 0 {
                        ProgressView(value: Double(applied), total: Double(counts))
                            .accessibilityHidden(true).padding(.vertical, 5)
                        Text("Tap a row to mark its sticker applied. Tap again to undo without reprinting.")
                            .font(.subheadline).foregroundStyle(.secondary)
                    }
                    if let issue {
                        Text(issue).font(.subheadline).foregroundStyle(.orange)
                            .accessibilityIdentifier("labelProgress.status")
                    }
                    if queue.receiptSaveFailed {
                        Text("Print order changes couldn’t be saved. Keep the app open while you match labels.")
                            .font(.footnote).foregroundStyle(.orange)
                    }
                }
            } header: {
                Text(current.finishedAt.formatted(date: .abbreviated, time: .standard))
            }
            if !current.confirmed.isEmpty {
                let next = current.nextUnappliedID
                Section(next == nil ? "All confirmed labels applied" : "In roll order") {
                    ForEach(Array(current.confirmed.enumerated()), id: \.element.id) { index, row in
                        confirmedRow(row, position: index + 1, isNext: row.id == next, in: current)
                    }
                }
            }
            if !current.uncertain.isEmpty {
                Section {
                    Text("Check the strip before retrying. The printer may have printed these labels.")
                        .font(.subheadline)
                    ForEach(current.uncertain) { row in
                        HStack {
                            Image(systemName: "questionmark.circle").foregroundStyle(.orange)
                            cardInfo(row)
                        }.accessibilityElement(children: .combine)
                    }
                } header: {
                    Text("Unconfirmed · \(current.uncertain.count)")
                }
            }
        }
        .id(current.id)
        .task(id: current.id) { stickers = queue.artwork(for: current) }
        .navigationTitle("Print Order").navigationBarTitleDisplayMode(.inline)
        .quickFeedback(.labels, screen: "Print Order")
        .toolbar {
            if showsHistory && queue.printReceipts.count > 1 {
                ToolbarItem(placement: .topBarLeading) {
                    Menu {
                        ForEach(queue.printReceipts) { job in
                            Button {
                                selectedID = job.id
                            } label: {
                                let name = job.confirmed.first?.cardName ?? "Unconfirmed"
                                Text("\(job.finishedAt.formatted(date: .abbreviated, time: .standard)) · \(name) (\(job.confirmed.count))")
                            }
                        }
                    } label: {
                        Label("Recent print orders", systemImage: "clock.arrow.circlepath")
                    }
                }
            }
            if issue == nil {
                ToolbarItem(placement: .confirmationAction) {
                    Button("Done", action: onClose).accessibilityIdentifier("labelReceipt.done")
                }
            }
        }
        .safeAreaInset(edge: .bottom, spacing: 0) {
            if issue != nil {
                LabelActionBar {
                    Button("Review Queue", action: onClose)
                        .buttonStyle(.borderedProminent).accessibilityIdentifier("labelProgress.reviewQueue")
                }
            }
        }
    }

    private func progressCount(_ title: String, _ value: Int, of total: Int, id: String) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(title).font(.subheadline).foregroundStyle(.secondary)
            Text("\(value.formatted()) of \(total.formatted())").font(.title3.bold().monospacedDigit())
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("\(title): \(value.formatted()) of \(total.formatted())")
        .accessibilityIdentifier(id)
    }

    private func confirmedRow(_ row: LabelPrintReceipt.Row, position: Int, isNext: Bool, in job: LabelPrintReceipt) -> some View {
        let applied = job.applied.contains(row.id)
        let fields: [String?] = ["Label \(position)", row.cardName, row.priceText, "Copy \(row.copyNumber)",
                                 row.cardDetails?.game, row.cardDetails?.summary, row.location]
        let description = fields.compactMap { $0 }.filter { !$0.isEmpty }.joined(separator: ", ")
        return Button {
            queue.toggleApplied(entryID: row.id, receiptID: job.id)
        } label: {
            VStack(alignment: .leading, spacing: 12) {
                HStack(alignment: .top, spacing: 10) {
                    Text(position.formatted()).font(.headline.monospacedDigit())
                        .foregroundStyle(.indigo).frame(minWidth: 28, minHeight: 28)
                        .background(Color.indigo.opacity(0.12), in: RoundedRectangle(cornerRadius: 8))
                    if row.cardDetails?.imageURL != nil && !typeSize.isAccessibilitySize {
                        LabelInventoryThumbnail(url: row.cardDetails?.imageURL)
                    }
                    cardInfo(row)
                    Image(systemName: applied ? "checkmark.circle.fill" : "circle")
                        .font(.title2).foregroundStyle(applied ? Color.green : Color.secondary)
                }
                if let artwork = stickers[row.id] {
                    PrintedSticker(artwork: artwork)
                        .frame(maxWidth: .infinity, maxHeight: isNext || job.confirmed.count == 1 ? 144 : 78)
                }
                if isNext || applied {
                    Label(applied ? "Applied · Undo" : "Mark as applied", systemImage: applied ? "arrow.uturn.backward" : "checkmark")
                        .font(.headline)
                        .foregroundStyle(.tint)
                        .frame(maxWidth: .infinity, minHeight: 46)
                        .background(Color.accentColor.opacity(0.1), in: RoundedRectangle(cornerRadius: 12))
                }
            }
            .padding(.vertical, 5).contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(description)
        .accessibilityValue(applied ? "Applied" : "Not applied")
        .accessibilityHint("Double tap to change whether this sticker is applied.")
        .accessibilityIdentifier("labelReceipt.row.\(position)")
    }

    private func cardInfo(_ row: LabelPrintReceipt.Row) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(row.cardName).font(.headline)
            HStack(alignment: .firstTextBaseline) {
                Text(row.priceText).font(.subheadline.bold().monospacedDigit()).foregroundStyle(.tint)
                Text("Copy \(row.copyNumber)").font(.caption).foregroundStyle(.secondary)
            }
            if let details = row.cardDetails, !details.summary.isEmpty {
                Text(details.summary).font(.caption).foregroundStyle(.secondary)
            }
            let source = [row.cardDetails?.game, row.location].compactMap { $0 }.filter { !$0.isEmpty }
            if !source.isEmpty {
                Text(source.joined(separator: " · ")).font(.caption).foregroundStyle(.secondary)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .fixedSize(horizontal: false, vertical: true)
    }
}

/// Render lazily as rows become visible. A changed price or a different roll
/// must never change the bitmap shown alongside a previously printed card.
@MainActor private struct PrintedSticker: View {
    let artwork: LabelPrintReceipt.Artwork
    @State private var image: UIImage?

    var body: some View {
        Group {
            if let image {
                Image(uiImage: image).resizable().interpolation(.high).scaledToFit()
                    .padding(3).background(.white, in: RoundedRectangle(cornerRadius: 4))
                    .overlay(RoundedRectangle(cornerRadius: 4).stroke(.gray.opacity(0.35)))
            } else {
                Color.clear
            }
        }
        .aspectRatio(CGFloat(artwork.raster.height) / CGFloat(artwork.raster.width), contentMode: .fit)
        .frame(maxWidth: .infinity)
        .padding(8)
        .background(Color(uiColor: .secondarySystemFill), in: RoundedRectangle(cornerRadius: 14))
        .accessibilityHidden(true)
        .onAppear {
            if image == nil {
                image = try? InventoryLabelRenderer.image(raster: artwork.raster, rotated: artwork.rotated)
            }
        }
    }
}

/// The presented screen observes the live job itself. Formatting values in the
/// presenting view's sheet builder can leave the sheet with an old count.
@MainActor private struct LabelPrintProgressView: View {
    let progress: LabelPrintProgressSession
    let queue: LabelPrintQueue
    let printer: NiimbotPrinter
    #if DEBUG
    var fixture: LabelPrintProgressFixture?
    #endif

    private var upload: NiimbotUploadProgress? {
        guard progress.isRunning, !progress.didRequestStop else { return nil }
        #if DEBUG
        if let fixture { return fixture.uploadProgress }
        #endif
        return printer.uploadProgress
    }

    private var status: String {
        #if DEBUG
        if let fixture, fixture.stage == .labels, progress.isRunning, !progress.didRequestStop,
           progress.completed(in: queue.entries) < progress.total { return "Waiting for printer confirmation…" }
        #endif
        return progress.status(in: queue.entries, printerStatus: printer.status)
    }

    private var activityState: DiagnosticActivityState {
        DiagnosticActivityState(labelCount: progress.total, pendingCount: queue.pendingCount,
            completedCount: progress.completed(in: queue.entries), failedCount: queue.failedCount,
            uncertainCount: queue.uncertainCount, canProceed: !progress.isRunning,
            printerConnected: printer.isConnected, rollReading: printer.isReadingRoll,
            blockReason: progress.isRunning ? .printerBusy : .ready)
    }

    var body: some View {
        NavigationStack {
            if let receipt = progress.receipt, !progress.isRunning {
                LabelPrintReceiptView(queue: queue, initial: receipt, issue: progress.issue) {
                    if !progress.didSucceed {
                        DiagnosticLog.shared.activity(.action, screen: .labelProgress, action: .openQueue, state: activityState)
                    }
                    progress.close()
                }
            } else {
                progressContent
            }
        }
        .interactiveDismissDisabled(progress.isRunning)
        .presentationDetents([.large])
        .presentationDragIndicator(.hidden)
        .onAppear {
            DiagnosticLog.shared.activity(.screen, screen: .labelProgress, state: activityState)
            progress.presentationDidAppear()
        }
        .onDisappear {
            DiagnosticLog.shared.activity(.exit, screen: .labelProgress, state: activityState)
            if progress.isRunning { progress.stop(queue: queue, using: printer) }
        }
        .accessibilityIdentifier("labelProgress.screen")
    }

    private var progressContent: some View {
        VStack(spacing: 24) {
            Spacer(minLength: 12)
            Image(systemName: progress.isRunning ? "printer.fill" : "pause.circle")
                .font(.system(size: 48)).foregroundStyle(.tint).accessibilityHidden(true)
            Text(progress.isRunning ? "Printing Labels" : "Review Printing")
                .font(.title2.bold())
            VStack(spacing: 8) {
                Text("Confirmed printed: \(progress.completed(in: queue.entries).formatted()) of \(progress.total.formatted())")
                    .font(.title3.monospacedDigit())
                    .accessibilityIdentifier("labelProgress.count")
                ProgressView(value: Double(progress.completed(in: queue.entries)), total: Double(max(1, progress.total)))
                    .accessibilityLabel("Confirmed printed labels")
                    .accessibilityIdentifier("labelProgress.bar")
                Text("The printed count updates when the printer confirms it.")
                    .font(.footnote).foregroundStyle(.secondary).multilineTextAlignment(.center)
            }
            if let upload {
                VStack(spacing: 8) {
                    HStack {
                        Text(upload.pages.count == 1
                             ? "Sending label \(upload.pages.lowerBound + 1)"
                             : "Sending labels \(upload.pages.lowerBound + 1)–\(upload.pages.upperBound)")
                            .accessibilityIdentifier("labelProgress.uploadRange")
                        Spacer()
                        Text("\(Int((upload.fraction * 100).rounded(.down)))%")
                            .monospacedDigit().accessibilityIdentifier("labelProgress.uploadPercent")
                    }.font(.subheadline)
                    ProgressView(value: upload.fraction)
                        .accessibilityLabel("Sending to printer")
                        .accessibilityValue("\(Int((upload.fraction * 100).rounded(.down))) percent")
                        .accessibilityIdentifier("labelProgress.uploadBar")
                }
            } else {
                Text(status)
                    .font(.subheadline).foregroundStyle(.secondary).multilineTextAlignment(.center)
                    .accessibilityIdentifier("labelProgress.status")
            }
            if progress.isRunning {
                Text("Keep the app open until the printer finishes.")
                    .font(.footnote).foregroundStyle(.secondary)
            }
            #if DEBUG
            if let fixture, progress.isRunning, fixture.stage != .idle {
                Button(fixture.stage == .finishing ? "Finish Test Print"
                       : fixture.stage == .uploading ? "Advance Test Upload" : "Confirm Test Labels") { fixture.confirm() }
                    .buttonStyle(.bordered)
                    .accessibilityIdentifier(fixture.stage == .finishing
                        ? "labelProgress.fixtureFinish" : fixture.stage == .uploading
                            ? "labelProgress.fixtureUpload" : "labelProgress.fixtureConfirm")
            }
            #endif
            Spacer(minLength: 12)
        }.padding(24).frame(maxWidth: 560)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .background(Color(uiColor: .systemGroupedBackground))
            .safeAreaInset(edge: .bottom, spacing: 0) {
                LabelActionBar {
                    if progress.isRunning {
                        Button(progress.didRequestStop ? "Stopping…" : "Pause Printing", role: .destructive) {
                            DiagnosticLog.shared.activity(.action, screen: .labelProgress, action: .pausePrinting, state: activityState)
                            progress.stop(queue: queue, using: printer)
                        }.buttonStyle(.borderedProminent).disabled(progress.didRequestStop)
                            .accessibilityIdentifier("labelProgress.pause")
                    } else {
                        Button("Review Queue") {
                            DiagnosticLog.shared.activity(.action, screen: .labelProgress, action: .openQueue, state: activityState)
                            progress.close()
                        }.buttonStyle(.borderedProminent)
                            .accessibilityIdentifier("labelProgress.reviewQueue")
                    }
                }
            }
    }
}

@MainActor private struct QueuedLabelPreview: View {
    let raster: LabelRaster
    let paper: InventoryLabelSize
    @State private var image: UIImage?
    var body: some View {
        Group {
            if let image { LabelBitmapImage(image: image) }
            else { Text("Preview unavailable").foregroundStyle(.secondary) }
        }.onAppear { image = try? InventoryLabelRenderer.image(raster: raster, paper: paper) }
    }
}
