import SwiftUI
import UIKit

struct ShowInventorySelectionKey: Hashable, Identifiable, Sendable {
    let lotID: UUID
    let location: ShowInventoryLocation
    var id: Self { self }
}

enum ShowInventorySelection {
    static func copyCount(_ quantity: Int) -> String {
        quantity == 1 ? "1 copy" : "\(quantity.formatted()) copies"
    }

    /// Include selected copies hidden by a search, even when one lot is split across locations.
    /// Keep incomplete quotes distinct from a genuine zero-dollar selection.
    static func marketValue(_ quantities: [ShowInventorySelectionKey: Int], inventory: [ShowInventoryItem]) -> Decimal? {
        guard !quantities.isEmpty else { return nil }
        let selectedIDs = Set(quantities.keys.map(\.lotID))
        let items = Dictionary(uniqueKeysWithValues: inventory.lazy
            .filter { selectedIDs.contains($0.id) }.map { ($0.id, $0) })
        var lines: [ShowTransactionCardLine] = []
        for (key, quantity) in quantities {
            guard let item = items[key.lotID], quantity > 0, quantity <= item.quantity(in: key.location) else { return nil }
            lines.append(.init(inventoryID: item.id, card: item.card, quantity: quantity, inventoryLocation: key.location))
        }
        return ShowSaleMath.marketTotal(lines)
    }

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

