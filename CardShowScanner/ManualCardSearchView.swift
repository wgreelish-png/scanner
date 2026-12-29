import SwiftUI
import SwiftData

private struct ManualSearchSelection: Identifiable, Hashable {
    let id = UUID()
    let card: CardCandidate
}

struct ManualCardInventoryDestination {
    let name: String
    let add: @MainActor (CardCandidate, Int) throws -> Void
}

struct ManualCardSearchView: View {
    let list: CardList?
    let allowsGameChange: Bool
    let draft: ScanBatchDraft?
    let focusSearchOnAppear: Bool
    private let pricing: any MarketPricing
    private let usesIsolatedDraft: Bool
    private let initialCondition: String
    private let rescanConditions: (@MainActor (CardCandidate) -> [RescanConditionOption])?
    private let inventoryLocation: ShowInventoryLocation?
    private let inventoryDestination: ManualCardInventoryDestination?
    private let pageScanDate: Date?
    private let placement: BinderPlacement?
    private let initialQuery: String
    @State private var startedSearch = false
    @Environment(\.dismiss) private var dismiss
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    @State private var model: ManualCardSearchModel
    @State private var selection: ManualSearchSelection?
    @State private var didAddCard = false
    @State private var isVisible = false
    @State private var showingFilters = false
    @FocusState private var focusedField: SearchField?
    private enum SearchField: Hashable { case query, set, number }
    init(list: CardList?, game: String, allowsGameChange: Bool, draft: ScanBatchDraft? = nil,
         focusSearchOnAppear: Bool = false,
         catalog: any CardCatalogSearching = CachedCardCatalog.shared,
         pricing: any MarketPricing = StandardMarketPricing(),
         usesIsolatedDraft: Bool = false, initialCondition: String = "Near Mint",
         inventoryLocation: ShowInventoryLocation? = nil,
         inventoryDestination: ManualCardInventoryDestination? = nil, pageScanDate: Date? = nil,
         placement: BinderPlacement? = nil, initialQuery: String = "",
         rescanConditions: (@MainActor (CardCandidate) -> [RescanConditionOption])? = nil) {
        self.list = list; self.allowsGameChange = allowsGameChange; self.draft = draft
        self.focusSearchOnAppear = focusSearchOnAppear
        self.pricing = pricing
        self.usesIsolatedDraft = usesIsolatedDraft
        self.initialCondition = initialCondition
        self.rescanConditions = rescanConditions
        self.inventoryLocation = inventoryLocation
        self.inventoryDestination = inventoryDestination
        self.pageScanDate = pageScanDate
        self.placement = placement
        self.initialQuery = initialQuery
        _model = State(initialValue: ManualCardSearchModel(game: TCGGameRegistry.scannerKey(for: game) != nil ? game : "Pokémon", catalog: catalog))
    }
    private var activityState: DiagnosticActivityState {
        .init(selectedCount: model.results.count, canProceed: !model.isSearching && !model.results.isEmpty,
              blockReason: model.isSearching ? .preparing : (model.error != nil ? .unavailable : (model.results.isEmpty ? .noSelection : .ready)),
              cardCount: (draft?.list ?? list)?.quantity ?? 0,
              searchHasText: model.hasCriteria)
    }
    var body: some View {
        NavigationStack {
            List {
                Section {
                    if allowsGameChange && (list?.cards.isEmpty ?? true) {
                        Picker("Game", selection: Binding(get: { model.game }, set: { model.changeGame($0) })) {
                            ForEach(CatalogOptions.games(including: model.game), id: \.self) { Text($0) }
                        }
                    }
                    TextField("Name, card number or set", text: Binding(get: { model.query }, set: { model.updateQuery($0) }))
                        .textInputAutocapitalization(.never).autocorrectionDisabled()
                        .focused($focusedField, equals: .query)
                        .accessibilityIdentifier("catalog.query")
                    Text("Search saved \(model.game) cards. Add a number or set to narrow the five closest matches.")
                        .font(.caption).foregroundStyle(.secondary)
                    DisclosureGroup("Set & number filters", isExpanded: $showingFilters) {
                        TextField("Set name or abbreviation", text: Binding(get: { model.filters.set }, set: model.updateSetFilter))
                            .textInputAutocapitalization(.never).autocorrectionDisabled()
                            .focused($focusedField, equals: .set)
                            .accessibilityIdentifier("catalog.setFilter")
                        TextField("Collector number", text: Binding(get: { model.filters.number }, set: model.updateNumberFilter))
                            .textInputAutocapitalization(.never).autocorrectionDisabled()
                            .focused($focusedField, equals: .number)
                            .accessibilityIdentifier("catalog.numberFilter")
                        if !model.filters.isEmpty {
                            Button("Clear Filters") { model.clearFilters() }
                                .accessibilityIdentifier("catalog.clearFilters")
                        }
                    }.accessibilityIdentifier("catalog.filters")
                }
                if model.isSearching {
                    ProgressView(model.hasCriteria ? "Searching…" : "Opening saved catalog…")
                }
                if let error = model.error {
                    Section {
                        Text(error).foregroundStyle(.secondary)
                        Button("Retry Search") {
                            DiagnosticLog.shared.activity(.action, screen: .manualSearch, action: .retrySearch, state: activityState)
                            model.load()
                        }.disabled(model.isSearching)
                    }
                } else if !model.isSearching && model.hasCriteria && model.results.isEmpty {
                    ContentUnavailableView("No matches", systemImage: "magnifyingglass", description: Text("Try the card name, its number, or its set."))
                }
                if !model.results.isEmpty {
                    Section("Closest matches") {
                        LazyVGrid(columns: Array(repeating: GridItem(.flexible(), spacing: 12, alignment: .top), count: dynamicTypeSize.isAccessibilitySize ? 1 : 2), spacing: 16) {
                            ForEach(model.results) { card in
                                Button {
                                    guard selection == nil else { return }
                                    DiagnosticLog.shared.activity(.action, screen: .manualSearch, action: .selectCard, state: activityState)
                                    focusedField = nil
                                    model.suspendForSelection()
                                    selection = ManualSearchSelection(card: card)
                                } label: { CatalogSearchTile(card: card) }
                                    .buttonStyle(.plain).disabled(model.isSearching).accessibilityIdentifier("catalog.result." + card.identity.productID)
                            }
                        }
                    }
                }
            }.navigationTitle("Search & Add").navigationBarTitleDisplayMode(.inline)
                .quickFeedback(.scan, screen: "Search & Add")
                .scrollDismissesKeyboard(.interactively)
                .toolbar {
                    ToolbarItem(placement: .cancellationAction) {
                        Button("Done") {
                            DiagnosticLog.shared.activity(.action, screen: .manualSearch, action: .close, state: activityState)
                            closeSearch()
                        }
                    }
                    ToolbarItemGroup(placement: .keyboard) {
                        Spacer()
                        Button("Done") { focusedField = nil }
                            .fixedSize().frame(minWidth: 64, minHeight: 44)
                            .accessibilityIdentifier("catalog.keyboardDone")
                    }
                }
                .navigationDestination(item: $selection) { selected in
                    ManualCardConfirmationView(card: selected.card, list: list, draft: draft, pricing: pricing,
                        usesIsolatedDraft: usesIsolatedDraft, initialCondition: initialCondition, inventoryLocation: inventoryLocation,
                        inventoryDestination: inventoryDestination, pageScanDate: pageScanDate, placement: placement, rescanConditions: rescanConditions,
                        onBack: { selection = nil }) { _ in
                            didAddCard = true; focusedField = nil; closeSearch()
                        }
                }
        }
        .onAppear {
            isVisible = true
            DiagnosticLog.shared.activity(.screen, screen: .manualSearch, state: activityState)
        }
        .onChange(of: activityState) { _, state in
            guard isVisible, selection == nil else { return }
            DiagnosticLog.shared.activity(.state, screen: .manualSearch, state: state)
        }
        .onChange(of: selection?.id) { previous, current in
            guard previous != nil, current == nil, !didAddCard, isVisible else { return }
            model.resumeAfterSelection()
            DiagnosticLog.shared.activity(.screen, screen: .manualSearch, state: activityState)
        }
        .task {
            if !startedSearch && !initialQuery.isEmpty { model.updateQuery(initialQuery) }
            else { model.load() }
            startedSearch = true
        }
        .task(id: selection?.id) {
            guard focusSearchOnAppear, selection == nil else { return }
            do { try await Task.sleep(for: .milliseconds(350)) } catch { return }
            guard isVisible, selection == nil, focusedField == nil, !Task.isCancelled else { return }
            focusedField = .query
        }
        .onDisappear {
            DiagnosticLog.shared.activity(.exit, screen: .manualSearch, state: activityState)
            isVisible = false; focusedField = nil; model.cancel()
        }
    }

