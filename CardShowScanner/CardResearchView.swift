import SwiftUI

/// Saved-card actions remain explicit; research uses only a value copy.
enum CardResearchContext {
    case savedCard(InventoryCard)
    case importedCard(InventoryCard)
    case showInventory(UUID, ShowBudgetStore, ShowInventoryLocation)

    var detailsTitle: String {
        switch self {
        case .savedCard: return "Edit Card"
        case .importedCard: return "Imported Card Details"
        case .showInventory: return "Inventory Details"
        }
    }
    var detailsIdentifier: String {
        switch self {
        case .savedCard: return "cardResearch.editCard"
        case .importedCard: return "cardResearch.importedDetails"
        case .showInventory: return "cardResearch.inventoryDetails"
        }
    }
    var detailsSymbol: String {
        switch self {
        case .savedCard: return "pencil"
        case .importedCard: return "info.circle"
        case .showInventory: return "shippingbox"
        }
    }
}

/// One shared card header and two read-only modes. Only explicit inventory Save
/// outside this page can commit a card or quote; research never applies values.
struct CardResearchView: View {
    @Environment(\.scenePhase) private var scenePhase
    @Environment(\.dynamicTypeSize) private var textSize
    @State private var model: CardResearchModel
    @State private var visible = false
    @State private var showingInfo = false
    @State private var showingFeedback = false
    @State private var showingConnection = false
    @State private var showingCardDetails = false
    private let inputCard: CardCandidate
    private let cardContext: CardResearchContext?

    init(card: CardCandidate, initialSection: CardResearchSection = .market,
         grader: String = "PSA", grade: String = "",
         publicPricing: any MarketPricing = StandardMarketPricing(),
         opportunities: any OpportunitiesProviding = ConfiguredOpportunitiesProvider(),
         research: any ResearchProviding = ConfiguredResearchProvider(),
         context: CardResearchContext? = nil) {
        inputCard = card
        cardContext = context
        _model = State(initialValue: CardResearchModel(card: card, initialSection: initialSection,
            grader: grader, grade: grade, publicPricing: publicPricing, opportunities: opportunities, research: research))
    }

    private var activityState: DiagnosticActivityState {
        .init(isPreparing: model.section == .market
              ? model.market.publicLoading || model.market.activityLoading : model.graded.loading)
    }

