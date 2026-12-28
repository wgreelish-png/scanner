import SwiftUI
import UniformTypeIdentifiers

@MainActor struct ShowInventoryExportView: View {
    enum Format { case physical, tcgTracking }

    let store: ShowBudgetStore
    let pendingQuantity: Int?
    let inventoryLocation: ShowInventoryLocation
    let format: Format
    private let initialMode: ShowInventoryCSVExport.Mode?
    private let websiteProvider: (any CardShowInventoryProviding)?
    private let websiteLocations: ShowWebsiteLocations

    init(store: ShowBudgetStore, pendingQuantity: Int?, websiteProvider: (any CardShowInventoryProviding)? = nil,
         inventoryLocation: ShowInventoryLocation, format: Format = .physical,
         websiteLocations: ShowWebsiteLocations? = nil, initialMode: ShowInventoryCSVExport.Mode? = nil) {
        self.initialMode = initialMode
        self.store = store; self.pendingQuantity = pendingQuantity; self.websiteProvider = websiteProvider
        self.inventoryLocation = inventoryLocation; self.format = format; self.websiteLocations = websiteLocations ?? .shared
    }

    var body: some View {
        switch format {
        case .physical:
            PhysicalInventoryExportView(store: store, location: inventoryLocation, pendingQuantity: pendingQuantity,
                websiteLocations: websiteLocations)
                .id(inventoryLocation)
        case .tcgTracking:
            TCGTrackingInventoryExportView(store: store, pendingQuantity: pendingQuantity,
                location: inventoryLocation, websiteProvider: websiteProvider, websiteLocations: websiteLocations,
                initialMode: initialMode)
                .id(inventoryLocation)
        }
    }
}

@MainActor private struct TCGTrackingInventoryExportView: View {
    let store: ShowBudgetStore
    let pendingQuantity: Int?
    let location: ShowInventoryLocation
    let websiteLocations: ShowWebsiteLocations

    @Environment(\.scenePhase) private var scenePhase
    @State private var resolver: ShowInventorySKUResolver
    @State private var resolutionRevision = 0
    @State private var review: Review?
    @State private var chosenMode: ShowInventoryCSVExport.Mode?
    @State private var editing: ShowInventoryItem?
    @State private var resolvingTask: Task<Void, Never>?
    @State private var exporting = false
    @State private var fileTask: Task<Void, Never>?
    @State private var document = CSVDocument(text: "")
    @State private var filename = ""
    @State private var shareURL: URL?
    @State private var sharing = false
    @State private var error: String?
    @State private var savedFilename: String?
    @State private var websiteProvider: any CardShowInventoryProviding
    @State private var websiteTask: Task<Void, Never>?
    @State private var websiteRequestID: UUID?
    @State private var freshCounts: FreshCounts?
    @State private var refreshFailure: String?
    @State private var needsSignIn = false
    @State private var showingSignIn = false
    @State private var comparisonBlocked = false

    init(store: ShowBudgetStore, pendingQuantity: Int?, location: ShowInventoryLocation,
         websiteProvider: (any CardShowInventoryProviding)?, websiteLocations: ShowWebsiteLocations,
         initialMode: ShowInventoryCSVExport.Mode?) {
        _chosenMode = State(initialValue: initialMode)
        self.store = store
        self.pendingQuantity = pendingQuantity
        self.location = location
        self.websiteLocations = websiteLocations
        _resolver = State(initialValue: ShowInventorySKUResolver(location: location))
        #if DEBUG
        let provider = websiteProvider ?? ShowTransactionFixtureScreen.inventoryExportWebsiteProvider()
        #else
        let provider = websiteProvider
        #endif
        _websiteProvider = State(initialValue: provider ?? CardShowInventoryWebsiteClient())
    }

    private struct ImportedSource: Equatable, Sendable {
        let locationID: Int?
        let snapshotID: Data?
    }

    private struct FreshCounts {
        let id: UUID
        let importedSource: ImportedSource
        let snapshot: ShowInventoryExportWebsiteSnapshot
    }

    private struct Revision: Equatable, Sendable {
        let stock: ShowInventorySyncRevision
        let importedSource: ImportedSource
        let destination: CardShowInventoryLocation?
        let freshCountsID: UUID?
        let comparisonBlocked: Bool
        let resolution: Int
        let loaded: Bool
    }

