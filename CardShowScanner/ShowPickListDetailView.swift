import SwiftUI

@MainActor struct ShowPickListDetailView: View {
    let listID: UUID
    let store: ShowPickListStore

    private enum Filter: Hashable { case remaining, all }
    private struct Change {
        let rowID: ShowPickListRowID
        let name: String
        let before: Int
        let after: Int
        let position: Int
        let planned: Int
    }
    private struct Editor: Identifiable {
        let target: ShowPickListTarget
        let position: Int
        var id: ShowPickListRowID { target.id }
    }
    private struct Load: Equatable {
        let listID: UUID
        let revision: Int
        let attempt: Int
        let hydrated: Bool
    }

    @State private var filter = Filter.remaining
    @State private var editing: Editor?
    @State private var history: [Change] = []
    @State private var groups: PickListGroups?
    @State private var loadError: String?
    @State private var attempt = 0
    @State private var locationLimit = 20
    @State private var rowLimits: [Int: Int] = [:]
    @State private var error: String?

    init(listID: UUID, store: ShowPickListStore) {
        self.listID = listID
        self.store = store
    }

    var body: some View {
        let list = store.list(id: listID)
        let revision = store.revision(for: listID)
        Group {
            if !store.isLoaded || loadError != nil {
                ContentUnavailableView {
                    Label("Couldn’t open pick lists", systemImage: "exclamationmark.circle")
                } description: {
                    Text(loadError ?? store.error ?? "Your saved pick lists could not be loaded.")
                } actions: {
                    Button("Retry") {
                        if !store.isLoaded { store.reload() }
                        loadError = nil
                        attempt += 1
                    }
                }
            } else if let list, let groups, groups.listID == listID, groups.revision == revision {
                checklist(list, groups: groups)
            } else {
                ProgressView("Opening pick list…")
            }
        }
        .navigationTitle(list?.name ?? "Pick List")
        .navigationBarTitleDisplayMode(.inline)
        .accessibilityIdentifier("showPickList.detail")
        .toolbar {
            if let change = history.last, groups?.listID == listID, store.isLoaded, list != nil {
                ToolbarItem(placement: .topBarTrailing) {
                    Button("Undo") { undo(change) }
                        .accessibilityHint("Restore the previous picked quantity for \(change.name).")
                        .accessibilityIdentifier("showPickList.undo")
                }
            }
        }
        .task(id: Load(listID: listID, revision: revision, attempt: attempt, hydrated: list != nil)) { await open() }
        .onChange(of: listID) { _, _ in
            history.removeAll()
            editing = nil
            filter = .remaining
            rowLimits.removeAll()
            locationLimit = 20
            loadError = nil
        }
        .sheet(item: $editing) { editor in
            PickListQuantityEditor(target: editor.target) { quantity in
                try setPicked(quantity, for: editor.target, position: editor.position)
            }
        }
        .failureAlert($error)
    }

    private func open() async {
        guard store.isLoaded else { return }
        if groups?.listID == listID, groups?.revision == store.revision(for: listID), store.list(id: listID) != nil { return }
        do {
            try await store.open(listID: listID)
            try Task.checkCancellation()
            guard let list = store.list(id: listID) else {
                loadError = "This pick list is no longer available."
                return
            }
            let revision = store.revision(for: listID)
            let work = Task.detached(priority: .userInitiated) { try PickListGroups(list: list, revision: revision) }
            let built = try await withTaskCancellationHandler(operation: { try await work.value }, onCancel: { work.cancel() })
            try Task.checkCancellation()
            guard revision == store.revision(for: listID) else { return }
            groups = built
            loadError = nil
        } catch {
            if !Task.isCancelled { loadError = error.localizedDescription }
        }
    }

