import Foundation

protocol CardCatalogSearching: Sendable {
    func search(_ query: String, game: String, limit: Int) async throws -> [CardCandidate]
    func search(_ query: String, game: String, limit: Int, filters: CardCatalogFilters) async throws -> [CardCandidate]
}

struct CardCatalogFilters: Equatable, Sendable {
    var set = ""
    var number = ""
    var isEmpty: Bool {
        self.set.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty &&
            number.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }
}

extension CardCatalogSearching {
    /// Compatibility for injected catalogs that expose the original combined
    /// query interface. The production cache applies field filters before its
    /// result limit; this fallback never filters an already truncated result.
    func search(_ query: String, game: String, limit: Int, filters: CardCatalogFilters) async throws -> [CardCandidate] {
        let combined = [query, filters.set, filters.number]
            .map { String($0.prefix(256)).trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }.joined(separator: " ")
        return try await search(combined, game: game, limit: limit)
    }
}

enum CardCatalogFailure: LocalizedError {
    case unavailable, incomplete, invalid, unsupportedGame
    var errorDescription: String? {
        switch self {
        case .unavailable: return "The saved catalog for this game is not available yet. Open the scanner once to download it, then return here."
        case .incomplete, .invalid: return "The saved catalog could not be read completely. Use Check Database Updates in the scanner, then retry search."
        case .unsupportedGame: return "Choose a supported game to search."
        }
    }
}

