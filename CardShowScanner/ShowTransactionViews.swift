import SwiftUI
import SwiftData
import UIKit

/// A transaction is confirmed once, using one stable command identity. The
/// selected scan list is a snapshot; recording never edits its rows or prices.
@MainActor struct ShowTransactionForm: View {
    @Environment(\.dismiss) private var dismiss
    @Environment(\.modelContext) private var context
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    @Query(sort: \CardList.createdAt, order: .reverse) private var lists: [CardList]
    @State private var store: ShowBudgetStore
    @State private var kind: ShowTransactionKind
    @State private var incomingListID: UUID?
    @State private var lastIncomingID: UUID?
    @State private var showID: UUID?
    @State private var location: ShowInventoryLocation
    @State private var draftID = UUID()
    @State private var incoming: [ShowIncomingCard] = []
    @State private var capturedList: ShowTransactionListService.IncomingSnapshot?
    @State private var cart: ShowTransactionCart
    @State private var saleAgreement: [ShowInventorySelectionKey: Int]?
    @State private var tradeAgreement: [ShowInventorySelectionKey: Int]?
    @State private var purchaseCash = ""
    @State private var incomingValue = ""
    @State private var outgoingValue = ""
    @State private var saleReceived = ""
    @State private var offerCash = ""
    @State private var incomingValueEdited = false
    @State private var outgoingValueEdited = false
    @State private var makeEven = false
    @State private var note = ""
    @State private var selectingInventory = false
    @State private var editingIncomingList = false
    @State private var incomingDetailsExpanded = false
    @State private var outgoingDetailsExpanded = false
    @State private var editingCashAmount = false
    @State private var editingIncomingCost: ShowIncomingCard?
    @State private var incomingCostsExpanded = false
    @State private var incomingEditMessage: String?
    @State private var saleReceivedEdited = true
    @State private var error: String?
    @State private var isRecording = false
    @State private var didPrepare = false
    @State private var tagApprovals = TagApprovalStore.shared
    @FocusState private var focused: MoneyField?
    private let initialInventoryID: UUID?
    private let confirmingSelection: Bool
    private let isPickedCheckout: Bool
    private let sourceID: ShowInventorySource.ID?
    private let onPickedSelectionChanged: ([ShowInventorySelectionKey: Int]) -> Void
    private let initialLocation: ShowInventoryLocation?
    private let contextualList: Bool
    private let offerContext: ShowTransactionOfferContext?
    private let onRecorded: (UUID) -> Void

    private enum MoneyField: Hashable { case incoming, outgoing, note }

    init(store: ShowBudgetStore? = nil, initialKind: ShowTransactionKind = .sale,
         initialListID: UUID? = nil, initialInventoryID: UUID? = nil,
         confirmingSelection: Bool = false,
         inventoryLocation: ShowInventoryLocation? = nil,
         offerContext: ShowTransactionOfferContext? = nil,
         pickedQuantities: [ShowInventorySelectionKey: Int]? = nil, sourceID: ShowInventorySource.ID? = nil,
         expectedStockVersions: [ShowInventorySelectionKey: Int]? = nil,
         onPickedSelectionChanged: @escaping ([ShowInventorySelectionKey: Int]) -> Void = { _ in },
         onRecorded: @escaping (UUID) -> Void = { _ in }) {
        let store = store ?? .shared
        _store = State(initialValue: store)
        _kind = State(initialValue: offerContext?.kind ?? initialKind)
        _incomingListID = State(initialValue: initialListID)
        let pickedLocations = Set((pickedQuantities ?? [:]).keys.map(\.location)).inDisplayOrder
        let defaultLocation = inventoryLocation ?? pickedLocations.first ?? ShowWebsiteLocations.shared.availableLocations.first ?? .legacyDefault
        _location = State(initialValue: defaultLocation)
        let quantities = pickedQuantities ?? [:]
        _cart = State(initialValue: ShowTransactionCart(store: store, quantities: quantities,
            expectedStockVersions: expectedStockVersions, sourceID: sourceID))
        _outgoingDetailsExpanded = State(initialValue: !quantities.isEmpty)
        isPickedCheckout = pickedQuantities != nil
        self.sourceID = sourceID
        self.onPickedSelectionChanged = onPickedSelectionChanged
        self.initialInventoryID = initialInventoryID
        self.confirmingSelection = confirmingSelection
        initialLocation = inventoryLocation
        contextualList = initialListID != nil
        self.offerContext = offerContext
        self.onRecorded = onRecorded
    }

    private var isTrade: Bool { kind != .sale && kind != .purchase }
    private var selectedShow: ShowBudgetEvent? { store.visibleShows.first { $0.id == showID } }
    private var incomingLists: [CardList] { lists.filter { !$0.isCardShowInventory } }
    private var cartChanged: Bool {
        guard kind != .purchase, let agreed = kind == .sale ? saleAgreement : tradeAgreement else { return false }
        return agreed != cart.quantities
    }
    private var outgoingQuantities: [ShowInventorySelectionKey: Int] { cart.quantities }
    private var selectedLines: [ShowTransactionCardLine] { cart.lines }
    private var stalePicks: Bool { kind != .purchase && !cart.staleKeys(in: store).isEmpty }

    private func updateOutgoingQuantities(_ quantities: [ShowInventorySelectionKey: Int]) {
        guard !isRecording, quantities != cart.quantities else { return }
        if cart.quantities.isEmpty && !quantities.isEmpty { outgoingDetailsExpanded = true }
        cart.update(quantities, in: store)
        if contextualTrade && tradeAgreement == nil { tradeAgreement = quantities }
        // Never apply allocations for a prior basket to a different set of lots.
        // Keep explicit amounts until the seller chooses another amount.
        saleReceivedEdited = true
        makeEven = offerContext?.makeEven ?? false
        if isPickedCheckout { onPickedSelectionChanged(quantities) }
    }

    private var outgoingReference: Int64? { ShowSaleMath.suggestedTotal(selectedLines) }
    private var stickerSuggestion: TagSaleSuggestion? {
        TagPricingContext.saleSuggestion(lines: selectedLines, inventory: store.inventory, store: tagApprovals)
    }
    private var saleText: String { saleReceived }
    private var outgoingText: String {
        if let amount = offerContext?.outgoingValueCents { return showTransactionInput(amount) }
        return outgoingValueEdited ? outgoingValue : outgoingReference.map(showTransactionInput) ?? ""
    }
    private var contextualTrade: Bool { contextualList && isTrade && offerContext != nil }
    private var needsOfferCash: Bool { contextualList && offerContext != nil && kind != .trade }
    private var showNeedsSelection: Bool { showID.map { !store.canRecord(showID: $0) } ?? true }
    private struct Evaluation: Equatable {
        var showID: UUID?
        var draft: ShowTransactionDraft?
        var amounts: ShowTransactionAmounts?
        var accounting: ShowTransactionAccounting?
        var message: String?
        var needsCostAllocation = false
    }

    private var evaluatedPreview: Evaluation {
        var evaluation = Evaluation(showID: showID)
        do {
            let draft = try preparedDraft()
            evaluation.draft = draft
            let percent = selectedShow?.reinvestmentPercent ?? 65
            evaluation.amounts = try ShowTransactionMath.calculate(draft, saleReinvestmentPercent: percent)
            evaluation.accounting = try ShowTransactionMath.preview(draft, inventory: store.inventory,
                saleReinvestmentPercent: percent)
        } catch {
            evaluation.message = error.localizedDescription
            if let input = error as? ShowTransactionInputFailure, case .confirmEvenTrade = input {
                evaluation.message = nil // The in-place trade options explain the difference.
            }
            evaluation.needsCostAllocation = error as? ShowTransactionFailure == .costAllocationRequired
        }
        return evaluation
    }

    private func canRecord(preview: ShowTransactionAmounts?, accounting: ShowTransactionAccounting?) -> Bool {
        guard let showID else { return false }
        return store.isLoaded && !store.isSaving && !isRecording && !selectingInventory && !editingIncomingList && !editingCashAmount && editingIncomingCost == nil && !context.hasChanges && store.canRecord(showID: showID) && preview != nil && accounting != nil
    }

