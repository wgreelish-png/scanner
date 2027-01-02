import SwiftUI
import SafariServices

/// Standalone stickers work without stock, a saved show or tag approvals.
@MainActor struct CustomPriceTagView: View {
    private let onPrintingCompleted: (() -> Void)?
    @Environment(\.dismiss) private var dismiss
    @State private var model: CustomPriceTagModel
    @State private var paperPreferences: LabelPaperPreferences
    private var tagSettings: PriceTagDesignStore { .shared }
    private var choice: PriceTagDesignChoice { tagSettings.choice }
    @State private var queue = LabelPrintQueue.shared
    @State private var printer = NiimbotPrinter.shared
    @State private var printing = LabelDirectPrintController()
    @State private var showingQueue = false
    @State private var showingSoldListings = false
    @State private var bitmap: InventoryLabelBitmap?
    @State private var previewDraft: CustomPriceTagDraft?
    @State private var previewError: String?
    @FocusState private var focused: Field?
    private enum Field { case price, copies, card, grade, dealCount, dealTotal, setName, number, condition }

    private var designReady: Bool {
        model.designIsReady(for: choice, location: inventoryLocation, in: .shared)
    }

    private var artworkReady: Bool {
        guard designReady else { return false }
        if model.design == nil && model.kind != .promotion && model.sellerName == nil &&
            model.builtInStyle == .priceOnly { return true }
        return bitmap != nil && previewDraft == model.artworkDraft && previewError == nil
    }

    private var activityState: DiagnosticActivityState {
        let blocked: DiagnosticActivityBlockReason = !queue.isLoaded ? .queueUnavailable
            : queue.isPrinting || printing.isBusy ? .printerBusy
            : model.preparing ? .preparing
            : (!queue.canPrepareNewBatch && !model.hasPreparedQueue) ? .unfinishedQueue
            : (!model.hasPreparedQueue && printer.isReadingRoll) ? .rollReading
            : (model.draft == nil || !artworkReady) ? .invalidInput
            : !printing.printerReady(printer) ? .printerDisconnected : .ready
        return DiagnosticActivityState(labelCount: model.draft?.copies,
            pendingCount: queue.pendingCount, completedCount: queue.completedCount,
            failedCount: queue.failedCount, uncertainCount: queue.uncertainCount,
            previewReady: designReady && bitmap != nil && previewDraft == model.artworkDraft, isPreparing: model.preparing,
            canProceed: blocked == .ready, printerConnected: printer.isConnected,
            rollReading: printer.isReadingRoll, blockReason: blocked)
    }

    private let inventoryLocation: ShowInventoryLocation?

    init(isBulk: Bool = false, graded: GradedTagContext? = nil, paperPreferences: LabelPaperPreferences = .shared,
         inventoryLocation: ShowInventoryLocation? = nil, onPrintingCompleted: (() -> Void)? = nil) {
        self.onPrintingCompleted = onPrintingCompleted
        self.inventoryLocation = inventoryLocation
        _paperPreferences = State(initialValue: paperPreferences)
        let model = CustomPriceTagModel(paperSize: paperPreferences.size, pricePosition: paperPreferences.pricePosition,
                                        graded: graded)
        model.isBulk = graded == nil && isBulk
        _model = State(initialValue: model)
    }