    private func closeSearch() {
        isVisible = false; focusedField = nil; model.cancel()
        dismiss()
    }
}

private struct CatalogSearchTile: View {
    let card: CardCandidate
    var body: some View {
        VStack(alignment: .leading, spacing: 7) {
            CardImageView(url: card.imageURL, context: .thumbnail) { phase in
                if let image = phase.image { image.resizable().scaledToFit() }
                else { Image(systemName: "rectangle.portrait").resizable().scaledToFit().padding(24).foregroundStyle(.secondary) }
            }.frame(maxWidth: .infinity).aspectRatio(5.0 / 7.0, contentMode: .fit)
                .background(.quaternary).clipShape(RoundedRectangle(cornerRadius: 10)).accessibilityHidden(true)
            Text(card.name).font(.headline).foregroundStyle(.primary)
            Text(card.set).font(.caption).foregroundStyle(.secondary)
            Text(card.number).font(.caption.bold()).foregroundStyle(.secondary)
        }.frame(maxWidth: .infinity, alignment: .topLeading).contentShape(Rectangle())
    }
}

private struct CatalogCardPreview: View {
    let card: CardCandidate
    var body: some View {
        HStack(alignment: .top, spacing: 14) {
            CardImageView(url: card.imageURL, context: .detail) { phase in
                if let image = phase.image { image.resizable().scaledToFit() }
                else { Image(systemName: "rectangle.portrait").resizable().scaledToFit().padding(16).foregroundStyle(.secondary) }
            }.frame(width: 76, height: 106).background(.quaternary).clipShape(RoundedRectangle(cornerRadius: 8)).accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 6) {
                Text(card.name).font(.headline).foregroundStyle(.primary)
                Text(card.set).font(.subheadline).foregroundStyle(.secondary)
                Text(card.number).font(.subheadline).foregroundStyle(.secondary)
            }.frame(maxWidth: .infinity, alignment: .leading)
        }.padding(.vertical, 4).contentShape(Rectangle())
    }
}

