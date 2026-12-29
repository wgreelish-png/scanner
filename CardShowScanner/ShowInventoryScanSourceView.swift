import SwiftUI
import UniformTypeIdentifiers

@MainActor struct ShowInventoryScanSourceView: View {
    @Environment(\.dismiss) private var dismiss
    @State private var finishError: String?
    @State private var finished = false
    @State private var exporting = false
    @State private var exportText = ""
    @State private var exportError: String?

    let title: String
    let savedRows: [ShowIncomingCard]
    let pending: ShowInventoryPendingScanPreview?
    let printedTags: [UUID: StickerPrice]
    let inventoryLocation: ShowInventoryLocation
    let labelStore: ShowBudgetStore?
    let labelSourceID: UUID?
    let canContinue: Bool
    let onContinue: () -> Void
    let onFinish: () throws -> Void

    private var pendingRows: [ShowIncomingCard] { pending?.rows ?? [] }

    init(title: String, savedRows: [ShowIncomingCard], pending: ShowInventoryPendingScanPreview?,
         printedTags: [UUID: StickerPrice],
         inventoryLocation: ShowInventoryLocation,
         labelStore: ShowBudgetStore? = nil, labelSourceID: UUID? = nil, canContinue: Bool,
         onContinue: @escaping () -> Void, onFinish: @escaping () throws -> Void) {
        self.title = title
        self.savedRows = savedRows
        self.pending = pending
        self.printedTags = printedTags
        self.inventoryLocation = inventoryLocation
        self.labelStore = labelStore
        self.labelSourceID = labelSourceID
        self.canContinue = canContinue
        self.onContinue = onContinue
        self.onFinish = onFinish
    }

    var body: some View {
        NavigationStack {
            List {
                if let pending {
                    Section {
                        if pending.stockChanged {
                            Label("Inventory changed in \(inventoryLocation.title)", systemImage: "exclamationmark.triangle")
                                .foregroundStyle(.orange).font(.headline)
                                .accessibilityIdentifier("scanSource.stockChanged")
                            Text("This count is saved for reference. Export the cards before choosing Start Over in Post-Show Count. Your current stock is unchanged.")
                                .font(.subheadline)
                        }
                        Button("Export Saved Cards CSV", systemImage: "arrow.up.doc") {
                            exportText = pending.csv()
                            exporting = true
                        }.accessibilityIdentifier("scanSource.exportPending")
                    }
                }
                if let labelStore, let labelSourceID {
                    CountResolutionHistoryView(store: labelStore, sourceID: labelSourceID, location: inventoryLocation)
                    NavigationLink {
                        PriceTagsView(store: labelStore, initialSourceID: .list(labelSourceID), initialSourceName: title,
                            inventoryLocation: inventoryLocation, returnToSource: true)
                    } label: { Label("Print Price Tags for This Source", systemImage: "printer") }
                        .accessibilityIdentifier("scanSource.printTags")
                        .accessibilityHint("Review labels for copies from this source that are available in inventory.")
                }
                BinderPagesLink(rows: savedRows + pendingRows, sourceID: labelSourceID)
                if !savedRows.isEmpty { rowSection("In this source", rows: savedRows) }
                if !pendingRows.isEmpty {
                    rowSection(pending?.mode == .replace ? "Counted in \(inventoryLocation.title)"
                        : "Waiting to add to \(inventoryLocation.title)", rows: pendingRows)
                } else if savedRows.isEmpty {
                    ContentUnavailableView("No cards scanned yet", systemImage: "viewfinder")
                }
            }
            .navigationTitle(title)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Close") { dismiss() }.accessibilityIdentifier("scanSource.close")
                }
            }
            .safeAreaInset(edge: .bottom, spacing: 0) {
                if pending?.stockChanged != true { actions }
            }
            .fileExporter(isPresented: $exporting, document: CSVDocument(text: exportText),
                          contentType: .commaSeparatedText, defaultFilename: "Saved Cards.csv") { result in
                if case .failure(let error) = result { exportError = error.localizedDescription }
            }
            .failureAlert($exportError)
            .accessibilityIdentifier("scanSource.detail")
        }
    }

    private func rowSection(_ title: String, rows: [ShowIncomingCard]) -> some View {
        Section {
            ForEach(rows) { row in
                VStack(alignment: .leading, spacing: 4) {
                    Text(row.card.name).font(.headline)
                    Text([row.card.identity.game, row.card.set, row.card.number, row.card.identity.printing,
                          row.card.identity.condition, row.card.identity.language]
                        .filter { !$0.isEmpty }.joined(separator: " · "))
                        .font(.caption).foregroundStyle(.secondary)
                    Text("Quantity \(row.quantity.formatted())").font(.subheadline)
                    if let tag = printedTags[row.id] {
                        Text(row.quantity == 1 ? "Tag read \(tag.displayText)" : "First copy’s tag read \(tag.displayText)")
                            .font(.caption)
                    }
                }.accessibilityElement(children: .combine)
                    .accessibilityIdentifier("scanSource.row." + row.id.uuidString)
            }
        } header: {
            let count = rows.reduce(0) { $0 + $1.quantity }
            Text("\(title) · \(count.formatted()) \(count == 1 ? "card" : "cards")")
        }
    }

    private var actions: some View {
        VStack(alignment: .leading, spacing: 8) {
            if let finishError {
                Text(finishError).font(.footnote).foregroundStyle(.red)
                    .accessibilityIdentifier("scanSource.finishError")
            }
            if !canContinue {
                Text("Finish any open scan in this location or retry when inventory is available.")
                    .font(.footnote).foregroundStyle(.secondary)
            }
            Button(action: onContinue) {
                Label("Continue Scanning", systemImage: "viewfinder").frame(maxWidth: .infinity, minHeight: 44)
            }.buttonStyle(.bordered).accessibilityIdentifier("scanSource.continue")
            if let pendingMode = pending?.mode, !pendingRows.isEmpty {
                Button {
                    do { try onFinish(); finished = true }
                    catch { finishError = error.localizedDescription }
                } label: {
                    Text(pendingMode == .replace ? "Review Count" : "Add to Inventory")
                        .frame(maxWidth: .infinity, minHeight: 44)
                }.buttonStyle(.borderedProminent).accessibilityIdentifier("scanSource.finish")
            }
        }
        .disabled(!canContinue || finished)
        .padding(.horizontal, 16).padding(.vertical, 10)
        .background(.bar)
    }
}

