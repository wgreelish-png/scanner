import SwiftUI

@MainActor struct ShowWorkingInventorySettingsView: View {
    let store: ShowBudgetStore
    let selectedLocation: ShowInventoryLocation?
    @Binding var game: String
    @Binding var sourceID: ShowInventorySource.ID?
    @Binding var sourceName: String?
    @Binding var sortPreference: String
    let onImportedAt: (ShowInventoryLocation) -> Void
    let onMove: () -> Void

    private enum Action: String, Hashable, Identifiable {
        case website, list, manual, scan, scans, csv, websiteCSV, tags, clear
        var id: Self { self }
        var prompt: String {
            switch self {
            case .website: "Inventory to Import"
            case .list, .manual, .scan: "Add Cards To"
            case .scans: "Scan Lists For"
            case .csv, .websiteCSV: "Inventory to Export"
            case .tags: "Print Tags For"
            case .clear: "Inventory to Clear"
            }
        }
    }
    private struct Route: Hashable {
        let action: Action
        let location: ShowInventoryLocation
    }
    private struct ClearReview {
        let location: ShowInventoryLocation
        let count: Int
        let revision: ShowInventorySyncRevision
    }

    @State private var route: Route?
    @State private var chooseLocation: Action?
    @State private var afterChoice: Route?
    @State private var manualTarget: ShowInventoryLocation?
    @State private var clearReview: ClearReview?
    @State private var confirmingClear = false
    @State private var error: String?
    @State private var pendingScans: [ShowInventoryLocation: Int] = [:]

    private var locations: [ShowInventoryLocation] { ShowWebsiteLocations.shared.availableLocations }
    private var standalone: Bool { ShowWebsiteLocations.shared.usesStandaloneInventory }
    private var scope: [ShowInventoryLocation] { selectedLocation.map { [$0] } ?? locations }
    private var stock: [ShowInventoryItem] { store.availableInventory(forSource: sourceID, in: scope) }

    var body: some View {
        List {
            Section("Locations") {
                AddLocalInventoryLocation(registry: .shared)
                if !standalone { websiteLocations }
            }
            if !locations.isEmpty {
                Section("Display") { displayOptions }
                ForEach(scope.filter { pendingScans[$0] != nil }) { location in
                    Section("Unfinished scan · " + location.title) { pendingActions(location) }
                }
                Section(selectedLocation.map { "Import into " + $0.title } ?? "Import cards") {
                    if !standalone { action("From TCGTracking", icon: "arrow.down.circle", .website, id: "fromWebsite") }
                    action("From Saved List", icon: "list.bullet", .list, id: "fromList")
                }
                Section {
                    action("Scan Cards", icon: "viewfinder", .scan, id: "scanMore")
                    action("Add Manually", icon: "plus.circle", .manual, id: "addCards")
                    action("Scan Lists and Rescan", icon: "list.bullet.rectangle", .scans, id: "importSnapshot")
                } header: { Text("Add cards") } footer: {
                    if selectedLocation == nil {
                        Text("New scans and manual entries start in Unassigned. Choose a location while scanning or move cards later.")
                    }
                }
                Section("Tags and exports") {
                    action(sourceID == nil ? "Print Price Tags" : "Print Tags for This Source", icon: "printer",
                           .tags, id: sourceID == nil ? "priceTags" : "printSourceTags")
                    action("Export Inventory CSV", icon: "doc", .csv, id: "exportLocation")
                    if !standalone { action("Export for TCGTracking", icon: "square.and.arrow.up", .websiteCSV, id: "exportTCGTracking") }
                }
                if standalone {
                    Section {
                        websiteLocations
                    } header: { Text("Optional TCGTracking inventory") } footer: {
                        Text("You can connect later from Settings → Review Scanner Setup. Your local stock stays on this iPhone.")
                    }
                }
                Section {
                    if selectedLocation != nil, locations.count > 1 {
                        Button("Move Cards", systemImage: "arrow.left.arrow.right") {
                            onMove()
                        }.disabled(!stock.contains { $0.quantity > 0 })
                            .accessibilityIdentifier("showInventory.moveCards")
                    }
                    Button("Clear Inventory", systemImage: "trash", role: .destructive) { begin(.clear) }
                        .disabled(!store.isLoaded || store.isSaving || !store.inventory.contains { lot in scope.contains { lot.quantity(in: $0) > 0 } })
                        .accessibilityIdentifier("showInventory.clearInventory")
                }
            }
        }
        .navigationTitle("Inventory Settings").navigationBarTitleDisplayMode(.inline)
        .onAppear { refreshPendingScans() }
        .onChange(of: scope) { _, choices in
            if let route, !locations.contains(route.location) { self.route = nil }
            if let manualTarget, !locations.contains(manualTarget) { self.manualTarget = nil }
            if choices.isEmpty { chooseLocation = nil }
            refreshPendingScans()
        }
        .navigationDestination(item: $route) { destination($0) }
        .sheet(item: $chooseLocation, onDismiss: {
            if let target = afterChoice { afterChoice = nil; perform(target) }
        }) { operation in
            NavigationStack {
                ShowInventoryLocationBrowser(store: store, locations: choices(for: operation), selected: nil,
                                             title: operation.prompt, onSelectAll: nil) { location in
                    afterChoice = Route(action: operation, location: location)
                    chooseLocation = nil
                }.toolbar {
                    ToolbarItem(placement: .cancellationAction) { Button("Cancel") { chooseLocation = nil } }
                }
            }
        }
        .sheet(item: $manualTarget) { location in
            ShowInventoryManualAddView(store: store, location: location, destinationName: location.title, game: game)
        }
        .confirmationDialog("Clear \(clearReview?.location.title ?? "inventory")?", isPresented: $confirmingClear,
                            titleVisibility: .visible) {
            Button("Clear Inventory", role: .destructive) { clear() }
                .accessibilityIdentifier("showInventory.confirmClearInventory")
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("Remove all \((clearReview?.count ?? 0).formatted()) copies from this inventory on this iPhone, across every game and source. Your TCGTracking stock and saved lists are kept.")
        }
        .failureAlert($error)
    }

