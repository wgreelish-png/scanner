import SwiftUI

/// Browses live stock across the included inventories. Every lot detail keeps a
/// physical location so that quantity and printed-tag evidence stay scoped.
@MainActor struct ShowCombinedInventoryList: View {
    let store: ShowBudgetStore
    let locations: [ShowInventoryLocation]
    let items: [ShowInventoryItem]
    let sort: ShowInventorySort
    let search: String
    let sourceID: ShowInventorySource.ID?
    let onOpenLocation: (ShowInventoryLocation) -> Void

    @State private var expandedGroups: Set<ShowInventoryGroup.ID> = []
    @State private var expandedLots: Set<UUID> = []

    private struct StockShare: Identifiable {
        let location: ShowInventoryLocation
        let quantity: Int
        var id: ShowInventoryLocation { location }
    }

    var body: some View {
        let groups = sort.groups(items, search: search)
        let locationOrder = Dictionary(locations.enumerated().map { ($0.element, $0.offset) },
                                       uniquingKeysWith: { first, _ in first })
        if groups.isEmpty {
            ContentUnavailableView.search(text: search)
        } else {
            ForEach(groups) { group in
                if group.lots.count == 1 {
                    lotRow(group.representative, skuLabel: group.skuLabel, showsLotDetails: false, locationOrder: locationOrder)
                } else {
                    groupRow(group, locationOrder: locationOrder)
                    if expandedGroups.contains(group.id) {
                        ForEach(group.lots) { lot in
                            lotRow(lot, skuLabel: group.skuLabel, showsLotDetails: true, locationOrder: locationOrder)
                        }
                    }
                }
            }
        }
    }

    private func stockShares(_ lots: [ShowInventoryItem], locationOrder: [ShowInventoryLocation: Int]) -> [StockShare] {
        var totals: [ShowInventoryLocation: Int] = [:]
        for lot in lots {
            for location in lot.allocatedLocations where locationOrder[location] != nil {
                totals[location, default: 0] += lot.quantity(in: location)
            }
        }
        let ranked = totals.compactMap { location, quantity in
            locationOrder[location].map { (rank: $0, share: StockShare(location: location, quantity: quantity)) }
        }
        return ranked.sorted { $0.rank < $1.rank }.map { $0.share }
    }

    private func breakdown(_ shares: [StockShare]) -> String {
        shares.map { "\($0.location.title) × \($0.quantity.formatted())" }.joined(separator: " · ")
    }

    private func groupRow(_ group: ShowInventoryGroup, locationOrder: [ShowInventoryLocation: Int]) -> some View {
        let expanded = expandedGroups.contains(group.id)
        let key = "group." + group.accessibilityID
        return expander(expanded: expanded, key: key, contents: "acquisition lots") {
            if expanded { expandedGroups.remove(group.id) }
            else { expandedGroups.insert(group.id) }
        } label: {
            summaryRow(item: group.representative, origin: "\(group.lots.count.formatted()) acquisition lots",
                       skuLabel: group.skuLabel, quantity: group.quantity, key: key,
                       shares: stockShares(group.lots, locationOrder: locationOrder))
        }
    }

    @ViewBuilder private func lotRow(_ lot: ShowInventoryItem, skuLabel: String?, showsLotDetails: Bool,
                                     locationOrder: [ShowInventoryLocation: Int]) -> some View {
        let shares = stockShares([lot], locationOrder: locationOrder)
        let key = "lot." + lot.id.uuidString
        let origin = store.inventorySource(forLotID: lot.id)?.name ?? lot.originTitle
        if shares.count > 1 {
            let expanded = expandedLots.contains(lot.id)
            expander(expanded: expanded, key: key, contents: "stock locations") {
                if expanded { expandedLots.remove(lot.id) }
                else { expandedLots.insert(lot.id) }
            } label: {
                summaryRow(item: lot, origin: origin, skuLabel: skuLabel, quantity: lot.quantity, key: key,
                           shares: shares, showsLotDetails: showsLotDetails)
            }
            if expanded {
                ForEach(shares) { share in
                    lotLink(lot, in: share.location) {
                        LabeledContent(share.location.title, value: "Qty \(share.quantity.formatted())")
                            .padding(.leading, showsLotDetails ? 32 : 16)
                    }
                }
            }
        } else if let share = shares.first {
            lotLink(lot, in: share.location) {
                summaryRow(item: lot, origin: origin, skuLabel: skuLabel, quantity: share.quantity, key: key,
                           shares: shares, showsLotDetails: showsLotDetails)
            }
        }
    }