private struct ManualCardConfirmationView: View {
    let list: CardList?
    let draft: ScanBatchDraft?
    let onAdded: (CardCandidate) -> Void
    let onBack: () -> Void
    let usesIsolatedDraft: Bool
    let inventoryLocation: ShowInventoryLocation?
    let inventoryDestination: ManualCardInventoryDestination?
    let binderSlot: Int?
    @Environment(\.modelContext) private var context
    @State private var model: ManualCardAddModel
    @State private var hasRequestedPrice = false
    @State private var quantityText = "1"
    @FocusState private var quantityFocused: Bool
    init(card: CardCandidate, list: CardList?, draft: ScanBatchDraft?, pricing: any MarketPricing,
         usesIsolatedDraft: Bool, initialCondition: String, inventoryLocation: ShowInventoryLocation?,
         inventoryDestination: ManualCardInventoryDestination?, pageScanDate: Date?, placement: BinderPlacement?,
         rescanConditions: (@MainActor (CardCandidate) -> [RescanConditionOption])?,
         onBack: @escaping () -> Void, onAdded: @escaping (CardCandidate) -> Void) {
        self.list = list; self.draft = draft; self.onAdded = onAdded; self.onBack = onBack
        self.usesIsolatedDraft = usesIsolatedDraft
        self.inventoryLocation = inventoryLocation
        self.inventoryDestination = inventoryDestination
        self.binderSlot = placement?.position.slot
        _model = State(initialValue: ManualCardAddModel(card: card, pricing: pricing, initialCondition: initialCondition,
                                                       rescanConditions: rescanConditions, saveCard: SessionService.scannerSave(at: pageScanDate, placement: placement)))
    }
    private var validPrinting: Bool {
        model.pricing.card.printings.isEmpty || model.pricing.card.printings.contains(model.pricing.card.identity.printing)
    }

