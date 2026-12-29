import SwiftUI

@MainActor struct InventoryCheckCountingView: View {
    let model: InventoryCheckModel
    let onReview: () -> Void
    @State private var checklist = false
    @State private var search = ""
    @State private var editing: InventoryCheckRow?
    @GestureState private var drag = CGSize.zero
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        let totals = model.totals
        VStack(spacing: 12) {
            VStack(spacing: 8) {
                Picker("Check mode", selection: $checklist) {
                    Text("Swipe").tag(false)
                    Text("Checklist").tag(true)
                }.pickerStyle(.segmented).accessibilityIdentifier("inventoryCheck.mode")
                HStack {
                    VStack(alignment: .leading, spacing: 3) {
                        Text("\(totals.kept + totals.missing) of \(totals.expected) checked")
                            .font(.subheadline.weight(.semibold))
                            .accessibilityIdentifier("inventoryCheck.progress")
                        Text("\(totals.missing) missing · \(totals.skipped) skipped")
                            .font(.caption).foregroundStyle(.secondary)
                    }.monospacedDigit()
                    Spacer()
                    Button("Undo", systemImage: "arrow.uturn.backward") { model.undo() }
                        .font(.subheadline).disabled(!model.canUndo)
                        .accessibilityIdentifier("inventoryCheck.undo")
                }
                ProgressView(value: Double(totals.kept + totals.missing), total: Double(max(1, totals.expected)))
                    .accessibilityLabel("Copies checked")
            }.padding(.horizontal)
            if checklist {
                countList
            } else if let row = model.current {
                swipeView(row).padding(.horizontal)
            } else {
                ScrollView {
                    VStack(spacing: 16) {
                        Image(systemName: "checklist").font(.largeTitle).foregroundStyle(.tint)
                        Text(totals.skipped > 0 ? "Some cards were skipped" : "All cards checked")
                            .font(.title2.bold())
                        Text("Your counts are saved. Inventory changes only when you confirm them in Review.")
                            .foregroundStyle(.secondary)
                        if totals.skipped > 0 {
                            Button("Check Skipped Cards") { model.revisitSkipped() }
                                .buttonStyle(.borderedProminent).accessibilityIdentifier("inventoryCheck.revisit")
                        }
                        Button("Edit Checklist") { checklist = true }.buttonStyle(.bordered)
                    }.multilineTextAlignment(.center).padding(28)
                }
            }
        }
        .background(Color(uiColor: .systemGroupedBackground))
        .navigationTitle("Check Inventory").navigationBarTitleDisplayMode(.inline)
        .quickFeedback(.inventory, screen: "Check Inventory")
        .toolbar {
            ToolbarItem(placement: .topBarTrailing) {
                Button("Review", action: onReview).bold().accessibilityIdentifier("inventoryCheck.review")
            }
        }
        .sheet(item: $editing) { row in
            InventoryCheckCountEditor(row: row) { count in
                editing = nil
                model.setCount(count, for: row.id)
            }
        }
    }

    private func swipeView(_ row: InventoryCheckRow) -> some View {
        VStack(spacing: 12) {
            ViewThatFits(in: .vertical) {
                face(row, large: true).fixedSize(horizontal: false, vertical: true)
                    .gesture(swipe(row))
                face(row, large: false).fixedSize(horizontal: false, vertical: true)
                    .gesture(swipe(row))
                // Leave long descriptions scrollable. The artwork remains a swipe target.
                ScrollView { face(row, large: false, scrolling: true) }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .background(Color(uiColor: .secondarySystemGroupedBackground), in: RoundedRectangle(cornerRadius: 22))
            .offset(x: reduceMotion ? 0 : min(70, max(-70, drag.width * 0.45)),
                    y: reduceMotion ? 0 : min(0, max(-40, drag.height * 0.35)))
            .id(row.id)
            if row.expected > 1 {
                Button("Set Remaining Copies", systemImage: "number") { editing = row }
                    .buttonStyle(.bordered).accessibilityIdentifier("inventoryCheck.setCount")
            }
            HStack(spacing: 8) {
                decision("Don’t Have", symbol: "arrow.left", color: .orange, id: "missing") {
                    model.setCount(0, for: row.id)
                }
                decision("Skip", symbol: "arrow.up", color: .secondary, id: "skip") {
                    model.setCount(nil, for: row.id)
                }
                decision("Still Have", symbol: "arrow.right", color: .teal, id: "have") {
                    model.setCount(row.expected, for: row.id)
                }
            }
        }.padding(.bottom, 12)
    }

    private func swipe(_ row: InventoryCheckRow) -> some Gesture {
        DragGesture(minimumDistance: 20, coordinateSpace: .global)
            .updating($drag) { value, offset, _ in offset = value.translation }
            .onEnded { value in
                guard model.current?.id == row.id else { return }
                let delta = value.translation
                if abs(delta.width) >= 60, abs(delta.width) > abs(delta.height) {
                    model.setCount(delta.width > 0 ? row.expected : 0, for: row.id)
                } else if delta.height <= -60, -delta.height > abs(delta.width) {
                    model.setCount(nil, for: row.id)
                }
            }
    }

    private func decision(_ title: String, symbol: String, color: Color, id: String,
                          action: @escaping () -> Void) -> some View {
        Button(action: action) {
            VStack(spacing: 4) {
                Image(systemName: symbol).font(.headline).foregroundStyle(color)
                Text(title).font(.subheadline.weight(.semibold)).multilineTextAlignment(.center)
            }
            .frame(maxWidth: .infinity, minHeight: 54).padding(.vertical, 4)
            .background(color.opacity(0.13), in: RoundedRectangle(cornerRadius: 14))
        }.buttonStyle(.plain).accessibilityIdentifier("inventoryCheck." + id)
    }

    private func face(_ row: InventoryCheckRow, large: Bool, scrolling: Bool = false) -> some View {
        VStack(spacing: 10) {
            Label(row.location.title, systemImage: "shippingbox").font(.subheadline.weight(.medium)).foregroundStyle(.tint)
            ShowInventoryArtwork(card: row.card, width: large ? 150 : 80, context: .detail)
                .contentShape(Rectangle()).gesture(swipe(row), including: scrolling ? .gesture : .none)
            Text(row.card.name).font(.title2.bold()).accessibilityIdentifier("inventoryCheck.current")
            Text(details(row)).font(.subheadline).foregroundStyle(.secondary)
            if let source = row.source { Text(source).font(.caption).foregroundStyle(.secondary) }
            Divider()
            Text(row.expected == 1 ? "1 copy expected" : "\(row.expected) copies expected").font(.headline)
            if let price = price(row) { Text(price).font(.subheadline.monospacedDigit()) }
        }
        .multilineTextAlignment(.center).padding(16)
        .frame(maxWidth: .infinity).contentShape(Rectangle())
    }

    private func details(_ row: InventoryCheckRow) -> String {
        let identity = row.card.identity
        return [showCardSetLabel(row.card), identity.game, identity.printing, identity.condition, identity.language]
            .filter { !$0.isEmpty }.joined(separator: " · ")
    }

    private func checklistInfo(_ row: InventoryCheckRow) -> String {
        let fields: [String?] = [row.location.title, row.source, price(row)]
        return fields.compactMap { $0 }.joined(separator: " · ")
    }

    private func price(_ row: InventoryCheckRow) -> String? {
        if let tag = row.lastPrinted { return "Last printed tag \(tag)" }
        return row.card.marketPrice.map { "Last market price \($0.money)" }
    }

    private var filtered: [InventoryCheckRow] {
        let text = search.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return model.rows }
        return model.rows.filter { row in
            [row.card.name, details(row), row.location.title, row.source ?? "", row.card.identity.skuID ?? ""]
                .joined(separator: " ").localizedCaseInsensitiveContains(text)
        }
    }

    private var countList: some View {
        List(filtered) { row in
            let status = row.counted.map { "\($0) of \(row.expected) on hand" }
                ?? (row.skipped ? "Skipped" : "\(row.expected) to check")
            Button { editing = row } label: {
                HStack {
                    ShowInventoryArtwork(card: row.card, width: 46, context: .thumbnail)
                    VStack(alignment: .leading, spacing: 4) {
                        Text(row.card.name).font(.headline)
                        Text(details(row)).font(.caption).foregroundStyle(.secondary)
                        Text(checklistInfo(row)).font(.caption).foregroundStyle(.secondary)
                        Text(status).font(.subheadline.bold())
                            .foregroundStyle(row.missing > 0 || row.skipped ? Color.orange : Color.primary)
                    }
                    Spacer()
                    Image(systemName: row.counted == nil ? "circle" : "checkmark.circle.fill").foregroundStyle(.tint)
                }.contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel("\(row.card.name), \(details(row)), \(checklistInfo(row))")
            .accessibilityValue(status)
            .accessibilityHint("Edit remaining copies")
            .accessibilityIdentifier("inventoryCheck.row." + row.id.uuidString)
            .swipeActions(edge: .leading) {
                Button("Still Have") { model.setCount(row.expected, for: row.id) }.tint(.teal)
            }
            .swipeActions(edge: .trailing) {
                Button("Don’t Have") { model.setCount(0, for: row.id) }.tint(.orange)
                Button("Skip") { model.setCount(nil, for: row.id) }
            }
        }
        .listStyle(.plain).scrollDismissesKeyboard(.immediately)
        .searchable(text: $search, placement: .navigationBarDrawer(displayMode: .always),
                    prompt: "Card, set, SKU or location")
    }
}