    private struct Review: Sendable {
        let revision: Revision
        let export: ShowInventoryCSVExport
        let importedAt: Date?
        let websiteQuantity: Int?
        let issueRows: [UUID: ShowInventoryItem]
        let overrides: [UUID: String]
        let overriddenRows: [ShowInventoryItem]
        let conflictingIDs: Set<UUID>
        let lookupRows: [ShowInventoryItem]

        nonisolated init(revision: Revision, inventory: [ShowInventoryItem], location: ShowInventoryLocation,
                         website: ShowInventoryExportWebsiteSnapshot?, overrides: [UUID: String]) {
            self.revision = revision
            self.overrides = overrides
            let report = ShowInventoryCSVExport(inventory: inventory, location: location, destination: revision.destination,
                website: website, resolvedSKUs: overrides)
            export = report
            websiteQuantity = report.hasWebsiteBaseline ? website?.seeds.reduce(0) { $0 + $1.quantity } : nil
            importedAt = website?.fetchedAt
            let affected = Set(report.issues.flatMap(\.rowIDs)).union(overrides.keys)
            let rows = inventory.filter { $0.quantity(in: location) > 0 && affected.contains($0.id) }
            issueRows = Dictionary(rows.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
            overriddenRows = rows.filter { overrides[$0.id] != nil }
            conflictingIDs = Set(report.issues.filter { $0.kind == .conflictingSKU || $0.kind == .ambiguousIdentity }.flatMap(\.rowIDs))
            let missing = Set(report.issues.filter { $0.kind == .unresolvedCard || $0.kind == .invalidSKU }.flatMap(\.rowIDs))
            lookupRows = rows.filter {
                missing.contains($0.id) && ShowInventoryCSVExport.storedSKU(for: $0.recountCard) == nil &&
                    ShowInventorySKUResolver.supportsLookup(for: $0)
            }
        }
    }

    private var importedSource: ImportedSource {
        ImportedSource(locationID: store.inventorySourceLocationID(in: location), snapshotID: store.lastInventorySnapshotID(in: location))
    }

    private var selectedDestination: CardShowInventoryLocation? {
        guard let destination = websiteLocations.destination(for: location),
              ShowInventoryCSVExport.isVerifiedDestination(destination, for: location),
              importedSource.locationID.map({ $0 == destination.id }) ?? true else { return nil }
        return destination
    }

    private var verifiedDestination: CardShowInventoryLocation? {
        guard let selectedDestination,
              websiteLocations.verifiedDestination(for: location) == selectedDestination else { return nil }
        return selectedDestination
    }

    private var destinationName: String { verifiedDestination?.name ?? "the selected TCGTracking inventory" }

    private var duplicateDestinationName: Bool {
        guard let verifiedDestination else { return false }
        return websiteLocations.hasDuplicateWebsiteName(verifiedDestination)
    }

    private var currentFreshCounts: FreshCounts? {
        guard !comparisonBlocked, let freshCounts, freshCounts.importedSource == importedSource,
              freshCounts.snapshot.location.id == verifiedDestination?.id else { return nil }
        return freshCounts
    }

    private var revision: Revision {
        Revision(stock: .init(store: store), importedSource: importedSource, destination: verifiedDestination,
                 freshCountsID: currentFreshCounts?.id, comparisonBlocked: comparisonBlocked,
                 resolution: resolutionRevision, loaded: store.isLoaded)
    }

