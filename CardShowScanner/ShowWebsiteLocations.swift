import Foundation
import Observation

/// A location ID identifies a website inventory. Its display name can change at any time.
@MainActor @Observable final class ShowWebsiteLocations {
    static var shared: ShowWebsiteLocations { InventoryProfiles.shared.resources.locations }
    static func forCurrentProfile() -> ShowWebsiteLocations {
#if DEBUG
        let arguments = ProcessInfo.processInfo.arguments
        let prefix = "--show-transactions-fixture-id="
        if arguments.contains("--show-transactions-ui-fixture"),
           let argument = arguments.first(where: { $0.hasPrefix(prefix) }),
           let id = UUID(uuidString: String(argument.dropFirst(prefix.count))),
           let defaults = UserDefaults(suiteName: "ShowInventoryLocations.fixture." + id.uuidString) {
            return ShowWebsiteLocations(defaults: defaults, publishesNames: true)
        }
#endif
        return ShowWebsiteLocations(defaults: InventoryProfile.current.defaults, publishesNames: true)
    }
    private let profileID = InventoryProfile.current.id
    private let defaults: UserDefaults
    private static let storageKey = "show.websiteInventorySelections.v1"
    private static let catalogKey = "show.lastWebsiteLocationCatalog.v1"
    private static let browsedInventoryKey = "show.lastBrowsedInventory.v1"
    private var lastCatalog: [CardShowInventoryLocation]?
    private var browsedInventory: ShowInventoryLocation?
    private let publishesNames: Bool
    private var records: [Record]
    private var localInventories: Set<ShowInventoryLocation> = []

    private struct Record: Codable, Equatable {
        let scope: ShowInventoryLocation
        var destination: CardShowInventoryLocation
        var nameVerified: Bool? = nil
        var included: Bool
    }

    private final class Names: @unchecked Sendable {
        let lock = NSLock()
        var titles: [ShowInventoryLocation: String] = [:]
    }
    private nonisolated static let names = Names()
    nonisolated static func cachedName(for scope: ShowInventoryLocation) -> String? {
        names.lock.withLock { names.titles[scope] }
    }

    convenience init(defaults: UserDefaults = .standard) {
        self.init(defaults: defaults, publishesNames: false)
    }

    private init(defaults: UserDefaults, publishesNames: Bool) {
        self.defaults = defaults
        self.publishesNames = publishesNames
        lastCatalog = defaults.data(forKey: Self.catalogKey).flatMap { try? JSONDecoder().decode([CardShowInventoryLocation].self, from: $0) }
        browsedInventory = defaults.string(forKey: Self.browsedInventoryKey).flatMap(ShowInventoryLocation.init(rawValue:))
        records = defaults.data(forKey: Self.storageKey)
            .flatMap { try? JSONDecoder().decode([Record].self, from: $0) } ?? []
        publishNames()
    }

    var availableLocations: [ShowInventoryLocation] {
        if records.isEmpty { return [.topLoaders, .binder] }
        let selected = includedDestinations
        let unlinked = localInventories.subtracting(records.map(\.scope))
        return sorted(Array(selected.keys) + Array(unlinked), names: selected)
    }

    var lastBrowsedInventory: ShowInventoryLocation? {
        guard let browsedInventory, availableLocations.contains(browsedInventory) else { return nil }
        return browsedInventory
    }

    func rememberBrowsedInventory(_ scope: ShowInventoryLocation?) {
        if let scope {
            guard availableLocations.contains(scope) else { return }
            defaults.set(scope.rawValue, forKey: Self.browsedInventoryKey)
        } else {
            defaults.removeObject(forKey: Self.browsedInventoryKey)
        }
        browsedInventory = scope
    }

    var includedDestinations: [ShowInventoryLocation: CardShowInventoryLocation] {
        Dictionary(uniqueKeysWithValues: records.filter(\.included).map { ($0.scope, $0.destination) })
    }

    var hasConfiguredWebsiteLocations: Bool { !records.isEmpty }
    var knownDestinations: [CardShowInventoryLocation] { records.map(\.destination) }

    func hasDuplicateWebsiteName(_ destination: CardShowInventoryLocation) -> Bool {
        (lastCatalog ?? knownDestinations).contains { $0.id != destination.id && $0.name == destination.name }
    }

    func matchesFrozenWebsiteLocation(_ saved: CardShowInventoryLocation) -> Bool {
        if let lastCatalog { return lastCatalog.contains(saved) }
        if let record = records.first(where: { $0.destination.id == saved.id && $0.nameVerified != false }) {
            return record.destination == saved
        }
        return true
    }

    private func sorted(_ scopes: [ShowInventoryLocation], names: [ShowInventoryLocation: CardShowInventoryLocation]) -> [ShowInventoryLocation] {
        scopes.sorted {
            let left = names[$0]?.name ?? $0.title
            let right = names[$1]?.name ?? $1.title
            let comparison = left.localizedStandardCompare(right)
            return comparison == .orderedSame ? $0.rawValue < $1.rawValue : comparison == .orderedAscending
        }
    }

    func includes(websiteID: Int) -> Bool {
        records.contains { $0.included && $0.destination.id == websiteID }
    }

    func destination(for scope: ShowInventoryLocation) -> CardShowInventoryLocation? {
        records.first { $0.included && $0.scope == scope }?.destination
    }