    var body: some View {
        let evaluation = evaluatedPreview
        let ready = canRecord(preview: evaluation.amounts, accounting: evaluation.accounting)
        let activity = DiagnosticActivityState(selectedCount: outgoingQuantities.values.reduce(0, +),
            isPreparing: isRecording, canProceed: ready,
            blockReason: !store.isLoaded ? .unavailable : store.isSaving || isRecording ? .saving
                : showNeedsSelection ? .notActive : ready ? .ready : .invalidInput,
            cardCount: incoming.reduce(0) { $0 + $1.quantity })
        NavigationStack {
            Form {
                if !contextualList || showNeedsSelection || !store.isLoaded || store.visibleShows.count > 1 {
                    transactionSection
                } else if let selectedShow {
                    LabeledContent("Show", value: selectedShow.name).font(.subheadline)
                }
                if let error {
                    Section { Text(error).foregroundStyle(.orange).accessibilityIdentifier("showTransaction.error") }
                }
                // A selected sale cart already has its contents. Lead with the amount
                // the seller still has to enter, and keep Edit Cart one tap away.
                if kind == .sale && !cart.quantities.isEmpty {
                    valuesSection
                    outgoingPicker
                } else {
                    if kind != .purchase { outgoingPicker }
                    if kind != .sale && !contextualList { incomingPicker }
                    valuesSection
                }
                if kind != .sale { locationSection }
                if stalePicks {
                    Section { Text(ShowTransactionInputFailure.selectionChanged.localizedDescription).foregroundStyle(.orange) }
                } else if let message = evaluation.message, cashAmountWasEntered, error == nil {
                    Section { Text(message).font(.subheadline).foregroundStyle(.orange) }
                }
                if inlineSummary && (!isListPurchase || evaluation.accounting != nil) { Section { dealNumbers(evaluation) } }
                if kind != .purchase && !cart.lines.isEmpty { outgoingSection(evaluation.accounting) }
                if kind != .sale && (contextualList || incomingListID != nil) {
                    incomingSection(evaluation.accounting, needsCostAllocation: evaluation.needsCostAllocation)
                }
                if !contextualList {
                    Section {
                        TextField("Note, optional", text: $note, axis: .vertical)
                            .lineLimit(2...4).focused($focused, equals: .note).accessibilityIdentifier("showTransaction.note")
                    }
                }
            }
            .scrollDismissesKeyboard(.interactively)
            .safeAreaInset(edge: .bottom, spacing: 0) { checkoutBar(evaluation, ready: ready) }
            .interactiveDismissDisabled(isRecording || editingCashAmount || cartChanged || !saleReceived.isEmpty ||
                !purchaseCash.isEmpty || !offerCash.isEmpty || incomingValueEdited || outgoingValueEdited ||
                !note.isEmpty || (!isPickedCheckout && !cart.quantities.isEmpty))
            .navigationTitle(confirmingSelection || contextualList ? "Confirm Transaction" : "Record \(kind.title)")
            .quickFeedback(.inventory, screen: "Transaction")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    if !selectingInventory && !editingIncomingList {
                        Button("Cancel") {
                            DiagnosticLog.shared.activity(.action, screen: .transaction, action: .cancel, state: activity)
                            dismiss()
                        }.accessibilityIdentifier("showTransaction.cancel")
                    }
                }
                ToolbarItemGroup(placement: .keyboard) {
                    if !selectingInventory && !editingIncomingList && !editingCashAmount && editingIncomingCost == nil {
                        Spacer()
                        Button("Done") { endEditing() }.fixedSize()
                            .frame(minWidth: 64, minHeight: 44).accessibilityIdentifier("showTransaction.keyboardDone")
                    }
                }
            }
            .navigationDestination(isPresented: $selectingInventory) {
                ShowPickedInventorySelectionView(store: store, sourceID: sourceID, initialLocation: initialLocation,
                    staleKeys: cart.staleKeys(in: store),
                    quantities: Binding(get: { cart.quantities }, set: updateOutgoingQuantities))
            }
            .navigationDestination(isPresented: $editingIncomingList) {
                if let list = incomingLists.first(where: { $0.id == incomingListID }) {
                    CardListView(list: list, transactionEditing: true)
                        .toolbar { ToolbarItem(placement: .confirmationAction) {
                            Button("Done") { endEditing(); editingIncomingList = false }
                                .accessibilityLabel("Return to Transaction")
                                .accessibilityIdentifier("showTransaction.returnFromEdit")
                        } }
                } else { ContentUnavailableView("List unavailable", systemImage: "tray") }
            }
            .onChange(of: editingIncomingList) { previous, current in
                if previous && !current { refreshIncomingAfterEdit() }
            }
            .onAppear {
                prepare()
                DiagnosticLog.shared.activity(.screen, screen: .transaction, state: activity)
            }
            .onChange(of: activity) { _, state in DiagnosticLog.shared.activity(.state, screen: .transaction, state: state) }
            .onDisappear { DiagnosticLog.shared.activity(.exit, screen: .transaction) }
            .onChange(of: incomingListID) { _, _ in loadIncoming() }
            .onChange(of: kind) { previous, next in
                editingCashAmount = false
                makeEven = false
                if previous.budgetKind != next.budgetKind {
                    incoming = incoming.map { line in
                        var line = line
                        line.allocatedCostCents = nil
                        return line
                    }
                    updateIncomingDefault()
                }
            }
        }
        .sheet(item: $editingIncomingCost) { line in
            ShowTransactionCostEditor(title: "Lot Cost", label: "Total cost for this lot",
                detail: "\(line.card.name) · Quantity \(line.quantity). Enter the total acquisition cost for all copies in this lot. Other lots share the remaining transaction cost.",
                identifier: "incomingCost", initialText: line.allocatedCostCents.map(showTransactionInput) ?? "") { amount in
                guard amount != line.allocatedCostCents else { return }
                if let index = incoming.firstIndex(where: { $0.id == line.id }) {
                    incoming[index].allocatedCostCents = amount
                }
            }
        }
    }

    private var isListPurchase: Bool { contextualList && kind == .purchase }

    private var incomingCount: Int { incoming.reduce(0) { $0 + $1.quantity } }

    private var incomingMarket: some View {
        LabeledContent(isTrade ? "Market in" : "Market value",
                       value: ShowSaleMath.incomingMarketTotal(incoming)?.money ?? "Incomplete")
            .monospacedDigit().accessibilityIdentifier("showTransaction.preview.incomingMarket")
    }

    /// A destination applies only to incoming copies without a saved location.
    /// Selecting outgoing stock never changes it, even for a mixed trade.
    @ViewBuilder private var locationSection: some View {
        if !incoming.isEmpty {
            let unassigned = incoming.filter { $0.inventoryLocation == nil }.reduce(0) { $0 + $1.quantity }
            let destinations = incoming.reduce(into: [ShowInventoryLocation: Int]()) { result, line in
                if let assigned = line.inventoryLocation { result[assigned, default: 0] += line.quantity }
            }
            Section("Add to inventory") {
                if unassigned > 0 {
                    Picker(destinations.isEmpty ? "Destination" : "\(unassigned.formatted()) without a destination",
                           selection: $location) {
                        ForEach(ShowWebsiteLocations.shared.availableLocations) { option in
                            Text(option.title).tag(option)
                        }
                    }.pickerStyle(.menu)
                        .accessibilityIdentifier("showTransaction.inventoryLocation")
                }
                ForEach(Set(destinations.keys).inDisplayOrder) { destination in
                    LabeledContent(destination.title, value: destinations[destination, default: 0].formatted())
                        .accessibilityIdentifier("showTransaction.to." + destination.rawValue)
                }
                if isListPurchase {
                    LabeledContent(capturedList?.name ?? "Selected list",
                                   value: incomingCount == 1 ? "1 card" : "\(incomingCount.formatted()) cards")
                        .accessibilityIdentifier("showTransaction.incomingSummary")
                    incomingMarket
                }
            }
        }
    }

    // On short screens and at large text sizes the detail rows scroll with
    // the form, keeping enough space to edit the cart above the keyboard.
    @Environment(\.verticalSizeClass) private var verticalSizeClass
    private var inlineSummary: Bool {
        dynamicTypeSize >= .xxLarge || verticalSizeClass == .compact || editingCashAmount || focused != nil
    }

    @ViewBuilder private func dealNumbers(_ evaluation: Evaluation) -> some View {
        if kind != .purchase && !cart.quantities.isEmpty {
            LabeledContent(isTrade ? "Market out" : "Market value", value: ShowSaleMath.marketTotal(cart.lines)?.money ?? "Incomplete")
                .accessibilityIdentifier("showTransaction.preview.outgoingMarket")
        }
        if kind != .sale && !incoming.isEmpty && !isListPurchase { incomingMarket }
        if isTrade, let draft = evaluation.draft {
            let agreedOut = ShowTransactionCashInput.money(draft.outgoingValueCents)
            let agreedIn = ShowTransactionCashInput.money(draft.incomingValueCents)
            LabeledContent("Agreed", value: "\(agreedOut) out · \(agreedIn) in")
                .accessibilityIdentifier("showTransaction.preview.agreed")
        }
        if let accounting = evaluation.accounting {
            LabeledContent("Buying funds change", value: ShowTransactionCashInput.signedMoney(accounting.buyingFundsDeltaCents))
                .accessibilityIdentifier("showTransaction.preview.buyingFundsChange")
        }
    }

    private func nextStep(_ evaluation: Evaluation) -> String {
        if showNeedsSelection { return "Choose an active show" }
        if kind != .purchase && cart.quantities.isEmpty { return "Choose cards from inventory" }
        if kind != .sale && incoming.isEmpty { return "Choose a scanned list" }
        if evaluation.needsCostAllocation { return "Allocate the remaining cost" }
        if kind == .sale && saleReceived.isEmpty { return "Enter cash received" }
        if kind == .purchase && !cashAmountWasEntered { return "Enter cash paid" }
        if needsOfferCash && offerCash.isEmpty { return "Enter the cash difference" }
        if stalePicks { return "Review changed stock" }
        if isTrade { return "Check the trade values" }
        return "Review the transaction"
    }

    private func checkoutBar(_ evaluation: Evaluation, ready: Bool) -> some View {
        VStack(spacing: 5) {
            if !inlineSummary {
                VStack(spacing: 3) { dealNumbers(evaluation) }
                    .font(.subheadline).monospacedDigit()
            }
            if let preview = evaluation.amounts, !editingCashAmount, !isListPurchase {
                let direction = preview.receivedCents > 0 ? "You receive" : preview.paidCents > 0 ? "You pay"
                    : isTrade ? "Even trade" : "Cash total"
                LabeledContent(direction, value: ShowTransactionCashInput.money(max(preview.paidCents, preview.receivedCents)))
                    .font(.headline).monospacedDigit()
                    .accessibilityElement(children: .combine)
                    .accessibilityIdentifier("showTransaction.preview.cash")
            } else if !editingCashAmount && !ready {
                Text(nextStep(evaluation)).font(.subheadline.weight(.medium)).foregroundStyle(.primary)
                    .accessibilityIdentifier("showTransaction.nextStep")
            }
            recordButton(evaluation, ready: ready)
        }.padding(.horizontal, 16).padding(.vertical, 8).background(.regularMaterial)
            .accessibilityElement(children: .contain)
            .accessibilityIdentifier("showTransaction.checkoutBar")
    }

    private func recordTitle(_ evaluation: Evaluation) -> String {
        let action = "Record \(kind.budgetKind.title)"
        if isListPurchase, let amount = evaluation.amounts?.paidCents, !editingCashAmount {
            return action + " · " + showTransactionMoney(amount)
        }
        guard !dynamicTypeSize.isAccessibilitySize else { return action }
        let count = kind == .purchase ? incomingCount : cart.count
        guard count > 0 else { return action }
        if isTrade && !incoming.isEmpty {
            return action + " · \(count.formatted()) out · \(incomingCount.formatted()) in"
        }
        return action + (count == 1 ? " · 1 card" : " · \(count.formatted()) cards")
    }

    private func recordButton(_ evaluation: Evaluation, ready: Bool) -> some View {
        Button { record(evaluation) } label: {
            HStack(spacing: 6) {
                if isRecording { ProgressView() }
                Text(recordTitle(evaluation)).font(.headline).monospacedDigit()
                    .lineLimit(nil).multilineTextAlignment(.center)
                    .fixedSize(horizontal: false, vertical: true)
            }
            .padding(.horizontal, 12).padding(.vertical, 6)
            .frame(maxWidth: .infinity, minHeight: 50)
            .foregroundStyle(ready ? Color.white : Color.primary)
            .background(ready ? Color(red: 0.30, green: 0.22, blue: 0.77) : Color(uiColor: .secondarySystemFill),
                        in: RoundedRectangle(cornerRadius: 14))
            .contentShape(Rectangle())
        }.buttonStyle(.plain).disabled(!ready)
            .accessibilityIdentifier("showTransaction.record")
    }

    private func endEditing() {
        focused = nil
        UIApplication.shared.sendAction(#selector(UIResponder.resignFirstResponder), to: nil, from: nil, for: nil)
    }

    private var transactionSection: some View {
        Section {
            if !contextualList {
                VStack(alignment: .leading, spacing: 10) {
                    transactionTypeButtons.disabled(editingCashAmount)
                    if isTrade {
                        tradeTypeButtons
                    }
                    if kind == .purchase && !cart.quantities.isEmpty {
                        Text("Your sale cart is set aside. This purchase only adds incoming cards.")
                            .font(.footnote).foregroundStyle(.secondary)
                    }
                }.accessibilityElement(children: .contain)
                    .accessibilityIdentifier("showTransaction.kind")
            }
            Picker("Show", selection: $showID) {
                Text("Choose a show").tag(Optional<UUID>.none)
                ForEach(store.visibleShows) { show in
                    Text(show.name).tag(Optional(show.id)).disabled(!store.canRecord(showID: show.id))
                }
            }.pickerStyle(.menu).accessibilityIdentifier("showTransaction.show")
            if !store.isLoaded {
                Text(store.error ?? "Your saved show budget must be available before recording.")
                    .font(.caption).foregroundStyle(.orange)
            } else if let showID, !store.canRecord(showID: showID) {
                Text("This show is outside its recording dates. Choose an active show before recording.")
                    .font(.caption).foregroundStyle(.orange)
            } else if showID == nil {
                Text("Choose an active show. You can create a show in Show Budget.")
                    .font(.caption).foregroundStyle(.secondary)
            }
        }
    }

    @ViewBuilder private var transactionTypeButtons: some View {
        if dynamicTypeSize >= .xxLarge {
            VStack(spacing: 8) { mainTypeButtons }
        } else {
            HStack(spacing: 8) { mainTypeButtons }
        }
    }

    @ViewBuilder private var mainTypeButtons: some View {
        kindButton("Sale", accessibilityLabel: ShowTransactionKind.sale.title,
                   selected: kind == .sale, identifier: "sale") { kind = .sale }
        kindButton("Trade", accessibilityLabel: ShowTransactionKind.trade.title,
                   selected: isTrade, identifier: "trade") {
            if !isTrade { kind = .trade }
        }
        if !isPickedCheckout {
            kindButton("Purchase", accessibilityLabel: ShowTransactionKind.purchase.title,
                       selected: kind == .purchase, identifier: "purchase") { kind = .purchase }
        }
    }

    @ViewBuilder private var tradeTypeButtons: some View {
        if dynamicTypeSize >= .xxLarge {
            VStack(spacing: 8) { tradeCashButtons }
        } else {
            HStack(spacing: 8) { tradeCashButtons }
        }
    }

    @ViewBuilder private var tradeCashButtons: some View {
        kindButton("Even", accessibilityLabel: ShowTransactionKind.trade.title,
                   selected: kind == .trade, identifier: "tradeEven") { kind = .trade }
        kindButton("You pay", accessibilityLabel: ShowTransactionKind.tradePayCustomer.title,
                   selected: kind == .tradePayCustomer, identifier: "tradePayCustomer") { kind = .tradePayCustomer }
        kindButton("You receive", accessibilityLabel: ShowTransactionKind.tradeReceiveCash.title,
                   selected: kind == .tradeReceiveCash, identifier: "tradeReceiveCash") { kind = .tradeReceiveCash }
    }

    private func kindButton(_ title: String, accessibilityLabel: String, selected: Bool,
                            identifier: String, action: @escaping () -> Void) -> some View {
        Button {
            endEditing()
            action()
        } label: {
            Text(title).font(.subheadline.weight(selected ? .semibold : .regular))
                .multilineTextAlignment(.center)
                .foregroundStyle(selected ? Color.accentColor : Color.primary)
                .padding(.horizontal, 8).padding(.vertical, 10)
                .frame(maxWidth: .infinity, minHeight: 44)
                .background(selected ? Color.accentColor.opacity(0.15) : Color.clear,
                            in: RoundedRectangle(cornerRadius: 10))
                .overlay {
                    RoundedRectangle(cornerRadius: 10)
                        .strokeBorder(selected ? Color.accentColor : Color.secondary.opacity(0.4), lineWidth: 1)
                }
                .contentShape(RoundedRectangle(cornerRadius: 10))
        }.buttonStyle(.plain)
            .accessibilityLabel(accessibilityLabel)
            .accessibilityAddTraits(selected ? .isSelected : [])
            .accessibilityIdentifier("showTransaction.kind." + identifier)
    }

    @ViewBuilder private func incomingSection(_ accounting: ShowTransactionAccounting?, needsCostAllocation: Bool) -> some View {
        if contextualList {
            Section("Selected cards") {
                if incoming.count > 1 {
                    DisclosureGroup("Review all \(incomingCount.formatted()) cards", isExpanded: $incomingDetailsExpanded) {
                        if incomingDetailsExpanded { incomingCardRows(accounting) }
                    }.accessibilityIdentifier("showTransaction.reviewIncoming")
                } else {
                    incomingCardRows(accounting)
                }
                if needsCostAllocation { incomingCostDisclosure(accounting) }
                if incoming.isEmpty {
                    Text(error ?? "This list is unavailable. Return to the list and try again.")
                        .foregroundStyle(.secondary)
                }
            }.accessibilityElement(children: .contain)
                .accessibilityIdentifier("showTransaction.incomingCards")
        } else {
            genericIncomingSection(accounting)
        }
    }

    private func incomingCardRows(_ accounting: ShowTransactionAccounting?) -> some View {
        let costs = Dictionary(uniqueKeysWithValues: (accounting?.incoming ?? []).map { ($0.inventoryID, $0) })
        return ForEach(incoming) { line in
            compactCardRow(card: line.card, quantity: line.quantity,
                           acquisitionCost: line.allocatedCostCents ?? costs[line.id]?.totalCostCents,
                           destination: line.inventoryLocation ?? location)
                .accessibilityIdentifier("showTransaction.incomingCard." + line.id.uuidString)
        }
    }

    private var incomingPicker: some View {
        Section {
            Picker("Incoming scanned list", selection: $incomingListID) {
                Text("Choose a list").tag(Optional<UUID>.none)
                ForEach(incomingLists) { list in
                    let used = store.transaction(forListID: list.id) != nil
                    let recorded = used || hasLegacyOutcome(list)
                    let owned = store.hasOwnedInventory(forListID: list.id)
                    let detail = recorded ? "Already recorded" : owned ? "Already in inventory" : "\(list.quantity) cards"
                    Text(list.name + " · " + detail)
                        .tag(Optional(list.id)).disabled(recorded || owned || list.quantity <= 0)
                }
            }.pickerStyle(.menu).disabled(editingCashAmount).accessibilityIdentifier("showTransaction.incomingList")
            if let incomingListID, store.transaction(forListID: incomingListID) != nil {
                Text("This list already belongs to a recorded transaction. Undo that transaction before using the list again.")
                    .font(.caption).foregroundStyle(.orange)
            } else if let list = incomingLists.first(where: { $0.id == incomingListID }), hasLegacyOutcome(list) {
                Text("This list already has a completed outcome. Review its existing outcome before recording another transaction.")
                    .font(.caption).foregroundStyle(.orange)
            }
            if incomingLists.isEmpty {
                Text("Scan cards into a list before recording incoming stock.").foregroundStyle(.secondary)
            }
        }
    }

    private func genericIncomingSection(_ accounting: ShowTransactionAccounting?) -> some View {
        Section {
            if let list = incomingLists.first(where: { $0.id == incomingListID }) {
                VStack(alignment: .leading, spacing: 4) {
                    Text(capturedList?.name ?? list.name).font(.subheadline.weight(.semibold))
                    Text("\(incoming.reduce(0) { $0 + $1.quantity }) cards · \(incoming.count) rows")
                        .font(.caption).foregroundStyle(.secondary)
                }.accessibilityElement(children: .combine)
                    .accessibilityIdentifier("showTransaction.incomingSummary")
                Button("Review / Edit Selected List", systemImage: "pencil") {
                    endEditing(); editingIncomingList = true
                }.frame(minHeight: 44).accessibilityIdentifier("showTransaction.editIncomingList")
            }
            if let incomingEditMessage { Text(incomingEditMessage).font(.caption).foregroundStyle(.secondary).accessibilityIdentifier("showTransaction.incomingEditStatus") }
            if incomingListID != nil && (incoming.isEmpty || error != nil) {
                Button("Reload Incoming List", action: loadIncoming).frame(minHeight: 44)
                    .accessibilityIdentifier("showTransaction.reloadIncoming")
            }
            if !incoming.isEmpty {
                DisclosureGroup("Selected cards · \(incoming.count) rows", isExpanded: $incomingDetailsExpanded) {
                    if incomingDetailsExpanded {
                        ForEach(incoming) { line in
                            VStack(alignment: .leading) {
                                ShowTransactionCardRow(card: line.card, quantity: line.quantity)
                                Text("Add to " + (line.inventoryLocation ?? location).title)
                                    .font(.caption).foregroundStyle(.secondary)
                            }
                        }
                    }
                }.accessibilityIdentifier("showTransaction.incomingCards")
                incomingCostDisclosure(accounting)
            }
        } header: {
            Text("Cards coming in")
        } footer: {
            Text("The whole selected list becomes local stock. Your scanned list and its market reference prices stay as saved.")
        }
    }

    private func compactCardRow(card: CardCandidate, quantity: Int, acquisitionCost: Int64?,
                                destination: ShowInventoryLocation? = nil, source: ShowInventoryLocation? = nil) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(alignment: .firstTextBaseline) {
                Text(card.name).font(.headline)
                Spacer(minLength: 12)
                Text("Qty \(quantity)").font(.subheadline).foregroundStyle(.secondary)
            }
            Text([card.set, card.number, card.identity.printing, card.identity.condition]
                .filter { !$0.isEmpty }.joined(separator: " · "))
                .font(.caption).foregroundStyle(.secondary)
            if let source { Text("From " + source.title).font(.caption).foregroundStyle(.secondary) }
            if let destination { Text("Add to " + destination.title).font(.caption).foregroundStyle(.secondary) }
            HStack {
                Text("Acquisition cost").foregroundStyle(.secondary)
                Spacer()
                Text(acquisitionCost.map(showTransactionMoney) ?? "Unknown").monospacedDigit()
            }.font(.caption)
            HStack {
                Text("Market reference").foregroundStyle(.secondary)
                Spacer()
                Text(card.marketPrice.map { ($0 * Decimal(quantity)).money } ?? "Unavailable").monospacedDigit()
            }.font(.caption)
        }.padding(.vertical, 4).accessibilityElement(children: .combine)
    }

    @ViewBuilder private func incomingCostDisclosure(_ accounting: ShowTransactionAccounting?) -> some View {
        DisclosureGroup("Acquisition costs · \(incoming.count) lots", isExpanded: $incomingCostsExpanded) {
            if incomingCostsExpanded {
                let costs = Dictionary(uniqueKeysWithValues: (accounting?.incoming ?? []).map { ($0.inventoryID, $0) })
                let canEdit = !isTrade || accounting == nil || accounting?.totalCostCents != nil
                ForEach(incoming) { line in
                    incomingCostRow(line, calculatedCost: costs[line.id]?.totalCostCents, canEdit: canEdit)
                }
            }
        }.accessibilityIdentifier("showTransaction.incomingCosts")
        if let accounting, accounting.incoming.contains(where: { $0.totalCostCents == nil }) {
            Text("Incoming acquisition cost is unknown because some outgoing stock has no recorded cost. Record with unknown cost, or set the outgoing lot costs in Show Inventory first.")
                .font(.caption).foregroundStyle(.orange)
                .accessibilityIdentifier("showTransaction.incomingCostUnknown")
        } else if accounting == nil {
            Text("Enter costs for lots that cannot be allocated automatically. Your entered costs are kept and must fit the transaction's total cost.")
                .font(.caption).foregroundStyle(.secondary)
        } else {
            Text("Your entered lot costs are kept. Any remaining cost is allocated automatically across the other lots. Review or edit each lot before recording.")
                .font(.caption).foregroundStyle(.secondary)
        }
    }

    private func incomingCostRow(_ line: ShowIncomingCard, calculatedCost: Int64?, canEdit: Bool) -> some View {
        let amount = line.allocatedCostCents ?? calculatedCost
        return VStack(alignment: .leading, spacing: 4) {
            Button {
                endEditing()
                var edited = line
                edited.allocatedCostCents = amount
                editingIncomingCost = edited
            } label: {
                VStack(alignment: .leading, spacing: 4) {
                    Text("\(line.card.name) · Qty \(line.quantity)").foregroundStyle(.primary)
                    HStack {
                        Text(line.allocatedCostCents == nil ? "Allocated lot cost" : "Entered lot cost")
                            .foregroundStyle(.secondary)
                        Spacer()
                        Text(amount.map(showTransactionMoney) ?? "Unknown").monospacedDigit()
                        Image(systemName: "pencil")
                    }.font(.subheadline)
                }.frame(minHeight: 44).contentShape(Rectangle())
            }.disabled(!canEdit)
                .accessibilityLabel("Edit cost for \(line.card.name), quantity \(line.quantity)")
                .accessibilityValue(amount.map(showTransactionMoney) ?? "Unknown")
                .accessibilityIdentifier("showTransaction.incomingCost." + line.id.uuidString)
            if line.allocatedCostCents != nil {
                Button("Use Automatic Allocation") {
                    if let index = incoming.firstIndex(where: { $0.id == line.id }) {
                        incoming[index].allocatedCostCents = nil
                    }
                }.font(.caption).frame(minHeight: 44)
                    .accessibilityIdentifier("showTransaction.resetIncomingCost." + line.id.uuidString)
            }
        }
    }

    private var outgoingPicker: some View {
        Section {
            Button {
                DiagnosticLog.shared.activity(.action, screen: .transaction, action: .addCards,
                    state: .init(selectedCount: outgoingQuantities.values.reduce(0, +)))
                endEditing(); selectingInventory = true
            } label: {
                HStack {
                    Label(outgoingQuantities.isEmpty ? "Select Inventory Cards" : "Edit Cart", systemImage: "cart")
                    Spacer()
                    Text("\(cart.count.formatted()) selected")
                        .monospacedDigit().foregroundStyle(.secondary)
                        .accessibilityIdentifier("showTransaction.selectedQuantity")
                }.frame(minHeight: 44).contentShape(Rectangle())
            }.buttonStyle(.borderless).disabled(editingCashAmount)
                .accessibilityLabel(outgoingQuantities.isEmpty ? "Select Inventory Cards" : "Edit Cart")
                .accessibilityValue("\(cart.count.formatted()) selected")
                .accessibilityIdentifier("showTransaction.selectInventory")
            let counts = outgoingQuantities.reduce(into: [ShowInventoryLocation: Int]()) {
                $0[$1.key.location, default: 0] += $1.value
            }
            ForEach(Set(counts.keys).inDisplayOrder) { place in
                LabeledContent((isTrade ? "Trade from " : "Sell from ") + place.title, value: counts[place, default: 0].formatted())
                    .font(.subheadline).accessibilityIdentifier("showTransaction.from." + place.rawValue)
            }
            if cartChanged {
                Label("Cart changed. Your agreed amount was kept. Check it before recording.", systemImage: "info.circle")
                    .font(.footnote).foregroundStyle(.secondary)
                    .accessibilityIdentifier("showTransaction.cartChanged")
            }
        }
    }

    private func cartRow(_ line: ShowTransactionCardLine, key: ShowInventorySelectionKey,
                         cost: Int64?, suffix: String) -> some View {
        let available = store.availableInventoryQuantity(forLotID: key.lotID, source: sourceID, location: key.location)
        return VStack(alignment: .leading, spacing: 4) {
            compactCardRow(card: line.card, quantity: line.quantity, acquisitionCost: cost, source: key.location)
                .accessibilityIdentifier("showTransaction.selectedCard." + suffix)
            if available > 1, line.quantity <= available {
                Stepper("Copies", value: Binding(get: { cart.quantities[key] ?? line.quantity }, set: { quantity in
                    guard !isRecording, cart.quantities[key] != nil, (1...available).contains(quantity) else { return }
                    var next = cart.quantities
                    next[key] = quantity
                    updateOutgoingQuantities(next)
                }), in: 1...available)
                .accessibilityValue(line.quantity.formatted())
                .accessibilityIdentifier("showTransaction.copies." + suffix)
            }
        }
    }

    private func outgoingSection(_ accounting: ShowTransactionAccounting?) -> some View {
        Section {
            let lines = selectedLines
            if !lines.isEmpty {
                DisclosureGroup("Selected cards · \(lines.count) rows", isExpanded: $outgoingDetailsExpanded) {
                    let stock = Dictionary(uniqueKeysWithValues: store.inventory.map { ($0.id, $0) })
                    let copiesPerLot = Dictionary(grouping: lines, by: \.inventoryID)
                    let costs = Dictionary(uniqueKeysWithValues: zip(lines.map(\.checkoutKey), accounting?.outgoing ?? []))
                    ForEach(lines, id: \.checkoutKey) { line in
                        let key = line.selectionKey(fallback: location)
                        let split = copiesPerLot[line.inventoryID, default: []].count > 1
                        let suffix = line.inventoryID.uuidString + (split ? "." + key.location.rawValue : "")
                        let cost = costs[key]?.totalCostCents ?? (split ? nil : outgoingCost(line, in: stock))
                        cartRow(line, key: key, cost: cost, suffix: suffix)
                            .swipeActions(edge: .trailing, allowsFullSwipe: true) {
                                Button("Remove", role: .destructive) {
                                    guard !isRecording else { return }
                                    endEditing()
                                    var quantities = outgoingQuantities
                                    quantities.removeValue(forKey: key)
                                    updateOutgoingQuantities(quantities)
                                    DiagnosticLog.shared.activity(.action, screen: .transaction, action: .removeCard,
                                        state: .init(selectedCount: quantities.values.reduce(0, +)))
                                }.disabled(isRecording)
                                    .accessibilityIdentifier("showTransaction.remove." + suffix)
                            }
                    }
                }
            }
        }
    }

    private var valuesSection: some View {
        Section {
            if kind == .sale {
                ShowInlineCashAmount(title: "Actual cash received", value: saleReceived,
                    identifier: "sale", editIdentifier: "showTransaction.editSaleAmount",
                    controlsIdentifier: "cashEditor", isEditing: $editingCashAmount) { amount in
                        saleReceived = ShowTransactionCashInput.input(amount)
                        saleReceivedEdited = true; saleAgreement = cart.quantities
                    }.disabled(isRecording)
                if let suggestion = stickerSuggestion, suggestion.usesApprovedPrices,
                   let amount = ShowTransactionCashInput.nearestWholeDollarCents(suggestion.totalCents) {
                    Button {
                        endEditing(); editingCashAmount = false
                        saleReceived = ShowTransactionCashInput.input(amount)
                        saleReceivedEdited = amount != suggestion.totalCents
                        saleAgreement = cart.quantities
                    } label: {
                        HStack {
                            Text("Use approved sticker total")
                            Spacer()
                            Text(ShowTransactionCashInput.money(amount)).monospacedDigit()
                        }.frame(minHeight: 44)
                    }.accessibilityIdentifier("showTransaction.resetSaleTotal")
                }
            } else if contextualList && offerContext != nil {
                if needsOfferCash {
                    ShowInlineCashAmount(title: kind == .tradeReceiveCash ? "Actual cash received" : "Actual cash paid",
                        value: offerCash, identifier: "offerCash", editIdentifier: "showTransaction.editOfferCashAmount",
                        controlsIdentifier: "offerCashEditor", isEditing: $editingCashAmount) { amount in
                            offerCash = ShowTransactionCashInput.input(amount)
                            tradeAgreement = cart.quantities
                        }.disabled(isRecording)
                    if let amount = offerContext?.cashSuggestionCents {
                        if isListPurchase && !editingCashAmount && ShowTransactionCashInput.parseWholeDollars(offerCash) == amount {
                            Label("Rounded offer applied", systemImage: "checkmark.circle.fill")
                                .font(.subheadline).foregroundStyle(.secondary)
                                .accessibilityIdentifier("showTransaction.offerApplied")
                        } else {
                            calculatedOfferButton(amount: amount, cash: true) {
                                offerCash = ShowTransactionCashInput.input(amount)
                                tradeAgreement = cart.quantities
                            }
                        }
                    }
                } else {
                    Label("No cash changes hands", systemImage: "equal.circle")
                }
            } else {
                if kind == .purchase {
                    ShowInlineCashAmount(title: "Actual cash paid", value: purchaseCash,
                        identifier: "incoming", editIdentifier: "showTransaction.editIncomingAmount",
                        controlsIdentifier: "incomingCashEditor", isEditing: $editingCashAmount) { amount in
                            purchaseCash = ShowTransactionCashInput.input(amount)
                        }.disabled(isRecording)
                } else {
                    amountField("Agreed incoming card value", text: Binding(get: { incomingValue }, set: {
                        incomingValue = $0; incomingValueEdited = true; makeEven = false
                    }), field: .incoming)
                }
                if let incomingDefault = capturedList?.defaultValueCents,
                   let amount = kind == .purchase ? (offerContext?.cashSuggestionCents ?? ShowTransactionCashInput.nearestWholeDollarCents(incomingDefault)) : incomingDefault {
                    calculatedOfferButton(amount: amount, cash: kind == .purchase) {
                        if kind == .purchase { purchaseCash = ShowTransactionCashInput.input(amount) }
                        else { incomingValueEdited = true; incomingValue = showTransactionInput(amount) }
                        makeEven = false
                    }
                }
                if isTrade {
                    amountField("Agreed outgoing card value", text: Binding(get: { outgoingText }, set: {
                        outgoingValue = $0; outgoingValueEdited = true; makeEven = false; tradeAgreement = cart.quantities
                    }), field: .outgoing)
                    if kind == .trade { evenTradeControl }
                }
            }
        } header: {
            if isTrade && !contextualTrade { Text("Agreed card values") }
        }
    }

    private func calculatedOfferButton(amount: Int64, cash: Bool, apply: @escaping () -> Void) -> some View {
        Button {
            endEditing(); editingCashAmount = false
            apply()
        } label: {
            HStack {
                Text(cash ? "Use rounded offer" : "Use calculated trade offer")
                    .lineLimit(nil).fixedSize(horizontal: false, vertical: true)
                Spacer()
                Text(ShowTransactionCashInput.money(amount)).monospacedDigit()
                    .padding(.horizontal, 10).padding(.vertical, 6)
                    .background(.quaternary, in: RoundedRectangle(cornerRadius: 6))
            }.frame(minHeight: 44)
        }.accessibilityIdentifier("showTransaction.useCalculatedOffer")
    }

    private func outgoingCost(_ line: ShowTransactionCardLine, in stock: [UUID: ShowInventoryItem]) -> Int64? {
        guard let item = stock[line.inventoryID] else { return nil }
        return try? ShowCostBasisMath.consumedCost(totalCostCents: item.remainingCostCents,
            quantity: item.quantity, consumedQuantity: line.quantity)
    }

    private var cashAmountWasEntered: Bool {
        if kind == .sale { return !saleReceived.isEmpty }
        if needsOfferCash { return !offerCash.isEmpty }
        return kind == .purchase ? !purchaseCash.isEmpty : !incomingValue.isEmpty
    }

    private func amountField(_ title: String, text: Binding<String>, field: MoneyField) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(title).font(.subheadline)
            HStack {
                Text("USD").foregroundStyle(.secondary)
                TextField("0.00", text: text).keyboardType(.decimalPad).focused($focused, equals: field)
                    .monospacedDigit().accessibilityLabel(title)
                    .accessibilityIdentifier("showTransaction.amount." + String(describing: field))
            }.frame(minHeight: 64)
        }
    }

    @ViewBuilder private var evenTradeControl: some View {
        if !cart.quantities.isEmpty, !incoming.isEmpty, let incomingCents = ShowBudgetMoney.parse(incomingValue),
           let outgoingCents = ShowBudgetMoney.parse(outgoingText), incomingCents != outgoingCents {
            if makeEven {
                Label("Even trade · No cash changes hands", systemImage: "equal.circle.fill")
                    .foregroundStyle(.indigo).accessibilityIdentifier("showTransaction.evenConfirmed")
                LabeledContent(outgoingCents > incomingCents ? "Value conceded" : "Extra incoming value",
                               value: showTransactionMoney(abs(outgoingCents - incomingCents)))
                Button("Review Cash Difference") { makeEven = false }.frame(minHeight: 44)
            } else {
                let receive = outgoingCents > incomingCents
                let difference = ShowTransactionCashInput.money(abs(outgoingCents - incomingCents))
                Button(receive ? "Receive \(difference)" : "Pay \(difference)") {
                    endEditing()
                    kind = receive ? .tradeReceiveCash : .tradePayCustomer
                }.frame(minHeight: 44).accessibilityIdentifier("showTransaction.applyDifference")
                Button("Make Even Trade") { endEditing(); makeEven = true }
                    .frame(minHeight: 44).accessibilityIdentifier("showTransaction.makeEven")
            }
        }
    }

    private func prepareInventory() -> String? {
        do {
            try ShowInventoryBridge.seedFromImportedList(context: context, store: store)
            return nil
        } catch { return error.localizedDescription }
    }

    private func prepare() {
        guard !didPrepare else { return }
        didPrepare = true
        let inventoryError = isPickedCheckout ? nil : prepareInventory()
        showID = store.eligibleActiveShow?.id ?? store.visibleShows.first(where: { store.canRecord(showID: $0.id) })?.id
        if outgoingQuantities.isEmpty, let initialInventoryID,
           store.availableInventoryQuantity(forLotID: initialInventoryID, source: sourceID, location: location) > 0 {
            updateOutgoingQuantities([.init(lotID: initialInventoryID, location: location): 1])
        }
        if incomingListID != nil { loadIncoming() }
        if let offerContext {
            makeEven = offerContext.makeEven
            if let amount = offerContext.incomingTradeValueCents, kind != .purchase {
                incomingValue = showTransactionInput(amount)
            }
        }
        if let inventoryError { error = inventoryError }
    }

    private func loadIncoming() {
        incomingDetailsExpanded = false
        incomingCostsExpanded = false
        incoming = []; capturedList = nil
        // The first list may be selected after typing the price. Never carry
        // another list's payment or trade agreement to a replacement list.
        if lastIncomingID != nil && lastIncomingID != incomingListID {
            purchaseCash = ""
            incomingValueEdited = false
            incomingValue = ""
        }
        lastIncomingID = incomingListID
        makeEven = false; incomingEditMessage = nil
        guard let incomingListID else { return }
        guard let list = incomingLists.first(where: { $0.id == incomingListID }) else {
            error = "This scanned list is no longer available. Choose another list."
            return
        }
        do {
            let snapshot = try ShowTransactionListService.incomingSnapshot(for: list, kind: kind, context: context,
                listMarket: offerContext?.listMarket ?? ListMarketPrices.shared.snapshot(for: list))
            incoming = snapshot.cards
            capturedList = snapshot
            error = nil
            if !incomingValueEdited && kind != .purchase { incomingValue = snapshot.defaultValueCents.map(showTransactionInput) ?? "" }
        } catch { self.error = error.localizedDescription }
    }

    private func refreshIncomingAfterEdit(reportChanges: Bool = true) {
        guard let list = incomingLists.first(where: { $0.id == incomingListID }) else {
            incoming = []; capturedList = nil
            error = "The incoming list is no longer available. Choose another list."
            return
        }
        do {
            guard !context.hasChanges else { throw ShowTransactionListFailure.unsavedChanges }
            let updated = try ShowTransactionListService.incomingSnapshot(for: list, kind: kind, context: context,
                listMarket: offerContext?.listMarket ?? ListMarketPrices.shared.snapshot(for: list))
            let refreshed = preservingIncomingCosts(updated.cards)
            let changed = incoming != refreshed || capturedList?.defaultValueCents != updated.defaultValueCents ||
                capturedList?.name != updated.name
            incoming = refreshed; capturedList = updated
            if !reportChanges { incomingEditMessage = nil }
            if !incomingValueEdited && kind != .purchase { incomingValue = updated.defaultValueCents.map(showTransactionInput) ?? "" }
            if changed && reportChanges {
                makeEven = false
                incomingEditMessage = (kind == .purchase ? !purchaseCash.isEmpty : incomingValueEdited)
                    ? "List updated. Your agreed total was kept. Review it before recording."
                    : "List and calculated offer updated. Review the transaction before recording."
            }
            error = nil
        } catch {
            incoming = []; capturedList = nil
            self.error = error.localizedDescription
        }
    }

    private func preservingIncomingCosts(_ cards: [ShowIncomingCard]) -> [ShowIncomingCard] {
        let previous = Dictionary(uniqueKeysWithValues: incoming.map { ($0.id, $0) })
        return cards.map { card in
            guard let old = previous[card.id], old.card == card.card, old.quantity == card.quantity else { return card }
            var updated = card
            updated.allocatedCostCents = old.allocatedCostCents
            return updated
        }
    }

    private func updateIncomingDefault() {
        guard kind != .sale, incomingListID != nil else { return }
        refreshIncomingAfterEdit(reportChanges: false)
    }

    private func preparedDraft() throws -> ShowTransactionDraft {
        var draft = ShowTransactionDraft(id: draftID, kind: kind, note: note, location: location)
        if kind != .sale {
            guard let incomingListID, let capturedList, capturedList.listID == incomingListID, !incoming.isEmpty else {
                throw ShowTransactionInputFailure.chooseIncoming
            }
            guard !store.hasOwnedInventory(forListID: incomingListID) else { throw ShowTransactionListFailure.alreadyInInventory }
            guard store.transaction(forListID: incomingListID) == nil else {
                throw ShowTransactionFailure.incomingListAlreadyUsed
            }
            guard let list = incomingLists.first(where: { $0.id == incomingListID }) else {
                throw ShowTransactionListFailure.listUnavailable
            }
            if hasLegacyOutcome(list) { throw ShowTransactionFailure.legacyListOutcomeExists }
            let amount: Int64
            if contextualList && offerContext != nil && kind == .purchase {
                guard let cash = ShowTransactionCashInput.parseWholeDollars(offerCash) else {
                    throw ShowTransactionInputFailure.invalidCash("cash paid")
                }
                amount = cash
            } else if contextualTrade, let offerContext {
                guard let outgoing = offerContext.outgoingValueCents else {
                    throw ShowTransactionInputFailure.invalidAmount("outgoing card value")
                }
                if kind == .trade {
                    guard let incoming = offerContext.incomingTradeValueCents else {
                        throw ShowTransactionInputFailure.invalidAmount("incoming card value")
                    }
                    amount = incoming
                } else {
                    guard let cash = ShowTransactionCashInput.parseWholeDollars(offerCash) else {
                        throw ShowTransactionInputFailure.invalidCash(kind == .tradeReceiveCash ? "cash received" : "cash paid")
                    }
                    let agreed = kind == .tradeReceiveCash ? outgoing.subtractingReportingOverflow(cash) : outgoing.addingReportingOverflow(cash)
                    guard !agreed.overflow, ShowBudgetMoney.isValid(agreed.partialValue) else {
                        if kind == .tradeReceiveCash {
                            throw ShowTransactionInputFailure.cashDirection("Cash received cannot exceed the agreed price of your outgoing cards.")
                        }
                        throw ShowTransactionInputFailure.invalidAmount("incoming card value")
                    }
                    amount = agreed.partialValue
                    if cash == 0 { draft.kind = .trade; draft.makeEven = true }
                }
            } else {
                guard let entered = kind == .purchase ? ShowTransactionCashInput.parseWholeDollars(purchaseCash) : ShowBudgetMoney.parse(incomingValue) else {
                    if kind == .purchase { throw ShowTransactionInputFailure.invalidCash("cash paid") }
                    throw ShowTransactionInputFailure.invalidAmount("incoming card value")
                }
                amount = entered
            }
            draft.incomingListID = capturedList.listID; draft.incomingListName = capturedList.name
            draft.incoming = incoming; draft.incomingValueCents = amount
        }
        if kind != .purchase {
            draft.outgoing = cart.selections
            guard !draft.outgoing.isEmpty else { throw ShowTransactionInputFailure.chooseOutgoing }
            guard !stalePicks else { throw ShowTransactionInputFailure.selectionChanged }
        }
        if kind == .sale {
            guard let amount = ShowTransactionCashInput.parseWholeDollars(saleText) else {
                throw ShowTransactionInputFailure.invalidCash("actual cash received")
            }
            draft.saleReceivedCents = amount
            draft.feeCents = 0
            if !saleReceivedEdited, let suggestion = stickerSuggestion {
                let allocations = Dictionary(uniqueKeysWithValues: suggestion.allocations.map { ($0.id, $0.receivedCents) })
                for index in draft.outgoing.indices {
                    draft.outgoing[index].allocatedProceedsCents = allocations[draft.outgoing[index].selectionKey()]
                }
            }
        } else if isTrade {
            guard let amount = ShowBudgetMoney.parse(outgoingText) else {
                throw ShowTransactionInputFailure.invalidAmount("outgoing card value")
            }
            draft.outgoingValueCents = amount
            draft.makeEven = needsOfferCash && draft.kind == .trade ? true : makeEven
            if draft.kind == .trade && !draft.makeEven && draft.incomingValueCents != amount {
                throw ShowTransactionInputFailure.confirmEvenTrade
            }
            if draft.kind == .tradePayCustomer && draft.incomingValueCents <= amount {
                throw ShowTransactionInputFailure.cashDirection("Pay Customer requires incoming value greater than outgoing value.")
            }
            if draft.kind == .tradeReceiveCash && amount <= draft.incomingValueCents {
                throw ShowTransactionInputFailure.cashDirection("Receive Cash requires outgoing value greater than incoming value.")
            }
        }
        guard draft.stockLocations.isSubset(of: Set(ShowWebsiteLocations.shared.availableLocations)) else {
            throw ShowTransactionInputFailure.unavailableDestination
        }
        return draft
    }

    private func record(_ reviewed: Evaluation) {
        guard let showID, canRecord(preview: reviewed.amounts, accounting: reviewed.accounting) else { return }
        endEditing()
        guard evaluatedPreview == reviewed, let draft = reviewed.draft else {
            error = "The transaction changed. Review the updated cards and totals before recording."
            return
        }
        let activity = DiagnosticActivityState(selectedCount: outgoingQuantities.values.reduce(0, +),
            cardCount: incoming.reduce(0) { $0 + $1.quantity })
        DiagnosticLog.shared.activity(.action, screen: .transaction, action: .recordTransaction, state: activity)
        isRecording = true
        defer { isRecording = false }
        do {
            let receipt = try ShowTransactionListService.record(draft, showID: showID, context: context, store: store,
                                                                reviewed: capturedList)
            DiagnosticLog.shared.activity(.outcome, screen: .transaction, action: .saved, state: activity)
            onRecorded(receipt.id)
            dismiss()
        } catch {
            self.error = error.localizedDescription
            DiagnosticLog.shared.activity(.outcome, screen: .transaction, action: .failed, state: activity)
        }
    }

    private func hasLegacyOutcome(_ list: CardList) -> Bool {
        list.transactionOutcomeData != nil && list.outcomeRecord?.kind != .nothingHappened
    }
}

