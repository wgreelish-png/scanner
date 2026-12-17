import SwiftUI

@MainActor struct ShowInventoryDeleteReview: View {
    @Environment(\.dismiss) private var dismiss
    let store: ShowBudgetStore
    let quantities: [ShowInventorySelectionKey: Int]
    let sourceID: ShowInventorySource.ID?
    let stockVersions: [ShowInventorySelectionKey: Int]
    let onDeleted: () -> Void

    @State private var operationID = UUID()
    @State private var expectedAvailable: [ShowInventorySelectionKey: Int]
    @State private var error: String?

    init(store: ShowBudgetStore, quantities: [ShowInventorySelectionKey: Int], sourceID: ShowInventorySource.ID?,
         stockVersions: [ShowInventorySelectionKey: Int], onDeleted: @escaping () -> Void) {
        self.store = store
        self.quantities = quantities
        self.sourceID = sourceID
        self.stockVersions = stockVersions
        self.onDeleted = onDeleted
        _expectedAvailable = State(initialValue: ShowInventorySelection.availableQuantities(for: quantities.keys, in: store))
    }

    private var current: Bool {
        ShowInventorySelection.isAvailable(quantities, in: store, source: sourceID,
                                          locations: Set(ShowWebsiteLocations.shared.availableLocations)) &&
        quantities.keys.allSatisfy { key in
            store.labelStockVersion(for: key.lotID, location: key.location).index == stockVersions[key] &&
            store.availableInventoryQuantity(forLotID: key.lotID, source: nil, location: key.location) == expectedAvailable[key]
        }
    }

    var body: some View {
        let count = quantities.values.reduce(0, +)
        let lots = Dictionary(uniqueKeysWithValues: store.inventory.map { ($0.id, $0) })
        let byLocation = Dictionary(grouping: quantities.keys, by: \.location)
        NavigationStack {
            List {
                ForEach(byLocation.keys.inDisplayOrder) { location in
                    Section(location.title) {
                        let keys = (byLocation[location] ?? []).sorted {
                            let left = lots[$0.lotID]?.card.name ?? ""
                            let right = lots[$1.lotID]?.card.name ?? ""
                            let order = left.localizedStandardCompare(right)
                            return order == .orderedSame ? $0.lotID.uuidString < $1.lotID.uuidString : order == .orderedAscending
                        }
                        ForEach(keys) { key in
                            let card = lots[key.lotID]?.card
                            LabeledContent {
                                Text("× \(quantities[key, default: 0].formatted())").monospacedDigit()
                            } label: {
                                Text(card?.name ?? "Unavailable card")
                                if let card { Text([card.set, card.number, card.identity.printing, card.identity.condition]
                                    .filter { !$0.isEmpty }.joined(separator: " · ")) }
                            }
                        }
                    }
                }
            }
            .safeAreaInset(edge: .bottom) {
                VStack(spacing: 8) {
                    Text(current ? "This removes copies from this iPhone’s show inventory. Your saved lists and TCGTracking stock are kept."
                         : "Stock changed. Cancel and reselect the copies to delete.")
                        .font(.footnote).foregroundStyle(.secondary)
                    Button(role: .destructive) { delete() } label: {
                        Text(count == 1 ? "Delete 1 Copy" : "Delete \(count.formatted()) Copies")
                            .frame(maxWidth: .infinity, minHeight: 44)
                    }.buttonStyle(.bordered).disabled(count == 0 || !current || store.isSaving)
                        .accessibilityIdentifier("showInventory.confirmDeleteSelected")
                }.padding(.horizontal).padding(.vertical, 8).background(.bar)
            }
            .navigationTitle("Delete Copies").navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") { dismiss() }.accessibilityIdentifier("showInventory.cancelDeleteSelected")
                }
            }
            .failureAlert($error)
        }
    }

    private func delete() {
        guard current else { return }
        do {
            try store.deleteInventory(quantities, expectedAvailable: expectedAvailable, operationID: operationID)
            onDeleted()
        } catch { self.error = showViewError(error) }
    }
}