    private var quantity: Int? {
        guard let quantity = Int(quantityText), (1...ShowBudgetBook.maximumQuantity).contains(quantity) else { return nil }
        return quantity
    }

    private var canAdd: Bool {
        hasRequestedPrice && !model.needsConditionChoice && !model.isSaving && !model.isSaved && !model.pricing.priceLoading && validPrinting &&
            (inventoryDestination == nil || quantity != nil)
    }

    private var activityState: DiagnosticActivityState {
        .init(isPreparing: model.isSaving,
              canProceed: canAdd,
              blockReason: model.isSaving ? .saving : (!hasRequestedPrice || model.pricing.priceLoading ? .preparing
                  : (!validPrinting || model.needsConditionChoice ? .invalidInput : (model.isSaved ? .unavailable : .ready))),
              cardCount: (draft?.list ?? list)?.quantity ?? 0)
    }
    var body: some View {
            Form {
                Section { CatalogCardPreview(card: model.pricing.card) }
                Section("Printing & condition") {
                    Picker("Type / printing", selection: Binding(get: { model.pricing.card.identity.printing }, set: { printing in
                        DiagnosticLog.shared.activity(.action, screen: .manualConfirmation, action: .changePrinting, state: activityState)
                        model.changePrinting(printing)
                    })) {
                        ForEach(Array(Set(model.pricing.card.printings + [model.pricing.card.identity.printing])).sorted(), id: \.self) { Text($0) }
                    }.pickerStyle(.menu)
                    if !validPrinting { Text("Choose a printing returned for this card.").foregroundStyle(.orange) }
                    if !model.needsConditionChoice {
                        Picker("Condition", selection: Binding(get: { model.pricing.card.identity.condition }, set: chooseCondition)) {
                            ForEach(CatalogOptions.conditions, id: \.self) { Text($0) }
                        }.accessibilityIdentifier("catalog.confirmCondition")
                        if let match = model.rescanOptions.first {
                            Text("Using the saved condition for this printing. \(match.quantity) remaining.")
                                .font(.caption).foregroundStyle(.secondary)
                        }
                        marketDetails
                    }
                }.disabled(model.isSaving || model.isSaved)
                if model.needsConditionChoice {
                    Section("Choose this copy’s condition") {
                        RescanConditionChoices(options: model.rescanOptions, identifier: "manual.conditionChoice", onChoose: chooseCondition)
                    }.disabled(model.isSaving || model.isSaved)
                }
                if let error = model.error { Section { Text(error).foregroundStyle(.red) } }
                addActions
            }.navigationTitle("Confirm Card").navigationBarTitleDisplayMode(.inline)
                .quickFeedback(.scan, screen: "Confirm Card")
                .navigationBarBackButtonHidden(true)
                .toolbar {
                    ToolbarItem(placement: .cancellationAction) {
                        Button("Cancel") {
                            DiagnosticLog.shared.activity(.action, screen: .manualConfirmation, action: .cancel, state: activityState)
                            onBack()
                        }.disabled(model.isSaving)
                    }
                    if inventoryDestination != nil {
                        ToolbarItemGroup(placement: .keyboard) {
                            Spacer()
                            Button("Done") { quantityFocused = false }
                                .accessibilityIdentifier("catalog.quantityDone")
                        }
                    }
                }
                .onAppear { DiagnosticLog.shared.activity(.screen, screen: .manualConfirmation, state: activityState) }
                .onChange(of: activityState) { _, state in
                    DiagnosticLog.shared.activity(.state, screen: .manualConfirmation, state: state)
                }
                .task {
                    guard !hasRequestedPrice else { return }
                    hasRequestedPrice = true; model.loadInitialPrice()
                }
                .onDisappear {
                    DiagnosticLog.shared.activity(.exit, screen: .manualConfirmation, state: activityState)
                    model.pricing.cancelLookup()
                }
                .confirmationDialog("Finish the other active session?", isPresented: $model.needsSessionSwitch) {
                    Button("Finish & Add to This List") { add(finishingOtherSession: true) }
                    Button("Cancel", role: .cancel) {}
                } message: { Text("Its list and saved offers will be kept. This card will be added to \(list?.name ?? "this list").") }
    }