    var body: some View {
        List {
            Section {
                VStack(alignment: .leading, spacing: 8) {
                    if textSize.isAccessibilitySize {
                        VStack(alignment: .leading, spacing: 8) { artwork; identity }
                    } else {
                        HStack(spacing: 12) { artwork; identity }
                    }
                    Divider()
                    price
                }
                .listRowInsets(EdgeInsets(top: 12, leading: 16, bottom: 12, trailing: 16))
                if model.section == .graded, model.graded.selectedGrader != "RAW", !model.graded.loading {
                    NavigationLink {
                        CustomPriceTagView(graded: GradedTagContext(research: model.graded))
                    } label: {
                        Label(model.graded.selectedGrade?.preferredValuation == nil ? "Create a Manual Graded Tag" : "Create Graded Price Tag",
                              systemImage: "tag")
                    }
                    .accessibilityIdentifier("research.gradedTag")
                    .accessibilityHint("Review sold listings or edit the price before printing. Inventory stays unchanged.")
                }
            }
            Section {
                VStack(alignment: .leading, spacing: 2) {
                    ResearchOptionRow(title: "Printing", options: model.printings,
                        selection: model.card.requiresPrintingSelection == true ? "" : model.card.identity.printing,
                        accessibilityPrefix: "cardResearch.printing", onSelect: {
                            DiagnosticLog.shared.activity(.action, screen: .cardResearch, action: .changePrinting)
                            model.selectPrinting($0)
                        })
                    if !model.languages.isEmpty {
                        ResearchOptionRow(title: "Language", options: model.languages,
                            selection: model.card.identity.language,
                            accessibilityPrefix: "cardResearch.language",
                            onSelect: {
                                DiagnosticLog.shared.activity(.action, screen: .cardResearch, action: .changeLanguage)
                                model.selectLanguage($0)
                            })
                    }
                    if model.section == .graded, !model.otherGradedChoices.isEmpty {
                        Menu("Other priced grades") {
                            ForEach(model.otherGradedChoices) { choice in
                                Button(choice.label) { model.selectGradedChoice(choice) }
                            }
                        }.accessibilityIdentifier("cardResearch.otherGrades")
                    }
                    if model.section == .market {
                        CardConditionPicker(selection: Binding(get: { model.card.identity.condition }, set: {
                            DiagnosticLog.shared.activity(.action, screen: .cardResearch, action: .changeCondition)
                            model.selectCondition($0)
                        }),
                                            accessibilityPrefix: "cardResearch.condition")
                    }
                    if let url = MarketplaceLinks.tcgplayerProduct(model.card.identity.productID) {
                        Link(destination: url) {
                            Label("View Card on TCGplayer", systemImage: "arrow.up.right.square")
                                .font(.subheadline.weight(.semibold)).multilineTextAlignment(.center)
                                .fixedSize(horizontal: false, vertical: true)
                                .frame(maxWidth: .infinity, minHeight: 44)
                                .foregroundStyle(.indigo)
                        }.buttonStyle(.plain).accessibilityIdentifier("cardResearch.tcgplayer")
                            .accessibilityHint("Opens raw-card listings and sales history. Choose the matching printing and condition on TCGplayer.")
                    }
                }
                .listRowInsets(EdgeInsets(top: 2, leading: 16, bottom: 2, trailing: 16))
            }
            if model.section == .market {
                MarketInsightsContent(model: model.market, window: $model.marketWindow, onConnection: openConnection)
            } else {
                GradedResearchContent(model: model.graded)
            }
        }
        .listSectionSpacing(8)
        .navigationTitle("Card Research").navigationBarTitleDisplayMode(.inline)
        .sheet(isPresented: $showingFeedback) { QuickFeedbackSheet(area: .prices, screen: "Card Research") }
        .toolbar(.visible, for: .tabBar)
        .safeAreaInset(edge: .top) {
            VStack(spacing: 7) {
                Picker("Research view", selection: Binding(get: { model.section }, set: {
                    DiagnosticLog.shared.activity(.action, screen: .cardResearch, action: .changeSection)
                    model.selectSection($0)
                })) {
                    ForEach(CardResearchSection.allCases) { Text($0.title).tag($0) }
                }.pickerStyle(.segmented).accessibilityIdentifier("cardResearch.section")
            }.padding(.horizontal).padding(.vertical, 6).background(.regularMaterial)
        }
        .safeAreaInset(edge: .bottom, spacing: 0) {
            if let cardContext, case .showInventory(let id, let store, let location) = cardContext {
                ShowInventoryQuickSellAction(itemID: id, store: store, inventoryLocation: location)
            }
        }
        .toolbar {
            ToolbarItemGroup(placement: .primaryAction) {
                Button {
                    DiagnosticLog.shared.activity(.action, screen: .cardResearch, action: .refresh, state: activityState)
                    model.refresh()
                } label: { Image(systemName: "arrow.clockwise") }
                    .accessibilityLabel(model.section == .market ? "Refresh market details" : "Refresh graded research")
                    .accessibilityIdentifier("cardResearch.refresh")
                Menu {
                    if let cardContext {
                        Button {
                            DiagnosticLog.shared.activity(.action, screen: .cardResearch, action: .openCard)
                            showingCardDetails = true
                        } label: {
                            Label(cardContext.detailsTitle, systemImage: cardContext.detailsSymbol)
                        }.accessibilityIdentifier(cardContext.detailsIdentifier)
                        Divider()
                    }
                    Button("Research Data Information", systemImage: "info.circle") { showingInfo = true }
                        .accessibilityIdentifier("cardResearch.info")
                    Button("TCGTracking API Connection", systemImage: "gearshape", action: openConnection)
                        .accessibilityIdentifier("cardResearch.connection")
                    Button("Quick feedback", systemImage: "ladybug") { showingFeedback = true }
                        .accessibilityIdentifier("quickFeedback.open")
                } label: { Image(systemName: "ellipsis.circle") }
                    .accessibilityLabel("Card actions").accessibilityIdentifier("cardResearch.options")
            }
        }
        .navigationDestination(isPresented: $showingConnection) { ResearchConnectionView() }
        .navigationDestination(isPresented: $showingCardDetails) {
            if let cardContext { cardDetails(cardContext) }
        }
        .onChange(of: showingConnection) { wasShowing, isShowing in
            if wasShowing && !isShowing { model.connectionDidChange() }
        }
        .sheet(isPresented: $showingInfo) { CardResearchInfoSheet(model: model) }
        .onAppear {
            visible = true
            DiagnosticLog.shared.activity(.screen, screen: .cardResearch, state: activityState)
            if scenePhase == .active { model.start() }
        }
        .onChange(of: activityState) { _, state in
            guard visible else { return }
            DiagnosticLog.shared.activity(.state, screen: .cardResearch, state: state)
        }
        .onDisappear {
            DiagnosticLog.shared.activity(.exit, screen: .cardResearch, state: activityState)
            visible = false; model.stop()
        }
        .onChange(of: scenePhase) { _, phase in
            if visible && phase == .active { model.start() } else { model.stop() }
        }
        .onChange(of: inputCard.identity) { _, _ in model.changeCard(inputCard) }
    }