    var body: some View {
        Form {
            if !model.hasPreparedQueue {
                LabelQueueNotice(queue: queue, identifier: "customLabels.reviewQueue") {
                    DiagnosticLog.shared.activity(.action, screen: .customLabels, action: .openQueue, state: activityState)
                    focused = nil
                    showingQueue = true
                }
            }
            if let graded = model.graded { gradedSection(graded) }
            tagSection
            labelsSection
            if needsCardFields { cardFields }
            previewSection
            if let error = model.error {
                Section { Text(error).font(.footnote).foregroundStyle(.orange) }
            }
            LabelEditorPrinterStatus(controller: printing, printer: printer)
        }
        .navigationTitle(model.graded == nil ? "Custom Price Tag" : "Graded Price Tag").navigationBarTitleDisplayMode(.inline)
        .quickFeedback(.labels, screen: "Custom price tag")
        .scrollDismissesKeyboard(.interactively)
        .navigationDestination(isPresented: $showingQueue) {
            LabelPrintQueueView(onPrintingCompleted: onPrintingCompleted)
        }
        .sheet(isPresented: $showingSoldListings, onDismiss: { focused = .price }) {
            if let url = model.soldListingsURL {
                SoldListingsBrowser(url: url).ignoresSafeArea()
            }
        }
        .safeAreaInset(edge: .bottom, spacing: 0) {
            VStack(spacing: 10) {
                HStack {
                    Text(model.copies == "1" ? "1 label" : "\(model.copies) labels").font(.subheadline).monospacedDigit()
                    Spacer(minLength: 12)
                    Button("Review Queue") { prepareBatch(directPrint: false) }
                    .font(.subheadline).buttonStyle(.plain)
                    .disabled(model.draft == nil || !artworkReady || model.preparing || queue.isPrinting || printing.isBusy || !queue.isLoaded
                              || (!model.hasPreparedQueue && printer.isReadingRoll)
                              || (!queue.canPrepareNewBatch && !model.hasPreparedQueue))
                    .accessibilityIdentifier("customLabels.prepare")
                }
                if !printer.isConnected && !printing.usesFixturePrinter {
                    ConnectLabelPrinterButton(identifier: "customLabels.connectPrinter")
                        .controlSize(.large).disabled(model.preparing || printing.isBusy)
                } else {
                    Button(model.draft?.copies == 1 ? "Print 1 Label" : "Print \(model.draft?.copies ?? 0) Labels") { prepareBatch(directPrint: true) }
                        .buttonStyle(.borderedProminent).controlSize(.large).frame(maxWidth: .infinity)
                        .disabled(model.draft == nil || !artworkReady || model.preparing || queue.isPrinting || printing.isBusy || !queue.isLoaded
                                  || printer.isReadingRoll || !printing.printerReady(printer)
                                  || (model.hasPreparedQueue ? !queue.canStart : !queue.canPrepareNewBatch))
                        .accessibilityIdentifier("customLabels.print")
                }
            }.padding(16).background(.bar)
        }
        .toolbar {
            ToolbarItem(placement: .topBarTrailing) {
                ClearLabelPrintQueueButton(identifier: "customLabels.clearQueue", activityScreen: .customLabels,
                                           inventoryLocation: inventoryLocation)
            }
            ToolbarItemGroup(placement: .keyboard) {
                Spacer()
                Button("Done") { focused = nil }.fixedSize().frame(minWidth: 64, minHeight: 44)
                    .accessibilityIdentifier("customLabels.keyboardDone")
            }
        }
        .onAppear {
            if !printing.usesFixturePrinter { printer.startPriceTagsConnection() }
            model.paperSize = paperPreferences.size
            model.pricePosition = paperPreferences.pricePosition
            DiagnosticLog.shared.activity(.screen, screen: .customLabels, state: activityState)
        }
        .onDisappear { DiagnosticLog.shared.activity(.exit, screen: .customLabels, state: activityState) }
        .onChange(of: activityState) { _, state in
            DiagnosticLog.shared.activity(.state, screen: .customLabels, state: state)
        }
        .onChange(of: paperPreferences.size) { _, size in model.paperSize = size }
        .onChange(of: paperPreferences.pricePosition) { _, position in model.pricePosition = position }
        .onChange(of: choice.resolve(for: inventoryLocation), initial: true) { _, design in
            model.design = design
        }
        .onChange(of: tagSettings.sellerName, initial: true) { _, name in model.sellerName = name }
        .onChange(of: tagSettings.style, initial: true) { _, style in model.style = style }
        .onChange(of: model.kind) { _, _ in
            DiagnosticLog.shared.activity(.action, screen: .customLabels, action: .changeLayout)
            focused = nil
        }
        .modifier(LabelDirectPrintPresentation(controller: printing, queue: queue, printer: printer,
            onSuccess: { if let onPrintingCompleted { onPrintingCompleted() } else { dismiss() } },
            onReview: { showingQueue = true }))
        .task(id: designReady ? model.artworkDraft : nil) {
            bitmap = nil; previewDraft = nil; previewError = nil
            guard designReady, let draft = model.artworkDraft else { return }
            do {
                try await Task.sleep(for: .milliseconds(120))
                try Task.checkCancellation()
                guard designReady, model.artworkDraft == draft else { return }
                let raster = try model.previewRaster(for: draft)
                bitmap = InventoryLabelBitmap(raster: raster,
                    previewImage: try InventoryLabelRenderer.image(raster: raster, paper: draft.paperSize))
                previewDraft = draft
            } catch is CancellationError {} catch { previewError = error.localizedDescription }
        }
    }

