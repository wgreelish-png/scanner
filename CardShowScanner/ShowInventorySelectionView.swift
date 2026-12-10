import SwiftUI
import UIKit

struct ShowInventorySelectionKey: Hashable, Identifiable, Sendable {
    let lotID: UUID
    let location: ShowInventoryLocation
    var id: Self { self }
}

enum ShowInventorySelection {
    struct Row: Identifiable {
        let key: ShowInventorySelectionKey
        let item: ShowInventoryItem
        var id: ShowInventorySelectionKey { key }
    }

    static func rows(for items: [ShowInventoryItem], locationOrder: [ShowInventoryLocation: Int]) -> [Row] {
        items.flatMap { item in
            item.allocatedLocations.compactMap { location -> (rank: Int, row: Row)? in
                guard let rank = locationOrder[location], let projected = item.projected(in: location) else { return nil }
                return (rank, Row(key: .init(lotID: item.id, location: location), item: projected))
            }.sorted { $0.rank < $1.rank }.map(\.row)
        }
    }

    @MainActor static func isAvailable(_ quantities: [ShowInventorySelectionKey: Int], in store: ShowBudgetStore,
                                       source: ShowInventorySource.ID? = nil, locations: Set<ShowInventoryLocation>) -> Bool {
        store.isLoaded && quantities.allSatisfy { key, quantity in
            locations.contains(key.location) && quantity > 0 &&
                store.availableInventoryQuantity(forLotID: key.lotID, source: source, location: key.location) >= quantity
        }
    }

    @MainActor static func availableQuantities<Keys: Sequence>(for keys: Keys, in store: ShowBudgetStore,
                                                              source: ShowInventorySource.ID? = nil) -> [ShowInventorySelectionKey: Int]
        where Keys.Element == ShowInventorySelectionKey {
        // An empty or unloaded location is recorded as zero, never as an absent selection key.
        keys.reduce(into: [:]) { counts, key in
            counts[key] = store.isLoaded
                ? store.availableInventoryQuantity(forLotID: key.lotID, source: source, location: key.location) : 0
        }
    }
}

/// Reuses the inventory's variant grouping while selecting exact copies from each location.
@MainActor struct ShowInventorySelectionRows: View {
    let store: ShowBudgetStore
    let groups: [ShowInventoryGroup]
    let locations: [ShowInventoryLocation]
    let search: String
    let showsLocations: Bool
    let staleKeys: Set<ShowInventorySelectionKey>
    let usesInventoryRowStyle: Bool
    @Binding var quantities: [ShowInventorySelectionKey: Int]
    @State private var expanded: Set<ShowInventoryGroup.ID> = []

    init(store: ShowBudgetStore, groups: [ShowInventoryGroup], locations: [ShowInventoryLocation],
         search: String, showsLocations: Bool,
         staleKeys: Set<ShowInventorySelectionKey> = [], usesInventoryRowStyle: Bool = false,
         quantities: Binding<[ShowInventorySelectionKey: Int]>) {
        self.store = store
        self.groups = groups
        self.locations = locations
        self.search = search
        self.showsLocations = showsLocations
        self.staleKeys = staleKeys
        self.usesInventoryRowStyle = usesInventoryRowStyle
        _quantities = quantities
    }

    var body: some View {
        let order = Dictionary(locations.enumerated().map { ($0.element, $0.offset) }, uniquingKeysWith: { first, _ in first })
        if groups.isEmpty {
            ContentUnavailableView.search(text: search)
        } else {
            ForEach(groups) { group in
                let rows = ShowInventorySelection.rows(for: group.lots, locationOrder: order)
                if rows.count == 1, let row = rows.first {
                    selectionRow(row, skuLabel: group.skuLabel)
                } else if !rows.isEmpty {
                    groupHeader(group, rows: rows)
                    if expanded.contains(group.id) {
                        let hasDistinctLots = Set(rows.map { $0.key.lotID }).count > 1
                        ForEach(rows) { row in selectionRow(row, showsLotDetails: hasDistinctLots) }
                    }
                }
            }
        }
    }

    private func groupHeader(_ group: ShowInventoryGroup, rows: [ShowInventorySelection.Row]) -> some View {
        let isExpanded = expanded.contains(group.id)
        let selected = rows.reduce(0) { $0 + (quantities[$1.key] ?? 0) }
        let available = rows.reduce(0) { $0 + $1.item.quantity }
        let choice = Set(rows.map { $0.key.location }).count > 1 ? "Choose copies by inventory" : "Choose copies by lot"
        let origin = selected == 0 ? choice : "\(selected.formatted()) selected"
        return Button {
            if isExpanded { expanded.remove(group.id) } else { expanded.insert(group.id) }
        } label: {
            HStack(spacing: 10) {
                ShowWorkingInventoryRow(item: group.representative, origin: origin, lastPrinted: nil,
                    skuLabel: group.skuLabel, displayedQuantity: available, accessibilitySuffix: "group." + group.accessibilityID,
                    usesInventoryRowStyle: usesInventoryRowStyle)
                Image(systemName: isExpanded ? "chevron.up" : "chevron.down").font(.caption.weight(.semibold))
                    .foregroundStyle(.secondary).accessibilityHidden(true)
            }.contentShape(Rectangle())
        }.buttonStyle(.plain)
            .accessibilityValue(isExpanded ? "Expanded" : "Collapsed")
            .accessibilityIdentifier("showInventory.group." + group.accessibilityID)
    }