    private var exportList: some View {
        List {
            Section {
                LabeledContent("Inventory", value: location.title)
                    .accessibilityIdentifier("showExport.physicalInventory")
                LabeledContent("TCGTracking destination", value: verifiedDestination?.name ?? "Name unverified")
                    .accessibilityIdentifier("showExport.websiteDestination")
            }
            if !store.isLoaded {
                Text(store.error ?? "Open your saved show inventory to prepare an export.")
                Button("Retry Loading") { store.reload() }
            } else if selectedDestination == nil {
                Text("Choose an included TCGTracking inventory in Settings to export this location.")
                    .accessibilityIdentifier("showExport.noDestination")
            } else if let review, review.revision == revision {
                if verifiedDestination == nil {
                    Text("Refresh Website Counts to verify the name of the selected TCGTracking inventory.")
                        .accessibilityIdentifier("showExport.unverifiedDestination")
                } else {
                    if duplicateDestinationName {
                        Text("More than one TCGTracking inventory has this name. Give the selected inventory a unique name on the website, then refresh the inventory list in Settings.")
                            .accessibilityIdentifier("showExport.duplicateDestination")
                    }
                    modeSection(review, mode: selectedMode(review))
                }
                let mode = selectedMode(review)
                totalsSection(review, mode: mode)
                websiteSection(review)
                if !review.export.issues.isEmpty { issueSection(review) }
                if !review.overrides.isEmpty { resolvedSection(review) }
                exportRowsSection(review.export, mode: mode)
            } else {
                ProgressView("Preparing inventory…")
            }
        }
        .navigationTitle("Export for TCGTracking")
        .navigationBarTitleDisplayMode(.inline)
        .safeAreaInset(edge: .bottom, spacing: 0) { fileActions }
    }

    private var observedExport: some View {
        exportList
        .task(id: revision) { await prepareReview() }
        .onDisappear {
            cancelWebsiteRefresh()
            resolvingTask?.cancel()
            resolver.cancel()
            fileTask?.cancel()
        }
        .onChange(of: scenePhase) { _, phase in
            if phase != .active { cancelWebsiteRefresh() }
        }
        .onChange(of: importedSource) { _, _ in
            cancelWebsiteRefresh()
            freshCounts = nil
            refreshFailure = nil
            needsSignIn = false
            comparisonBlocked = false
        }
        .onChange(of: selectedDestination?.id) { _, _ in
            cancelWebsiteRefresh()
            resolvingTask?.cancel()
            resolver.cancel()
            resolver = ShowInventorySKUResolver(location: location)
            resolutionRevision += 1
            freshCounts = nil
            refreshFailure = nil
            comparisonBlocked = false
        }
        .onChange(of: verifiedDestination) { _, _ in closeExportFiles() }
        .onChange(of: duplicateDestinationName) { _, duplicated in
            if duplicated { closeExportFiles() }
        }
    }

    var body: some View {
        observedExport
        .fullScreenCover(isPresented: $showingSignIn, onDismiss: {
            if scenePhase == .active { refreshWebsiteCounts() }
        }) {
            TCGTrackingConnectionView(continueTitle: "Return to Export") { showingSignIn = false }
        }
        .sheet(item: $editing) { row in
            ExportSKUEditor(item: row, sku: review?.overrides[row.id]) { input in
                let correction = review?.conflictingIDs.contains(row.id) == true || review?.overrides[row.id] != nil
                try resolver.setSKU(input, for: row, currentInventory: store.inventory, allowSavedSKUReplacement: correction)
                resolutionRevision += 1
                savedFilename = nil
            } onClear: {
                resolver.clearSKU(for: row)
                resolutionRevision += 1
                savedFilename = nil
            }
        }
        .sheet(isPresented: $sharing, onDismiss: cleanUpShare) {
            if let shareURL { ShareSheet(url: shareURL) }
        }
        .fileExporter(isPresented: $exporting, document: document, contentType: .commaSeparatedText,
                      defaultFilename: filename) { result in
            document = CSVDocument(text: "")
            switch result {
            case let .success(url): savedFilename = url.lastPathComponent
            case let .failure(failure):
                if (failure as? CocoaError)?.code != .userCancelled { error = failure.localizedDescription }
            }
        }
        .failureAlert($error)
    }

    private func selectedMode(_ review: Review) -> ShowInventoryCSVExport.Mode {
        review.export.hasWebsiteBaseline ? (chosenMode ?? .additionsOnly) : .allStock
    }

    private func prepareReview() async {
        guard store.isLoaded else { review = nil; return }
        let startingRevision = revision
        let book = store.book
        let scope = location
        let fresh = currentFreshCounts?.snapshot
        let overrides = resolver.skuOverrides(for: book.inventory)
        let result = await Task.detached(priority: .userInitiated) {
            let website = startingRevision.comparisonBlocked ? nil : (fresh ?? startingRevision.destination.flatMap {
                ShowInventoryExportWebsiteSnapshot.saved(in: book, for: scope, destination: $0)
            })
            return Review(revision: startingRevision, inventory: book.inventory, location: scope,
                website: website, overrides: overrides)
        }.value
        guard !Task.isCancelled, startingRevision == revision else { return }
        review = result
    }