    @ViewBuilder private var marketDetails: some View {
        LabeledContent("Market value", value: model.pricing.priceLoading ? "Checking…" : (model.pricing.card.marketPrice?.money ?? "Price unavailable"))
        if let metadata = model.pricing.card.marketPriceMetadata {
            Text(metadata.summary).font(.caption).foregroundStyle(.secondary)
        }
        if let message = model.pricing.priceMessage { Text(message).font(.caption).foregroundStyle(.secondary) }
        Button("Retry Market Price") {
            DiagnosticLog.shared.activity(.action, screen: .manualConfirmation, action: .retryPrice, state: activityState)
            model.pricing.refreshPrice()
        }.disabled(model.pricing.priceLoading)
        Text("Recent quotes are cached. You can add this card unpriced when a quote is unavailable.").font(.caption).foregroundStyle(.secondary)
    }

    private var addActions: some View {
        Section {
            if let inventoryDestination {
                LabeledContent("Inventory destination", value: inventoryDestination.name)
                    .accessibilityIdentifier("catalog.inventoryLocation")
                TextField("Copies", text: $quantityText)
                    .keyboardType(.numberPad).focused($quantityFocused)
                    .accessibilityIdentifier("catalog.inventoryQuantity")
                if quantity == nil {
                    Text("Enter a whole number of copies greater than zero.").font(.caption).foregroundStyle(.secondary)
                }
                Button("Add to Inventory", systemImage: "plus.circle.fill") { add() }
                    .disabled(!canAdd).accessibilityIdentifier("catalog.confirmInventoryAdd")
            } else {
                if let inventoryLocation {
                    LabeledContent("Inventory destination", value: inventoryLocation.title)
                        .accessibilityIdentifier("catalog.inventoryLocation")
                }
                Button("Add to List", systemImage: "plus.circle.fill") { add() }
                    .disabled(!canAdd).accessibilityIdentifier("catalog.confirmAdd")
                if let binderSlot {
                    Text("Adds one card to pocket \(binderSlot) in page order.").font(.caption).foregroundStyle(.secondary)
                } else {
                    Text("Adds one physical card as a new row at the end of this list.").font(.caption).foregroundStyle(.secondary)
                }
            }
        }
    }
    private func chooseCondition(_ condition: String) {
        DiagnosticLog.shared.activity(.action, screen: .manualConfirmation, action: .changeCondition, state: activityState)
        model.chooseCondition(condition)
    }
    private func add(finishingOtherSession: Bool = false) {
        guard canAdd else { return }
        DiagnosticLog.shared.activity(.action, screen: .manualConfirmation, action: .addCard, state: activityState)
        let added: Bool
        if let inventoryDestination, let quantity {
            added = model.addToInventory(quantity: quantity, save: inventoryDestination.add)
        } else if let list {
            added = model.add(to: list, context: context, finishingOtherSession: finishingOtherSession, draft: draft,
                              usesIsolatedDraft: usesIsolatedDraft, inventoryLocation: inventoryLocation)
        } else { return }
        if added {
            DiagnosticLog.shared.activity(.outcome, screen: .manualConfirmation, action: .addSucceeded, state: activityState)
            onAdded(model.pricing.card)
        } else if model.error != nil {
            DiagnosticLog.shared.activity(.outcome, screen: .manualConfirmation, action: .addFailed, state: activityState)
        }
    }
}