/// Inline editing isolates keystrokes from the transaction calculation. Each
/// edit starts blank; Cancel keeps the last agreed cash amount unchanged.
@MainActor private struct ShowInlineCashAmount: View {
    let title: String
    let value: String
    let identifier: String
    let editIdentifier: String
    let controlsIdentifier: String
    @Binding var isEditing: Bool
    let onSave: (Int64) -> Void
    @State private var text = ""
    @FocusState private var amountFocused: Bool

    private var amount: Int64? { ShowTransactionCashInput.parseWholeDollars(text) }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            if isEditing {
                Text(title).font(.subheadline)
                HStack {
                    Text("$").foregroundStyle(.secondary)
                    TextField("Amount", text: $text).keyboardType(.numberPad).focused($amountFocused)
                        .font(.title2).monospacedDigit().accessibilityLabel(title)
                        .accessibilityIdentifier("showTransaction.amount." + identifier)
                }.frame(minHeight: 44)
                HStack {
                    Button { finish() } label: {
                        Text("Cancel").frame(minWidth: 44, minHeight: 44)
                    }.accessibilityIdentifier("showTransaction." + controlsIdentifier + ".cancel")
                    Spacer()
                    Button {
                        guard let amount else { return }
                        onSave(amount); finish()
                    } label: {
                        Text("Done").fontWeight(.semibold).frame(minWidth: 44, minHeight: 44)
                    }.disabled(amount == nil)
                        .accessibilityIdentifier("showTransaction." + controlsIdentifier + ".done")
                }.buttonStyle(.borderless).frame(minHeight: 44)
            } else {
                Button {
                    text = ""; isEditing = true
                } label: {
                    VStack(alignment: .leading, spacing: 4) {
                        Text(title).font(.subheadline.weight(.medium)).foregroundStyle(.secondary)
                        HStack {
                            Text(ShowTransactionCashInput.parseWholeDollars(value).map(showTransactionMoney) ?? "Enter amount")
                                .font(.title2.weight(.semibold)).monospacedDigit()
                                .lineLimit(nil).fixedSize(horizontal: false, vertical: true)
                                .foregroundStyle(value.isEmpty ? Color.secondary : Color.primary)
                            Spacer(minLength: 4)
                            Image(systemName: "square.and.pencil").font(.title3)
                                .frame(width: 44, height: 44)
                                .background(Color.indigo.opacity(0.12), in: RoundedRectangle(cornerRadius: 12))
                        }
                    }.contentShape(Rectangle())
                }.buttonStyle(.borderless).accessibilityLabel("Edit " + title.lowercased())
                    .accessibilityValue(value.isEmpty ? "Not entered" : value)
                    .accessibilityIdentifier(editIdentifier)
            }
        }
        .task(id: isEditing) {
            guard isEditing else { return }
            await Task.yield()
            guard !Task.isCancelled, isEditing else { return }
            amountFocused = true
        }
    }

    private func finish() {
        amountFocused = false
        UIApplication.shared.sendAction(#selector(UIResponder.resignFirstResponder), to: nil, from: nil, for: nil)
        isEditing = false
    }
}