    private func openConnection() {
        DiagnosticLog.shared.activity(.action, screen: .cardResearch, action: .openConnection)
        showingConnection = true
    }

    @ViewBuilder private func cardDetails(_ context: CardResearchContext) -> some View {
        switch context {
        case .savedCard(let item): CardEditorView(item: item)
        case .importedCard(let item): CardShowInventoryCardView(item: item)
        case .showInventory(let id, let store, let location):
            ShowWorkingInventoryDetailView(itemID: id, store: store, inventoryLocation: location)
        }
    }

    private var artwork: some View {
        CardImageView(url: model.card.imageURL, context: .detail) { phase in
            if let image = phase.image { image.resizable().scaledToFit() }
            else {
                RoundedRectangle(cornerRadius: 8).fill(.quaternary)
                    .overlay { Image(systemName: "rectangle.portrait").font(.largeTitle).foregroundStyle(.secondary) }
            }
        }.frame(width: 60, height: 84).clipShape(RoundedRectangle(cornerRadius: 8)).accessibilityHidden(true)
    }
    private var identity: some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(model.card.name).font(.title3.bold()).fixedSize(horizontal: false, vertical: true).accessibilityIdentifier("cardResearch.name")
            Text(model.card.set).font(.subheadline).foregroundStyle(.secondary)
            Text(model.card.number.isEmpty ? model.card.identity.game : "#" + model.card.number + " · " + model.card.identity.game)
                .font(.caption.weight(.medium)).foregroundStyle(.secondary)
        }.frame(maxWidth: .infinity, alignment: .leading)
    }
    private var priceLayout: AnyLayout {
        textSize >= .xxLarge ? AnyLayout(VStackLayout(alignment: .leading, spacing: 4))
            : AnyLayout(HStackLayout(alignment: .center, spacing: 8))
    }

    @ViewBuilder private var price: some View {
        if model.section == .market {
            priceLayout {
                MarketPriceSummary(model: model.market)
                Text(model.card.identity.condition).font(.subheadline.weight(.semibold))
                    .padding(.horizontal, 10).padding(.vertical, 6)
                    .background(.indigo.opacity(0.10), in: RoundedRectangle(cornerRadius: 10))
                    .accessibilityIdentifier("cardResearch.quoteCondition")
            }
            if case .savedCard(let item)? = cardContext, model.market.publicDetails?.quote?.marketPrice == nil {
                if let saved = model.savedReference(for: item.snapshot) {
                    priceLayout {
                        Text("Saved on this list").frame(maxWidth: .infinity, alignment: .leading)
                        Text(saved.money).fontWeight(.semibold).monospacedDigit()
                            .accessibilityIdentifier("cardResearch.savedPrice")
                    }.font(.subheadline)
                }
                if !model.market.publicLoading {
                    Button { model.market.refreshPublic() } label: {
                        Label("Retry pricing", systemImage: "arrow.clockwise")
                            .frame(maxWidth: .infinity, minHeight: 44)
                    }.buttonStyle(.bordered).accessibilityIdentifier("cardResearch.retryPrice")
                }
            }
        } else {
            let valuation = model.graded.selectedGrade?.preferredValuation
            priceLayout {
                VStack(alignment: .leading, spacing: 4) {
                    Text(valuation?.title ?? "Graded valuation")
                        .font(.subheadline).foregroundStyle(.secondary)
                        .accessibilityIdentifier("research.gradePriceSource")
                    if model.graded.loading { ProgressView("Checking price…") }
                    else {
                        Text(valuation?.amount.money ?? "Price unavailable")
                            .font(valuation == nil ? .headline : .largeTitle.bold())
                            .monospacedDigit().fixedSize(horizontal: false, vertical: true)
                            .accessibilityIdentifier("research.gradePrice")
                    }
                }.frame(maxWidth: .infinity, alignment: .leading)
                if model.graded.details != nil {
                    ResearchGradePicker(model: model.graded).layoutPriority(1)
                }
            }
            Text(compactStatus).font(.caption).foregroundStyle(.secondary)
                .accessibilityIdentifier("cardResearch.updated")
        }
    }

    private var compactStatus: String {
        if let date = model.graded.details?.meta.generatedAt {
            return "Experimental · " + ResearchDateLabel.compact(date)
        }
        return "Graded research · Experimental"
    }
}

