import SwiftUI
import UniformTypeIdentifiers

@MainActor struct InventoryCheckView: View {
    @Environment(\.dismiss) private var dismiss
    @State private var model: InventoryCheckModel
    @State private var location: ShowInventoryLocation?
    @State private var order: InventoryCheckOrder = .name
    @State private var counting = false
    @State private var reviewing = false
    @State private var confirmingDiscard = false

    init(store: ShowBudgetStore) {
        _model = State(initialValue: InventoryCheckModel(store: store, url: InventoryCheckModel.defaultURL,
            locations: { ShowWebsiteLocations.shared.availableLocations },
            printedTags: { scope, items in
                InventoryLabelBatch.lastPrintedTexts(in: store, location: scope, sourceID: nil, items: items,
                    approvals: TagApprovalStore.shared, queueEntries: LabelPrintQueue.shared.entries)
            }))
    }

    var body: some View {
        NavigationStack {
            Group {
                if counting {
                    InventoryCheckCountingView(model: model) { reviewing = true }
                } else {
                    setup
                }
            }
            .toolbar {
                ToolbarItem(placement: .topBarLeading) {
                    Button("Close") { dismiss() }.accessibilityIdentifier("inventoryCheck.close")
                }
            }
            .navigationDestination(isPresented: $reviewing) {
                InventoryCheckReview(model: model, onFinish: { dismiss() })
            }
        }
        .alert("Inventory Check", isPresented: Binding(
            get: { model.error != nil || model.notice != nil },
            set: { if !$0 { model.error = nil; model.notice = nil } })) {
            Button("OK") {}
        } message: { Text(model.error ?? model.notice ?? "") }
    }

    private var setup: some View {
        Form {
            if !model.store.isLoaded {
                Section {
                    Text("Local inventory is unavailable.")
                    Button("Retry") { model.store.reload(); model.reload() }
                }
            } else if model.loadFailed {
                Section {
                    Text("Couldn’t open your saved count. Your inventory is separate and hasn’t been cleared.")
                    Button("Retry") { model.reload() }
                    discardButton
                }
            } else if let date = model.savedDate {
                Section("Saved check") {
                    Text(model.savedLocations.map(\.title).joined(separator: ", ")).font(.headline)
                    Text("Started \(date.formatted(date: .abbreviated, time: .shortened))")
                        .font(.subheadline).foregroundStyle(.secondary)
                    LabeledContent("Entries checked", value: "\(model.savedReviewed) of \(model.savedEntries)")
                    Button("Resume Check", systemImage: "play.fill") { counting = model.resume() }
                        .accessibilityIdentifier("inventoryCheck.resume")
                    discardButton
                }
            } else {
                Section {
                    Label("Count what came home", systemImage: "checklist").font(.headline)
                    Text("Start with available local stock after recorded sales. Each card keeps its condition, printing and last tag.")
                        .font(.subheadline).foregroundStyle(.secondary)
                }
                Section {
                    Picker("Inventory", selection: $location) {
                        Text("All Inventory").tag(nil as ShowInventoryLocation?)
                        ForEach(model.locations) { item in Text(item.title).tag(Optional(item)) }
                    }.accessibilityIdentifier("inventoryCheck.location")
                    Picker("Order", selection: $order) {
                        ForEach(InventoryCheckOrder.allCases, id: \.self) { value in
                            Text(value.rawValue).tag(value)
                        }
                    }.accessibilityIdentifier("inventoryCheck.order")
                } footer: {
                    Text("Includes all games and sources, one location at a time. Scan / Added Order uses the order cards first entered inventory.")
                }
                Section {
                    Button {
                        counting = model.start(location: location, order: order)
                    } label: {
                        Label("Start Check", systemImage: "play.fill").frame(maxWidth: .infinity)
                    }
                    .buttonStyle(.borderedProminent).controlSize(.large)
                    .disabled(model.locations.isEmpty || model.store.isSaving)
                    .accessibilityIdentifier("inventoryCheck.start")
                } footer: {
                    Text("Close at any time to save your place. Missing cards stay in stock until you review and confirm changes.")
                }
            }
        }
        .navigationTitle("Check Inventory").navigationBarTitleDisplayMode(.inline)
        .alert("Discard saved check?", isPresented: $confirmingDiscard) {
            Button("Cancel", role: .cancel) {}
            Button("Discard Check", role: .destructive) { _ = model.discard() }
        } message: {
            Text("Only the saved count and pending decisions will be removed. Your inventory and transaction history will stay intact.")
        }
    }