    private func checklist(_ list: ShowPickList, groups: PickListGroups) -> some View {
        let sections = groups.sections.filter { filter == .all || $0.remaining > 0 }
        return List {
            Section {
                VStack(alignment: .leading, spacing: 8) {
                    Text("\(groups.picked.formatted()) of \(groups.planned.formatted()) picked")
                        .font(.headline).accessibilityIdentifier("showPickList.progress")
                    ProgressView(value: Double(groups.picked), total: Double(max(groups.planned, 1)))
                        .accessibilityHidden(true)
                    if groups.picked == groups.planned {
                        Label("Pick list complete", systemImage: "checkmark.circle.fill")
                            .foregroundStyle(.green).accessibilityIdentifier("showPickList.complete")
                    } else {
                        Text("\((groups.planned - groups.picked).formatted()) remaining")
                            .foregroundStyle(.secondary).accessibilityIdentifier("showPickList.remaining")
                    }
                    Text("Planned \(list.createdAt.formatted(date: .abbreviated, time: .omitted))")
                        .font(.caption).foregroundStyle(.secondary)
                }
                Picker("Show cards", selection: $filter) {
                    Text("Remaining").tag(Filter.remaining)
                    Text("All").tag(Filter.all)
                }
                .pickerStyle(.segmented).accessibilityIdentifier("showPickList.filter")
            }
            ForEach(sections.prefix(locationLimit)) { section in
                Section {
                    let limit = rowLimits[section.id] ?? 40
                    let positions = filter == .all
                        ? Array(section.offsets.indices.prefix(limit)) : Array(section.unfinished.prefix(limit))
                    ForEach(positions, id: \.self) { position in
                        let target = list.targets[section.offsets[position]]
                        PickListCardRow(target: target, toggle: { toggle(target, position: position) },
                            edit: { editing = Editor(target: target, position: position) })
                    }
                    if positions.count < (filter == .all ? section.offsets.count : section.unfinished.count) {
                        Button("Show more cards") { rowLimits[section.id] = limit + 40 }
                    }
                } header: {
                    HStack(alignment: .firstTextBaseline) {
                        Text(verbatim: section.title)
                            .font(.headline)
                            .accessibilityIdentifier("showPickList.location.\(section.id)")
                        Spacer()
                        Text("\(section.remaining.formatted()) remaining")
                            .font(.subheadline).foregroundStyle(.secondary)
                    }
                    .textCase(nil)
                }
            }
            if sections.count > locationLimit {
                Button("Show more locations") { locationLimit += 20 }
            }
        }
    }

    private func toggle(_ target: ShowPickListTarget, position: Int) {
        let quantity = target.remainingQuantity == 0 ? 0 : target.plannedQuantity
        do { try setPicked(quantity, for: target, position: position) }
        catch { self.error = error.localizedDescription }
    }

    private func setPicked(_ quantity: Int, for target: ShowPickListTarget, position: Int) throws {
        guard quantity != target.pickedQuantity else { return }
        let change = Change(rowID: target.id, name: target.stock.card.name, before: target.pickedQuantity, after: quantity,
                            position: position, planned: target.plannedQuantity)
        try apply(change, from: change.before, to: change.after)
        history.append(change)
    }

    private func apply(_ change: Change, from before: Int, to after: Int) throws {
        let revision = store.revision(for: listID)
        try store.setPickedQuantity(after, listID: listID, rowID: change.rowID, expectedPickedQuantity: before)
        if groups?.listID == listID, groups?.revision == revision {
            groups?.update(locationID: change.rowID.locationID, position: change.position, delta: after - before,
                           complete: after == change.planned, revision: store.revision(for: listID))
        }
    }

    private func undo(_ change: Change) {
        do {
            try apply(change, from: change.after, to: change.before)
            history.removeLast()
        } catch {
            self.error = error.localizedDescription
        }
    }
}

/// Only location names are sorted. Card rows retain their saved order within each physical location.
private struct PickListGroups: Sendable {
    struct LocationSection: Identifiable, Sendable {
        let id: Int
        var title: String
        var remaining = 0
        var offsets: [Int] = []
        var unfinished = IndexSet()
    }

    private(set) var sections: [LocationSection] = []
    private var positions: [Int: Int] = [:]
    private(set) var planned = 0
    private(set) var picked = 0
    private(set) var revision: Int
    let listID: UUID

    init(list: ShowPickList, revision: Int) throws {
        listID = list.id
        self.revision = revision
        var countsByName: [String: Int] = [:]
        for (offset, target) in list.targets.enumerated() {
            if offset.isMultiple(of: 2_048) { try Task.checkCancellation() }
            let location = target.stock.location
            let section: Int
            if let existing = positions[location.id] {
                section = existing
            } else {
                section = sections.count
                positions[location.id] = section
                countsByName[location.name, default: 0] += 1
                sections.append(LocationSection(id: location.id, title: location.name))
            }
            planned += target.plannedQuantity
            picked += target.pickedQuantity
            if target.remainingQuantity > 0 {
                let position = sections[section].offsets.count
                sections[section].unfinished.insert(position)
                sections[section].remaining += target.remainingQuantity
            }
            sections[section].offsets.append(offset)
        }
        sections.sort {
            let order = $0.title.localizedStandardCompare($1.title)
            return order == .orderedSame ? $0.id < $1.id : order == .orderedAscending
        }
        for index in sections.indices {
            let id = sections[index].id
            positions[id] = index
            if countsByName[sections[index].title, default: 0] > 1 { sections[index].title += " (#\(id))" }
        }
    }