@MainActor private struct InventoryCheckCountEditor: View {
    @Environment(\.dismiss) private var dismiss
    let row: InventoryCheckRow
    let save: (Int?) -> Void
    @State private var text: String

    init(row: InventoryCheckRow, save: @escaping (Int?) -> Void) {
        self.row = row
        self.save = save
        _text = State(initialValue: String(row.counted ?? row.expected))
    }

    private var count: Int? {
        guard let value = Int(text), (0...row.expected).contains(value) else { return nil }
        return value
    }

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    Text(row.card.name).font(.headline)
                    Text("\(row.location.title) · \(row.card.identity.condition)").foregroundStyle(.secondary)
                    LabeledContent("Expected", value: row.expected.formatted())
                    HStack {
                        TextField("Copies on hand", text: $text).keyboardType(.numberPad)
                            .accessibilityIdentifier("inventoryCheck.quantity")
                        Stepper("Adjust count", value: Binding(get: { count ?? row.expected },
                            set: { text = String($0) }), in: 0...row.expected).labelsHidden().fixedSize()
                    }
                } footer: {
                    Text("Enter the number you still have, from 0 to \(row.expected).")
                }
                Button("Skip for Now") { save(nil) }.accessibilityIdentifier("inventoryCheck.skipCount")
            }
            .navigationTitle("Remaining Copies").navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Save") { if let count { save(count) } }.disabled(count == nil)
                        .accessibilityIdentifier("inventoryCheck.saveCount")
                }
            }
        }
    }
}
