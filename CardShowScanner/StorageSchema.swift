import Foundation
import SwiftData

/// Exact pre-batch persistent fields. Do not edit this schema after release.
enum ScannerSchemaV1: VersionedSchema {
    static var versionIdentifier: Schema.Version { .init(1, 0, 0) }
    static var models: [any PersistentModel.Type] { [CardList.self, InventoryCard.self, ScanSession.self] }
    @Model final class CardList {
        @Attribute(.unique) var id: UUID
        var name: String
        var createdAt: Date
        @Relationship(deleteRule: .cascade, inverse: \InventoryCard.list) var cards: [InventoryCard] = []
        init(name: String) { id = UUID(); self.name = name; createdAt = .now }
    }
    @Model final class InventoryCard {
        @Attribute(.unique) var id: UUID
        var data: Data
        var quantity: Int
        var addedAt: Date
        var list: CardList?
        init(data: Data, quantity: Int) { id = UUID(); self.data = data; self.quantity = quantity; addedAt = .now }
    }
    @Model final class ScanSession {
        var id: UUID
        var startedAt: Date
        var listName: String
        var addedQuantity: Int
        var knownValueText: String
        var unpricedQuantity: Int
        init(listName: String) {
            id = UUID(); startedAt = .now; self.listName = listName
            addedQuantity = 0; knownValueText = "0"; unpricedQuantity = 0
        }
    }
}

/// Exact released batch schema. Keep these persistent fields frozen as V3 evolves.
enum ScannerSchemaV2: VersionedSchema {
    static var versionIdentifier: Schema.Version { .init(2, 0, 0) }
    static var models: [any PersistentModel.Type] { [CardList.self, InventoryCard.self, ScanSession.self] }
    @Model final class CardList {
        @Attribute(.unique) var id: UUID
        var name: String
        var createdAt: Date
        @Relationship(deleteRule: .cascade, inverse: \InventoryCard.list) var cards: [InventoryCard] = []
        init(name: String) { id = UUID(); self.name = name; createdAt = .now }
    }
    @Model final class InventoryCard {
        @Attribute(.unique) var id: UUID
        var data: Data
        var quantity: Int
        var addedAt: Date
        var list: CardList?
        var cashOverrideText: String? = nil
        var tradeOverrideText: String? = nil
        var maximumOverrideText: String? = nil
        init(data: Data, quantity: Int = 1) {
            id = UUID(); self.data = data; self.quantity = quantity; addedAt = .now
        }
    }
    @Model final class ScanSession {
        var id: UUID
        var startedAt: Date
        var listName: String
        var addedQuantity: Int
        var knownValueText: String
        var unpricedQuantity: Int
        var listID: UUID? = nil
        var game: String? = nil
        var statusRaw: String = "completed"
        var completedAt: Date? = nil
        var cashRateText: String? = nil
        var tradeRateText: String? = nil
        var maximumRateText: String? = nil
        var savedOffersData: Data? = nil
        var lastConsumedRecognitionRef: String? = nil
        init(listName: String) {
            id = UUID(); startedAt = .now; self.listName = listName
            addedQuantity = 0; knownValueText = "0"; unpricedQuantity = 0
        }
    }
}

/// Exact released outcome schema. Keep these fields frozen for migration.
enum ScannerSchemaV3: VersionedSchema {
    static var versionIdentifier: Schema.Version { .init(3, 0, 0) }
    static var models: [any PersistentModel.Type] { [CardList.self, InventoryCard.self, ScanSession.self] }
    @Model final class CardList {
        @Attribute(.unique) var id: UUID
        var name: String
        var createdAt: Date
        var transactionOutcomeData: Data? = nil
        @Relationship(deleteRule: .cascade, inverse: \InventoryCard.list) var cards: [InventoryCard] = []
        init(name: String) { id = UUID(); self.name = name; createdAt = .now }
    }
    @Model final class InventoryCard {
        @Attribute(.unique) var id: UUID
        var data: Data
        var quantity: Int
        var addedAt: Date
        var list: CardList?
        var cashOverrideText: String? = nil
        var tradeOverrideText: String? = nil
        var maximumOverrideText: String? = nil
        init(data: Data, quantity: Int = 1) {
            id = UUID(); self.data = data; self.quantity = quantity; addedAt = .now
        }
    }
    @Model final class ScanSession {
        var id: UUID
        var startedAt: Date
        var listName: String
        var addedQuantity: Int
        var knownValueText: String
        var unpricedQuantity: Int
        var listID: UUID? = nil
        var game: String? = nil
        var statusRaw: String = "completed"
        var completedAt: Date? = nil
        var cashRateText: String? = nil
        var tradeRateText: String? = nil
        var maximumRateText: String? = nil
        var savedOffersData: Data? = nil
        var lastConsumedRecognitionRef: String? = nil
        init(listName: String) {
            id = UUID(); startedAt = .now; self.listName = listName
            addedQuantity = 0; knownValueText = "0"; unpricedQuantity = 0
        }
    }
}