    private func modeSection(_ review: Review, mode: ShowInventoryCSVExport.Mode) -> some View {
        Section {
            modeButton("Additions only", option: .additionsOnly, selected: mode)
                .disabled(!review.export.hasWebsiteBaseline)
                .accessibilityIdentifier("showExport.additionsOnly")
            modeButton("All available stock", option: .allStock, selected: mode)
                .accessibilityIdentifier("showExport.allStock")
        } header: {
            Text("Export mode")
        } footer: {
            VStack(alignment: .leading, spacing: 6) {
                if !review.export.hasWebsiteBaseline {
                    Text("Refresh Website Counts to compare with \(destinationName) before exporting additions.")
                }
                if mode == .additionsOnly {
                    Text("In TCGTracking, confirm \(destinationName), check the matches and quantities, then use Add once. Refresh Website Counts here after uploading to avoid adding the same copies again.")
                        .accessibilityIdentifier("showExport.importGuidance")
                } else {
                    Text("Use this file when \(destinationName) is new or empty. Confirm that destination and the matched quantities in TCGTracking, then use Add once. Adding this file to existing stock can duplicate cards.")
                        .accessibilityIdentifier("showExport.importGuidance")
                }
            }
        }
    }

    private func modeButton(_ title: String, option: ShowInventoryCSVExport.Mode,
                            selected: ShowInventoryCSVExport.Mode) -> some View {
        Button {
            chosenMode = option
            savedFilename = nil
        } label: {
            HStack {
                Text(title).foregroundStyle(.primary)
                Spacer()
                Image(systemName: selected == option ? "checkmark.circle.fill" : "circle")
                    .accessibilityHidden(true)
            }.contentShape(Rectangle())
        }
        .disabled(fileTask != nil || resolver.isResolving || websiteRequestID != nil)
        .accessibilityAddTraits(selected == option ? .isSelected : [])
    }

    private func totalsSection(_ review: Review, mode: ShowInventoryCSVExport.Mode) -> some View {
        Section("Export review · All games") {
            LabeledContent("Available cards", value: review.export.availableQuantity.formatted())
                .accessibilityIdentifier("showExport.available")
            LabeledContent("Copies in CSV", value: review.export.quantity(for: mode).formatted())
                .accessibilityIdentifier("showExport.copies")
            LabeledContent("Distinct SKUs", value: review.export.rows(for: mode).count.formatted())
                .accessibilityIdentifier("showExport.skus")
            if let pendingQuantity {
                Text(pendingQuantity > 0
                     ? "\(pendingQuantity.formatted()) unfinished scan copies are excluded until you finish the scan."
                     : "An unfinished scan is excluded until you finish it.")
                    .font(.footnote).foregroundStyle(.secondary)
                    .accessibilityIdentifier("showExport.draft")
            }
        }
    }

    private func websiteSection(_ review: Review) -> some View {
        Section {
            if let quantity = review.websiteQuantity {
                LabeledContent("Website copies", value: quantity.formatted())
                    .accessibilityIdentifier("showExport.websiteCopies")
            }
            if let fresh = currentFreshCounts?.snapshot {
                LabeledContent("Website counts checked", value: fresh.fetchedAt.formatted(date: .abbreviated, time: .shortened))
                    .accessibilityIdentifier("showExport.fetchedAt")
            } else if review.export.hasWebsiteBaseline {
                if let date = review.importedAt {
                    LabeledContent("Using saved import", value: date.formatted(date: .abbreviated, time: .shortened))
                        .accessibilityIdentifier("showExport.lastImport")
                } else { Text("Using counts from the saved import for \(destinationName).") }
            } else { Text("No complete website counts available.") }
            if websiteRequestID != nil {
                ProgressView("Reading \(destinationName) quantities…")
            } else {
                Button("Refresh Website Counts", systemImage: "arrow.clockwise") { refreshWebsiteCounts() }
                    .disabled(fileTask != nil || exporting || sharing || resolver.isResolving)
                    .accessibilityIdentifier("showExport.refreshWebsite")
            }
            if let refreshFailure {
                let retained = review.export.hasWebsiteBaseline
                    ? "The displayed comparison still uses the earlier counts." : "Additions are unavailable until a refresh succeeds."
                Text(refreshFailure + " " + retained)
                    .font(.footnote).foregroundStyle(.orange).accessibilityIdentifier("showExport.refreshFailure")
                if needsSignIn {
                    Button("Sign In to TCGTracking") { showingSignIn = true }
                        .accessibilityIdentifier("showExport.signIn")
                }
            }
        } header: {
            Text("Website counts")
        } footer: {
            Text("Refresh reads \(destinationName) without changing your local inventory.")
        }
    }