    /// The same lot can have copies in multiple locations. Count only the
    /// displayed allocations, even when the same SKU matches the search.
    static func hiddenCopies(_ quantities: [ShowInventorySelectionKey: Int], in groups: [ShowInventoryGroup]) -> Int {
        guard !quantities.isEmpty else { return 0 }
        var hidden = quantities
        for group in groups {
            for item in group.lots {
                for location in item.allocatedLocations {
                    hidden.removeValue(forKey: .init(lotID: item.id, location: location))
                }
                if hidden.isEmpty { return 0 }
            }
        }
        return hidden.values.reduce(0, +)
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
            let toggle = Button {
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
                .accessibilityAddTraits(selected > 0 ? .isSelected : [])
            if usesInventoryRowStyle {
                toggle.accessibilityIdentifier("showInventory.item." + suffix)
            } else {
                let components: [String?] = [item.card.name, "\(item.quantity) available", key.location.title,
                    showCardSetLabel(item.card), item.card.identity.printing, item.card.identity.condition,
                    item.card.identity.language, item.card.marketPrice?.money, source, skuLabel]
                let identity = components.compactMap { $0 }.filter { !$0.isEmpty }.joined(separator: ", ")
                toggle.accessibilityLabel(Text(identity))
                    .accessibilityIdentifier("showTransaction.stock." + suffix)
            }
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
                        Text("\(selected.formatted()) of \(item.quantity.formatted()) selected")
                            .font(.subheadline.weight(.medium)).monospacedDigit()
                    }
                    .frame(minHeight: 44)
                    .accessibilityLabel("Copies to select")
                    .accessibilityValue("\(selected.formatted()) of \(item.quantity.formatted()) selected")
                    .accessibilityIdentifier("showInventory.selectionQuantity." + suffix)
                } else {
                    Stepper("Quantity: \(selected)", value: quantity, in: 1...item.quantity)
                        .accessibilityIdentifier("showTransaction.quantity." + suffix)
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

/// The filter changes which stock is shown, never which copies are in the
/// transaction. Source-scoped checkouts keep that constraint in every location.
@MainActor struct ShowPickedInventorySelectionView: View {
    let store: ShowBudgetStore
    let sourceID: ShowInventorySource.ID?
    let staleKeys: Set<ShowInventorySelectionKey>
    @Binding var quantities: [ShowInventorySelectionKey: Int]
    @Environment(\.dismiss) private var dismiss
    @State private var location: ShowInventoryLocation?
    @State private var search = ""
    @State private var confirmingClear = false

    init(store: ShowBudgetStore, sourceID: ShowInventorySource.ID?, initialLocation: ShowInventoryLocation? = nil,
         staleKeys: Set<ShowInventorySelectionKey> = [], quantities: Binding<[ShowInventorySelectionKey: Int]>) {
        self.store = store
        self.sourceID = sourceID
        self.staleKeys = staleKeys
        _location = State(initialValue: initialLocation)
        _quantities = quantities
    }

    private var selectedCount: Int { quantities.values.reduce(0, +) }
    private var activityState: DiagnosticActivityState { .init(selectedCount: selectedCount) }

    var body: some View {
        let locations = ShowWebsiteLocations.shared.availableLocations
        let scope: [ShowInventoryLocation] = location.map { locations.contains($0) ? [$0] : [] } ?? locations
        let stock = store.availableInventory(forSource: sourceID, in: scope)
        let groups = ShowInventorySort.nameAscending.groups(stock, search: search)
        let hidden = ShowInventorySelection.hiddenCopies(quantities, in: groups)
        return List {
            Section {
                locationPicker(locations)
                if let sourceID {
                    Label(store.inventorySource(id: sourceID)?.name ?? "Selected source", systemImage: "tray")
                        .font(.subheadline).foregroundStyle(.secondary)
                        .accessibilityIdentifier("showInventorySelection.source")
                }
            }
            if !store.isLoaded {
                Section {
                    Text(store.error ?? "Saved inventory could not be opened.").foregroundStyle(.orange)
                    Button("Retry Loading") { store.reload() }
                }
            } else {
                if !staleKeys.isEmpty { staleSelection }
                if stock.isEmpty {
                    ContentUnavailableView("No available stock", systemImage: "shippingbox",
                        description: Text(location == nil ? "No cards are available in this inventory."
                            : "Choose another location to find available cards."))
                } else {
                    ShowInventorySelectionRows(store: store, groups: groups, locations: scope, search: search,
                        showsLocations: location == nil, staleKeys: staleKeys, quantities: $quantities)
                }
            }
        }
        .navigationTitle("Select Inventory Cards").navigationBarTitleDisplayMode(.inline)
        .searchable(text: $search, placement: .navigationBarDrawer(displayMode: .always),
                    prompt: "Name, set, number, condition or SKU")
        .scrollDismissesKeyboard(.interactively)
        .onSubmit(of: .search) { endEditing() }
        .safeAreaInset(edge: .bottom) { cartBar(hidden: hidden) }
        .toolbar {
            ToolbarItemGroup(placement: .keyboard) {
                Spacer()
                Button("Done") { endEditing() }.fixedSize().frame(minWidth: 64, minHeight: 44)
                    .accessibilityIdentifier("showInventorySelection.keyboardDone")
            }
        }
        .onAppear { DiagnosticLog.shared.activity(.screen, screen: .inventorySelection, state: activityState) }
        .onDisappear { endEditing(); DiagnosticLog.shared.activity(.exit, screen: .inventorySelection) }
    }

    private func locationPicker(_ locations: [ShowInventoryLocation]) -> some View {
        Picker("Inventory", selection: $location) {
            Text("All Inventory").tag(nil as ShowInventoryLocation?)
            ForEach(locations) { option in Text(option.title).tag(Optional(option)) }
            if let location, !locations.contains(location) {
                Text(location.title + " (unavailable)").tag(Optional(location)).disabled(true)
            }
        }
        .pickerStyle(.menu)
        .accessibilityValue(location?.title ?? "All Inventory")
        .accessibilityIdentifier("showInventorySelection.location")
    }

    private var staleSelection: some View {
        Section {
            Label("Stock changed. Remove the affected picks and choose the available copies again.",
                  systemImage: "exclamationmark.triangle")
                .font(.subheadline).foregroundStyle(.orange)
            Button("Remove Changed Cards") {
                quantities = quantities.filter { !staleKeys.contains($0.key) }
                DiagnosticLog.shared.activity(.action, screen: .inventorySelection, action: .changeQuantity, state: activityState)
            }.accessibilityIdentifier("showInventorySelection.removeStale")
        }
    }

    private func cartBar(hidden: Int) -> some View {
        let counts = VStack(alignment: .leading, spacing: 2) {
            Text("\(selectedCount.formatted()) selected").font(.headline).monospacedDigit()
                .accessibilityIdentifier("showInventorySelection.selectedCount")
            if hidden > 0 {
                Text("\(hidden.formatted()) hidden").font(.subheadline).foregroundStyle(.secondary)
                    .accessibilityHint("Filters hide selected copies. Review Cart includes all selected cards.")
                    .accessibilityIdentifier("showInventorySelection.hiddenCount")
            }
        }
        return ViewThatFits(in: .horizontal) {
            HStack(spacing: 12) {
                counts.fixedSize()
                Spacer()
                clearButton.fixedSize()
                reviewButton.fixedSize()
            }
            VStack(spacing: 8) {
                HStack { counts; Spacer(); clearButton }
                reviewButton
            }
        }
        .padding(.horizontal, 16).padding(.vertical, 10).background(.regularMaterial)
        .confirmationDialog("Clear this cart?", isPresented: $confirmingClear, titleVisibility: .visible) {
            Button("Clear All", role: .destructive) {
                quantities.removeAll()
                DiagnosticLog.shared.activity(.action, screen: .inventorySelection, action: .clearSelection, state: activityState)
            }.accessibilityIdentifier("showInventorySelection.confirmClear")
            Button("Keep Cards", role: .cancel) {}
                .accessibilityIdentifier("showInventorySelection.cancelClear")
        } message: {
            Text(selectedCount == 1 ? "Remove the selected card from this cart? Inventory stays unchanged." :
                "Remove all \(selectedCount.formatted()) selected copies, including hidden cards? Inventory stays unchanged.")
        }
    }

    @ViewBuilder private var clearButton: some View {
        if selectedCount > 0 {
            Button("Clear All") { endEditing(); confirmingClear = true }
                .font(.subheadline).frame(minHeight: 44)
                .accessibilityIdentifier("showInventorySelection.clear")
        }
    }

    private var reviewButton: some View {
        Button {
            DiagnosticLog.shared.activity(.action, screen: .inventorySelection, action: .saveChanges, state: activityState)
            endEditing()
            dismiss()
        } label: {
            Text(selectedCount > 0 ? "Review Cart" : "Done").fontWeight(.semibold).frame(maxWidth: .infinity, minHeight: 32)
        }
        .buttonStyle(.borderedProminent)
        .accessibilityIdentifier("showInventorySelection.done")
    }

    private func endEditing() {
        UIApplication.shared.sendAction(#selector(UIResponder.resignFirstResponder), to: nil, from: nil, for: nil)
    }
}