    private func selectionRow(_ row: ShowInventorySelection.Row, skuLabel: String? = nil,
                              showsLotDetails: Bool = false) -> some View {
        let key = row.key
        let item = row.item
        let selected = quantities[key] ?? 0
        let suffix = key.lotID.uuidString + (showsLocations ? "." + key.location.rawValue : "")
        let source = showsLotDetails ? store.inventorySource(forLotID: key.lotID)?.name ?? item.originTitle : nil
        let components = [showsLocations ? key.location.title : nil, source].compactMap { $0 }
        let origin = components.isEmpty ? nil : components.joined(separator: " · ")
        let content = VStack(alignment: .leading, spacing: 6) {
            Button {
                if selected > 0 { quantities.removeValue(forKey: key) }
                else { quantities[key] = 1 }
                record(.selectCard)
            } label: {
                HStack(spacing: 12) {
                    ShowWorkingInventoryRow(item: item, origin: origin, lastPrinted: nil, skuLabel: skuLabel,
                        accessibilitySuffix: suffix, showsLotDetails: showsLotDetails, usesInventoryRowStyle: usesInventoryRowStyle)
                    Image(systemName: selected > 0 ? "checkmark.circle.fill" : "circle")
                        .font(.title2).foregroundStyle(usesInventoryRowStyle && selected == 0 ? Color.secondary : .indigo)
                        .accessibilityHidden(true)
                        .contentTransition(.identity)
                        .transaction { $0.animation = nil; $0.disablesAnimations = true }
                }.frame(minHeight: 44).contentShape(Rectangle())
            }.buttonStyle(.plain)
                .accessibilityIdentifier("showInventory.item." + suffix)
                .accessibilityAddTraits(selected > 0 ? .isSelected : [])
            if selected > item.quantity || staleKeys.contains(key) {
                Text("Stock changed. Reselect this row.").font(.caption).foregroundStyle(.orange)
                    .accessibilityIdentifier("showInventory.selectionQuantity." + suffix)
            } else if selected > 0 {
                let quantity = Binding(get: { quantities[key] ?? 1 }, set: {
                    guard (1...item.quantity).contains($0) else { return }
                    quantities[key] = $0
                    record(.changeQuantity)
                })
                if usesInventoryRowStyle {
                    Stepper(value: quantity, in: 1...item.quantity) {
                        HStack(alignment: .firstTextBaseline, spacing: 6) {
                            Text("Copies to select").font(.subheadline)
                            Spacer(minLength: 4)
                            Text(selected.formatted()).font(.subheadline.weight(.semibold)).monospacedDigit()
                        }
                    }
                    .frame(minHeight: 44)
                    .accessibilityLabel("Copies to select")
                    .accessibilityValue(selected.formatted())
                    .accessibilityIdentifier("showInventory.selectionQuantity." + suffix)
                } else {
                    Stepper("Quantity: \(selected)", value: quantity, in: 1...item.quantity)
                        .accessibilityIdentifier("showInventory.selectionQuantity." + suffix)
                }
            }
        }
        return Group {
            if usesInventoryRowStyle {
                content.listRowBackground(
                    Color(uiColor: .systemBackground).overlay {
                        if selected > 0 { Color.indigo.opacity(0.07) }
                    }
                )
            } else {
                content
            }
        }
    }

    private func record(_ action: DiagnosticActivityAction) {
        DiagnosticLog.shared.activity(.action, screen: .inventorySelection, action: action,
            state: .init(selectedCount: quantities.values.reduce(0, +)))
    }
}

/// Selection has its own searchable list; checkout renders only the cart.
@MainActor struct ShowInventorySelectionView: View {
    let store: ShowBudgetStore
    let location: ShowInventoryLocation
    let sourceID: ShowInventorySource.ID?
    @Binding var quantities: [UUID: Int]
    @Environment(\.dismiss) private var dismiss
    @State private var search = ""

    init(store: ShowBudgetStore, location: ShowInventoryLocation = .legacyDefault, quantities: Binding<[UUID: Int]>,
         sourceID: ShowInventorySource.ID? = nil) {
        self.store = store
        self.location = location
        self.sourceID = sourceID
        _quantities = quantities
    }

    private var available: [ShowInventoryItem] {
        if let sourceID { return store.availableInventory(forSource: sourceID, location: location) }
        return store.inventory(in: location)
    }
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

/// Edits a picked cart across enabled physical inventories without leaving the transaction.
@MainActor struct ShowPickedInventorySelectionView: View {
    let store: ShowBudgetStore
    let sourceID: ShowInventorySource.ID?
    @Binding var quantities: [ShowInventorySelectionKey: Int]
    @Environment(\.dismiss) private var dismiss
    @State private var search = ""

    var body: some View {
        let locations = ShowWebsiteLocations.shared.availableLocations
        let stock = store.availableInventory(forSource: sourceID, in: locations)
        List {
            ShowInventorySelectionRows(store: store, groups: ShowInventorySort.nameAscending.groups(stock, search: search), locations: locations,
                search: search, showsLocations: true, quantities: $quantities)
        }
        .navigationTitle("Select Inventory Cards").navigationBarTitleDisplayMode(.inline)
        .searchable(text: $search, placement: .navigationBarDrawer(displayMode: .always), prompt: "Name, set, number, or condition")
        .scrollDismissesKeyboard(.interactively)
        .safeAreaInset(edge: .top) {
            HStack {
                Text("\(quantities.values.reduce(0, +)) selected").font(.headline)
                Spacer()
                if !quantities.isEmpty { Button("Clear") { quantities.removeAll() } }
            }.padding(.horizontal, 16).padding(.vertical, 10).background(.regularMaterial)
        }
        .toolbar {
            ToolbarItem(placement: .confirmationAction) {
                Button("Done") { dismiss() }.fontWeight(.semibold).accessibilityIdentifier("showInventorySelection.done")
            }
        }
    }
}
