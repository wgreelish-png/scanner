import Foundation

/// Underscores describe the website's browsing hierarchy. The original name and
/// numeric ID remain on every selectable location, including flat names.
struct WebsiteLocationDirectory: Sendable {
    enum Entry: Hashable, Sendable {
        case folder([String])
        case location(CardShowInventoryLocation)

        fileprivate var name: String {
            switch self {
            case .folder(let path): return path.joined(separator: "_")
            case .location(let location): return location.name
            }
        }
    }

    private let children: [[String]: [Entry]]
    private let searchable: [(entry: Entry, name: String)]

    init(_ locations: [CardShowInventoryLocation]) {
        var byParent: [[String]: Set<Entry>] = [:]
        for location in locations {
            var parent: [String] = []
            for component in Self.path(for: location.name).dropLast() {
                let child = parent + [component]
                byParent[parent, default: []].insert(.folder(child))
                parent = child
            }
            byParent[parent, default: []].insert(.location(location))
        }
        children = byParent.mapValues { $0.sorted(by: Self.precedes) }
        searchable = children.values.flatMap { $0 }.sorted(by: Self.precedes).map { ($0, Self.folded($0.name)) }
    }

    static func path(for name: String) -> [String] {
        let components = name.components(separatedBy: "_")
        guard components.allSatisfy({ !$0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }) else { return [name] }
        return components
    }

    func closestFolder(to path: [String]) -> [String] {
        var folder = path
        while !folder.isEmpty && children[folder] == nil { folder.removeLast() }
        return folder
    }

    func contents(at path: [String], search: String) -> [Entry] {
        let terms = Self.folded(search).split(whereSeparator: { $0.isWhitespace }).map(String.init)
        guard !terms.isEmpty else { return children[path] ?? [] }
        return searchable.compactMap { row in
            terms.allSatisfy { row.name.contains($0) } ? row.entry : nil
        }
    }

    private static func folded(_ text: String) -> String {
        text.folding(options: [.caseInsensitive, .diacriticInsensitive], locale: Locale(identifier: "en_US_POSIX"))
    }

    private static func precedes(_ lhs: Entry, _ rhs: Entry) -> Bool {
        switch (lhs, rhs) {
        case (.folder, .location): return true
        case (.location, .folder): return false
        default: break
        }
        let left = lhs.name, right = rhs.name
        let order = left.localizedStandardCompare(right)
        if order != .orderedSame { return order == .orderedAscending }
        if left != right { return left.utf8.lexicographicallyPrecedes(right.utf8) }
        if case .location(let a) = lhs, case .location(let b) = rhs { return a.id < b.id }
        return false
    }
}