    private var tagSection: some View {
        Section("Tag") {
            if model.graded == nil {
                Picker("Tag", selection: $model.kind) {
                    Text("Individual price").tag(CustomPriceTagModel.Kind.individual)
                    Text("2 for $1").tag(CustomPriceTagModel.Kind.bulk)
                    Text("Deal").tag(CustomPriceTagModel.Kind.promotion)
                }.pickerStyle(.segmented).accessibilityIdentifier("customLabels.tag")
            }
            switch model.kind {
            case .bulk:
                Text("Print extra 2 for $1 tags for cards or bins.").font(.caption).foregroundStyle(.secondary)
            case .promotion:
                promotionFields
            case .individual:
                HStack {
                    Text("$").foregroundStyle(.secondary)
                    TextField("Whole-dollar price", text: $model.price).keyboardType(.numberPad)
                        .focused($focused, equals: .price).accessibilityIdentifier("customLabels.price")
                }
                Text("Enter 0 for a write-in price. Inventory prices stay unchanged.")
                    .font(.caption).foregroundStyle(.secondary)
            }
        }
    }

    private var promotionFields: some View {
        Group {
            LabeledContent("Cards per deal") {
                TextField("3", text: $model.promotionQuantity)
                    .keyboardType(.numberPad).multilineTextAlignment(.trailing)
                    .focused($focused, equals: .dealCount).accessibilityIdentifier("customLabels.dealCount")
            }
            LabeledContent("Deal total ($)") {
                TextField("5", text: $model.promotionPrice)
                    .keyboardType(.numberPad).multilineTextAlignment(.trailing)
                    .focused($focused, equals: .dealTotal).accessibilityIdentifier("customLabels.dealTotal")
            }
            if let deal = model.artworkDraft {
                Text("\(deal.priceText) per deal. Each copy prints one sticker. This does not change checkout pricing.")
                    .font(.caption).foregroundStyle(.secondary)
            } else {
                Text("Enter 2–999 cards and a positive whole-dollar total.").font(.caption).foregroundStyle(.orange)
            }
        }
    }

    private var needsCardFields: Bool {
        if model.uses(.condition) { return true }
        return model.graded == nil && (model.uses(.name) || model.uses(.grade) || model.uses(.set) || model.uses(.number))
    }

    @ViewBuilder private var catalogFields: some View {
        if model.uses(.set) {
            TextField("Set", text: $model.setName).focused($focused, equals: .setName)
                .onSubmit {
                    if model.uses(.number) { focused = .number }
                    else { focused = model.graded == nil ? nil : .grade }
                }
                .accessibilityIdentifier("customLabels.set")
        }
        if model.uses(.number) {
            TextField("Card number", text: $model.number).focused($focused, equals: .number)
                .onSubmit { focused = model.graded == nil ? nil : .grade }
                .accessibilityIdentifier("customLabels.number")
        }
    }

    private var cardFields: some View {
        Section {
            if model.graded == nil && model.uses(.name) {
                TextField("Card name", text: $model.cardDescription).focused($focused, equals: .card)
                    .accessibilityIdentifier("customLabels.cardName")
            }
            if model.graded == nil { catalogFields }
            if model.uses(.condition) {
                TextField("Condition, e.g. NM", text: $model.condition).focused($focused, equals: .condition)
                    .textInputAutocapitalization(.characters).accessibilityIdentifier("customLabels.condition")
            }
            if model.graded == nil && model.uses(.grade) {
                TextField("Grader and grade, e.g. PSA 8", text: $model.grade).focused($focused, equals: .grade)
                    .textInputAutocapitalization(.characters).accessibilityIdentifier("customLabels.grade")
            }
        } header: {
            Text("Details on this design")
        } footer: {
            Text("Empty fields are left blank on the sticker.")
        }
    }