/// Optional acquisition edits keep typing and focus local, so a keystroke
/// never rebuilds the transaction calculation.
@MainActor private struct ShowTransactionCostEditor: View {
    let title: String
    let label: String
    let detail: String
    let identifier: String
    let onSave: (Int64) -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var text: String
    @State private var isApplying = false
    @FocusState private var amountFocused: Bool

    init(title: String, label: String, detail: String, identifier: String,
         initialText: String, onSave: @escaping (Int64) -> Void) {
        self.title = title; self.label = label; self.detail = detail
        self.identifier = identifier; self.onSave = onSave
        _text = State(initialValue: initialText)
    }

    private var amount: Int64? { ShowBudgetMoney.parse(text) }

    var body: some View {
        NavigationStack {
            VStack(alignment: .leading, spacing: 20) {
                Text(label).font(.headline)
                HStack(spacing: 12) {
                    Text("USD").foregroundStyle(.secondary)
                    TextField("0.00", text: $text)
                        .keyboardType(.decimalPad).focused($amountFocused)
                        .font(.largeTitle).monospacedDigit()
                        .accessibilityLabel(label)
                        .accessibilityIdentifier("showTransaction.amount." + identifier)
                    Button {
                        text = ""; amountFocused = true
                    } label: { Image(systemName: "xmark.circle.fill").font(.title2) }
                        .disabled(text.isEmpty || isApplying)
                        .accessibilityLabel("Clear amount")
                        .accessibilityIdentifier("showTransaction." + identifier + ".clear")
                }.frame(minHeight: 56)
                Text(detail).font(.subheadline).foregroundStyle(.secondary)
                Text("Enter a USD amount with up to two decimal places.")
                    .font(.footnote).foregroundStyle(.secondary)
                Spacer()
            }.padding(24)
                .navigationTitle(title).navigationBarTitleDisplayMode(.inline)
                .toolbar {
                    ToolbarItem(placement: .cancellationAction) {
                        Button("Cancel") { amountFocused = false; dismiss() }
                            .disabled(isApplying)
                            .accessibilityIdentifier("showTransaction." + identifier + ".cancel")
                    }
                    ToolbarItem(placement: .confirmationAction) {
                        Button("Done", action: apply).fontWeight(.semibold)
                            .disabled(amount == nil || isApplying)
                            .accessibilityIdentifier("showTransaction." + identifier + ".done")
                    }
                }
        }
        .interactiveDismissDisabled(isApplying)
        .task {
            await Task.yield()
            guard !Task.isCancelled else { return }
            amountFocused = true
        }
    }

