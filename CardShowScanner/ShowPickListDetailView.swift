import SwiftUI

@MainActor struct ShowPickListDetailView: View {
    let listID: UUID
    let store: ShowPickListStore

    private enum Filter: Hashable { case remaining, deferred, all }
    private let provider: (any ShowPickInventoryProviding)?
    private struct Change {
        let rowID: ShowPickListRowID
        let name: String
        let before: ShowPickListProgress
        let after: ShowPickListProgress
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
    @State private var editingPlan: PlanEdit?
    @State private var showDestination = false
    @State private var reviewing = false

    private struct PlanEdit: Identifiable {
        let list: ShowPickList
        let revision: Int
        var id: UUID { list.id }
    }
    @State private var history: [Change] = []
    @State private var groups: PickListGroups?
    @State private var loadError: String?
    @State private var attempt = 0
    @State private var locationLimit = 20
    @State private var rowLimits: [Int: Int] = [:]
    @State private var error: String?

    init(listID: UUID, store: ShowPickListStore, provider: (any ShowPickInventoryProviding)? = nil) {
        self.provider = provider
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
            } else if let list, let summary = store.summary(for: listID), let groups,
                      groups.listID == listID, groups.revision == revision {
                if !summary.hasStarted || reviewing {
                    checklist(list, groups: groups, summary: summary)
                } else {
                    run(list, groups: groups, summary: summary)
                }
            } else {
                ProgressView("Opening pick list…")
            }
        }
        .navigationTitle(list?.name ?? "Pick List")
        .quickFeedback(.inventory, screen: "Pick list details")
        .navigationBarTitleDisplayMode(.inline)
        .accessibilityIdentifier("showPickList.detail")
        .toolbar {
            if let change = history.last, groups?.listID == listID, store.isLoaded, store.summary(for: listID)?.isComplete == false {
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
            editingPlan = nil
            reviewing = false
            editing = nil
            filter = .remaining
            rowLimits.removeAll()
            locationLimit = 20
            loadError = nil
        }
        .sheet(item: $editing) { editor in
            PickListQuantityEditor(target: editor.target) { quantity in
                let disposition = quantity == editor.target.plannedQuantity ? .pending : editor.target.disposition
                try changeProgress(.init(pickedQuantity: quantity, disposition: disposition), target: editor.target, position: editor.position)
            }
        }
        .sheet(item: $editingPlan) { plan in
            NavigationStack {
                ShowPickListBuilderView(store: store, provider: provider, editing: plan.list, expectedRevision: plan.revision) { _ in
                    editingPlan = nil
                    history.removeAll()
                }
            }
        }
        .sheet(isPresented: $showDestination) {
            PickListDestinationChooser(provider: provider) { destination in
                guard let groups else { throw ShowPickListStoreFailure.changed }
                try store.assignDestination(destination, listID: listID, expectedRevision: groups.revision)
                self.groups?.acknowledge(revision: store.revision(for: listID))
                showDestination = false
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

    private func run(_ list: ShowPickList, groups: PickListGroups, summary: ShowPickListSummary) -> some View {
        let current = groups.next(in: list, preferred: summary.cursor)
        return ShowPickListRunView(list: list, summary: summary, revision: groups.revision, current: current,
            locations: groups.pendingLocations(in: list),
            jump: { rowID in
                do {
                    try store.setCursor(rowID, listID: listID, expectedRevision: groups.revision)
                    self.groups?.acknowledge(revision: store.revision(for: listID))
                } catch { self.error = error.localizedDescription }
            },
            editCount: { card in editing = Editor(target: card.target, position: card.position) },
            update: { card, progress in
                do {
                    try changeProgress(progress, target: card.target, position: card.position)
                } catch { self.error = error.localizedDescription }
            },
            review: {
                filter = list.pendingQuantity == 0 && list.skippedQuantity + list.missingQuantity > 0 ? .deferred : .all
                reviewing = true
            },
            chooseDestination: { showDestination = true },
            finish: {
                do {
                    try store.finishPicking(listID: listID, expectedRevision: groups.revision)
                    self.groups?.acknowledge(revision: store.revision(for: listID))
                    history.removeAll()
                } catch { self.error = error.localizedDescription }
            }, reopen: {
                do {
                    try store.reopenPicking(listID: listID, expectedRevision: groups.revision)
                    self.groups?.acknowledge(revision: store.revision(for: listID))
                    filter = list.skippedQuantity + list.missingQuantity > 0 ? .deferred : .all
                    reviewing = true
                } catch { self.error = error.localizedDescription }
            })
    }

    private func checklist(_ list: ShowPickList, groups: PickListGroups, summary: ShowPickListSummary) -> some View {
        let effectiveFilter: Filter = summary.hasStarted ? filter : .all
        let sections = groups.sections.filter { section in
            switch effectiveFilter {
            case .all: true
            case .remaining: !section.unfinished.isEmpty
            case .deferred: !section.deferred.isEmpty
            }
        }
        return List {
            Section {
                if !summary.hasStarted {
                    LabeledContent("Destination", value: list.destination?.name ?? "Not selected")
                    if list.destination == nil { destinationButton }
                    Text("\(groups.planned.formatted()) planned \(groups.planned == 1 ? "copy" : "copies") across \(groups.sections.count.formatted()) \(groups.sections.count == 1 ? "location" : "locations")")
                    Text("Planned \(list.createdAt.formatted(date: .abbreviated, time: .omitted))")
                        .font(.caption).foregroundStyle(.secondary)
                    Button {
                        do {
                            try store.startPicking(listID: listID, expectedRevision: groups.revision)
                            self.groups?.acknowledge(revision: store.revision(for: listID))
                            reviewing = false
                        } catch { self.error = error.localizedDescription }
                    } label: { Label("Start Picking", systemImage: "checklist") }
                    .buttonStyle(.borderedProminent).accessibilityIdentifier("showPickList.start")
                    Button("Edit Plan") { editingPlan = PlanEdit(list: list, revision: groups.revision) }
                        .accessibilityIdentifier("showPickList.editPlan")
                } else {
                    Button(summary.isComplete ? "Back to Results" : "Back to Guided Picking") { reviewing = false }
                        .accessibilityIdentifier("showPickList.run.resume")
                    Text("\(list.pickedQuantity.formatted()) of \(groups.planned.formatted()) picked")
                        .font(.headline).accessibilityIdentifier("showPickList.progress")
                    Picker("Show cards", selection: $filter) {
                        Text("To pick").tag(Filter.remaining)
                        Text("To revisit").tag(Filter.deferred)
                        Text("All").tag(Filter.all)
                    }
                    .pickerStyle(.segmented).accessibilityIdentifier("showPickList.filter")
                }
            }
            if sections.isEmpty {
                Text(effectiveFilter == .deferred ? "No skipped or missing cards." : "No cards waiting to be picked.")
                    .foregroundStyle(.secondary)
            }
            ForEach(sections.prefix(locationLimit)) { section in
                Section {
                    let limit = rowLimits[section.id] ?? 40
                    let positions = section.page(limit: limit, all: effectiveFilter == .all, deferredOnly: effectiveFilter == .deferred)
                    ForEach(positions, id: \.self) { position in
                        let target = list.targets[section.offsets[position]]
                        PickListCardRow(target: target, editable: summary.hasStarted && !summary.isComplete,
                            toggle: { toggle(target, position: position) },
                            edit: { editing = Editor(target: target, position: position) },
                            revisit: {
                                do {
                                    try changeProgress(.init(pickedQuantity: target.pickedQuantity), target: target, position: position)
                                    reviewing = false
                                } catch { self.error = error.localizedDescription }
                            })
                    }
                    if positions.count < (effectiveFilter == .all ? section.offsets.count :
                            effectiveFilter == .deferred ? section.deferred.count : section.unfinished.count) {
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

    private var destinationButton: some View {
        Button("Choose Destination") { showDestination = true }
            .accessibilityIdentifier("showPickList.destination.choose")
    }

    private func toggle(_ target: ShowPickListTarget, position: Int) {
        let quantity = target.remainingQuantity == 0 ? 0 : target.plannedQuantity
        do { try changeProgress(.init(pickedQuantity: quantity), target: target, position: position) }
        catch { self.error = error.localizedDescription }
    }

    private func changeProgress(_ progress: ShowPickListProgress, target: ShowPickListTarget, position: Int) throws {
        guard progress != target.progress else { return }
        let change = Change(rowID: target.id, name: target.stock.card.name, before: target.progress, after: progress,
                            position: position, planned: target.plannedQuantity)
        try apply(change, from: change.before, to: change.after)
        history.append(change)
    }

    private func apply(_ change: Change, from before: ShowPickListProgress, to after: ShowPickListProgress) throws {
        let revision = store.revision(for: listID)
        guard let list = store.list(id: listID), let currentGroups = groups, currentGroups.revision == revision else {
            throw ShowPickListStoreFailure.changed
        }
        let next = after.disposition == .pending && after.pickedQuantity < change.planned ? change.rowID :
            currentGroups.nextRow(after: change.rowID.locationID, position: change.position, in: list)
        try store.setProgress(after, listID: listID, rowID: change.rowID, expected: before, nextCursor: next, expectedRevision: revision)
        if groups?.listID == listID, groups?.revision == revision {
            groups?.update(locationID: change.rowID.locationID, position: change.position, before: before,
                           after: after, planned: change.planned, revision: store.revision(for: listID))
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
        var deferred = IndexSet()

        func page(limit: Int, all: Bool, deferredOnly: Bool) -> [Int] {
            if all { return Array(offsets.indices.prefix(limit)) }
            return Array((deferredOnly ? deferred : unfinished).prefix(limit))
        }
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
            let position = sections[section].offsets.count
            if target.pendingQuantity > 0 {
                sections[section].unfinished.insert(position)
                sections[section].remaining += target.pendingQuantity
            } else if target.disposition != .pending {
                sections[section].deferred.insert(position)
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

    func pendingLocations(in list: ShowPickList) -> [PickListRunLocation] {
        sections.compactMap { section in
            guard let first = section.unfinished.first else { return nil }
            return .init(id: section.id, title: section.title, pending: section.remaining,
                         next: list.targets[section.offsets[first]].id)
        }
    }

    func next(in list: ShowPickList, preferred: ShowPickListRowID?) -> PickListRunCard? {
        let index: Int, position: Int
        if let id = preferred, let offset = list.targets.offset(for: id), let section = positions[id.locationID],
           let p = self.position(of: offset, in: sections[section].offsets), sections[section].unfinished.contains(p) {
            index = section; position = p
        } else {
            guard let section = sections.firstIndex(where: { !$0.unfinished.isEmpty }),
                  let first = sections[section].unfinished.first else { return nil }
            index = section; position = first
        }
        let section = sections[index]
        return PickListRunCard(target: list.targets[section.offsets[position]], position: position, locationTitle: section.title,
            locationNumber: index + 1, locationCount: sections.count, rowCount: section.offsets.count)
    }

    private func position(of offset: Int, in offsets: [Int]) -> Int? {
        var low = 0, high = offsets.count
        while low < high {
            let mid = low + (high - low) / 2
            if offsets[mid] < offset { low = mid + 1 } else { high = mid }
        }
        return low < offsets.count && offsets[low] == offset ? low : nil
    }

    func nextRow(after locationID: Int, position: Int, in list: ShowPickList) -> ShowPickListRowID? {
        guard let current = positions[locationID] else { return nil }
        let section = sections[current]
        if let next = section.unfinished.integerGreaterThan(position) {
            return list.targets[section.offsets[next]].id
        }
        if let first = section.unfinished.first, first != position {
            return list.targets[section.offsets[first]].id
        }
        for distance in 1..<sections.count {
            let next = sections[(current + distance) % sections.count]
            if let first = next.unfinished.first { return list.targets[next.offsets[first]].id }
        }
        return nil
    }

    mutating func acknowledge(revision: Int) { self.revision = revision }

    mutating func update(locationID: Int, position: Int, before: ShowPickListProgress, after: ShowPickListProgress,
                         planned: Int, revision: Int) {
        guard let section = positions[locationID] else { return }
        self.revision = revision
        picked += after.pickedQuantity - before.pickedQuantity
        let oldPending = before.disposition == .pending ? planned - before.pickedQuantity : 0
        let newPending = after.disposition == .pending ? planned - after.pickedQuantity : 0
        sections[section].remaining += newPending - oldPending
        if newPending > 0 { sections[section].unfinished.insert(position) }
        else { sections[section].unfinished.remove(position) }
        if after.disposition != .pending { sections[section].deferred.insert(position) }
        else { sections[section].deferred.remove(position) }
    }
}

private struct PickListCardRow: View {
    let target: ShowPickListTarget
    let editable: Bool
    let toggle: () -> Void
    let edit: () -> Void
    let revisit: () -> Void

    var body: some View {
        let card = target.stock.card
        let key = "\(target.id.locationID).\(target.id.inventoryID)"
        let complete = target.remainingQuantity == 0
        let collector = card.number.isEmpty || card.number.hasPrefix("#") ? card.number : "#" + card.number
        let set = [card.set, collector].filter { !$0.isEmpty }.joined(separator: " · ")
        let variant = [card.identity.game, card.identity.printing, card.identity.condition, card.identity.language]
            .filter { !$0.isEmpty }.joined(separator: " · ")
        return HStack(alignment: .top, spacing: 8) {
            if editable && target.disposition == .pending {
                Button(action: toggle) {
                    Image(systemName: complete ? "checkmark.circle.fill" : target.pickedQuantity > 0 ? "circle.lefthalf.filled" : "circle")
                        .font(.title2).foregroundStyle(complete ? Color.green : Color.accentColor)
                        .frame(minWidth: 44, minHeight: 44)
                }
                .buttonStyle(.borderless)
                .accessibilityLabel(complete ? "Unpick \(card.name)" : "Pick all \(card.name)")
                .accessibilityValue("\(target.pickedQuantity) of \(target.plannedQuantity) picked")
                .accessibilityIdentifier("showPickList.toggle." + key)
            }

            VStack(alignment: .leading, spacing: 3) {
                Text(verbatim: card.name).font(.headline)
                if !set.isEmpty { Text(verbatim: set).font(.subheadline) }
                if !variant.isEmpty { Text(verbatim: variant).font(.caption).foregroundStyle(.secondary) }
                if let price = card.marketPrice {
                    Text("\(price.money) each").font(.caption).foregroundStyle(.secondary)
                }
                if target.disposition != .pending {
                    Text(target.disposition == .missing ? "\(target.missingQuantity.formatted()) not in location" : "\(target.skippedQuantity.formatted()) skipped")
                        .font(.subheadline)
                    if editable {
                        Button("Revisit Card", action: revisit).buttonStyle(.borderless)
                            .accessibilityIdentifier("showPickList.run.revisit." + key)
                    }
                }
                if editable {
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
                } else {
                    Text("\(target.plannedQuantity.formatted()) planned · \(target.pickedQuantity.formatted()) picked")
                        .font(.subheadline)
                }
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
