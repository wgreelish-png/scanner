import SwiftUI

/// SwiftUI recreates row views when a search or toggle changes. Keep the indexed
/// catalog for the lifetime of the browser and replace it only when the data changes.
private final class LocationDirectoryCache {
    private var locations: [CardShowInventoryLocation] = []
    private var index = WebsiteLocationDirectory([])

    func directory(for current: [CardShowInventoryLocation]) -> WebsiteLocationDirectory {
        if locations != current {
            locations = current
            index = WebsiteLocationDirectory(current)
        }
        return index
    }
}

/// Shared by account selection and sourcing. Folder navigation only changes the visible rows.
struct WebsiteLocationBrowserRows<Leaf: View>: View {
    let locations: [CardShowInventoryLocation]
    @Binding var path: [String]
    @Binding var search: String
    private let showsEmptySearch: Bool
    private let leaf: (CardShowInventoryLocation, String) -> Leaf
    @State private var cache = LocationDirectoryCache()
    @Environment(\.dismissSearch) private var dismissSearch

    init(locations: [CardShowInventoryLocation], path: Binding<[String]>, search: Binding<String>,
         showsEmptySearch: Bool = true, @ViewBuilder leaf: @escaping (CardShowInventoryLocation, String) -> Leaf) {
        self.locations = locations
        _path = path
        _search = search
        self.showsEmptySearch = showsEmptySearch
        self.leaf = leaf
    }

    var body: some View {
        let directory = cache.directory(for: locations)
        let searching = !search.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        let visiblePath = directory.closestFolder(to: path)
        let entries = directory.contents(at: visiblePath, search: search)
        return Group {
            if !searching && !visiblePath.isEmpty {
                Button {
                    path = Array(visiblePath.dropLast())
                } label: {
                    Label(visiblePath.joined(separator: " › "), systemImage: "chevron.backward")
                        .font(.subheadline)
                }
                .accessibilityLabel("Back to " + (visiblePath.dropLast().last ?? "all locations"))
                .accessibilityIdentifier("websiteLocations.parentFolder")
            }
            if searching && entries.isEmpty && showsEmptySearch {
                Text("No matching website locations or folders").foregroundStyle(.secondary)
                    .accessibilityIdentifier("websiteLocations.noMatches")
            }
            ForEach(entries, id: \.self) { entry in
                switch entry {
                case .folder(let folder):
                    Button {
                        if searching { dismissSearch(); search = "" }
                        path = folder
                    } label: {
                        HStack {
                            Label(searching ? folder.joined(separator: " › ") : folder.last ?? "",
                                  systemImage: "folder")
                            Spacer()
                            Image(systemName: "chevron.right").font(.caption).foregroundStyle(.tertiary)
                                .accessibilityHidden(true)
                        }.contentShape(Rectangle())
                    }
                    .accessibilityIdentifier("websiteLocations.folder." + folder.joined(separator: "_"))
                case .location(let destination):
                    leaf(destination, searching || visiblePath.isEmpty ? destination.name
                         : WebsiteLocationDirectory.path(for: destination.name).last ?? destination.name)
                }
            }
        }
        .onChange(of: locations) { _, _ in
            if path != visiblePath { path = visiblePath }
        }
    }
}

@MainActor struct ShowInventoryLocationBrowser: View {
    let store: ShowBudgetStore
    let registry: ShowWebsiteLocations
    let locations: [ShowInventoryLocation]
    let selected: ShowInventoryLocation?
    private let title: String
    let onSelect: (ShowInventoryLocation) -> Void

    @State private var path: [String] = []
    @State private var search = ""

    init(store: ShowBudgetStore, registry: ShowWebsiteLocations = .shared, locations: [ShowInventoryLocation],
         selected: ShowInventoryLocation?, title: String = "Choose Inventory", onSelect: @escaping (ShowInventoryLocation) -> Void) {
        self.store = store
        self.registry = registry
        self.locations = locations
        self.selected = selected
        self.title = title
        self.onSelect = onSelect
    }

    var body: some View {
        let included = registry.includedDestinations
        let destinations = locations.compactMap { included[$0] }
        let scopes = Dictionary(uniqueKeysWithValues: locations.compactMap { scope in
            included[scope].map { ($0.id, scope) }
        })
        let counts = Dictionary(grouping: destinations, by: { $0.name.localizedLowercase }).mapValues(\.count)
        let unlinked = locations.filter { included[$0] == nil }
        let term = search.trimmingCharacters(in: .whitespacesAndNewlines)
        let localMatches = unlinked.filter { term.isEmpty || $0.title.localizedStandardContains(term) }
        return List {
            if locations.isEmpty {
                ContentUnavailableView {
                    Label("No inventories selected", systemImage: "shippingbox")
                } actions: {
                    NavigationLink("Choose Website Locations") { WebsiteLocationSettingsView(store: store, registry: registry) }
                }
            }
            if !destinations.isEmpty {
                Section {
                    WebsiteLocationBrowserRows(locations: destinations, path: $path, search: $search,
                                               showsEmptySearch: localMatches.isEmpty) { location, title in
                        if let scope = scopes[location.id] {
                            selectionRow(scope, title: title, duplicateID: counts[location.name.localizedLowercase, default: 0] > 1 ? location.id : nil)
                        }
                    }
                }
            }
            if !localMatches.isEmpty && (path.isEmpty || !term.isEmpty) {
                Section("Local inventories") {
                    ForEach(localMatches) { location in selectionRow(location, title: location.title, duplicateID: nil) }
                }
            }
            if destinations.isEmpty && localMatches.isEmpty && !locations.isEmpty {
                ContentUnavailableView.search(text: search)
            }
        }
        .navigationTitle(title).navigationBarTitleDisplayMode(.inline)
        .searchable(text: $search, placement: .navigationBarDrawer(displayMode: .always), prompt: "Search locations or folders")
        .autocorrectionDisabled()
        .textInputAutocapitalization(.never)
    }

    private func selectionRow(_ location: ShowInventoryLocation, title: String, duplicateID: Int?) -> some View {
        Button {
            if registry.availableLocations.contains(location) { onSelect(location) }
        } label: {
            HStack {
                VStack(alignment: .leading) {
                    Text(title)
                    if let duplicateID { Text("Website ID " + String(duplicateID)).font(.caption).foregroundStyle(.secondary) }
                }
                Spacer()
                if selected == location { Image(systemName: "checkmark").accessibilityHidden(true) }
            }.contentShape(Rectangle())
        }
        .accessibilityAddTraits(selected == location ? .isSelected : [])
        .accessibilityIdentifier("showInventory.location." + location.rawValue)
    }
}