    private func apply() {
        guard !isApplying, let amount else { return }
        isApplying = true; amountFocused = false
        onSave(amount)
        dismiss()
    }
}


@MainActor private struct ShowSaleBreakdownView: View {
    let lines: [ShowTransactionCardLine]
    let receivedCents: Int64
    var approvedAllocations: [ShowSaleAllocation]? = nil
    @State private var expanded = false

    var body: some View {
        if !lines.isEmpty {
            if approvedAllocations == nil, ShowSaleMath.suggestedTotal(lines) != receivedCents,
               let percent = ShowSaleMath.marketPercentage(lines, receivedCents: receivedCents) {
                LabeledContent("Sale percentage of market", value: CSVExportService.number(OfferCalculator.cents(percent)) + "%")
                    .accessibilityIdentifier("showTransaction.salePercentage")
                Text("The same market percentage applies to every card, with cent rounding so allocations match the total received.")
                    .font(.caption).foregroundStyle(.secondary)
            }
            DisclosureGroup("Allocated sale prices", isExpanded: $expanded) {
                // A collapsed disclosure must not sort thousands of allocations
                // when a keyboard or unrelated checkout field changes.
                if expanded {
                    if let allocations = approvedAllocations ?? ShowSaleMath.allocations(lines, receivedCents: receivedCents) {
                        let cardsByKey = Dictionary(uniqueKeysWithValues: lines.map { ($0.checkoutKey, $0.card) })
                        ForEach(allocations) { allocation in
                            if let card = cardsByKey[allocation.id] {
                                let place = allocation.inventoryLocation.map { " · " + $0.title } ?? ""
                                LabeledContent("\(card.name) · Qty \(allocation.quantity)" + place,
                                    value: showTransactionMoney(allocation.receivedCents))
                            }
                        }
                    } else {
                        Text("A proportional breakdown needs market prices for every selected card and a nonzero market total.")
                            .font(.caption).foregroundStyle(.secondary)
                    }
                }
            }
        }
    }
}

