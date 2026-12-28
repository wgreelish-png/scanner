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
                            inventoryLocation: inventoryLocation)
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
    let onApply: () throws -> Void

    @State private var confirmingApply = false
    @State private var applied = false
    @State private var exporting = false
    @State private var exportText = ""
    @State private var error: String?

    var body: some View {
        NavigationStack {
            List {
                Section {
                    LabeledContent("Before", value: review.expected.formatted())
                    LabeledContent("Counted", value: review.scanned.formatted()).font(.headline)
                    LabeledContent("Kept", value: review.kept.formatted())
                    LabeledContent("Missing", value: review.missing.formatted())
                        .accessibilityIdentifier("postShow.missing")
                    LabeledContent("Added", value: review.added.formatted())
                        .accessibilityIdentifier("postShow.added")
                } header: {
                    Text(review.location.title).textCase(nil).font(.headline)
                } footer: {
                    Text("Applying this count replaces only this location on your device. Missing copies are removed without recording sales. TCGTracking stays unchanged.")
                }
                if !review.missingGames.isEmpty {
                    Section {
                        Label("No cards counted for these games", systemImage: "exclamationmark.triangle.fill")
                            .font(.headline).foregroundStyle(.orange)
                        ForEach(review.missingGames, id: \.id) { game in
                            LabeledContent(game.name, value: copies(game.quantity))
                        }
                    } footer: {
                        Text("Continue scanning if you still have cards from any of these games.")
                    }
                }
                Button("Export Comparison CSV", systemImage: "arrow.up.doc") {
                    exportText = review.csv()
                    exporting = true
                }.accessibilityIdentifier("postShow.export")
                if !review.missingRows.isEmpty {
                    changes("Missing · Will be removed", rows: review.missingRows)
                }
                if !review.addedRows.isEmpty {
                    changes("New · Will be added", rows: review.addedRows)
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
            .confirmationDialog("Apply count to \(review.location.title)?", isPresented: $confirmingApply,
                                titleVisibility: .visible) {
                Button("Apply Count", role: review.missing > 0 ? .destructive : nil) {
                    do {
                        try onApply()
                        applied = true
                    } catch { self.error = error.localizedDescription }
                }.accessibilityIdentifier("postShow.confirmApply")
                Button("Cancel", role: .cancel) {}
            } message: {
                Text(confirmationMessage)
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

    private var confirmationMessage: String {
        let count = "Replace \(copies(review.expected)) with \(copies(review.scanned)) in this location. This removes \(copies(review.missing)) and adds \(copies(review.added))."
        guard !review.missingGames.isEmpty else { return count }
        return count + "\n\nNo cards counted for " + review.missingGames.map(\.name).joined(separator: ", ") + "."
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
            Button(action: onContinue) {
                Label("Continue Scanning", systemImage: "viewfinder").frame(maxWidth: .infinity, minHeight: 44)
            }.buttonStyle(.bordered).accessibilityIdentifier("postShow.continue")
            Button {
                confirmingApply = true
            } label: {
                Text("Apply Count").frame(maxWidth: .infinity, minHeight: 44)
            }.buttonStyle(.borderedProminent)
                .disabled(review.scanned == 0)
                .accessibilityIdentifier("postShow.apply")
        }
        .disabled(applied)
        .padding(.horizontal, 16).padding(.vertical, 10)
        .background(.bar)
    }
}