    private var websiteLocations: some View {
        NavigationLink {
            WebsiteLocationSettingsView(store: store)
        } label: { Label("Manage Website Locations", systemImage: "shippingbox") }
            .accessibilityIdentifier("showInventory.manageLocations")
    }

    @ViewBuilder private var displayOptions: some View {
        Picker("Game", selection: $game) {
            Text("All Games").tag("")
            ForEach(InventoryGameFilter.games(in: stock, including: game), id: \.self) { Text($0).tag($0) }
        }.pickerStyle(.menu).accessibilityIdentifier("showInventory.game")
        InventorySourcePicker(sources: store.availableInventorySources(in: scope), selection: Binding(
            get: { sourceID }, set: { id in
                sourceName = id.flatMap { store.inventorySource(id: $0)?.name }
                sourceID = id
            }), unavailableName: sourceName, identifier: "showInventory.sourceFilter", label: "Added from", allTitle: "All Sources")
        Picker("Sort cards", selection: $sortPreference) {
            ForEach(ShowInventorySort.allCases) { option in
                Text(option.title).tag(option.rawValue).accessibilityIdentifier("showInventory.sort." + option.rawValue)
            }
        }.pickerStyle(.menu).accessibilityIdentifier("showInventory.sort")
    }

    private func action(_ title: String, icon: String, _ operation: Action, id: String) -> some View {
        Button(title, systemImage: icon) { begin(operation) }
            .disabled(!store.isLoaded || store.isSaving).accessibilityIdentifier("showInventory." + id)
    }

    @ViewBuilder private func pendingActions(_ location: ShowInventoryLocation) -> some View {
        NavigationLink {
            CardShowInventoryView(workingStore: store, initialGame: game, entry: .scanner, inventoryLocation: location)
        } label: { Label("Continue Scanning", systemImage: "viewfinder") }
            .disabled(!store.isLoaded || store.isSaving || LabelPrintQueue.shared.isPrinting ||
                      NiimbotPrinter.shared.isPrinting || NiimbotPrinter.shared.isConfiguringPaper)
            .accessibilityIdentifier("showInventory.resumeScan")
        if let count = pendingScans[location], count > 0 {
            NavigationLink {
                CardShowInventoryView(workingStore: store, initialGame: game, entry: .pendingList, inventoryLocation: location)
            } label: { LabeledContent("View Scan List", value: "\(count.formatted()) pending") }
                .accessibilityIdentifier("showInventory.pendingList")
        }
    }

    private func choices(for action: Action) -> [ShowInventoryLocation] {
        guard action == .website || action == .websiteCSV else { return locations }
        let included = ShowWebsiteLocations.shared.includedDestinations
        return locations.filter { included[$0] != nil }
    }