@MainActor private struct ShowTransactionAccountingSummary: View {
    let accounting: ShowTransactionAccounting?
    let kind: ShowTransactionKind
    let identifier: String

    var body: some View {
        LabeledContent(kind == .purchase ? "Acquisition cost" : "Cost of cards released",
                       value: accounting?.totalCostCents.map(showTransactionMoney) ?? "Unknown")
            .accessibilityIdentifier("showTransaction." + identifier + ".cost")
        if kind != .purchase {
            LabeledContent(kind == .sale ? "Sale proceeds" : "Cash proceeds",
                           value: accounting?.proceedsCents.map(showTransactionMoney) ?? "Unknown")
                .accessibilityIdentifier("showTransaction." + identifier + ".proceeds")
        }
        LabeledContent("Fees", value: accounting.map { showTransactionMoney($0.feeCents) } ?? "Unknown")
            .accessibilityIdentifier("showTransaction." + identifier + ".fees")
        if kind != .purchase {
            LabeledContent("Realized profit", value: accounting?.profitCents.map(showTransactionMoney) ?? "Unknown")
                .accessibilityIdentifier("showTransaction." + identifier + ".profit")
        }
        if accounting == nil {
            Text("Cost and profit were not recorded for this historical transaction.")
                .font(.caption).foregroundStyle(.secondary)
        } else if kind != .purchase && accounting?.profitCents == nil {
            Text("Profit is unknown because some acquisition costs are unavailable.")
                .font(.caption).foregroundStyle(.secondary)
        }
        if kind != .purchase && kind != .sale {
            Text("Trades carry acquisition cost into incoming stock after the cash difference. Cash received above that cost is realized profit.")
                .font(.caption).foregroundStyle(.secondary)
        }
    }
}