/// Reads the same native metadata cache used by recognition. It never starts a
/// camera, downloads another pack, or treats embedded snapshot prices as quotes.
actor CachedCardCatalog: CardCatalogSearching {
    static let shared = CachedCardCatalog()
    private struct Entry: Sendable {
        var card: CardCandidate
        var name: String
        var number: String
        var set: String
        var filterNumber: String
        var text: String
    }
    private struct Index: Sendable { var signature: String; var entries: [Entry] }
    private struct Source: Sendable { var signature: String; var metadataKeys: [String]; var legacy: Bool }
    private let cache: ScannerDatabaseCache
    private var indexes: [String: Index] = [:]
    private var loading: [String: Task<[Entry], Error>] = [:]
    init(cache: ScannerDatabaseCache = .shared) { self.cache = cache }

    func search(_ query: String, game: String, limit: Int = 5) async throws -> [CardCandidate] {
        try await search(query, game: game, limit: limit, filters: CardCatalogFilters())
    }

    /// Resolve a whole hosted page in one pass through the selected local pack.
    /// A search by name can miss variants or return a similarly named product.
    func hostedProducts(game: String, ids: Set<Int>) async -> [Int: CardCandidate] {
        guard !Task.isCancelled, !ids.isEmpty, let key = TCGGameRegistry.scannerKey(for: game),
              NSPCatalog.pack(key: key)?.localGame != nil,
              let entries = try? await cachedEntries(game: game, key: key) else { return [:] }
        var pending = Dictionary(uniqueKeysWithValues: ids.filter { $0 > 0 }.map { ("p:\($0)", $0) })
        var products: [Int: CardCandidate] = [:]
        for (offset, entry) in entries.enumerated() {
            if pending.isEmpty { break }
            if offset % 256 == 0, Task.isCancelled { return [:] }
            guard let id = pending.removeValue(forKey: entry.card.identity.productID),
                  TCGGameRegistry.scannerKey(for: entry.card.identity.game) == key else { continue }
            // Manual search can show a default "Normal" on rows without
            // variants. Only actual pack labels are choices for a hosted scan.
            var card = entry.card
            card.identity.printing = ""
            card.requiresPrintingSelection = true
            products[id] = card
        }
        return products
    }

    private func cachedEntries(game: String, key: String) async throws -> [Entry] {
        let source = try await source(for: key)
        let entries: [Entry]
        if let index = indexes[key], index.signature == source.signature { entries = index.entries }
        else {
            let loadKey = key + "|" + source.signature
            let task: Task<[Entry], Error>
            if let pending = loading[loadKey] { task = pending }
            else {
                let cache = cache
                task = Task { try await Self.load(source, cache: cache, game: game, gameKey: key) }
                loading[loadKey] = task
            }
            do {
                entries = try await task.value
                loading[loadKey] = nil
                // Bound resident metadata to the selected game. A changed
                // manifest automatically replaces the old search index.
                indexes = [key: Index(signature: source.signature, entries: entries)]
                try Task.checkCancellation()
            } catch { loading[loadKey] = nil; throw error }
        }
        return entries
    }

    func search(_ query: String, game: String, limit: Int = 5, filters: CardCatalogFilters) async throws -> [CardCandidate] {
        try Task.checkCancellation()
        guard let key = TCGGameRegistry.scannerKey(for: game) else { throw CardCatalogFailure.unsupportedGame }
        let entries = try await cachedEntries(game: game, key: key)
        let tokens = Self.searchText(query, gameKey: key).split(separator: " ").map(String.init)
        guard !tokens.isEmpty || !filters.isEmpty else { return [] }
        let setTokens = Self.normalize(String(filters.set.prefix(256))).split(separator: " ").map(String.init)
        let rawNumber = String(filters.number.prefix(128)).trimmingCharacters(in: .whitespacesAndNewlines)
        let numberFilter = rawNumber.isEmpty ? nil : Self.collectorNumber(rawNumber)
        // A nonempty filter containing no useful characters must not broaden
        // into an unfiltered list by accident.
        if !filters.set.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty && setTokens.isEmpty { return [] }
        if numberFilter == "" { return [] }
        let cap = min(5, max(1, limit))
        var best: [(entry: Entry, score: Int)] = []
        for (offset, entry) in entries.enumerated() {
            if offset % 256 == 0 { try Task.checkCancellation() }
            guard setTokens.allSatisfy({ entry.set.contains($0) }) else { continue }
            if let numberFilter {
                let matched = numberFilter.contains("/") ? entry.filterNumber == numberFilter
                    : entry.filterNumber.split(separator: "/", omittingEmptySubsequences: false).first.map(String.init) == numberFilter
                guard matched else { continue }
            }
            guard let score = Self.score(entry, tokens: tokens) else { continue }
            best.append((entry, score))
            best.sort {
                if $0.score != $1.score { return $0.score < $1.score }
                let a = $0.entry, b = $1.entry
                if a.name != b.name { return a.name < b.name }
                if a.card.set != b.card.set { return a.card.set < b.card.set }
                if a.number != b.number { return a.number.compare(b.number, options: .numeric) == .orderedAscending }
                return a.card.identity.productID < b.card.identity.productID
            }
            if best.count > cap { best.removeLast() }
        }
        return best.map { $0.entry.card }
    }

    private func source(for game: String) async throws -> Source {
        var path: String?
        if let current = try await cache.read("cur:" + game) { path = try Self.json(current) as? String }
        var entry: [String: Any]?
        if path == nil, let data = try await cache.read("index"),
           let index = try Self.json(data) as? [String: Any], let games = index["games"] as? [String: Any] {
            entry = games[game] as? [String: Any]
            path = (entry?["v2"] as? [String: Any])?["manifest"] as? String
        }
        if let path {
            guard ScannerDatabaseCache.validKey("M:" + path),
                  let data = try await cache.read("M:" + path), let manifest = try Self.json(data) as? [String: Any],
                  manifest["v"] as? Int == 2, let shards = manifest["shards"] as? [[String: Any]],
                  !shards.isEmpty, shards.count <= ScannerDatabaseCache.maximumKeys else { throw CardCatalogFailure.incomplete }
            let directory = path.lastIndex(of: "/").map { String(path[...$0]) } ?? ""
            let keys = try shards.map { shard -> String in
                guard let file = shard["meta"] as? String else { throw CardCatalogFailure.invalid }
                let key = "m:" + directory + file
                guard ScannerDatabaseCache.validKey(key) else { throw CardCatalogFailure.invalid }
                return key
            }
            return Source(signature: path, metadataKeys: keys, legacy: false)
        }
        if let version = entry?["ver"] {
            let value = (version as? String) ?? (version as? NSNumber)?.stringValue ?? ""
            let key = game + "@" + value
            guard ScannerDatabaseCache.validKey(key) else { throw CardCatalogFailure.invalid }
            return Source(signature: key, metadataKeys: [key], legacy: true)
        }
        indexes[game] = nil
        throw CardCatalogFailure.unavailable
    }

    private static func json(_ data: Data) throws -> Any {
        guard data.first == 0 else { throw CardCatalogFailure.invalid }
        return try JSONSerialization.jsonObject(with: Data(data.dropFirst()), options: [.fragmentsAllowed])
    }
    private static func load(_ source: Source, cache: ScannerDatabaseCache, game: String, gameKey: String) async throws -> [Entry] {
        var cards: [String: Entry] = [:]
        var filterSets: [String: String] = [:]
        func index(_ card: CardCandidate, abbreviation: String) throws {
            let setKey = card.set + " " + abbreviation
            let filterSet = filterSets[setKey] ?? normalize(setKey)
            filterSets[setKey] = filterSet
            let rankedNumber = canonicalNumber(card.number), filteredNumber = collectorNumber(card.number)
            let searchName = searchText(card.name, gameKey: gameKey)
            cards[card.identity.productID] = Entry(card: card, name: searchName, number: rankedNumber,
                set: filterSet, filterNumber: rankedNumber == filteredNumber ? rankedNumber : filteredNumber,
                text: searchName + " " + filterSet + " " + normalize(card.number))
            guard cards.count <= 500_000 else { throw CardCatalogFailure.invalid }
        }
        for key in source.metadataKeys {
            guard let data = try await cache.read(key) else { throw CardCatalogFailure.incomplete }
            let refs: [Any]
            if source.legacy {
                guard data.count >= 5, data.first == 2 else { throw CardCatalogFailure.invalid }
                let count = data[1..<5].reduce(0) { ($0 << 8) | Int($1) }
                guard count <= data.count - 5,
                      let rows = try JSONSerialization.jsonObject(with: data.subdata(in: 5..<(5 + count))) as? [Any] else { throw CardCatalogFailure.invalid }
                refs = rows
            } else {
                guard let meta = try json(data) as? [String: Any], let rows = meta["refs"] as? [Any] else { throw CardCatalogFailure.invalid }
                refs = rows
            }
            guard refs.count <= 500_000 else { throw CardCatalogFailure.invalid }
            for row in refs {
                guard let tuple = row as? [Any], tuple.count >= 5, let ref = tuple[0] as? String,
                      ref.range(of: #"^(p|t|ts|u):[0-9]{1,12}$"#, options: .regularExpression) != nil,
                      let name = tuple[1] as? String, !name.isEmpty, name.count <= 1000 else { continue }
                func text(_ index: Int) -> String { tuple.indices.contains(index) ? String((tuple[index] as? String ?? "").prefix(1000)) : "" }
                let number = text(2), abbreviation = text(3), set = text(4).isEmpty ? abbreviation : text(4)
                let variants = tuple.indices.contains(7) ? (tuple[7] as? [[String: Any]] ?? []) : []
                let printings = Array(Set(variants.prefix(30).compactMap { $0["label"] as? String }.filter { !$0.isEmpty && $0.count <= 1000 })).sorted()
                let primary = variants.first { $0["primary"] as? Bool == true }?["label"] as? String
                let printing = primary.flatMap { printings.contains($0) ? $0 : nil } ?? printings.first ?? "Normal"
                var image = URL(string: text(6))
                if image?.scheme != "https" || image?.host == nil || image?.user != nil || image?.password != nil { image = nil }
                if image == nil, ref.hasPrefix("p:") { image = URL(string: "https://cdn.tcgtracking.com/product/" + String(ref.dropFirst(2)) + "_400w.jpg") }
                if let current = image, current.host == "cdn.tcgtracking.com", current.query == nil,
                   current.path.range(of: #"^/product/[0-9]+_200w\.jpg$"#, options: .regularExpression) != nil,
                   var components = URLComponents(url: current, resolvingAgainstBaseURL: false) {
                    components.path = current.path.replacingOccurrences(of: "_200w.jpg", with: "_400w.jpg")
                    image = components.url
                }
                if var old = cards[ref] {
                    old.card.printings = Array(Set(old.card.printings + printings)).sorted()
                    cards[ref] = old
                } else {
                    let card = CardCandidate(identity: CardIdentity(game: game, productID: ref, printing: printing,
                        language: TCGGameRegistry.defaultLanguage(for: game)),
                        name: name, set: set, number: number, marketPrice: nil, imageURL: image, confidence: 0, printings: printings)
                    try index(card, abbreviation: abbreviation)
                }
            }
        }
        guard !cards.isEmpty else { throw CardCatalogFailure.unavailable }
        if gameKey == "tcgp:3" {
            // Identical artwork can leave entire products out of a visual pack.
            // Search the verified English entries too, preserving pack metadata.
            for family in PokemonPatternCatalog.families {
                for product in family {
                    if let existing = cards[product.ref] {
                        // The pack may use the same short name for every pattern.
                        var card = existing.card
                        if card.name == family.first?.name { card.name = product.name }
                        try index(card, abbreviation: existing.set + " WHT White Flare")
                    } else {
                        try index(product.candidate(game: game), abbreviation: "WHT")
                    }
                }
            }
        }
        return Array(cards.values)
    }
    private static func normalize(_ value: String) -> String {
        value.folding(options: [.caseInsensitive, .diacriticInsensitive], locale: Locale(identifier: "en_US_POSIX"))
            .replacingOccurrences(of: #"[^\p{L}\p{N}/]+"#, with: " ", options: .regularExpression)
            .split(separator: " ").joined(separator: " ")
    }
    /// Treat "Poké Ball" and "pokeball" as one search term. Independent
    /// "poke" and "ball" tokens could match a Master Ball in a Pokémon set.
    /// Only the index and query change. Pattern products keep their own IDs.
    private static func searchText(_ value: String, gameKey: String) -> String {
        let text = normalize(value)
        guard gameKey == "tcgp:3" || gameKey == "tcgp:85", text.contains("ball") else { return text }
        return text.replacingOccurrences(of: #"\b(poke|master) ball\b"#, with: "$1ball", options: .regularExpression)
    }
    private static func canonicalNumber(_ value: String) -> String {
        normalize(value).replacingOccurrences(of: " ", with: "").split(separator: "/", omittingEmptySubsequences: false)
            .map { Int($0).map(String.init) ?? String($0).replacingOccurrences(of: #"^([a-z]+)0+([0-9]+)$"#, with: "$1$2", options: .regularExpression) }.joined(separator: "/")
    }
    /// Compare collector-number components without converting them to integers.
    /// This handles long/alphanumeric codes and cosmetic zero padding while
    /// retaining the original collector number in every returned card.
    private static func collectorNumber(_ value: String) -> String {
        let components = value.folding(options: [.caseInsensitive, .diacriticInsensitive], locale: Locale(identifier: "en_US_POSIX"))
            .split(separator: "/", omittingEmptySubsequences: false)
        guard components.count <= 2 else { return "" }
        var result: [String] = []
        for component in components {
            let compact = component.unicodeScalars.filter { CharacterSet.alphanumerics.contains($0) }.map { String($0) }.joined()
            guard !compact.isEmpty else { return "" }
            var output = "", digits = ""
            func flushDigits() {
                if !digits.isEmpty {
                    let trimmed = digits.drop(while: { $0 == "0" })
                    output += trimmed.isEmpty ? "0" : String(trimmed)
                    digits = ""
                }
            }
            for character in compact {
                if character.isNumber { digits.append(character) }
                else { flushDigits(); output.append(character) }
            }
            flushDigits(); result.append(output)
        }
        return result.joined(separator: "/")
    }
    private static func score(_ entry: Entry, tokens: [String]) -> Int? {
        var score = 0
        for token in tokens {
            if token.allSatisfy({ $0.isNumber || $0 == "/" }) {
                let number = canonicalNumber(token)
                guard entry.number.hasPrefix(number) else { return nil }
                score += entry.number.split(separator: "/").first.map(String.init) == number ? 0 : 5
            } else if entry.number.hasPrefix(canonicalNumber(token)) { continue }
            else if entry.name == token { continue }
            else if entry.name.hasPrefix(token) { score += 1 }
            else if entry.name.contains(token) { score += 3 }
            else if entry.text.contains(token) { score += 10 }
            else { return nil }
        }
        return score
    }
}