    private func begin(_ action: Action) {
        if let selectedLocation, action == .website || choices(for: action).contains(selectedLocation) {
            perform(Route(action: action, location: selectedLocation))
        } else if action == .scan || action == .manual {
            perform(Route(action: action, location: .unassigned))
        } else {
            chooseLocation = action
        }
    }

    private func perform(_ target: Route) {
        guard locations.contains(target.location) else { return }
        switch target.action {
        case .manual: manualTarget = target.location
        case .clear:
            let count = store.inventory.reduce(0) { $0 + $1.quantity(in: target.location) }
            clearReview = ClearReview(location: target.location, count: count,
                                      revision: ShowInventorySyncRevision(store: store, websiteLocation: target.location))
            confirmingClear = count > 0
            if count == 0 { error = "This inventory is already empty." }
        default: route = target
        }
    }

    @ViewBuilder private func destination(_ target: Route) -> some View {
        let location = target.location
        switch target.action {
        case .website:
            CardShowInventoryView(workingStore: store, initialGame: game, entry: .website, inventoryLocation: location,
                                  onWebsiteImportCompleted: onImportedAt)
        case .list:
            ShowInventorySourceFromListView(store: store, location: location, destinationName: location.title)
        case .scan, .scans:
            CardShowInventoryView(workingStore: store, initialGame: game, entry: target.action == .scan ? .newScan : .scanLists,
                                  inventoryLocation: location)
        case .csv, .websiteCSV:
            ShowInventoryExportView(store: store, pendingQuantity: pendingScans[location], inventoryLocation: location,
                                    format: target.action == .csv ? .physical : .tcgTracking)
        case .tags:
            PriceTagsView(store: store, initialSourceID: sourceID, initialGame: game,
                          initialSourceName: sourceName, inventoryLocation: location)
        case .manual, .clear: EmptyView()
        }
    }

    private func clear() {
        guard let review = clearReview, locations.contains(review.location),
              ShowInventorySyncRevision(store: store, websiteLocation: review.location) == review.revision else {
            error = "This inventory changed. Review its current count before clearing it."
            return
        }
        do { try store.clearInventory(in: review.location); refreshPendingScans() }
        catch { self.error = showViewError(error) }
    }

    private func refreshPendingScans() {
        var counts: [ShowInventoryLocation: Int] = [:]
        for location in scope {
            do { counts[location] = try ShowInventoryScanDraft.savedPreview(store: store, location: location)?.newQuantity }
            catch {
                if ShowInventoryScanDraft.hasSavedDraft(store: store, location: location) { counts[location] = 0 }
            }
        }
        pendingScans = counts
    }
}

/// Available without a website account, including from the inventory browser.
@MainActor struct AddLocalInventoryLocation: View {
    let registry: ShowWebsiteLocations
    @State private var editing = false
    @State private var name = ""
    @State private var validationError: String?
    @State private var added: String?
    @FocusState private var focused: Bool

    var body: some View {
        if editing {
            TextField("Location name", text: $name)
                .focused($focused)
                .autocorrectionDisabled()
                .submitLabel(.done)
                .onSubmit(save)
                .onAppear { focused = true }
                .onChange(of: name) { _, _ in validationError = nil }
                .accessibilityIdentifier("showInventory.localName")
            if let validationError {
                Text(validationError).font(.footnote).foregroundStyle(.red)
            }
            HStack {
                Button("Cancel") { editing = false }
                Spacer()
                Button("Add Location", action: save)
                    .disabled(name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                    .accessibilityIdentifier("showInventory.saveLocalLocation")
            }.buttonStyle(.borderless)
        } else {
            Button("Add Local Location", systemImage: "folder.badge.plus") {
                name = ""
                validationError = nil
                added = nil
                editing = true
            }.accessibilityIdentifier("showInventory.addLocalLocation")
            if let added {
                Label("Added \(added) on this iPhone", systemImage: "checkmark.circle")
                    .font(.footnote)
                    .accessibilityIdentifier("showInventory.localLocationAdded")
            }
        }
    }

    private func save() {
        guard editing else { return }
        do {
            let scope = try registry.addLocalLocation(named: name)
            added = registry.localTitle(for: scope)
            editing = false
        } catch {
            validationError = error.localizedDescription
        }
    }
}