    private func refreshWebsiteCounts() {
        guard store.isLoaded, scenePhase == .active, websiteRequestID == nil, fileTask == nil,
              !resolver.isResolving, !exporting, !sharing, let destination = selectedDestination else { return }
        let source = importedSource
        let id = UUID()
        websiteRequestID = id
        needsSignIn = false
        refreshFailure = nil
        savedFilename = nil
        websiteTask = Task {
            defer {
                if websiteRequestID == id { websiteRequestID = nil; websiteTask = nil }
            }
            do {
                let snapshot = try await ShowInventoryExportWebsiteSnapshot.fetch(using: websiteProvider, locationID: destination.id)
                guard !Task.isCancelled, websiteRequestID == id, importedSource == source,
                      selectedDestination == destination else { return }
                if let active = snapshot.activeLocations { websiteLocations.updateNames(from: active) }
                websiteLocations.rememberName(snapshot.location, for: location)
                freshCounts = FreshCounts(id: id, importedSource: source, snapshot: snapshot)
                comparisonBlocked = false
            } catch {
                guard !Task.isCancelled, websiteRequestID == id, importedSource == source,
                      selectedDestination == destination else { return }
                let failure = error as? CardShowInventoryFailure
                needsSignIn = failure == .signInRequired || failure == .locationChanged
                switch failure {
                case .signInRequired: refreshFailure = "Sign in to TCGTracking to read the website counts."
                case .locationChanged:
                    comparisonBlocked = true
                    refreshFailure = "This TCGTracking account does not have the selected inventory ID. Check the signed-in account."
                case .locationNotFound:
                    comparisonBlocked = true
                    refreshFailure = "The selected inventory is no longer active in this TCGTracking account."
                case .ambiguousLocation:
                    comparisonBlocked = true
                    refreshFailure = "This account has more than one active location named \(destinationName). Give the intended location a unique name."
                default: refreshFailure = error.localizedDescription
                }
            }
        }
    }

    private func cancelWebsiteRefresh() {
        guard websiteRequestID != nil else { return }
        websiteRequestID = nil
        websiteTask?.cancel()
        websiteTask = nil
        websiteProvider.cancel()
        refreshFailure = "Website refresh was interrupted. Try again when you are ready."
    }

    private func issueSection(_ review: Review) -> some View {
        Section {
            if !review.lookupRows.isEmpty {
                if resolver.isResolving {
                    ProgressView(value: Double(resolver.attemptedCount), total: Double(max(1, resolver.totalCount))) {
                        Text("Checking SKUs · \(resolver.attemptedCount) of \(resolver.totalCount)")
                    }
                    Button("Stop Lookup") { resolver.cancel() }
                } else {
                    Button("Look Up Missing SKUs", systemImage: "magnifyingglass") {
                        guard resolvingTask == nil else { return }
                        resolvingTask = Task {
                            defer { resolvingTask = nil }
                            await resolver.resolveMissing(in: review.lookupRows, currentInventory: { store.inventory })
                            guard !Task.isCancelled else { return }
                            resolutionRevision += 1
                            savedFilename = nil
                        }
                    }.disabled(resolvingTask != nil || websiteRequestID != nil).accessibilityIdentifier("showExport.resolve")
                }
                if let message = resolver.message {
                    Text(message).font(.footnote).foregroundStyle(.secondary)
                }
            }
            ForEach(review.export.issues) { issue in
                VStack(alignment: .leading, spacing: 6) {
                    Text(issue.message).font(.subheadline)
                    ForEach(issue.rowIDs, id: \.self) { id in
                        if let row = review.issueRows[id] {
                            if [.unresolvedCard, .invalidSKU, .ambiguousIdentity, .conflictingSKU].contains(issue.kind) {
                                Button { editing = row } label: {
                                    HStack {
                                        cardLabel(row.recountCard)
                                        Spacer()
                                        Text("Enter SKU").font(.caption)
                                    }
                                }.buttonStyle(.borderless).disabled(resolver.isResolving || websiteRequestID != nil)
                                    .accessibilityIdentifier("showExport.editSKU." + id.uuidString)
                            } else {
                                cardLabel(row.recountCard)
                            }
                        }
                    }
                }
            }
        } header: {
            Text("Resolve before exporting")
        } footer: {
            Text("SKU corrections apply to this export. Match the exact card, printing, condition and language.")
        }
    }