/// Exact released one-way inventory mirror schema. Keep these fields frozen for migration.
enum ScannerSchemaV4: VersionedSchema {
    static var versionIdentifier: Schema.Version { .init(4, 0, 0) }
    static var models: [any PersistentModel.Type] { [CardList.self, InventoryCard.self, ScanSession.self] }
    @Model final class CardList {
        @Attribute(.unique) var id: UUID
        var name: String
        var createdAt: Date
        var transactionOutcomeData: Data? = nil
        var inventorySourceData: Data? = nil
        @Relationship(deleteRule: .cascade, inverse: \InventoryCard.list) var cards: [InventoryCard] = []
        init(name: String) { id = UUID(); self.name = name; createdAt = .now }
    }
    @Model final class InventoryCard {
        @Attribute(.unique) var id: UUID
        var data: Data
        var quantity: Int
        var addedAt: Date
        var list: CardList?
        var cashOverrideText: String? = nil
        var tradeOverrideText: String? = nil
        var maximumOverrideText: String? = nil
        var sourceInventoryID: Int? = nil
        init(data: Data, quantity: Int = 1) {
            id = UUID(); self.data = data; self.quantity = quantity; addedAt = .now
        }
    }
    @Model final class ScanSession {
        var id: UUID
        var startedAt: Date
        var listName: String
        var addedQuantity: Int
        var knownValueText: String
        var unpricedQuantity: Int
        var listID: UUID? = nil
        var game: String? = nil
        var statusRaw: String = "completed"
        var completedAt: Date? = nil
        var cashRateText: String? = nil
        var tradeRateText: String? = nil
        var maximumRateText: String? = nil
        var savedOffersData: Data? = nil
        var lastConsumedRecognitionRef: String? = nil
        init(listName: String) {
            id = UUID(); startedAt = .now; self.listName = listName
            addedQuantity = 0; knownValueText = "0"; unpricedQuantity = 0
        }
    }
}

/// Frozen physical-destination schema used through build 158.
enum ScannerSchemaV5: VersionedSchema {
    static var versionIdentifier: Schema.Version { .init(5, 0, 0) }
    static var models: [any PersistentModel.Type] { [CardList.self, InventoryCard.self, ScanSession.self] }
    @Model final class CardList {
        @Attribute(.unique) var id: UUID
        var name: String
        var createdAt: Date
        var transactionOutcomeData: Data? = nil
        var inventorySourceData: Data? = nil
        @Relationship(deleteRule: .cascade, inverse: \InventoryCard.list) var cards: [InventoryCard] = []
        init(name: String) { id = UUID(); self.name = name; createdAt = .now }
    }
    @Model final class InventoryCard {
        @Attribute(.unique) var id: UUID
        var data: Data
        var quantity: Int
        var addedAt: Date
        var list: CardList?
        var cashOverrideText: String? = nil
        var tradeOverrideText: String? = nil
        var maximumOverrideText: String? = nil
        var sourceInventoryID: Int? = nil
        var inventoryLocationRaw: String? = nil
        init(data: Data, quantity: Int = 1) {
            id = UUID(); self.data = data; self.quantity = quantity; addedAt = .now
        }
    }
    @Model final class ScanSession {
        var id: UUID
        var startedAt: Date
        var listName: String
        var addedQuantity: Int
        var knownValueText: String
        var unpricedQuantity: Int
        var listID: UUID? = nil
        var game: String? = nil
        var statusRaw: String = "completed"
        var completedAt: Date? = nil
        var cashRateText: String? = nil
        var tradeRateText: String? = nil
        var maximumRateText: String? = nil
        var savedOffersData: Data? = nil
        var lastConsumedRecognitionRef: String? = nil
        init(listName: String) {
            id = UUID(); startedAt = .now; self.listName = listName
            addedQuantity = 0; knownValueText = "0"; unpricedQuantity = 0
        }
    }
}

/// A physical position belongs to one saved row, independent of card identity.
enum ScannerSchemaV6: VersionedSchema {
    static var versionIdentifier: Schema.Version { .init(6, 0, 0) }
    static var models: [any PersistentModel.Type] { [CardList.self, InventoryCard.self, ScanSession.self] }
}

enum ScannerMigrationPlan: SchemaMigrationPlan {
    static var schemas: [any VersionedSchema.Type] {
        [ScannerSchemaV1.self, ScannerSchemaV2.self, ScannerSchemaV3.self, ScannerSchemaV4.self, ScannerSchemaV5.self, ScannerSchemaV6.self]
    }
    static var stages: [MigrationStage] {
        [.lightweight(fromVersion: ScannerSchemaV1.self, toVersion: ScannerSchemaV2.self),
         .lightweight(fromVersion: ScannerSchemaV2.self, toVersion: ScannerSchemaV3.self),
         .lightweight(fromVersion: ScannerSchemaV3.self, toVersion: ScannerSchemaV4.self),
         .lightweight(fromVersion: ScannerSchemaV4.self, toVersion: ScannerSchemaV5.self),
         .lightweight(fromVersion: ScannerSchemaV5.self, toVersion: ScannerSchemaV6.self)]
    }
}

@MainActor enum AppPersistence {
    static func open(url: URL? = nil, allowsSave: Bool = true) throws -> ModelContainer {
        let store: URL
        if let url { store = url }
        else {
            let support = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            store = support.appendingPathComponent("default.store")
        }
        if allowsSave {
            try FileManager.default.createDirectory(at: store.deletingLastPathComponent(), withIntermediateDirectories: true)
        }
        let schema = Schema(versionedSchema: ScannerSchemaV6.self)
        let configuration = ModelConfiguration("default", schema: schema, url: store, allowsSave: allowsSave, cloudKitDatabase: .none)
        // Never delete a store or substitute an in-memory database on migration failure.
        return try ModelContainer(for: schema, migrationPlan: ScannerMigrationPlan.self, configurations: [configuration])
    }
}