/// Historical card and money snapshots remain readable after source lists,
/// shows, or working inventory have changed.
@MainActor struct ShowTransactionDetailView: View {
    let transactionID: UUID
    @State private var store: ShowBudgetStore
    @State private var confirmingUndo = false
    @State private var incomingCardsExpanded = false
    @State private var outgoingCardsExpanded = false
    private let onDone: (() -> Void)?

    init(transactionID: UUID, store: ShowBudgetStore? = nil, onDone: (() -> Void)? = nil) {
        self.transactionID = transactionID
        self.onDone = onDone
        _store = State(initialValue: store ?? .shared)
    }

    private var receipt: ShowTransactionReceipt? { store.transactions.first { $0.id == transactionID } }

    var body: some View {
        List {
            if let receipt {
                receiptSection(receipt)
                moneySection(receipt)
                if !receipt.incoming.isEmpty {
                    cardsSection("Cards acquired", receipt: receipt, lines: receipt.acquiredLinesWithLocations, acquired: true, expanded: $incomingCardsExpanded)
                }
                if !receipt.outgoing.isEmpty {
                    cardsSection("Cards released", receipt: receipt, lines: receipt.outgoing, acquired: false, expanded: $outgoingCardsExpanded)
                }
                if !receipt.draft.note.isEmpty { Section("Note") { Text(receipt.draft.note) } }
            } else {
                ContentUnavailableView("Transaction unavailable", systemImage: "receipt",
                                       description: Text("This transaction could not be found in your saved history."))
            }
        }
        .navigationTitle("Transaction Receipt").navigationBarTitleDisplayMode(.inline)
        .quickFeedback(.inventory, screen: "Transaction Receipt")
        .onAppear { DiagnosticLog.shared.activity(.screen, screen: .transactionDetail) }
        .onDisappear { DiagnosticLog.shared.activity(.exit, screen: .transactionDetail) }
        .safeAreaInset(edge: .bottom) {
            if onDone != nil || receipt.map({ $0.reversedAt == nil }) == true {
                VStack(spacing: 6) {
                    if let receipt, receipt.reversedAt == nil {
                        Button(role: .destructive) { confirmingUndo = true } label: {
                            Label("Undo Transaction…", systemImage: "arrow.uturn.backward")
                                .frame(minHeight: 44)
                        }
                        .accessibilityHint("Review the stock and cash reversal before confirming. The receipt stays in history.")
                        .disabled(!store.isLoaded || store.isSaving)
                        .accessibilityIdentifier("showTransaction.undo")
                    }
                    if let onDone {
                        Button(action: onDone) {
                            Text("Done").font(.headline).frame(maxWidth: .infinity, minHeight: 44)
                        }.buttonStyle(.borderedProminent).tint(.indigo)
                            .accessibilityIdentifier("showTransaction.done")
                    }
                }.padding(.horizontal, 16).padding(.vertical, 8).frame(maxWidth: .infinity)
                    .background(.bar)
                    .accessibilityElement(children: .contain)
                    .accessibilityIdentifier("showTransaction.receiptActions")
            }
        }
        .sheet(isPresented: $confirmingUndo) {
            if let receipt { ShowTransactionUndoSheet(receipt: receipt, store: store) }
        }
    }

    private func receiptSection(_ receipt: ShowTransactionReceipt) -> some View {
        Section {
            if receipt.kind == .purchase || receipt.kind == .sale {
                let purchase = receipt.kind == .purchase
                let title = receipt.kind.title + (receipt.reversedAt == nil ? " recorded" : " undone")
                VStack(spacing: 6) {
                    Label(title, systemImage: receipt.reversedAt == nil ? "checkmark.circle.fill" : "arrow.uturn.backward.circle")
                        .font(.headline).foregroundStyle(.primary)
                    Text(showTransactionMoney(purchase ? receipt.paidCents : receipt.receivedCents))
                        .font(.largeTitle.bold()).monospacedDigit()
                    Text(purchase ? "Cash paid" : "Cash received").font(.subheadline).foregroundStyle(.secondary)
                }
                .frame(maxWidth: .infinity).padding(.vertical, 6)
                .accessibilityElement(children: .combine)
                .accessibilityIdentifier(purchase ? "showTransaction.receipt.paid" : "showTransaction.receipt.received")
            } else {
                LabeledContent("Transaction", value: receipt.kind.title)
            }
            let destinations = receipt.draft.stockLocations
            LabeledContent(receipt.kind == .purchase ? "Added to" : "Inventory", value: destinations.inDisplayOrder
                .map(\.title).joined(separator: " and "))
                .accessibilityIdentifier("showTransaction.receipt.inventoryLocation")
            LabeledContent("Show", value: receipt.showName)
            LabeledContent("Recorded", value: receipt.recordedAt.formatted(date: .abbreviated, time: .shortened))
            if let name = receipt.incomingListName { LabeledContent("Incoming list", value: name) }
            if let reversedAt = receipt.reversedAt {
                Label("Undone", systemImage: "arrow.uturn.backward.circle.fill").foregroundStyle(.secondary)
                    .accessibilityIdentifier("showTransaction.undone")
                LabeledContent("Undone on", value: reversedAt.formatted(date: .abbreviated, time: .shortened))
            }
        }
    }

    private func cardsSection(_ title: String, receipt: ShowTransactionReceipt, lines: [ShowTransactionCardLine], acquired: Bool, expanded: Binding<Bool>) -> some View {
        Section {
            DisclosureGroup(isExpanded: expanded) {
                if expanded.wrappedValue {
                    let accounting = acquired ? receipt.accounting?.incoming : receipt.accounting?.outgoing
                    let stock = Dictionary(uniqueKeysWithValues: store.inventory.map { ($0.id, $0) })
                    let sourceIDs = acquired ? [:] : acquisitionTransactionIDs
                    ForEach(Array(lines.enumerated()), id: \.element.checkoutKey) { index, line in
                        let destination = line.inventoryLocation ?? receipt.draft.location
                        receiptCardRow(line, accounting: accounting?[index], sale: receipt.kind == .sale,
                            acquired: acquired, item: stock[line.inventoryID], sourceID: sourceIDs[line.inventoryID],
                            destination: destination)
                    }
                }
            } label: {
                VStack(alignment: .leading, spacing: 4) {
                    Text(title)
                    Text("\(lines.reduce(0) { $0 + $1.quantity }) cards · \(lines.count) rows")
                        .font(.caption).foregroundStyle(.secondary)
                }
            }
        }
    }

    private func receiptCardRow(_ line: ShowTransactionCardLine, accounting: ShowCostLineAccounting?, sale: Bool,
                                acquired: Bool, item: ShowInventoryItem?, sourceID: UUID?, destination: ShowInventoryLocation) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            ShowTransactionCardRow(card: line.card, quantity: line.quantity)
            receiptLineAccounting(line, accounting: accounting, sale: sale)
            if !acquired { Text("From " + destination.title).font(.caption).foregroundStyle(.secondary) }
            if acquired {
                if let item {
                    NavigationLink {
                        ShowWorkingInventoryDetailView(itemID: line.inventoryID, store: store,
                            inventoryLocation: item.quantity == 0 || item.quantity(in: destination) > 0 ? destination : nil)
                    } label: { Label("View acquired lot", systemImage: "shippingbox") }
                        .accessibilityIdentifier("showTransaction.receipt.lot." + line.inventoryID.uuidString)
                }
                Text("Acquired for " + destination.title).font(.caption).foregroundStyle(.secondary)
            } else if let sourceID {
                NavigationLink {
                    ShowTransactionDetailView(transactionID: sourceID, store: store)
                } label: { Label("View acquisition receipt", systemImage: "receipt") }
                    .accessibilityIdentifier("showTransaction.receipt.source." + line.inventoryID.uuidString)
            } else {
                Text("Imported stock · Acquisition receipt unavailable")
                    .font(.caption).foregroundStyle(.secondary)
            }
        }
    }

    private func receiptLineAccounting(_ line: ShowTransactionCardLine, accounting: ShowCostLineAccounting?, sale: Bool) -> some View {
        VStack(spacing: 4) {
            LabeledContent("Lot cost", value: accounting?.totalCostCents.map(showTransactionMoney) ?? "Unknown")
                .accessibilityIdentifier("showTransaction.receipt.line.cost." + line.inventoryID.uuidString)
            if sale {
                LabeledContent("Sale proceeds", value: accounting?.proceedsCents.map(showTransactionMoney) ?? "Unknown")
                LabeledContent("Fees", value: accounting?.feeCents.map(showTransactionMoney) ?? "Unknown")
                LabeledContent("Realized profit", value: accounting?.profitCents.map(showTransactionMoney) ?? "Unknown")
            }
        }.font(.caption)
    }

    private var acquisitionTransactionIDs: [UUID: UUID] {
        var result: [UUID: UUID] = [:]
        for receipt in store.transactions {
            for line in receipt.incoming { result[line.inventoryID] = receipt.id }
        }
        return result
    }

    private func moneySection(_ receipt: ShowTransactionReceipt) -> some View {
        Section {
            if receipt.kind != .sale && receipt.kind != .purchase {
                LabeledContent("Agreed incoming card value", value: showTransactionMoney(receipt.incomingValueCents))
                LabeledContent("Agreed outgoing card value", value: showTransactionMoney(receipt.outgoingValueCents))
            }
            if receipt.kind != .purchase {
                LabeledContent("Cash paid", value: showTransactionMoney(receipt.paidCents))
                    .accessibilityIdentifier("showTransaction.receipt.paid")
            }
            if receipt.kind != .sale {
                LabeledContent("Cash received", value: showTransactionMoney(receipt.receivedCents))
                    .accessibilityIdentifier("showTransaction.receipt.received")
            }
            LabeledContent("Allocated for buying", value: showTransactionMoney(receipt.reinvestedCents))
            if let accounting = receipt.accounting {
                LabeledContent("Change to buying funds", value: ShowTransactionCashInput.signedMoney(accounting.buyingFundsDeltaCents))
                    .accessibilityIdentifier("showTransaction.receipt.buyingFundsChange")
            }
            LabeledContent("Saved for you", value: showTransactionMoney(receipt.savedCents))
            if receipt.concessionCents != 0 {
                LabeledContent(receipt.concessionCents > 0 ? "Value conceded · No cash" : "Extra incoming value · No cash",
                               value: showTransactionMoney(abs(receipt.concessionCents)))
                    .accessibilityIdentifier("showTransaction.receipt.concession")
            }
            if receipt.kind == .sale {
                ShowSaleBreakdownView(lines: receipt.outgoing, receivedCents: receipt.receivedCents,
                    approvedAllocations: approvedAllocations(in: receipt))
            }
            ShowTransactionAccountingSummary(accounting: receipt.accounting, kind: receipt.kind, identifier: "receipt")
        } header: { Text("Recorded amounts") } footer: {
            Text("These are the original receipt amounts. Card prices are market reference snapshots.")
        }
    }

    private func approvedAllocations(in receipt: ShowTransactionReceipt) -> [ShowSaleAllocation]? {
        guard receipt.draft.outgoing.contains(where: { $0.allocatedProceedsCents != nil }) else { return nil }
        return zip(receipt.outgoing, receipt.draft.outgoing).compactMap { line, selection in
            selection.allocatedProceedsCents.map { proceeds in
                ShowSaleAllocation(inventoryID: line.inventoryID, quantity: line.quantity,
                    receivedCents: proceeds, inventoryLocation: line.inventoryLocation)
            }
        }
    }
}