    private var discardButton: some View {
        Button("Discard Check", role: .destructive) { confirmingDiscard = true }
            .accessibilityIdentifier("inventoryCheck.discard")
    }
}

@MainActor private struct InventoryCheckReview: View {
    let model: InventoryCheckModel
    let onFinish: () -> Void
    @State private var saleAmount = ""
    @State private var showID: UUID?
    @State private var confirming = false
    @State private var exporting = false
    @State private var csv = ""
    @FocusState private var enteringAmount: Bool

    private var selectedShow: ShowBudgetEvent? { model.shows.first { $0.id == showID } }
    private var proceeds: Int64? {
        guard let cents = ShowBudgetMoney.parse(saleAmount), cents > 0 else { return nil }
        return cents
    }

    var body: some View {
        let totals = model.totals
        let missing = model.rows.filter { $0.missing > 0 }
        List {
            Section {
                Text("\(totals.expected) expected · \(totals.kept) kept · \(totals.missing) missing · \(totals.skipped) skipped · \(totals.unreviewed) unchecked")
                    .font(.headline.monospacedDigit()).accessibilityIdentifier("inventoryCheck.summary")
                if totals.outstanding > 0 {
                    Text("\(totals.outstanding) copies will stay open for review. Skipped and unchecked cards keep their current stock.")
                        .font(.subheadline).foregroundStyle(.secondary)
                }
                if !missing.isEmpty {
                    Button("Export Missing Cards CSV", systemImage: "square.and.arrow.up") {
                        csv = model.missingCSV
                        exporting = true
                    }.accessibilityIdentifier("inventoryCheck.export")
                }
            }
            if totals.sold > 0 { saleSection(totals.sold) }
            if !missing.isEmpty {
                Section {
                    Menu {
                        actions(for: nil, sources: Set(missing.map(\.location)))
                    } label: {
                        Label("Set All Missing", systemImage: "checklist")
                    }.accessibilityIdentifier("inventoryCheck.bulk")
                    ForEach(missing) { row in decision(row) }
                } header: {
                    Text("Missing cards")
                } footer: {
                    Text("Only missing copies are affected. Remove from Inventory records no income. A move keeps the copies in your local inventory.")
                }
            } else if totals.outstanding == 0 {
                Label("All copies accounted for", systemImage: "checkmark.circle.fill").foregroundStyle(.teal)
            }
        }
        .navigationTitle("Review Count").navigationBarTitleDisplayMode(.inline)
        .quickFeedback(.inventory, screen: "Review Count")
        .scrollDismissesKeyboard(.interactively)
        .safeAreaInset(edge: .bottom) { confirmationBar(totals) }
        .toolbar {
            ToolbarItemGroup(placement: .keyboard) {
                Spacer()
                Button("Done") { enteringAmount = false }
            }
        }
        .onAppear {
            if model.shows.count == 1 { showID = model.shows.first?.id }
        }
        .alert("Apply inventory changes?", isPresented: $confirming) {
            Button("Cancel", role: .cancel) {}
            Button("Confirm Changes") {
                if model.apply(showID: totals.sold > 0 ? showID : nil, saleCents: totals.sold > 0 ? proceeds : nil) {
                    onFinish()
                }
            }
        } message: { Text(confirmationText(totals, missing: missing)) }
        .fileExporter(isPresented: $exporting, document: CSVDocument(text: csv),
                      contentType: .commaSeparatedText, defaultFilename: "Missing-Cards") { result in
            if case .failure(let error) = result { model.error = error.localizedDescription }
        }
    }

    private func saleSection(_ copies: Int) -> some View {
        Section {
            if model.shows.isEmpty {
                Text("No current or past show is available. Keep these cards for review and set up the show in Budget.")
            } else {
                Picker("Show", selection: $showID) {
                    Text("Choose show").tag(nil as UUID?)
                    ForEach(model.shows) { show in
                        let date = (show.startDate ?? show.createdAt).formatted(date: .abbreviated, time: .omitted)
                        Text("\(show.name) · \(date)").tag(Optional(show.id))
                    }
                }.accessibilityIdentifier("inventoryCheck.show")
                HStack {
                    Text("Total received")
                    Spacer()
                    Text("$")
                    TextField("0.00", text: $saleAmount)
                        .multilineTextAlignment(.trailing).keyboardType(.decimalPad)
                        .focused($enteringAmount).accessibilityIdentifier("inventoryCheck.saleAmount")
                }
            }
        } header: {
            Text(copies == 1 ? "Missed sale · 1 copy" : "Missed sale · \(copies) copies")
        } footer: {
            Text("Enter the actual combined proceeds. This creates one sale receipt now for the selected show, even if it ended. Exclude sales already recorded.")
        }
    }