@MainActor struct PostShowCountReviewView: View {
    @State private var review: ShowRescanReview
    let onDecision: (ShowRescanReview) throws -> Void
    let onContinue: () -> Void
    let onSave: () throws -> Void
    let onApply: (ShowRescanReview, ShowInventoryScanDraft.Mode) throws -> Void

    init(review: ShowRescanReview, onDecision: @escaping (ShowRescanReview) throws -> Void,
         onContinue: @escaping () -> Void, onSave: @escaping () throws -> Void,
         onApply: @escaping (ShowRescanReview, ShowInventoryScanDraft.Mode) throws -> Void) {
        _review = State(initialValue: review)
        self.onDecision = onDecision
        self.onContinue = onContinue
        self.onSave = onSave
        self.onApply = onApply
    }

    @State private var pendingAction: ShowInventoryScanDraft.Mode?
    @State private var applied = false
    @State private var exporting = false
    @State private var exportText = ""
    @State private var error: String?

    var body: some View {
        NavigationStack {
            List {
                Section {
                    LabeledContent("In inventory", value: review.expected.formatted())
                    LabeledContent("This scan", value: review.scanned.formatted()).font(.headline)
                    Button("Continue Scanning", systemImage: "viewfinder", action: onContinue)
                        .accessibilityIdentifier("postShow.continue")
                } header: {
                    Text(review.location.title).textCase(nil).font(.headline)
                } footer: {
                    Text("Add keeps all stock and adds every scan. Replace keeps counted cards and any copies marked Still Owned.")
                }
                Section {
                    LabeledContent("Matched", value: review.kept.formatted())
                    LabeledContent("Missing", value: review.missing.formatted())
                        .accessibilityIdentifier("postShow.missing")
                    LabeledContent("New", value: review.added.formatted())
                        .accessibilityIdentifier("postShow.added")
                    if review.totals.resolved > 0 {
                        Text(review.totals.summary).font(.subheadline.weight(.medium))
                            .accessibilityIdentifier("postShow.decisions")
                    }
                    NavigationLink {
                        CountDifferenceList(review: $review, onDecision: onDecision)
                    } label: {
                        VStack(alignment: .leading, spacing: 4) {
                            Label("Review Differences", systemImage: "checklist")
                            let changed = review.differences.filter { $0.kind == .changed }.count
                            Text("\(changed) quantity changes · \(review.unclassified) unmarked copies")
                                .font(.caption).foregroundStyle(.secondary)
                        }
                    }.accessibilityIdentifier("postShow.differences")
                } header: {
                    Text("Compare copies")
                } footer: {
                    Text("Replace covers every game in this location. Unmarked missing copies are removed. No sales or cash are recorded.")
                }
                BinderPagesLink(rows: review.scannedRows, sourceID: review.id)
                CountStickersLink(stickers: review.stickers)
                if !review.missingGames.isEmpty {
                    Section {
                        Label("No cards counted for these games", systemImage: "exclamationmark.triangle.fill")
                            .font(.headline).foregroundStyle(.orange)
                        ForEach(review.missingGames, id: \.id) { game in
                            LabeledContent(game.name, value: copies(game.quantity))
                        }
                    } footer: {
                        Text("Replace removes these copies unless you mark them Still Owned. Add keeps them.")
                    }
                }
                Button("Export Comparison CSV", systemImage: "arrow.up.doc") {
                    exportText = review.csv()
                    exporting = true
                }.accessibilityIdentifier("postShow.export")
            }
            .navigationTitle("Review Count")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Save and Close") {
                        do { try onSave() }
                        catch { self.error = error.localizedDescription }
                    }.disabled(applied).accessibilityIdentifier("postShow.save")
                }
            }
            .safeAreaInset(edge: .bottom, spacing: 0) { actions }
            .accessibilityIdentifier("postShow.review")
            .confirmationDialog(pendingAction == .add ? "Add cards to \(review.location.title)?" : "Replace all inventory in \(review.location.title)?",
                                isPresented: Binding(get: { pendingAction != nil },
                                                     set: { if !$0 { pendingAction = nil } }),
                                titleVisibility: .visible, presenting: pendingAction) { action in
                if action == .add {
                    Button("Add to Inventory") { apply(action) }
                        .accessibilityIdentifier("postShow.confirmAdd")
                } else {
                    Button("Replace Inventory", role: .destructive) { apply(action) }
                        .accessibilityIdentifier("postShow.confirmApply")
                }
                Button("Cancel", role: .cancel) {}
            } message: { action in
                Text(confirmationMessage(for: action))
            }
            .fileExporter(isPresented: $exporting, document: CSVDocument(text: exportText),
                          contentType: .commaSeparatedText, defaultFilename: "Post-Show Count.csv") { result in
                if case .failure(let failure) = result { error = failure.localizedDescription }
            }
            .failureAlert($error)
        }
        .interactiveDismissDisabled()
    }

    private func copies(_ quantity: Int) -> String {
        "\(quantity.formatted()) \(quantity == 1 ? "copy" : "copies")"
    }

    private func apply(_ action: ShowInventoryScanDraft.Mode) {
        guard !applied else { return }
        do {
            try onApply(review, action)
            applied = true
        } catch { self.error = error.localizedDescription }
    }

    private func confirmationMessage(for action: ShowInventoryScanDraft.Mode) -> String {
        let scope = "Other locations and TCGTracking stay unchanged."
        if action == .add {
            var text = "Keep \(copies(review.expected)) and add \(copies(review.scanned)) for a total of \(copies(review.totalAfterAdding))."
            if review.kept > 0 {
                let match = review.kept == 1 ? "1 copy matches" : "\(review.kept.formatted()) copies match"
                text += "\n\n\(match) existing stock. Add only if you have the extra copies."
            }
            if !review.decisions.isEmpty { text += "\n\nAdd ignores your missing-card choices. Export the comparison first to keep them." }
            return text + "\n\n" + scope
        }
        var text = "Set stock to \(copies(review.totalAfterReplacing)) across all games. This removes \(copies(review.missing - review.totals.stillOwned)) and adds \(copies(review.added))."
        if !review.decisions.isEmpty { text += "\n\n" + review.totals.summary }
        if review.unclassified > 0 { text += "\n\nUnmarked copies to remove · \(review.unclassified)" }
        text += "\n\nNo sales or cash will be recorded."
        if !review.missingGames.isEmpty {
            text += "\n\nNo cards counted for " + review.missingGames.map(\.name).joined(separator: ", ") + "."
        }
        return text + "\n\n" + scope
    }

    private var actions: some View {
        VStack(spacing: 8) {
            Button { pendingAction = .add } label: {
                finishLabel("Add to Inventory", total: review.totalAfterAdding)
            }
            .buttonStyle(.borderedProminent)
            .accessibilityLabel("Add to Inventory")
            .accessibilityValue("\(review.totalAfterAdding.formatted()) total in \(review.location.title)")
            .accessibilityIdentifier("postShow.add")
            Button { pendingAction = .replace } label: {
                finishLabel("Replace Inventory", total: review.totalAfterReplacing)
            }
            .buttonStyle(.bordered)
            .tint(.red)
            .accessibilityLabel("Replace Inventory")
            .accessibilityValue("\(review.totalAfterReplacing.formatted()) total in \(review.location.title)")
            .accessibilityIdentifier("postShow.apply")
        }
        .disabled(applied || review.scanned == 0)
        .padding(.horizontal, 16).padding(.vertical, 10)
        .background(.bar)
    }

    private func finishLabel(_ title: String, total: Int) -> some View {
        ViewThatFits(in: .horizontal) {
            HStack {
                Text(title).fixedSize()
                Spacer()
                Text("\(total.formatted()) total").monospacedDigit().fixedSize()
            }
            VStack {
                Text(title)
                Text("\(total.formatted()) total").font(.caption)
            }
        }.frame(maxWidth: .infinity, minHeight: 44)
    }
}