    private var labelsSection: some View {
        Section("Labels") {
            LabeledContent("Copies") {
                TextField("1", text: $model.copies).keyboardType(.numberPad).multilineTextAlignment(.trailing)
                    .focused($focused, equals: .copies).frame(minWidth: 60)
                    .accessibilityIdentifier("customLabels.copies")
            }
            Picker("Physical paper", selection: Binding(get: { paperPreferences.size }, set: { size in
                DiagnosticLog.shared.activity(.action, screen: .customLabels, action: .changePaper)
                paperPreferences.select(size)
                model.paperSize = paperPreferences.size
            })) {
                ForEach(paperPreferences.availableSizes) { paper in Text(paper.title).tag(paper) }
            }.disabled(paperPreferences.detectedProduct != nil)
                .accessibilityIdentifier("customLabels.paper")
            Text(paperNote).font(.caption).foregroundStyle(.secondary)
                .accessibilityIdentifier("customLabels.paperSource")
            PriceTagDesignPicker(location: inventoryLocation)
            if model.design == nil && model.kind == .individual && model.graded == nil {
                PriceTagStylePicker(identifier: "customLabels.style")
            }
            if model.design == nil && model.builtInStyle == .priceOnly {
                LabelPricePositionPicker(selection: Binding(get: { model.pricePosition }, set: { position in
                    DiagnosticLog.shared.activity(.action, screen: .customLabels, action: .changeLayout)
                    model.pricePosition = position
                    paperPreferences.selectPricePosition(position)
                }), identifier: "customLabels.pricePosition")
            }
        }
    }

    private var paperNote: String {
        if printer.isReadingRoll { return "Reading label measurements…" }
        if paperPreferences.detectedProduct != nil {
            return "Detected from roll. The design fits within the printer’s 12 mm head."
        }
        return "1–100 copies. Check that the paper size matches the loaded roll."
    }

    private var previewSection: some View {
        Section("Preview") {
            if !designReady && PriceTagDesignStore.shared.error != nil {
                Text("Reload templates or choose Built-in to print.").font(.footnote).foregroundStyle(.secondary)
            } else if designReady, let bitmap, let previewDraft, previewDraft == model.artworkDraft {
                let layout = previewDraft.design?.name ?? (previewDraft.style == .cardDetails
                    ? previewDraft.style.title : previewDraft.pricePosition.title)
                Image(uiImage: bitmap.previewImage).resizable().interpolation(.high).scaledToFit()
                    .frame(maxWidth: .infinity).padding(12).background(.white)
                    .clipShape(RoundedRectangle(cornerRadius: 12))
                    .accessibilityLabel("Price tag preview")
                    .accessibilityValue("\(previewDraft.priceDescription) · \(previewDraft.paperSize.title) · \(layout)")
                    .accessibilityIdentifier("customLabels.preview")
            } else if let previewError {
                Text(previewError).font(.footnote).foregroundStyle(.orange)
            } else if model.artworkDraft != nil {
                ProgressView("Preparing preview…")
            } else {
                Text(model.kind == .promotion ? "Enter the cards per deal and the total price." : "Enter a whole-dollar price.")
                    .font(.footnote).foregroundStyle(.secondary)
            }
            if model.graded != nil {
                Text("The card and grade appear in Print Order. Only the fields in the preview print.")
                    .font(.caption).foregroundStyle(.secondary)
            }
        }
    }