    func verifiedDestination(for scope: ShowInventoryLocation) -> CardShowInventoryLocation? {
        guard let destination = records.first(where: { $0.included && $0.scope == scope && $0.nameVerified != false })?.destination,
              lastCatalog?.contains(where: { $0.id == destination.id }) ?? true else { return nil }
        return destination
    }

    func setIncluded(_ included: Bool, destination: CardShowInventoryLocation, store: ShowBudgetStore) throws {
        guard destination.id > 0, CardShowInventoryDecoder.isValidLocationName(destination.name) else {
            throw CardShowInventoryFailure.invalidResponse
        }
        var next = records
        let scope: ShowInventoryLocation
        if let index = next.firstIndex(where: { $0.destination.id == destination.id }) {
            scope = next[index].scope
            next[index].destination = destination
            next[index].included = included
        } else {
            guard store.isLoaded else { throw ShowTransactionFailure.invalidInventory }
            scope = store.book.boundInventoryLocation(forWebsiteID: destination.id) ?? .website(destination.id)
            guard !next.contains(where: { $0.scope == scope }) else { throw CardShowInventoryFailure.locationChanged }
            next.append(.init(scope: scope, destination: destination, included: included))
        }
        if !included, browsedInventory == scope { rememberBrowsedInventory(nil) }
        persist(next)
        refreshLocalInventories(store)
    }

    func updateNames(from active: [CardShowInventoryLocation]) {
        saveCatalog(active)
        updateRecordNames(from: active)
    }

    private func saveCatalog(_ active: [CardShowInventoryLocation]) {
        guard lastCatalog != active, let data = try? JSONEncoder().encode(active) else { return }
        defaults.set(data, forKey: Self.catalogKey)
        lastCatalog = active
    }

    private func updateRecordNames(from active: [CardShowInventoryLocation]) {
        var next = records
        let indices = Dictionary(uniqueKeysWithValues: next.indices.map { (next[$0].destination.id, $0) })
        for destination in active {
            guard let index = indices[destination.id], CardShowInventoryDecoder.isValidLocationName(destination.name) else { continue }
            next[index].destination = destination
            next[index].nameVerified = true
        }
        persist(next)
    }

    func rememberName(_ destination: CardShowInventoryLocation, for scope: ShowInventoryLocation) {
        guard self.destination(for: scope)?.id == destination.id else { return }
        guard CardShowInventoryDecoder.isValidLocationName(destination.name) else { return }
        if var catalog = lastCatalog {
            if let index = catalog.firstIndex(where: { $0.id == destination.id }) { catalog[index] = destination }
            else { catalog.append(destination) }
            saveCatalog(catalog)
        }
        updateRecordNames(from: [destination])
    }

    /// Only a saved website ID establishes a link to an existing local inventory.
    func restoreBindings(store: ShowBudgetStore, mirrors: [CardList] = []) {
        var next = records
        func restore(_ scope: ShowInventoryLocation, id: Int, name: String?) {
            guard id > 0, !next.contains(where: { $0.scope == scope || $0.destination.id == id }) else { return }
            let verified = name.flatMap { CardShowInventoryDecoder.isValidLocationName($0) ? $0 : nil }
            next.append(.init(scope: scope, destination: .init(id: id, name: verified ?? "Location #\(id)"),
                              nameVerified: verified != nil, included: true))
        }
        for mirror in mirrors {
            if let link = mirror.cardShowInventory, let scope = link.websiteLocation {
                if let index = next.firstIndex(where: { $0.scope == scope && $0.destination.id == link.locationID }),
                   next[index].nameVerified == false, CardShowInventoryDecoder.isValidLocationName(link.locationName) {
                    next[index].destination = .init(id: link.locationID, name: link.locationName)
                    next[index].nameVerified = true
                } else {
                    restore(scope, id: link.locationID, name: link.locationName)
                }
            }
        }
        for (id, scope) in store.book.websiteScopeBindings {
            restore(scope, id: id, name: nil)
        }
        persist(next)
        refreshLocalInventories(store)
    }

    private func refreshLocalInventories(_ store: ShowBudgetStore) {
        let locations = Set([ShowInventoryLocation.topLoaders, .binder].filter { scope in
            store.inventory.contains { $0.quantity(in: scope) > 0 } || ShowInventoryScanDraft.hasSavedDraft(store: store, location: scope)
        })
        if locations != localInventories { localInventories = locations }
    }

    private func persist(_ next: [Record]) {
        guard next != records, let data = try? JSONEncoder().encode(next) else { return }
        defaults.set(data, forKey: Self.storageKey)
        records = next
        publishNames()
    }

    private func publishNames() {
        guard publishesNames, profileID == InventoryProfile.current.id else { return }
        let byName = Dictionary(grouping: records, by: { $0.destination.name })
        var titles: [ShowInventoryLocation: String] = [:]
        for record in records {
            let destination = record.destination
            titles[record.scope] = (byName[destination.name]?.count ?? 0) > 1
                ? "\(destination.name) (#\(destination.id))" : destination.name
        }
        Self.names.lock.withLock { Self.names.titles = titles }
    }
}

extension Sequence where Element == ShowInventoryLocation {
    var inDisplayOrder: [Element] {
        sorted { lhs, rhs in
            let order = lhs.title.localizedStandardCompare(rhs.title)
            return order == .orderedSame ? lhs.rawValue < rhs.rawValue : order == .orderedAscending
        }
    }
}
