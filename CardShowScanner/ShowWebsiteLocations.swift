import Foundation
import Observation

/// Stable inventory identities are separate from local and website display names.
@MainActor @Observable final class ShowWebsiteLocations {
    static var shared: ShowWebsiteLocations { InventoryProfiles.shared.resources.locations }
    static func forProfile(_ profile: InventoryProfile) -> ShowWebsiteLocations {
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
        return ShowWebsiteLocations(defaults: profile.defaults, publishesNames: true, profileID: profile.id)
    }
    private let profileID: UUID
    private let defaults: UserDefaults
    private static let storageKey = "show.websiteInventorySelections.v1"
    private static let catalogKey = "show.lastWebsiteLocationCatalog.v1"
    private static let browsedInventoryKey = "show.lastBrowsedInventory.v1"
    private static let keepLocalKey = "show.keepLocalInventories.v1"
    private static let localNamesKey = "show.localInventoryNames.v1"
    private static let setupPathKey = "scanner.setup.path.v1"
    private(set) var keepsLocalInventories: Bool
    private(set) var setupPath: BetaSetupPath?
    private var lastCatalog: [CardShowInventoryLocation]?
    private var browsedInventory: ShowInventoryLocation?
    private let publishesNames: Bool
    private var records: [Record]
    private var localNames: [ShowInventoryLocation: String]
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

    private init(defaults: UserDefaults, publishesNames: Bool, profileID: UUID = InventoryProfile.current.id) {
        self.profileID = profileID
        self.defaults = defaults
        self.publishesNames = publishesNames
        keepsLocalInventories = defaults.bool(forKey: Self.keepLocalKey)
        setupPath = defaults.string(forKey: Self.setupPathKey).flatMap(BetaSetupPath.init(rawValue:))
        lastCatalog = defaults.data(forKey: Self.catalogKey).flatMap { try? JSONDecoder().decode([CardShowInventoryLocation].self, from: $0) }
        browsedInventory = defaults.string(forKey: Self.browsedInventoryKey).flatMap(ShowInventoryLocation.init(rawValue:))
        let saved = defaults.data(forKey: Self.storageKey)
            .flatMap { try? JSONDecoder().decode([Record].self, from: $0) } ?? []
        records = saved.filter { $0.scope.permitsWebsite($0.destination.id) }
        localNames = (defaults.dictionary(forKey: Self.localNamesKey) ?? [:]).reduce(into: [:]) { result, entry in
            guard let scope = ShowInventoryLocation(rawValue: entry.key), scope.localID != nil,
                  let value = entry.value as? String, Self.validLocalName(value) else { return }
            result[scope] = value
        }
        publishNames()
    }

    /// A local setup changes navigation only. Existing website links, stock,
    /// sign-in and optional services are never removed as a side effect.
    var usesStandaloneInventory: Bool { setupPath == .standalone && !hasConfiguredWebsiteLocations }

    func completeSetup(_ path: BetaSetupPath) {
        if path == .standalone { setKeepsLocalInventories(true) }
        defaults.set(path.rawValue, forKey: Self.setupPathKey)
        setupPath = path
    }

    /// Keep even an empty destination after connecting. A saved scan list
    /// can already point at it before any copies have been added to stock.
    func setKeepsLocalInventories(_ keep: Bool) {
        guard keep != keepsLocalInventories else { return }
        defaults.set(keep, forKey: Self.keepLocalKey)
        keepsLocalInventories = keep
        publishNames()
    }

    private var unlinkedLocations: Set<ShowInventoryLocation> {
        var local = localInventories.union(localNames.keys)
        if keepsLocalInventories || records.isEmpty { local.formUnion(ShowInventoryLocation.allCases) }
        // A scanned card can always wait here, including after linking a website.
        local.insert(.unassigned)
        // A previously bound scope still belongs to its website ID, even when excluded.
        return local.subtracting(records.map(\.scope))
    }