    private func resolvedSection(_ review: Review) -> some View {
        Section {
            DisclosureGroup("SKUs supplied for this export (\(review.overrides.count))") {
                ForEach(review.overriddenRows) { row in
                    if let sku = review.overrides[row.id] {
                        Button { editing = row } label: {
                            LabeledContent(row.recountCard.name, value: sku)
                        }.disabled(resolver.isResolving || websiteRequestID != nil)
                    }
                }
            }
        }
    }

    @ViewBuilder private func exportRowsSection(_ export: ShowInventoryCSVExport, mode: ShowInventoryCSVExport.Mode) -> some View {
        let rows = export.rows(for: mode)
        if !rows.isEmpty {
            Section("Cards in CSV") {
                ForEach(rows, id: \.skuID) { row in
                    HStack(alignment: .top) {
                        VStack(alignment: .leading, spacing: 3) {
                            cardLabel(row.card)
                            Text("SKU \(row.skuID)").font(.caption).foregroundStyle(.secondary)
                        }
                        Spacer()
                        Text("×\(row.quantity.formatted())").monospacedDigit()
                            .accessibilityLabel("Quantity \(row.quantity)")
                    }.accessibilityElement(children: .combine)
                }
            }
        } else if export.issues.isEmpty {
            Text(export.availableQuantity == 0 ? "There are no available cards to export."
                 : "No quantities exceed the website counts for \(destinationName).")
                .foregroundStyle(.secondary)
        }
    }

    private var fileActions: some View {
        VStack(spacing: 6) {
            if let savedFilename {
                Text("Saved \(savedFilename)").font(.footnote).foregroundStyle(.secondary)
            }
            HStack {
                Button { prepareFile(share: false) } label: {
                    Label("Save to Files", systemImage: "folder").frame(maxWidth: .infinity, minHeight: 36)
                }.buttonStyle(.borderedProminent).accessibilityIdentifier("showExport.save")
                Button { prepareFile(share: true) } label: {
                    Label("Share CSV", systemImage: "square.and.arrow.up").frame(maxWidth: .infinity, minHeight: 36)
                }.buttonStyle(.bordered).accessibilityIdentifier("showExport.share")
            }
            .disabled(!readyForFile)
        }
        .padding(.horizontal).padding(.vertical, 8).background(.bar)
    }

    private var readyForFile: Bool {
        guard let review, review.revision == revision, !store.isSaving, !resolver.isResolving,
              verifiedDestination != nil, !duplicateDestinationName, !comparisonBlocked, fileTask == nil, websiteRequestID == nil,
              !exporting, shareURL == nil else { return false }
        return review.export.issues.isEmpty && !review.export.rows(for: selectedMode(review)).isEmpty
    }