    private func summaryRow(item: ShowInventoryItem, origin: String, skuLabel: String?, quantity: Int,
                            key: String, shares: [StockShare], showsLotDetails: Bool = false) -> some View {
        let stockByLocation = breakdown(shares)
        return VStack(alignment: .leading, spacing: 3) {
            ShowWorkingInventoryRow(item: item, origin: origin, lastPrinted: nil, skuLabel: skuLabel,
                                    displayedQuantity: quantity, accessibilitySuffix: "combined." + key,
                                    showsLotDetails: showsLotDetails)
            Text(stockByLocation).font(.caption).foregroundStyle(.secondary)
                .padding(.leading, showsLotDetails ? 76 : 60)
                .accessibilityLabel("Stock by location. \(stockByLocation)")
                .accessibilityIdentifier("showInventory.combined.locations." + key)
        }
    }

    private func expander<Label: View>(expanded: Bool, key: String, contents: String, action: @escaping () -> Void,
                                      @ViewBuilder label: () -> Label) -> some View {
        Button(action: action) {
            HStack(spacing: 10) {
                label()
                Image(systemName: expanded ? "chevron.up" : "chevron.down")
                    .font(.caption.weight(.semibold)).foregroundStyle(.secondary).accessibilityHidden(true)
            }.contentShape(Rectangle())
        }.buttonStyle(.plain)
            .accessibilityValue(expanded ? "Expanded" : "Collapsed")
            .accessibilityHint(expanded ? "Hide \(contents)." : "Show \(contents).")
            .accessibilityIdentifier("showInventory.combined." + key)
    }

    private func lotLink<Label: View>(_ lot: ShowInventoryItem, in location: ShowInventoryLocation,
                                      @ViewBuilder label: () -> Label) -> some View {
        NavigationLink {
            ShowCombinedInventoryLotView(store: store, lotID: lot.id, location: location, sourceID: sourceID,
                                         onOpenLocation: onOpenLocation)
        } label: { label() }
            .accessibilityIdentifier("showInventory.combined.open.\(lot.id.uuidString).\(location.rawValue)")
    }
}

@MainActor private struct ShowCombinedInventoryLotView: View {
    @Environment(\.dismiss) private var dismiss
    let store: ShowBudgetStore
    let lotID: UUID
    let location: ShowInventoryLocation
    let sourceID: ShowInventorySource.ID?
    let onOpenLocation: (ShowInventoryLocation) -> Void

    var body: some View {
        List {
            if let lot = store.availableInventory(forSource: sourceID, location: location).first(where: { $0.id == lotID }) {
                let sticker = InventoryLabelBatch.lastPrintedTexts(in: store, location: location, sourceID: sourceID,
                    items: [lot], approvals: .shared, queueEntries: LabelPrintQueue.shared.entries)[lot.id]
                Section {
                    ShowWorkingInventoryRow(item: lot, origin: store.inventorySource(forLotID: lot.id)?.name ?? lot.originTitle,
                                            lastPrinted: nil, skuLabel: ShowInventoryCSVExport.storedSKU(for: lot.recountCard).map { "SKU " + $0 })
                        .accessibilityElement(children: .contain)
                        .accessibilityIdentifier("showInventory.combined.detailLot")
                    LabeledContent("Stock location", value: location.title)
                        .accessibilityIdentifier("showInventory.combined.detailLocation")
                    if let sticker {
                        LabeledContent("Last printed tag", value: sticker)
                            .accessibilityIdentifier("showInventory.combined.lastPrintedTag")
                    }
                    LabeledContent("Cost for these copies", value: lot.remainingCostCents.map { ShowBudgetMoney.decimal($0).money } ?? "Unknown")
                }
                Section {
                    NavigationLink {
                        CardResearchView(card: lot.recountCard)
                    } label: { Label("Market & Graded Research", systemImage: "magnifyingglass") }
                    Button {
                        dismiss()
                        onOpenLocation(location)
                    } label: { Label("Open \(location.title)", systemImage: "shippingbox") }
                        .accessibilityIdentifier("showInventory.combined.browseLocation")
                }
            } else {
                ContentUnavailableView("Inventory lot unavailable", systemImage: "shippingbox")
            }
        }
        .navigationTitle("Inventory Lot").navigationBarTitleDisplayMode(.inline)
    }
}