    var availableLocations: [ShowInventoryLocation] {
        let selected = includedDestinations
        let unlinked = unlinkedLocations
        if records.isEmpty {
            return ShowInventoryLocation.allCases + sorted(Array(unlinked.subtracting(ShowInventoryLocation.allCases)), names: [:])
        }
        return sorted(Array(selected.keys) + Array(unlinked.subtracting([.unassigned])), names: selected) + [.unassigned]
    }

    private static func validLocalName(_ name: String) -> Bool {
        (1...60).contains(name.count) && name.rangeOfCharacter(from: .controlCharacters) == nil
    }

    enum LocalNameFailure: LocalizedError {
        case invalid, duplicate
        var errorDescription: String? {
            switch self {
            case .invalid: return "Enter a location name up to 60 characters long."
            case .duplicate: return "That name is already in use. Choose another name."
            }
        }
    }

    @discardableResult func addLocalLocation(named input: String) throws -> ShowInventoryLocation {
        let name = input.trimmingCharacters(in: .whitespacesAndNewlines)
        guard Self.validLocalName(name) else { throw LocalNameFailure.invalid }
        let reserved = ShowInventoryLocation.allCases.map(\.defaultTitle) + ["All Inventory", "Top Loaders"]
        guard !reserved.contains(where: { $0.localizedCaseInsensitiveCompare(name) == .orderedSame }),
              !matchesLocalName(name) else { throw LocalNameFailure.duplicate }
        let scope = ShowInventoryLocation.local(UUID())
        localNames[scope] = name
        defaults.set(Dictionary(uniqueKeysWithValues: localNames.map { ($0.key.rawValue, $0.value) }),
                     forKey: Self.localNamesKey)
        publishNames()
        return scope
    }

    func localTitle(for scope: ShowInventoryLocation) -> String {
        localNames[scope] ?? scope.defaultTitle
    }

    /// Linked locations have user-defined names, e.g. "Card Show - Binder".
    /// This only affects camera options. The original scope still owns the cards.
    func isBinderLocation(_ location: ShowInventoryLocation) -> Bool {
        let name = destination(for: location)?.name ?? localTitle(for: location)
        let words = name.lowercased().split { !$0.isLetter && !$0.isNumber }
        return words.contains { $0 == "binder" || $0 == "binders" }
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

    /// Only the display label needs an ID when the other location is local.
    /// Name-based CSV exports still compare website locations exclusively.
    func matchesLocalName(_ name: String) -> Bool {
        unlinkedLocations.contains { localTitle(for: $0).localizedCaseInsensitiveCompare(name) == .orderedSame }
    }

    func displayName(for destination: CardShowInventoryLocation) -> String {
        guard matchesLocalName(destination.name) || hasDuplicateWebsiteName(destination) else { return destination.name }
        return "\(destination.name) (#\(destination.id))"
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
            let left = names[$0]?.name ?? localTitle(for: $0)
            let right = names[$1]?.name ?? localTitle(for: $1)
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
            guard scope.permitsWebsite(id), !next.contains(where: { $0.scope == scope || $0.destination.id == id }) else { return }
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
        var locations = Set([ShowInventoryLocation.topLoaders, .binder].filter { scope in
            store.inventory.contains { $0.quantity(in: scope) > 0 } || ShowInventoryScanDraft.hasSavedDraft(store: store, location: scope)
        })
        // Recover stock by its stable ID even if the local name preference is unavailable.
        for item in store.inventory where item.quantity > 0 {
            guard let quantities = item.websiteQuantities else { continue }
            for key in quantities.keys {
                if let scope = ShowInventoryLocation(rawValue: key), scope.localID != nil { locations.insert(scope) }
            }
        }
        if locations != localInventories {
            localInventories = locations
            publishNames()
        }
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
        let localTitles = unlinkedLocations.map { localTitle(for: $0) }
        var titles = localNames
        for record in records {
            let destination = record.destination
            let collides = localTitles.contains { $0.localizedCaseInsensitiveCompare(destination.name) == .orderedSame }
            titles[record.scope] = collides || (byName[destination.name]?.count ?? 0) > 1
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