    private func prepareFile(share: Bool) {
        guard readyForFile, let review, let destination = verifiedDestination else { return }
        let mode = selectedMode(review)
        let modeName = mode == .additionsOnly ? "Additions" : "All-Stock"
        let name = "\(inventoryFileStem(destination.name))-\(destination.id)-\(modeName).csv"
        savedFilename = nil
        fileTask = Task {
            defer { fileTask = nil }
            do {
                let csv = try await Task.detached(priority: .userInitiated) { try review.export.csv(for: mode) }.value
                guard !Task.isCancelled else { return }
                guard revision == review.revision, mode == selectedMode(review), !duplicateDestinationName else {
                    error = "Inventory changed while preparing the file. Review the updated quantities and try again."
                    return
                }
                if share {
                    let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
                    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
                    let url = directory.appendingPathComponent(name)
                    do { try Data(csv.utf8).write(to: url, options: .atomic) }
                    catch { try? FileManager.default.removeItem(at: directory); throw error }
                    shareURL = url
                    sharing = true
                } else {
                    filename = name
                    document = CSVDocument(text: csv)
                    exporting = true
                }
            } catch {
                self.error = error.localizedDescription
            }
        }
    }

    private func cleanUpShare() {
        if let shareURL { try? FileManager.default.removeItem(at: shareURL.deletingLastPathComponent()) }
        shareURL = nil
    }

    private func closeExportFiles() {
        fileTask?.cancel()
        exporting = false; document = CSVDocument(text: "")
        sharing = false; cleanUpShare()
        editing = nil
        savedFilename = nil
    }
}

@MainActor private struct PhysicalInventoryExportView: View {
    let store: ShowBudgetStore
    let location: ShowInventoryLocation
    let pendingQuantity: Int?
    let websiteLocations: ShowWebsiteLocations
    @State private var document = CSVDocument(text: "")
    @State private var exporting = false
    @State private var fileTask: Task<Void, Never>?
    @State private var shareURL: URL?
    @State private var sharing = false
    @State private var error: String?

    private var enabled: Bool { websiteLocations.availableLocations.contains(location) }
    private var inventoryName: String { websiteLocations.destination(for: location)?.name ?? location.title }
    private var fileName: String { "\(inventoryFileStem(inventoryName))-Inventory.csv" }

    var body: some View {
        let inventory = store.inventory(in: location).filter { $0.quantity > 0 }
        List {
            if !store.isLoaded {
                Section {
                    Text(store.error ?? "Open your saved show inventory to prepare an export.")
                    Button("Retry Loading") { store.reload() }
                }
            } else {
                Section {
                    LabeledContent("Inventory", value: inventoryName)
                        .accessibilityIdentifier("showExport.physicalInventory")
                    LabeledContent("Copies in CSV", value: inventory.reduce(0) { $0 + $1.quantity }.formatted())
                        .accessibilityIdentifier("showExport.copies")
                    if let pendingQuantity, pendingQuantity > 0 {
                        Text("\(pendingQuantity.formatted()) unfinished scan copies are excluded until you finish the scan.")
                            .accessibilityIdentifier("showExport.draft")
                    }
                } footer: {
                    if enabled {
                        Text("This stock list includes all games and sources in \(inventoryName). Use Export for TCGTracking for a website import file.")
                    } else {
                        Text("Include this inventory in Settings to export its stock.")
                    }
                }
                Section("Cards in CSV") {
                    ForEach(inventory) { item in
                        LabeledContent {
                            Text(item.quantity.formatted()).monospacedDigit()
                        } label: {
                            cardLabel(item.recountCard)
                        }
                    }
                }
            }
        }
        .navigationTitle("Export \(inventoryName)")
        .navigationBarTitleDisplayMode(.inline)
        .safeAreaInset(edge: .bottom, spacing: 0) {
            HStack {
                Button { prepareFile(share: false) } label: {
                    Label("Save to Files", systemImage: "folder").frame(maxWidth: .infinity, minHeight: 36)
                }.buttonStyle(.borderedProminent).accessibilityIdentifier("showExport.save")
                Button { prepareFile(share: true) } label: {
                    Label("Share CSV", systemImage: "square.and.arrow.up").frame(maxWidth: .infinity, minHeight: 36)
                }.buttonStyle(.bordered).accessibilityIdentifier("showExport.share")
            }
            .disabled(!enabled || !store.isLoaded || store.isSaving || inventory.isEmpty || fileTask != nil || exporting || sharing)
            .padding().background(.bar)
        }
        .sheet(isPresented: $sharing, onDismiss: cleanUpShare) {
            if let shareURL { ShareSheet(url: shareURL) }
        }
        .fileExporter(isPresented: $exporting, document: document, contentType: .commaSeparatedText, defaultFilename: fileName) { result in
            document = CSVDocument(text: "")
            if case .failure(let failure) = result, (failure as? CocoaError)?.code != .userCancelled {
                error = failure.localizedDescription
            }
        }
        .onDisappear { fileTask?.cancel() }
        .onChange(of: enabled) { _, active in
            guard !active else { return }
            fileTask?.cancel()
            exporting = false; document = CSVDocument(text: "")
            sharing = false; cleanUpShare()
        }
        .failureAlert($error)
    }