    private func decision(_ row: InventoryCheckRow) -> some View {
        let identity = row.card.identity
        let details = [showCardSetLabel(row.card), identity.printing, identity.condition, identity.language, row.location.title]
            .filter { !$0.isEmpty }.joined(separator: " · ")
        return Menu {
            actions(for: row.id, sources: [row.location])
        } label: {
            HStack(spacing: 12) {
                ShowInventoryArtwork(card: row.card, width: 42, context: .thumbnail)
                VStack(alignment: .leading, spacing: 4) {
                    Text(row.card.name).font(.headline).foregroundStyle(.primary)
                    Text(details).font(.caption).foregroundStyle(.secondary)
                    Text("\(row.missing) of \(row.expected) missing").font(.subheadline.weight(.medium))
                    if row.hasMultipleLots && row.missing < row.expected {
                        Text("Oldest copies first").font(.caption).foregroundStyle(.secondary)
                    }
                    Text(row.action.title).font(.subheadline).foregroundStyle(.tint)
                }
                Spacer()
                Image(systemName: "chevron.up.chevron.down").font(.caption)
            }.contentShape(Rectangle())
        }
        .accessibilityLabel("\(row.card.name), \(details), \(row.missing) of \(row.expected) missing")
        .accessibilityValue(row.action.title).accessibilityIdentifier("inventoryCheck.decision." + row.id.uuidString)
    }

    @ViewBuilder private func actions(for id: UUID?, sources: Set<ShowInventoryLocation>) -> some View {
        action(.sold, for: id)
        action(.remove, for: id)
        ForEach(model.locations.filter { !sources.contains($0) }) { destination in
            action(.move(destination), for: id)
        }
        action(.review, for: id)
    }

    private func action(_ choice: InventoryCheckAction, for id: UUID?) -> some View {
        Button(choice.title) {
            let sold = model.totals.sold
            model.decide(choice, for: id)
            if sold != model.totals.sold { saleAmount = "" }
        }
    }

    private func confirmationBar(_ totals: InventoryCheckTotals) -> some View {
        let issues = totals.sold > 0 && (selectedShow == nil || proceeds == nil)
        return VStack(spacing: 8) {
            if totals.changing > 0 {
                Text("\(totals.sold) sold · \(totals.removed) removed · \(totals.moved) moved")
                    .font(.subheadline.weight(.medium))
                if issues {
                    Text(selectedShow == nil ? "Choose a show for the sale." : "Enter the total you received above.")
                        .font(.footnote).foregroundStyle(.secondary)
                }
                Button("Apply Changes") {
                    enteringAmount = false
                    confirming = true
                }.buttonStyle(.borderedProminent).disabled(issues || model.store.isSaving || model.loadFailed)
                    .accessibilityIdentifier("inventoryCheck.apply")
            } else if totals.outstanding > 0 {
                Button("Save for Later", action: onFinish).buttonStyle(.borderedProminent)
            } else {
                Button("Finish Check") {
                    if model.apply(showID: nil, saleCents: nil) { onFinish() }
                }.buttonStyle(.borderedProminent).accessibilityIdentifier("inventoryCheck.finish")
            }
        }.controlSize(.large).padding().frame(maxWidth: .infinity).background(.bar)
    }

    private func confirmationText(_ totals: InventoryCheckTotals, missing: [InventoryCheckRow]) -> String {
        var lines: [String] = []
        if let show = selectedShow, let proceeds, totals.sold > 0 {
            lines.append("Record \(totals.sold) sold for \(ShowBudgetMoney.decimal(proceeds).money) at \(show.name).")
        }
        if totals.removed > 0 { lines.append("Remove \(totals.removed) without recording a sale.") }
        let destinations = Set(missing.compactMap { row -> String? in
            if case .move(let to) = row.action { return to.title }
            return nil
        })
        if totals.moved > 0 { lines.append("Move \(totals.moved) to \(destinations.sorted().joined(separator: ", ")).") }
        if totals.outstanding > 0 { lines.append("Keep \(totals.outstanding) for later review.") }
        lines.append("These changes apply only to this local inventory.")
        return lines.joined(separator: "\n")
    }
}