    private func gradedSection(_ context: GradedTagContext) -> some View {
        Section("Graded card") {
            if context.card.isEmpty {
                NavigationLink {
                    // Research can push its own prefilled editor. Keep this manual draft on the stack.
                    AnyView(PSAResearchFlow())
                } label: {
                    Label("Scan or Look Up a PSA Slab", systemImage: "barcode.viewfinder")
                }
                .accessibilityIdentifier("customLabels.psaResearch")
                TextField(model.uses(.set) || model.uses(.number) ? "Card name" : "Card, set and number", text: $model.cardDescription)
                    .autocorrectionDisabled().focused($focused, equals: .card)
                    .submitLabel(.next).onSubmit {
                        if model.uses(.set) { focused = .setName }
                        else { focused = model.uses(.number) ? .number : .grade }
                    }
                    .accessibilityIdentifier("customLabels.gradedCard")
                catalogFields
            } else {
                Text(context.card).font(.headline).accessibilityIdentifier("customLabels.gradedCard")
                if !context.variant.isEmpty {
                    Text(context.variant).font(.caption).foregroundStyle(.secondary)
                }
            }
            if context.grade.isEmpty {
                TextField("Grader and grade, e.g. PSA 8", text: $model.grade)
                    .textInputAutocapitalization(.characters).autocorrectionDisabled()
                    .submitLabel(.next).onSubmit { focused = .price }
                    .focused($focused, equals: .grade).accessibilityIdentifier("customLabels.grade")
            } else {
                LabeledContent("Grade", value: context.grade).accessibilityIdentifier("customLabels.grade")
            }
            if let valuation = context.valuation {
                LabeledContent(valuation.title, value: valuation.amount.money)
                    .accessibilityIdentifier("customLabels.valuation")
                if !context.suggestedPrice.isEmpty {
                    Text("Suggested tag $\(context.suggestedPrice) · Edit below")
                        .font(.caption).foregroundStyle(.secondary)
                }
            }
            Button("Check eBay Sold Listings", systemImage: "safari") {
                focused = nil
                showingSoldListings = true
            }
            .disabled(model.soldListingsURL == nil)
            .accessibilityIdentifier("customLabels.soldListings")
            if !model.cardDescription.isEmpty && !model.grade.isEmpty && model.gradedCardName == nil {
                Text("Use a shorter card name and grade for the print order.").font(.caption).foregroundStyle(.orange)
            } else {
                Text("Search sends the card name, set, number and grade when available. Check the variant on eBay, then tap Done to set your price.")
                    .font(.caption).foregroundStyle(.secondary)
            }
        }
    }

    private func prepareBatch(directPrint: Bool) {
        guard artworkReady, !printing.isBusy, !queue.isPrinting else { return }
        focused = nil
        model.paperSize = paperPreferences.size
        model.pricePosition = paperPreferences.pricePosition
        if model.hasPreparedQueue {
            submitBatch(directPrint: directPrint, replacingUnprinted: false)
        } else {
            printing.prepare(queue: queue) {
                submitBatch(directPrint: directPrint, replacingUnprinted: true)
            }
        }
    }

    private func submitBatch(directPrint: Bool, replacingUnprinted: Bool) {
        guard !printing.isBusy, !queue.isPrinting, artworkReady,
              !printer.isReadingRoll || (!directPrint && model.hasPreparedQueue),
              !directPrint || printing.printerReady(printer) else { return }
        DiagnosticLog.shared.activity(.action, screen: .customLabels,
            action: directPrint ? .printLabels : model.hasPreparedQueue ? .openQueue : .prepareLabels,
            state: activityState)
        let prepared = model.prepare(replacingUnprinted: replacingUnprinted)
        DiagnosticLog.shared.activity(.outcome, screen: .customLabels, action: .prepareLabels,
            state: DiagnosticActivityState(labelCount: model.draft?.copies,
                pendingCount: queue.pendingCount, completedCount: queue.completedCount,
                failedCount: queue.failedCount, uncertainCount: queue.uncertainCount, succeeded: prepared))
        guard prepared else { return }
        if directPrint && printing.start(queue: queue, printer: printer) { return }
        showingQueue = true
    }
}

/// Keep eBay's pages, login and browsing history in the system browser.
private struct SoldListingsBrowser: UIViewControllerRepresentable {
    let url: URL
    func makeUIViewController(context: Context) -> SFSafariViewController {
        SFSafariViewController(url: url)
    }
    func updateUIViewController(_ controller: SFSafariViewController, context: Context) {}
}