    private func prepareFile(share: Bool) {
        guard enabled, store.isLoaded, !store.isSaving, fileTask == nil, !exporting, !sharing else { return }
        let snapshot = store.inventory
        let location = self.location
        fileTask = Task {
            defer { fileTask = nil }
            do {
                let csv = await Task.detached(priority: .userInitiated) {
                    let export = PhysicalInventoryCSVExport(inventory: snapshot, location: location)
                    return export.rows.isEmpty ? nil : export.csv
                }.value
                guard !Task.isCancelled else { return }
                guard enabled, store.isLoaded, store.inventory == snapshot, let csv else {
                    error = "Available stock changed. Review the current quantities and try again."
                    return
                }
                if share {
                    let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
                    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
                    let url = directory.appendingPathComponent(fileName)
                    do { try Data(csv.utf8).write(to: url, options: .atomic) }
                    catch { try? FileManager.default.removeItem(at: directory); throw error }
                    shareURL = url
                    sharing = true
                } else {
                    document = CSVDocument(text: csv)
                    exporting = true
                }
            } catch {
                self.error = error.localizedDescription
            }
        }
    }

    private func cleanUpShare() {
        if let shareURL { try? FileManager.default.removeItem(at: shareURL.deletingLastPathComponent()) }
        shareURL = nil
    }
}

private func inventoryFileStem(_ name: String) -> String {
    let safe = name.split(whereSeparator: { !$0.isLetter && !$0.isNumber }).joined(separator: "-")
    return safe.isEmpty ? "Inventory" : String(safe.prefix(60))
}

private func cardLabel(_ card: CardCandidate) -> some View {
    VStack(alignment: .leading, spacing: 3) {
        Text(card.name).font(.subheadline.weight(.semibold))
        Text([card.identity.game, card.set, card.number.isEmpty ? "" : "#" + card.number, card.identity.printing,
              card.identity.condition, card.identity.language].filter { !$0.isEmpty }.joined(separator: " · "))
            .font(.caption).foregroundStyle(.secondary)
    }
}

@MainActor private struct ExportSKUEditor: View {
    let item: ShowInventoryItem
    let onSave: (String) throws -> Void
    let onClear: () -> Void
    let hasOverride: Bool
    @Environment(\.dismiss) private var dismiss
    @State private var input: String
    @State private var error: String?

    init(item: ShowInventoryItem, sku: String?, onSave: @escaping (String) throws -> Void, onClear: @escaping () -> Void) {
        self.item = item
        hasOverride = sku != nil
        _input = State(initialValue: sku ?? "")
        self.onSave = onSave
        self.onClear = onClear
    }

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    cardLabel(item.recountCard)
                    if let savedSKU = ShowInventoryCSVExport.storedSKU(for: item.recountCard) {
                        LabeledContent("Saved TCGplayer SKU", value: savedSKU)
                    }
                }
                Section {
                    TextField("TCGPlayer SKU", text: $input)
                        .keyboardType(.numberPad)
                        .accessibilityIdentifier("showExport.skuInput")
                } footer: {
                    Text("Enter the numeric TCGPlayer SKU for this exact variant. A product ID identifies the card across variants.")
                }
                if hasOverride {
                    Button("Remove Export Correction") { onClear(); dismiss() }
                }
            }
            .navigationTitle("SKU for this export").navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Apply") {
                        do { try onSave(input); dismiss() }
                        catch { self.error = error.localizedDescription }
                    }.disabled(input.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                        .accessibilityIdentifier("showExport.applySKU")
                }
            }
            .failureAlert($error)
        }
    }
}