    mutating func update(locationID: Int, position: Int, delta: Int, complete: Bool, revision: Int) {
        guard let section = positions[locationID] else { return }
        self.revision = revision
        picked += delta
        sections[section].remaining -= delta
        if complete { sections[section].unfinished.remove(position) }
        else { sections[section].unfinished.insert(position) }
    }
}

private struct PickListCardRow: View {
    let target: ShowPickListTarget
    let toggle: () -> Void
    let edit: () -> Void

    var body: some View {
        let card = target.stock.card
        let key = "\(target.id.locationID).\(target.id.inventoryID)"
        let complete = target.remainingQuantity == 0
        let collector = card.number.isEmpty || card.number.hasPrefix("#") ? card.number : "#" + card.number
        let set = [card.set, collector].filter { !$0.isEmpty }.joined(separator: " · ")
        let variant = [card.identity.game, card.identity.printing, card.identity.condition, card.identity.language]
            .filter { !$0.isEmpty }.joined(separator: " · ")
        return HStack(alignment: .top, spacing: 8) {
            Button(action: toggle) {
                Image(systemName: complete ? "checkmark.circle.fill" : target.pickedQuantity > 0 ? "circle.lefthalf.filled" : "circle")
                    .font(.title2).foregroundStyle(complete ? Color.green : Color.accentColor)
                    .frame(minWidth: 44, minHeight: 44)
            }
            .buttonStyle(.borderless)
            .accessibilityLabel(complete ? "Unpick \(card.name)" : "Pick all \(card.name)")
            .accessibilityValue("\(target.pickedQuantity) of \(target.plannedQuantity) picked")
            .accessibilityIdentifier("showPickList.toggle." + key)

            VStack(alignment: .leading, spacing: 3) {
                Text(verbatim: card.name).font(.headline)
                if !set.isEmpty { Text(verbatim: set).font(.subheadline) }
                if !variant.isEmpty { Text(verbatim: variant).font(.caption).foregroundStyle(.secondary) }
                if let price = card.marketPrice {
                    Text("\(price.money) each").font(.caption).foregroundStyle(.secondary)
                }
                Button(action: edit) {
                    HStack(spacing: 6) {
                        Text("\(target.pickedQuantity.formatted()) of \(target.plannedQuantity.formatted()) picked · \(target.remainingQuantity.formatted()) remaining")
                        Image(systemName: "pencil")
                    }
                    .font(.subheadline)
                    .frame(minHeight: 44, alignment: .leading)
                }
                .buttonStyle(.borderless)
                .accessibilityLabel("Edit picked quantity for \(card.name)")
                .accessibilityValue("\(target.pickedQuantity) of \(target.plannedQuantity) picked, \(target.remainingQuantity) remaining")
                .accessibilityIdentifier("showPickList.quantity." + key)
            }
        }
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("showPickList.row." + key)
    }
}

@MainActor private struct PickListQuantityEditor: View {
    @Environment(\.dismiss) private var dismiss
    let target: ShowPickListTarget
    let save: (Int) throws -> Void
    @State private var text: String
    @State private var error: String?

    init(target: ShowPickListTarget, save: @escaping (Int) throws -> Void) {
        self.target = target
        self.save = save
        _text = State(initialValue: String(target.pickedQuantity))
    }

    private var count: Int? {
        guard let value = Int(text), (0...target.plannedQuantity).contains(value) else { return nil }
        return value
    }

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    LabeledContent("Target", value: target.plannedQuantity.formatted())
                    HStack {
                        Text("Picked")
                        TextField("Picked quantity", text: $text)
                            .keyboardType(.numberPad).multilineTextAlignment(.trailing)
                            .accessibilityIdentifier("showPickList.quantityField")
                        Stepper("Adjust picked quantity", value: Binding(
                            get: { count ?? target.pickedQuantity },
                            set: { text = String($0) }
                        ), in: 0...target.plannedQuantity)
                        .labelsHidden().fixedSize().accessibilityIdentifier("showPickList.quantityStepper")
                    }
                } header: {
                    Text(verbatim: target.stock.card.name).textCase(nil)
                } footer: {
                    Text("Enter a whole number from 0 to \(target.plannedQuantity.formatted()).")
                }
            }
            .navigationTitle("Picked Quantity").navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") { dismiss() }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Save") {
                        guard let count else { return }
                        do { try save(count); dismiss() }
                        catch { self.error = error.localizedDescription }
                    }
                    .disabled(count == nil || count == target.pickedQuantity)
                    .accessibilityIdentifier("showPickList.saveQuantity")
                }
            }
            .failureAlert($error)
        }
    }
}