/// A successful checkout returns to the screen that opened it. Keep the
/// shortcut tied to the exact receipt, even after another tab records a deal.
@MainActor struct ShowRecentTransaction: View {
    let store: ShowBudgetStore
    @Binding var transactionID: UUID?
    @State private var showingReceipt = false
    @State private var confirmingUndo = false

    private var receipt: ShowTransactionReceipt? {
        guard let transactionID else { return nil }
        return store.transactions.first { $0.id == transactionID }
    }

    var body: some View {
        if let receipt {
            VStack(spacing: 0) {
                if receipt.reversedAt == nil {
                    HStack(spacing: 10) {
                        Button {
                            showingReceipt = true
                        } label: {
                            HStack(spacing: 8) {
                                Image(systemName: "checkmark.circle.fill").foregroundStyle(.green)
                                VStack(alignment: .leading, spacing: 3) {
                                    Text("\(receipt.kind.budgetKind.title) recorded").font(.subheadline.bold())
                                        .foregroundStyle(.primary)
                                    Text(receiptCaption(receipt)).font(.caption)
                                }.frame(maxWidth: .infinity, alignment: .leading)
                            }.contentShape(Rectangle())
                        }.accessibilityIdentifier("showTransaction.recentReceipt")
                        Button("Undo") { confirmingUndo = true }
                            .buttonStyle(.bordered).disabled(store.isSaving || !store.isLoaded)
                            .accessibilityIdentifier("showTransaction.recentUndo")
                        Button { transactionID = nil } label: {
                            Image(systemName: "xmark").frame(width: 44, height: 44)
                        }.accessibilityLabel("Dismiss receipt shortcut")
                            .accessibilityIdentifier("showTransaction.dismissRecent")
                    }
                    .padding(.leading, 16).padding(.trailing, 4).padding(.vertical, 6)
                    .background(.regularMaterial).overlay(alignment: .top) { Divider() }
                }
            }
            .sheet(isPresented: $showingReceipt) {
                NavigationStack {
                    ShowTransactionDetailView(transactionID: receipt.id, store: store, onDone: { showingReceipt = false })
                }
            }
            .sheet(isPresented: $confirmingUndo) {
                ShowTransactionUndoSheet(receipt: receipt, store: store)
            }
        }
    }

    private func receiptCaption(_ receipt: ShowTransactionReceipt) -> String {
        if receipt.receivedCents > 0 { return "Received \(ShowTransactionCashInput.money(receipt.receivedCents)) · Receipt" }
        if receipt.paidCents > 0 { return "Paid \(ShowTransactionCashInput.money(receipt.paidCents)) · Receipt" }
        return "No cash · Receipt"
    }
}

@MainActor private struct ShowTransactionUndoSheet: View {
    let receipt: ShowTransactionReceipt
    let store: ShowBudgetStore
    @Environment(\.dismiss) private var dismiss
    @State private var isUndoing = false
    @State private var error: String?

    var body: some View {
        NavigationStack {
            List {
                Section {
                    LabeledContent(receipt.kind.budgetKind.title, value: receipt.showName)
                    LabeledContent("Recorded", value: receipt.recordedAt.formatted(date: .abbreviated, time: .shortened))
                    LabeledContent("Inventory", value: receipt.draft.stockLocations.inDisplayOrder.map(\.title).joined(separator: ", "))
                    Text("Undo restores stock and show funds. The receipt stays in history.")
                        .font(.footnote).foregroundStyle(.secondary)
                }
                Section("Stock reversal") {
                    reversalRows("Return to stock", lines: receipt.outgoing)
                    reversalRows("Remove from stock", lines: receipt.acquiredLinesWithLocations)
                    Text("If acquired stock has been used in a later transaction, undo that later transaction first.")
                        .font(.caption).foregroundStyle(.secondary)
                }
                Section("Cash reversal") {
                    LabeledContent("Cash paid reversed", value: showTransactionMoney(receipt.paidCents))
                    LabeledContent("Cash received reversed", value: showTransactionMoney(receipt.receivedCents))
                    LabeledContent("Buying allocation removed", value: showTransactionMoney(receipt.reinvestedCents))
                    LabeledContent("Savings removed", value: showTransactionMoney(receipt.savedCents))
                    if let accounting = receipt.accounting, accounting.feeCents > 0 {
                        LabeledContent("Fee returned to buying funds", value: showTransactionMoney(accounting.feeCents))
                    }
                }
                if let error {
                    Section { Text(error).foregroundStyle(.orange).accessibilityIdentifier("showTransaction.undoError") }
                }
            }
            .navigationTitle("Undo Transaction?").navigationBarTitleDisplayMode(.inline)
            .safeAreaInset(edge: .bottom) {
                Button(role: .destructive, action: undo) {
                    HStack {
                        if isUndoing { ProgressView() }
                        Text("Confirm Undo Transaction").font(.headline)
                    }.frame(maxWidth: .infinity, minHeight: 44)
                }.buttonStyle(.borderedProminent).tint(.red)
                    .disabled(isUndoing || store.isSaving || receipt.reversedAt != nil)
                    .accessibilityIdentifier("showTransaction.confirmUndo")
                    .padding(.horizontal, 16).padding(.vertical, 10).background(.regularMaterial)
            }
            .toolbar { ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } } }
        }
    }

    @ViewBuilder private func reversalRows(_ title: String, lines: [ShowTransactionCardLine]) -> some View {
        if let first = lines.first {
            let count = lines.reduce(0) { $0 + $1.quantity }
            if lines.count == 1 {
                VStack(alignment: .leading, spacing: 4) {
                    Text(title).font(.subheadline.bold())
                    reversalLine(first)
                }
            } else {
                DisclosureGroup("\(title) · \(count.formatted()) cards") {
                    ForEach(lines, id: \.checkoutKey) { line in reversalLine(line) }
                }
            }
        }
    }

    private func reversalLine(_ line: ShowTransactionCardLine) -> some View {
        VStack(alignment: .leading, spacing: 3) {
            Text("\(line.quantity.formatted()) × \(line.card.name)")
            Text([line.card.set, line.card.number, line.card.identity.printing, line.card.identity.condition,
                  (line.inventoryLocation ?? receipt.draft.location).title]
                .filter { !$0.isEmpty }.joined(separator: " · "))
                .font(.caption).foregroundStyle(.secondary)
        }
    }

    private func undo() {
        guard !isUndoing, store.isLoaded, !store.isSaving, receipt.reversedAt == nil else { return }
        DiagnosticLog.shared.activity(.action, screen: .transactionDetail, action: .undoTransaction)
        isUndoing = true
        defer { isUndoing = false }
        do {
            try store.undoTransaction(receipt.id)
            error = nil
            dismiss()
            DiagnosticLog.shared.activity(.outcome, screen: .transactionDetail, action: .saved)
        } catch {
            self.error = error.localizedDescription
            DiagnosticLog.shared.activity(.outcome, screen: .transactionDetail, action: .failed)
        }
    }
}

struct ShowTransactionCardRow: View {
    let card: CardCandidate
    let quantity: Int
    var quantityTitle = "Quantity"

    var body: some View {
        HStack(alignment: .top, spacing: 12) {
            CardImageView(url: card.imageURL, context: .thumbnail) { phase in
                if let image = phase.image { image.resizable().scaledToFit() }
                else {
                    RoundedRectangle(cornerRadius: 6).fill(.quaternary)
                        .overlay { Image(systemName: "rectangle.portrait").foregroundStyle(.secondary) }
                }
            }.frame(width: 54, height: 76).clipShape(RoundedRectangle(cornerRadius: 6)).accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 4) {
                Text(card.name).font(.headline).foregroundStyle(.primary)
                Text([card.set, card.number.isEmpty ? "" : "#" + card.number].filter { !$0.isEmpty }.joined(separator: " · "))
                    .font(.caption).foregroundStyle(.secondary)
                Text(card.identity.printing + " · " + card.identity.condition)
                    .font(.caption).foregroundStyle(.secondary)
                Text("\(quantityTitle): \(quantity)").font(.subheadline).foregroundStyle(.primary)
                Text(card.marketPrice.map { "Market reference: " + $0.money + " each" } ?? "Market reference unavailable")
                    .font(.caption).foregroundStyle(.secondary)
            }.frame(maxWidth: .infinity, alignment: .leading)
        }.padding(.vertical, 4)
    }
}

private extension ShowTransactionCardLine {
    var checkoutKey: ShowInventorySelectionKey { selectionKey() }
}

private enum ShowTransactionInputFailure: LocalizedError {
    case selectionChanged, unavailableDestination
    case chooseIncoming, chooseOutgoing, invalidAmount(String), invalidCash(String), confirmEvenTrade, cashDirection(String)
    var errorDescription: String? {
        switch self {
        case .selectionChanged: return "The stock available for this selection has changed. Open the cart to reselect changed copies."
        case .unavailableDestination: return "Choose an enabled inventory for incoming cards or restore the location in Settings."
        case .chooseIncoming: return "Choose a nonempty scanned list for the incoming cards."
        case .chooseOutgoing: return "Select cards and quantities from your local stock."
        case .invalidAmount(let label): return "Enter \(label) in USD with up to two decimal places."
        case .invalidCash(let label): return "Enter \(label) in whole dollars."
        case .confirmEvenTrade: return "Choose a cash trade type or tap Make Even Trade to confirm no cash changes hands."
        case .cashDirection(let message): return message
        }
    }
}

private func showTransactionMoney(_ cents: Int64) -> String { ShowBudgetMoney.decimal(cents).money }
private func showTransactionInput(_ cents: Int64) -> String {
    String(cents / 100) + "." + String(format: "%02lld", cents % 100)
}