/// Keep a single available value readable. Only show a picker when the
/// seller needs to choose a different variant or resolve an unknown one.
private struct ResearchOptionRow: View {
    let title: String
    let options: [String]
    let selection: String
    let accessibilityPrefix: String
    let onSelect: (String) -> Void
    private var visibleOptions: [String] { options.filter { !$0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty } }

    var body: some View {
        let identifier = selection.isEmpty ? accessibilityPrefix : accessibilityPrefix + "." + selection
        if visibleOptions.count == 1 && visibleOptions.first == selection {
            LabeledContent(title, value: selection).frame(minHeight: 44)
                .accessibilityElement(children: .combine).accessibilityIdentifier(identifier)
        } else if !visibleOptions.isEmpty {
            Menu {
                ForEach(visibleOptions, id: \.self) { option in
                    Button { onSelect(option) } label: {
                        if selection == option { Label(option, systemImage: "checkmark") }
                        else { Text(option) }
                    }.accessibilityIdentifier(accessibilityPrefix + "." + option)
                }
            } label: {
                LabeledContent(title) {
                    HStack(spacing: 5) {
                        Text(selection.isEmpty ? "Choose" : selection).fixedSize(horizontal: false, vertical: true)
                        Image(systemName: "chevron.up.chevron.down").font(.caption)
                    }.foregroundStyle(.indigo)
                }.frame(minHeight: 44).contentShape(Rectangle())
            }.buttonStyle(.plain).accessibilityIdentifier(identifier)
        }
    }
}

private struct CardResearchInfoSheet: View {
    let model: CardResearchModel
    @Environment(\.dismiss) private var dismiss
    var body: some View {
        NavigationStack {
            List {
                Section {
                    Text("Selections on this page are for research. They do not save a card, apply a price or change offers.")
                    Text("All prices are USD. Missing data is unavailable; returned zeroes remain zero.")
                }
                if model.section == .market {
                    Section("Market data") {
                        Text("Current market prices use the public Open API for the selected printing, language and condition.")
                        if let metadata = model.market.publicDetails?.metadata {
                            LabeledContent("Price data updated", value: metadata.updatedAt?.formatted(date: .abbreviated, time: .shortened) ?? "Unavailable")
                            LabeledContent("Retrieved", value: metadata.fetchedAt.formatted(date: .abbreviated, time: .shortened))
                        }
                        Text("Asking prices and market quotes are separate from completed sales. Open API and Beta activity are both supplied by TCGTracking.")
                    }
                    Section("Optional sales activity") {
                        Text("Beta activity covers active opportunities. Missing coverage does not mean zero sales or stock. Reported period counts overlap and must not be added together.")
                        if let details = model.market.activityDetails {
                            LabeledContent("Data generated", value: details.meta.generatedAt.map(ResearchDateLabel.full) ?? "Unavailable")
                            if let date = details.sku.trends?.updatedAt { LabeledContent("Activity updated", value: ResearchDateLabel.full(date)) }
                        }
                    }
                } else {
                    Section("Graded Research") {
                        Text("Research remains experimental. Estimates, sales and population apply only to the exact returned printing, language, grader and grade. A guide estimate is separate from a recorded sale.")
                        Text("The provider reports Raw grades across conditions. Confidence is a provider rating on a scale of 1 to 5.")
                        if let date = model.graded.details?.meta.generatedAt { LabeledContent("Data generated", value: ResearchDateLabel.full(date)) }
                        if let date = model.graded.selectedVariant?.updatedAt { LabeledContent("Variant updated", value: ResearchDateLabel.full(date)) }
                        if let date = model.graded.selectedGrade?.syncedOn { LabeledContent("Grade synced", value: date) }
                    }
                }
            }.navigationTitle("About This Data").navigationBarTitleDisplayMode(.inline)
                .toolbar { ToolbarItem(placement: .confirmationAction) { Button("Done") { dismiss() } } }
        }
    }
}

private enum ResearchDateLabel {
    static func date(_ value: String) -> Date? {
        let formatter = ISO8601DateFormatter()
        if let date = formatter.date(from: value) { return date }
        formatter.formatOptions.insert(.withFractionalSeconds)
        return formatter.date(from: value)
    }
    static func compact(_ value: String) -> String { date(value)?.formatted(date: .abbreviated, time: .omitted) ?? value }
    static func full(_ value: String) -> String { date(value)?.formatted(date: .abbreviated, time: .shortened) ?? value }
}
