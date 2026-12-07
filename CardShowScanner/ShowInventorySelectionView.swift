import SwiftUI
import UIKit

/// Selection has its own searchable list; checkout renders only the cart.
@MainActor struct ShowInventorySelectionView: View {
    let store: ShowBudgetStore
    let location: ShowInventoryLocation
    @Binding var quantities: [UUID: Int]
    @Environment(\.dismiss) private var dismiss
    @State private var search = ""

    init(store: ShowBudgetStore, location: ShowInventoryLocation = .legacyDefault, quantities: Binding<[UUID: Int]>) {
        self.store = store
        self.location = location
        _quantities = quantities
    }

    private var available: [ShowInventoryItem] { store.inventory(in: location) }
    private var activityState: DiagnosticActivityState {
        .init(selectedCount: quantities.values.reduce(0, +), cardCount: available.reduce(0) { $0 + $1.quantity })
    }
    var body: some View {
        List {
            let stock = available
            let groups = ShowInventorySort.nameAscending.groups(stock, search: search)
            if stock.isEmpty {
                ContentUnavailableView("No available stock", systemImage: "shippingbox",
                    description: Text("Add cards to \(location.title) before choosing cards for this transaction."))
            } else if groups.isEmpty { ContentUnavailableView.search(text: search) }
            ForEach(groups) { group in
                if group.lots.count > 1 {
                    DisclosureGroup {
                        ForEach(group.lots) { item in selectionRow(item, showSource: true) }
                    } label: {
                        VStack(alignment: .leading, spacing: 4) {
                            ShowTransactionCardRow(card: group.representative.card, quantity: group.quantity, quantityTitle: "Available")
                            if let label = group.skuLabel { Text(label).font(.caption).foregroundStyle(.secondary) }
                            let selected = group.lots.reduce(0) { $0 + (quantities[$1.id] ?? 0) }
                            Text(selected > 0 ? "\(selected) selected" : "Choose copies by source")
                                .font(.caption).foregroundStyle(.secondary)
                        }
                    }
                } else {
                    selectionRow(group.representative, showSource: false)
                }
            }
        }
        .navigationTitle("Select Inventory Cards").navigationBarTitleDisplayMode(.inline)
        .searchable(text: $search, placement: .navigationBarDrawer(displayMode: .always), prompt: "Name, set, number, or condition")
        .scrollDismissesKeyboard(.interactively)
        .onSubmit(of: .search) { endEditing() }
        .safeAreaInset(edge: .top) {
            HStack {
                VStack(alignment: .leading, spacing: 3) {
                    Text("\(quantities.values.reduce(0, +)) selected").font(.headline)
                    Text(location.title).font(.subheadline).foregroundStyle(.secondary)
                        .accessibilityIdentifier("showInventorySelection.location")
                }
                Spacer()
                if !quantities.isEmpty {
                    Button("Clear") {
                        quantities.removeAll()
                        DiagnosticLog.shared.activity(.action, screen: .inventorySelection, action: .clearSelection, state: activityState)
                    }
                }
            }.padding(.horizontal, 16).padding(.vertical, 10).background(.regularMaterial)
        }
        .toolbar {
            ToolbarItem(placement: .confirmationAction) {
                Button("Done") {
                    DiagnosticLog.shared.activity(.action, screen: .inventorySelection, action: .saveChanges, state: activityState)
                    endEditing(); dismiss()
                }.fontWeight(.semibold)
                    .accessibilityIdentifier("showInventorySelection.done")
            }
            ToolbarItemGroup(placement: .keyboard) {
                Spacer()
                Button("Done") { endEditing() }.fixedSize().frame(minWidth: 64, minHeight: 44)
                    .accessibilityIdentifier("showInventorySelection.keyboardDone")
            }
        }
        .onAppear { DiagnosticLog.shared.activity(.screen, screen: .inventorySelection, state: activityState) }
        .onDisappear { endEditing(); DiagnosticLog.shared.activity(.exit, screen: .inventorySelection) }
    }

    private func selectionRow(_ item: ShowInventoryItem, showSource: Bool) -> some View {
        let selected = quantities[item.id] ?? 0
        return VStack(alignment: .leading, spacing: 8) {
            Button {
                if selected > 0 { quantities.removeValue(forKey: item.id) }
                else { quantities[item.id] = 1 }
                DiagnosticLog.shared.activity(.action, screen: .inventorySelection, action: .selectCard, state: activityState)
            } label: {
                HStack(spacing: 12) {
                    if showSource {
                        VStack(alignment: .leading, spacing: 4) {
                            Text(store.inventorySource(forLotID: item.id)?.name ?? item.originTitle).font(.headline)
                            Text(item.acquiredAt.formatted(date: .abbreviated, time: .omitted))
                            Text("\(item.quantity) available · " +
                                (item.remainingCostCents.map { ShowBudgetMoney.decimal($0).money + " lot cost" } ?? "Cost unknown"))
                        }.font(.subheadline).frame(maxWidth: .infinity, alignment: .leading)
                    } else {
                        ShowTransactionCardRow(card: item.card, quantity: item.quantity, quantityTitle: "Available")
                    }
                    Image(systemName: selected > 0 ? "checkmark.circle.fill" : "circle")
                        .font(.title2).foregroundStyle(selected > 0 ? Color.indigo : Color.secondary)
                }.frame(minHeight: 44).contentShape(Rectangle())
            }.buttonStyle(.plain)
                .accessibilityLabel(Text("\(item.card.name), \(item.quantity) available" +
                    (showSource ? ", " + (store.inventorySource(forLotID: item.id)?.name ?? item.originTitle) : "")))
                .accessibilityAddTraits(selected > 0 ? .isSelected : [])
                .accessibilityIdentifier("showTransaction.stock." + item.id.uuidString)
            if selected > 0 {
                Stepper("Quantity: \(selected)", value: Binding(get: { quantities[item.id] ?? 1 }, set: {
                    quantities[item.id] = $0
                    DiagnosticLog.shared.activity(.action, screen: .inventorySelection, action: .changeQuantity, state: activityState)
                }), in: 1...item.quantity)
                    .accessibilityIdentifier("showTransaction.quantity." + item.id.uuidString)
            }
        }.padding(.vertical, 6)
    }

    private func endEditing() {
        UIApplication.shared.sendAction(#selector(UIResponder.resignFirstResponder), to: nil, from: nil, for: nil)
    }
}
