import SwiftUI
import UniformTypeIdentifiers

@MainActor struct ShowInventoryScanSourceView: View {
    @Environment(\.dismiss) private var dismiss
    @State private var finishError: String?
    @State private var finished = false

    let title: String
    let savedRows: [ShowIncomingCard]
    let pendingRows: [ShowIncomingCard]
    let printedTags: [UUID: StickerPrice]
    let pendingMode: ShowInventoryScanDraft.Mode?
    let inventoryLocation: ShowInventoryLocation
    let labelStore: ShowBudgetStore?
    let labelSourceID: UUID?
    let canContinue: Bool
    let onContinue: () -> Void
    let onFinish: () throws -> Void

    init(title: String, savedRows: [ShowIncomingCard], pendingRows: [ShowIncomingCard],
         printedTags: [UUID: StickerPrice], pendingMode: ShowInventoryScanDraft.Mode?,
         inventoryLocation: ShowInventoryLocation,
         labelStore: ShowBudgetStore? = nil, labelSourceID: UUID? = nil, canContinue: Bool,
         onContinue: @escaping () -> Void, onFinish: @escaping () throws -> Void) {
        self.title = title
        self.savedRows = savedRows
        self.pendingRows = pendingRows
        self.printedTags = printedTags
        self.pendingMode = pendingMode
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
                if let labelStore, let labelSourceID {
                    NavigationLink {
                        PriceTagsView(store: labelStore, initialSourceID: .list(labelSourceID), initialSourceName: title,
                            inventoryLocation: inventoryLocation, returnToSource: true)
                    } label: { Label("Print Price Tags for This Source", systemImage: "printer") }
                        .accessibilityIdentifier("scanSource.printTags")
                        .accessibilityHint("Review labels for copies from this source that are available in inventory.")
                }
                if !savedRows.isEmpty { rowSection("In this source", rows: savedRows) }
                if !pendingRows.isEmpty {
                    rowSection(pendingMode == .replace ? "Counted for \(inventoryLocation.title) rescan"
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
            .safeAreaInset(edge: .bottom, spacing: 0) { actions }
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
            if let pendingMode, !pendingRows.isEmpty {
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
    let review: ShowRescanReview
    let onContinue: () -> Void
    let onSave: () throws -> Void
    let onApply: (ShowInventoryScanDraft.Mode) throws -> Void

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
                    Text("Add keeps your current stock and adds every scanned copy. Replace sets this location to exactly what you scanned.")
                }
                Section {
                    LabeledContent("Matched", value: review.kept.formatted())
                    LabeledContent("Missing", value: review.missing.formatted())
                        .accessibilityIdentifier("postShow.missing")
                    LabeledContent("New", value: review.added.formatted())
                        .accessibilityIdentifier("postShow.added")
                } header: {
                    Text("If you replace inventory")
                } footer: {
                    Text("Replacement covers all games in this location. Missing copies are removed without recording sales.")
                }
                if !review.missingGames.isEmpty {
                    Section {
                        Label("No cards counted for these games", systemImage: "exclamationmark.triangle.fill")
                            .font(.headline).foregroundStyle(.orange)
                        ForEach(review.missingGames, id: \.id) { game in
                            LabeledContent(game.name, value: copies(game.quantity))
                        }
                    } footer: {
                        Text("Replacing inventory removes these copies. Adding cards keeps them.")
                    }
                }
                Button("Export Comparison CSV", systemImage: "arrow.up.doc") {
                    exportText = review.csv()
                    exporting = true
                }.accessibilityIdentifier("postShow.export")
                if !review.missingRows.isEmpty {
                    changes("Removed only if you replace", rows: review.missingRows)
                }
                if !review.addedRows.isEmpty {
                    changes("New copies", rows: review.addedRows)
                }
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
            try onApply(action)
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
            return text + "\n\n" + scope
        }
        var text = "Replace \(copies(review.expected)) with \(copies(review.scanned)) across all games. This removes \(copies(review.missing)) and adds \(copies(review.added))."
        if !review.missingGames.isEmpty {
            text += "\n\nNo cards counted for " + review.missingGames.map(\.name).joined(separator: ", ") + "."
        }
        return text + "\n\n" + scope
    }

    private func changes(_ title: String, rows: [ShowRescanReview.Row]) -> some View {
        Section(title) {
            ForEach(rows) { row in
                HStack {
                    VStack(alignment: .leading, spacing: 4) {
                        Text(row.card.name).font(.headline)
                        Text([row.card.identity.game, row.card.set, row.card.number, row.card.identity.printing,
                              row.card.identity.condition, row.card.identity.language]
                            .filter { !$0.isEmpty }.joined(separator: " · "))
                            .font(.caption).foregroundStyle(.secondary)
                    }
                    Spacer()
                    Text("×\(row.quantity.formatted())").monospacedDigit()
                        .accessibilityLabel(copies(row.quantity))
                }.accessibilityElement(children: .combine)
            }
        }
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
                finishLabel("Replace Inventory", total: review.scanned)
            }
            .buttonStyle(.bordered)
            .tint(.red)
            .accessibilityLabel("Replace Inventory")
            .accessibilityValue("\(review.scanned.formatted()) total in \(review.location.title)")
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
