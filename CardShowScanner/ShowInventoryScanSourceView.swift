import SwiftUI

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
                Text("Return to Inventory Source to finish any open scan or retry when inventory is available.")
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
                    Text(pendingMode == .replace ? "Finish Rescan" : "Add to Inventory")
                        .frame(maxWidth: .infinity, minHeight: 44)
                }.buttonStyle(.borderedProminent).accessibilityIdentifier("scanSource.finish")
            }
        }
        .disabled(!canContinue || finished)
        .padding(.horizontal, 16).padding(.vertical, 10)
        .background(.bar)
    }
}
