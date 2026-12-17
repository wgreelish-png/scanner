import Foundation

struct NSPPack: Identifiable, Hashable, Sendable {
    let key: String
    let name: String
    let categoryID: Int?

    var id: String { key }

    var localGame: String? {
        guard let categoryID, let game = TCGGameRegistry.name(for: categoryID),
              TCGGameRegistry.gameKeys[game] == key else { return nil }
        return game
    }
}

enum NSPCatalog {
    /// The hosted scanner’s published game table on December 17, 2026, in provider order.
    /// Only rows with a published public category carry a numeric ID.
    static let packs: [NSPPack] = [
        .init(key: "tcgp:3", name: "Pokémon", categoryID: 3),
        .init(key: "tcgp:2", name: "Yu-Gi-Oh!", categoryID: 2),
        .init(key: "tcgp:1", name: "Magic: The Gathering", categoryID: 1),
        .init(key: "tcgp:68", name: "One Piece Card Game", categoryID: 68),
        .init(key: "tcgp:71", name: "Disney Lorcana", categoryID: 71),
        .init(key: "tcgp:85", name: "Pokémon Japan", categoryID: 85),
        .init(key: "tcgp:79", name: "Star Wars: Unlimited", categoryID: 79),
        .init(key: "tcgp:62", name: "Flesh and Blood", categoryID: 62),
        .init(key: "tcgp:75", name: "Akora TCG", categoryID: 75),
        .init(key: "tcgp:78", name: "Alpha Clash", categoryID: 78),
        .init(key: "tcgp:61", name: "Argent Saga TCG", categoryID: 61),
        .init(key: "tcgp:58", name: "Bakugan TCG", categoryID: 58),
        .init(key: "tcgp:72", name: "Battle Spirits Saga", categoryID: 72),
        .init(key: "tcgp:16", name: "Cardfight Vanguard", categoryID: 16),
        .init(key: "tcgp:60", name: "Chrono Clash System", categoryID: 60),
        .init(key: "tcgp:90", name: "CookieRun: Braverse TCG", categoryID: 90),
        .init(key: "tcgp:92", name: "Cyberpunk TCG", categoryID: 92),
        .init(key: "tcgt:42165", name: "Demon Slayer", categoryID: nil),
        .init(key: "tcgp:18", name: "Dice Masters", categoryID: 18),
        .init(key: "tcgp:63", name: "Digimon Card Game", categoryID: 63),
        .init(key: "tcgp:28", name: "Dragoborne", categoryID: 28),
        .init(key: "tcgp:80", name: "Dragon Ball Super: Fusion World", categoryID: 80),
        .init(key: "tcgp:27", name: "Dragon Ball Super: Masters", categoryID: 27),
        .init(key: "tcgp:23", name: "Dragon Ball Z TCG", categoryID: 23),
        .init(key: "tcgp:83", name: "Elestrals", categoryID: 83),
        .init(key: "tcgp:47", name: "Exodus TCG", categoryID: 47),
        .init(key: "tcgp:24", name: "Final Fantasy TCG", categoryID: 24),
        .init(key: "tcgp:17", name: "Force of Will", categoryID: 17),
        .init(key: "tcgp:19", name: "Future Card BuddyFight", categoryID: 19),
        .init(key: "tcgp:65", name: "Gate Ruler", categoryID: 65),
        .init(key: "tcgp:88", name: "Godzilla Card Game", categoryID: 88),
        .init(key: "tcgp:74", name: "Grand Archive TCG", categoryID: 74),
        .init(key: "tcgp:86", name: "Gundam Card Game", categoryID: 86),
        .init(key: "tcgp:87", name: "hololive OFFICIAL CARD GAME", categoryID: 87),
        .init(key: "tcgt:42163", name: "KPop Demon Hunters", categoryID: nil),
        .init(key: "tcgp:76", name: "Kryptik TCG", categoryID: 76),
        .init(key: "tcgp:48", name: "Lightseekers TCG", categoryID: 48),
        .init(key: "tcgp:30", name: "MetaX TCG", categoryID: 30),
        .init(key: "tcgp:66", name: "MetaZoo", categoryID: 66),
        .init(key: "tcgp:53", name: "Munchkin CCG", categoryID: 53),
        .init(key: "tcgt:42162", name: "My Little Pony", categoryID: nil),
        .init(key: "tcgt:42164", name: "Naruto", categoryID: nil),
        .init(key: "tcgp:91", name: "Palworld OFFICIAL CARD GAME", categoryID: 91),
        .init(key: "tcgt:6", name: "Pokémon (Chinese)", categoryID: nil),
        .init(key: "tcgp:89", name: "Riftbound: League of Legends Trading Card Game", categoryID: 89),
        .init(key: "tcgp:94", name: "Rush of Ikorr", categoryID: 94),
        .init(key: "tcgp:73", name: "Shadowverse: Evolve", categoryID: 73),
        .init(key: "tcgp:77", name: "Sorcery: Contested Realm", categoryID: 77),
        .init(key: "tcgp:26", name: "Star Wars: Destiny", categoryID: 26),
        .init(key: "tcgp:37", name: "The Caster Chronicles", categoryID: 37),
        .init(key: "tcgt:42166", name: "tokidoki", categoryID: nil),
        .init(key: "tcgp:57", name: "Transformers TCG", categoryID: 57),
        .init(key: "tcgp:81", name: "Union Arena", categoryID: 81),
        .init(key: "tcgp:25", name: "UniVersus", categoryID: 25),
        .init(key: "tcgp:54", name: "Warhammer Age of Sigmar Champions TCG", categoryID: 54),
        .init(key: "tcgp:20", name: "Weiss Schwarz", categoryID: 20),
        .init(key: "tcgt:43096", name: "Winx Club", categoryID: nil),
        .init(key: "tcgp:67", name: "WIXOSS", categoryID: 67),
        .init(key: "tcgp:13", name: "WoW", categoryID: 13),
        .init(key: "tcgp:36", name: "Zombie World Order TCG", categoryID: 36),
    ]

    private static let byKey = Dictionary(uniqueKeysWithValues: packs.map { ($0.key, $0) })
    private static let byName = Dictionary(uniqueKeysWithValues: packs.map { (nameKey($0.name), $0) })

    static func pack(key: String) -> NSPPack? { byKey[key] }

    static func pack(forGame game: String) -> NSPPack? {
        if let key = TCGGameRegistry.scannerKey(for: game) { return pack(key: key) }
        return byName[nameKey(game)]
    }

    private static func nameKey(_ name: String) -> String {
        name.trimmingCharacters(in: .whitespacesAndNewlines)
            .folding(options: [.caseInsensitive, .diacriticInsensitive], locale: Locale(identifier: "en_US_POSIX"))
    }
}
