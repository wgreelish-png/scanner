import SwiftUI
import PhotosUI

/// A template belongs to one seller. Location assignments affect new batches only.
@MainActor struct PriceTagDesignerView: View {
    @State private var store = PriceTagDesignStore.shared
    @State private var locations = ShowWebsiteLocations.shared
    @State private var showingStarters = false
    @State private var editing: TagEditingSession?
    @State private var deleting: PriceTagDesign?
    @State private var error: String?

    var body: some View {
        List {
            if let problem = store.error {
                Label(problem, systemImage: "exclamationmark.triangle").foregroundStyle(.orange)
                Button("Reload Templates") { store.reload() }
            }
            Section {
                PriceTagSellerSettings()
                PriceTagStylePicker(identifier: "tagDesigner.style")
                if store.choice != .automatic, store.error == nil {
                    Button("Use Profile and Location Defaults") {
                        do { try store.setChoice(.automatic) }
                        catch { self.error = error.localizedDescription }
                    }
                }
            } header: {
                Text("Built-in labels")
            } footer: {
                Text("PokéDen price uses your saved name and the card’s condition. Custom templates keep their own fields. Settings apply to new labels throughout this profile.")
            }
            Section {
                Button {
                    showingStarters.toggle()
                } label: {
                    HStack {
                        Label("New Template", systemImage: "plus.circle.fill")
                        Spacer()
                        Image(systemName: showingStarters ? "chevron.up" : "chevron.down")
                            .font(.caption).accessibilityHidden(true)
                    }
                    .font(.headline).frame(minHeight: 44)
                }
                .disabled(store.error != nil)
                .accessibilityValue(showingStarters ? "Expanded" : "Collapsed")
                .accessibilityIdentifier("tagDesigner.new")
                if showingStarters && store.error == nil {
                    Button("Logo and price", systemImage: "tag") { create(.branded()) }
                        .accessibilityIdentifier("tagDesigner.branded")
                    Button("Seller and condition", systemImage: "person.crop.rectangle") { create(.seller(store.sellerName ?? "")) }
                        .accessibilityHint("Add your name or code alongside a logo, price and each card’s condition.")
                        .accessibilityIdentifier("tagDesigner.seller")
                    Button("Card details", systemImage: "rectangle.stack") { create(.details()) }
                        .accessibilityIdentifier("tagDesigner.details")
                    Button("Graded card", systemImage: "medal") { create(.graded()) }
                        .accessibilityIdentifier("tagDesigner.graded")
                    Button("Bulk deal", systemImage: "tag.square") { create(.deal(), deal: true) }
                        .accessibilityIdentifier("tagDesigner.deal")
                }
                ForEach(store.designs) { design in
                    templateRow(design)
                }
            } header: {
                Text("My templates")
            } footer: {
                Text("Seller and condition starts with your current name. Its caption stays fixed so you can make separate templates for other sellers.")
            }
            if !store.designs.isEmpty {
                Section {
                    assignment("Profile default", location: nil)
                } footer: {
                    Text("These settings apply to new labels in this profile. Saved batches keep their original artwork.")
                }
                Section("By location") {
                    ForEach(locations.availableLocations, id: \.self) { location in
                        let title = locations.destination(for: location).map { locations.displayName(for: $0) }
                            ?? locations.localTitle(for: location)
                        assignment(title, location: location)
                    }
                }
            }
        }
        .navigationTitle("Price Tag Designer")
        .navigationBarTitleDisplayMode(.inline)
        .quickFeedback(.labels, screen: "Price Tag Designer")
        .sheet(item: $editing) { session in
            TagTemplateEditor(store: store, session: session)
        }
        .confirmationDialog("Delete template?", isPresented: Binding(
            get: { deleting != nil }, set: { if !$0 { deleting = nil } }
        ), titleVisibility: .visible, presenting: deleting) { design in
            Button("Delete Template", role: .destructive) {
                do { try store.delete(design.id) }
                catch { self.error = error.localizedDescription }
            }
            Button("Cancel", role: .cancel) {}
        } message: { design in
            Text("Deleting “\(design.name)” also removes its default assignments. Saved print batches stay unchanged.")
        }
        .failureAlert($error)
    }

    private func templateRow(_ design: PriceTagDesign) -> some View {
        HStack(spacing: 10) {
            Button { editing = TagEditingSession(design: design) } label: {
                HStack(spacing: 12) {
                    TagTemplateThumbnail(design: design)
                    VStack(alignment: .leading, spacing: 3) {
                        Text(design.name).font(.headline).foregroundStyle(.primary)
                        if store.defaultID == design.id {
                            Label("Profile default", systemImage: "checkmark.circle.fill").font(.caption)
                        } else {
                            Text(design.elements.map { $0.kind.title }.joined(separator: " · "))
                                .font(.caption).foregroundStyle(.secondary).lineLimit(2)
                        }
                    }
                    Spacer(minLength: 0)
                }.frame(minHeight: 52).contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityIdentifier("tagDesigner.edit." + design.id.uuidString)
            Menu {
                Button("Edit Template", systemImage: "pencil") { editing = TagEditingSession(design: design) }
                Button("Duplicate", systemImage: "plus.square.on.square") {
                    var copy = design
                    copy.id = UUID()
                    create(copy)
                }
                if design.id != store.defaultID {
                    Button("Make Profile Default", systemImage: "checkmark.circle") { assign(design.id, to: nil) }
                }
                Button("Delete", systemImage: "trash", role: .destructive) { deleting = design }
            } label: {
                Image(systemName: "ellipsis.circle").frame(width: 44, height: 44)
            }
            .buttonStyle(.borderless)
            .accessibilityLabel("Options for " + design.name)
            .accessibilityIdentifier("tagDesigner.options." + design.id.uuidString)
        }
    }

    private func assignment(_ title: String, location: ShowInventoryLocation?) -> some View {
        let choice = Binding<UUID?>(get: {
            if let location { return store.assignedID(for: location) }
            return store.defaultID
        }, set: { assign($0, to: location) })
        return Picker(title, selection: choice) {
            Text(location == nil ? "Built-in layout" : "Use profile default").tag(nil as UUID?)
            ForEach(store.designs) { design in
                Text(design.name).tag(Optional(design.id))
            }
        }.pickerStyle(.menu)
            .accessibilityIdentifier(location.map { "tagDesigner.location." + $0.rawValue } ?? "tagDesigner.default")
    }

    private func assign(_ id: UUID?, to location: ShowInventoryLocation?) {
        do { try store.setDefault(id, for: location) }
        catch { self.error = error.localizedDescription }
    }

    private func create(_ starter: PriceTagDesign, deal: Bool = false) {
        showingStarters = false
        var design = starter
        var counter = 2
        while store.designs.contains(where: { $0.name.localizedCaseInsensitiveCompare(design.name) == .orderedSame }) {
            let suffix = " \(counter)"
            design.name = String(starter.name.prefix(48 - suffix.count)) + suffix
            counter += 1
        }
        editing = TagEditingSession(design: design, isNew: true, deal: deal)
    }
}

private struct TagEditingSession: Identifiable {
    let design: PriceTagDesign
    var isNew = false
    var deal = false
    var id: UUID { design.id }
}

@MainActor private struct TagTemplateThumbnail: View {
    let design: PriceTagDesign
    @State private var image: UIImage?

    var body: some View {
        Group {
            if let image {
                Image(uiImage: image).interpolation(.none).resizable().scaledToFit()
            } else {
                Image(systemName: "tag").foregroundStyle(.gray)
            }
        }
        .frame(width: 76, height: 36).background(.white, in: RoundedRectangle(cornerRadius: 5))
        .accessibilityHidden(true)
        .task(id: design) {
            image = try? InventoryLabelRenderer.render(design: design, content: .sample, paper: .medium40x12).previewImage
        }
    }
}

private struct TagPreviewRequest: Equatable {
    let design: PriceTagDesign
    let paper: InventoryLabelSize
    let deal: Bool

    @MainActor func render() throws -> UIImage {
        var sample = PriceTagContent.sample
        if deal { sample.price = "3 for $5" }
        return try InventoryLabelRenderer.render(design: design, content: sample, paper: paper).previewImage
    }
}

@MainActor private struct TagTemplateEditor: View {
    let store: PriceTagDesignStore
    let session: TagEditingSession
    @Environment(\.dismiss) private var dismiss
    @State private var design: PriceTagDesign
    @State private var selected: UUID?
    @State private var deal: Bool
    @State private var paper = LabelPaperPreferences.shared.size
    @State private var image: UIImage?
    @State private var previewError: String?
    @State private var photo: PhotosPickerItem?
    @State private var hideGuides = false
    @State private var discarding = false
    @State private var suggestedLayout: PriceTagDesign?
    @State private var error: String?

    init(store: PriceTagDesignStore, session: TagEditingSession) {
        self.store = store
        self.session = session
        _design = State(initialValue: session.design)
        _selected = State(initialValue: session.design.elements.first?.id)
        _deal = State(initialValue: session.deal)
    }

    private var request: TagPreviewRequest {
        previewRequest(for: design)
    }

    private func previewRequest(for layout: PriceTagDesign) -> TagPreviewRequest {
        // Permit typing through an empty name or caption without losing the canvas.
        // Saving always validates the actual fields, never the sample placeholders.
        var preview = layout
        preview.name = "Preview"
        for index in preview.elements.indices where preview.elements[index].isEmptyCaption {
            preview.elements[index].text = "Text"
        }
        return TagPreviewRequest(design: preview, paper: paper, deal: deal)
    }

    var body: some View {
        NavigationStack {
            GeometryReader { geometry in
                VStack(spacing: 0) {
                    TagDesignCanvas(design: $design, selected: $selected, paper: paper, image: image,
                                    hideGuides: hideGuides)
                        .frame(height: min(188, max(64, geometry.size.height * 0.25)))
                        .padding(.horizontal, 16)
                    canvasToolbar
                    Form {
                        Section {
                            LabeledContent("Template name") {
                                TextField("Template name", text: $design.name)
                                    .multilineTextAlignment(.trailing)
                                    .accessibilityIdentifier("tagDesigner.name")
                            }
                            if let previewError {
                                Label(previewError, systemImage: "exclamationmark.triangle")
                                    .font(.subheadline).foregroundStyle(.orange)
                                    .accessibilityIdentifier("tagDesigner.previewError")
                            }
                        } footer: {
                            if design.elements.contains(where: \.isEmptyCaption) {
                                Text("Enter a name or code in Custom text, or remove that field before saving.")
                            } else if !hideGuides {
                                Text("Drag a field to move it or its corner to resize it. For precise adjustments, use Size & position.")
                            }
                        }
                        if let field = selectedField {
                            fieldSection(field)
                        }
                        templateSection
                    }
                    .scrollDismissesKeyboard(.interactively)
                }
                .background(Color(uiColor: .systemGroupedBackground))
                .disabled(photo != nil)
            }
            .navigationTitle(session.isNew ? "New Template" : "Edit Template")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") {
                        if session.design == design { dismiss() } else { discarding = true }
                    }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Save") { save() }
                        .disabled(photo != nil || design.elements.contains(where: \.isEmptyCaption))
                        .accessibilityIdentifier("tagDesigner.save")
                }
            }
            .confirmationDialog("Discard template changes?", isPresented: $discarding, titleVisibility: .visible) {
                Button("Discard Changes", role: .destructive) { dismiss() }
                Button("Keep Editing", role: .cancel) {}
            }
            .confirmationDialog("Make room on the tag?", isPresented: Binding(
                get: { suggestedLayout != nil }, set: { if !$0 { suggestedLayout = nil } }
            ), titleVisibility: .visible, presenting: suggestedLayout) { layout in
                Button(layout.elements.last?.kind == .logo ? "Add Logo Column" : "Add Row Below") {
                    design = layout
                    selected = layout.elements.last?.id
                }
                Button("Cancel", role: .cancel) {}
            } message: { _ in
                Text("The existing fields will shrink to fit. To make space yourself, cancel and drag the corner of a field, then tap Add again.")
            }
            .failureAlert($error)
        }
        .interactiveDismissDisabled(design != session.design || photo != nil)
        .task(id: request) { await updatePreview(request) }
        .task(id: photo) { await importLogo() }
    }

    private var selectedField: Binding<PriceTagElement>? {
        guard let field = design.elements.first(where: { $0.id == selected }) else { return nil }
        return Binding(get: { design.elements.first { $0.id == field.id } ?? field }, set: { value in
            guard let index = design.elements.firstIndex(where: { $0.id == field.id }) else { return }
            design.elements[index] = value
        })
    }

    private var canvasToolbar: some View {
        HStack(spacing: 12) {
            Menu {
                ForEach(design.elements) { field in
                    Button {
                        selected = field.id
                        hideGuides = false
                    } label: {
                        if field.id == selected { Label(fieldTitle(field), systemImage: "checkmark") }
                        else { Text(fieldTitle(field)) }
                    }
                }
            } label: {
                HStack(spacing: 6) {
                    Text(selectedField.map { fieldTitle($0.wrappedValue) } ?? "Fields").lineLimit(1)
                    Image(systemName: "chevron.up.chevron.down").font(.caption)
                }.frame(minHeight: 44)
            }.accessibilityIdentifier("tagDesigner.fieldPicker")
            Spacer(minLength: 0)
            Menu {
                ForEach(PriceTagElement.Kind.allCases, id: \.self) { kind in
                    if kind != .price && !(kind == .logo && design.elements.contains { $0.kind == .logo }) {
                        Button(kind.title) { add(kind) }
                            .accessibilityIdentifier("tagDesigner.add." + kind.rawValue)
                    }
                }
            } label: {
                Label("Add", systemImage: "plus").frame(minWidth: 44, minHeight: 44)
            }
            .disabled(design.elements.count >= 12)
            .accessibilityLabel("Add field")
            .accessibilityIdentifier("tagDesigner.add")
            Button { hideGuides.toggle() } label: {
                Image(systemName: hideGuides ? "pencil" : "eye")
                    .frame(width: 44, height: 44)
            }
            .accessibilityLabel(hideGuides ? "Show editing guides" : "Preview printed tag")
            .accessibilityIdentifier("tagDesigner.preview")
            .disabled(image == nil)
        }.padding(.horizontal, 16).font(.subheadline.weight(.medium))
    }

    private func fieldTitle(_ field: PriceTagElement) -> String {
        let sameKind = design.elements.filter { $0.kind == field.kind }
        guard sameKind.count > 1, let index = sameKind.firstIndex(where: { $0.id == field.id }) else {
            return field.kind.title
        }
        return field.kind.title + " " + String(index + 1)
    }

    private func fieldSection(_ field: Binding<PriceTagElement>) -> some View {
        let kind = field.wrappedValue.kind
        let fieldID = field.wrappedValue.id
        return Section {
            if kind == .logo {
                PhotosPicker(selection: $photo, matching: .images) {
                    if photo != nil {
                        ProgressView("Preparing logo…")
                    } else {
                        Label(design.logoPNG == nil ? "Choose Logo" : "Replace Logo", systemImage: "photo")
                    }
                }.accessibilityIdentifier("tagDesigner.chooseLogo")
                if design.logoPNG != nil {
                    Button("Use PokéDen Logo") { design.logoPNG = nil }
                }
            } else if kind.isText {
                if kind == .text {
                    TextField("Seller name, code or caption", text: field.text)
                        .autocorrectionDisabled()
                        .accessibilityIdentifier("tagDesigner.text")
                }
                Picker("Font", selection: field.font) {
                    ForEach(PriceTagElement.FontChoice.allCases, id: \.self) { font in
                        Text(font.title).tag(font)
                    }
                }.accessibilityIdentifier("tagDesigner.font")
                Stepper("Font size · \(field.wrappedValue.fontSize)", value: field.fontSize, in: 6...96)
                    .accessibilityIdentifier("tagDesigner.fontSize")
                Toggle("Bold", isOn: field.bold)
            }
            DisclosureGroup("Size & position") {
                TagFieldPlacement(field: field)
            }.accessibilityIdentifier("tagDesigner.placement")
            if kind != .price {
                Button("Remove Field", role: .destructive) {
                    design.elements.removeAll { $0.id == fieldID }
                    if kind == .logo { design.logoPNG = nil }
                    selected = design.elements.first(where: { $0.kind == .price })?.id
                }
                .accessibilityIdentifier("tagDesigner.remove")
            }
        } header: {
            Text(fieldTitle(field.wrappedValue))
        } footer: {
            if kind == .logo {
                Text("Choose a high-contrast logo. It stays on this iPhone and prints in black and white.")
            } else if kind == .price {
                Text("The price comes from each tag and shrinks to fit.")
            } else if kind == .text {
                Text("This text prints on every tag using this template. Use a short name or code, up to 50 characters.")
            } else if kind == .condition {
                Text("List and inventory tags use each copy’s condition. For custom tags, enter the condition when preparing the tag.")
            } else if !kind.isLine {
                Text("Sample data is for preview only. Missing card details leave this area blank.")
            }
        }.id(fieldID)
    }

    private var templateSection: some View {
        Section {
            Stepper(design.borderWidth == 0 ? "Border · Off" : "Border · \(design.borderWidth)",
                    value: $design.borderWidth, in: 0...4)
                .accessibilityIdentifier("tagDesigner.border")
            Picker("Preview paper", selection: $paper) {
                ForEach(LabelPaperPreferences.shared.availableSizes) { size in
                    Text(size.title).tag(size)
                }
            }
            Picker("Sample price", selection: $deal) {
                Text(PriceTagContent.sample.price).tag(false)
                Text("3 for $5").tag(true)
            }
        } header: {
            Text("Template")
        } footer: {
            Text("Preview paper and sample values don’t change print settings or prices.")
        }
    }

    private func save() {
        do {
            var value = design
            value.name = value.name.trimmingCharacters(in: .whitespacesAndNewlines)
            try value.validate()
            _ = try TagPreviewRequest(design: value, paper: paper, deal: deal).render()
            try store.save(value)
            dismiss()
        } catch { self.error = error.localizedDescription }
    }

    private func updatePreview(_ request: TagPreviewRequest) async {
        do {
            // Coalesce drag updates so a printer bitmap is only rebuilt after movement stops.
            try await Task.sleep(for: .milliseconds(55))
            try Task.checkCancellation()
            image = try request.render()
            previewError = nil
        } catch is CancellationError {
            return
        } catch {
            image = nil
            hideGuides = false
            previewError = error.localizedDescription
        }
    }

    private func importLogo() async {
        guard let photo else { return }
        defer { if !Task.isCancelled { self.photo = nil } }
        do {
            guard let data = try await photo.loadTransferable(type: Data.self) else {
                error = "Couldn’t read that image. Choose another logo."
                return
            }
            try Task.checkCancellation()
            let png = try await Task.detached(priority: .userInitiated) {
                try InventoryLabelRenderer.normalizedLogo(data)
            }.value
            try Task.checkCancellation()
            design.logoPNG = png
            hideGuides = false
        } catch {
            if !Task.isCancelled { self.error = error.localizedDescription }
        }
    }

    private func add(_ kind: PriceTagElement.Kind) {
        hideGuides = false
        let field = PriceTagElement(kind: kind)
        if let next = field.placed(in: design, paper: paper) {
            design.elements.append(next)
            selected = next.id
            return
        }
        if !kind.isLine {
            // Never silently move existing fields or insert an overlapping field.
            let layout = field.makingRoom(in: design)
            if (try? previewRequest(for: layout).render()) != nil {
                suggestedLayout = layout
                return
            }
        }
        error = "There’s no clear space for that field. Drag an existing field’s corner to make it smaller, or remove a field. Then tap Add again."
    }
}

private extension PriceTagElement {
    /// Try the starter position first, then the edges of the free regions.
    /// Keep dividers inside the border and allow horizontal and vertical lines to cross.
    func placed(in design: PriceTagDesign, paper: InventoryLabelSize) -> Self? {
        let area = paper.geometry?.printableArea
        let padding = Double(design.borderWidth + 1)
        let left = padding / (area?.width ?? Double(paper.feedDots))
        let top = padding / (area?.height ?? Double(paper.headDots))
        let obstacles = design.elements.filter { !kind.isLine || !$0.kind.isLine || $0.kind == kind }
        let xs = [x, left] + obstacles.map { $0.x + $0.width + 0.01 }.sorted()
        let ys = [y, top] + obstacles.map { $0.y + $0.height + 0.01 }.sorted()
        let unit = CGRect(x: 0, y: 0, width: 1, height: 1)
        let occupied = obstacles.map { $0.frame(in: unit) }
        for scale in [1.0, 0.75, 0.5] {
            var next = self
            if kind != .verticalLine { next.width *= scale }
            if kind != .horizontalLine { next.height *= scale }
            for row in ys where row >= top && row + next.height <= 1 - top {
                next.y = row
                for column in xs where column >= left && column + next.width <= 1 - left {
                    next.x = column
                    let rect = next.frame(in: unit)
                    if !occupied.contains(where: { $0.intersects(rect) }) { return next }
                }
            }
        }
        return nil
    }

    func makingRoom(in design: PriceTagDesign) -> PriceTagDesign {
        var layout = design
        var next = self
        for index in layout.elements.indices {
            if kind == .logo {
                layout.elements[index].x = 0.32 + layout.elements[index].x * 0.68
                layout.elements[index].width *= 0.68
            } else {
                layout.elements[index].y *= 0.73
                layout.elements[index].height *= 0.73
            }
            layout.elements[index].constrain()
        }
        if kind == .logo {
            next.width = 0.26
        } else {
            next.x = 0.035
            next.y = 0.75
            next.width = 0.93
            next.height = 0.20
        }
        layout.elements.append(next)
        return layout
    }

    func frame(in area: CGRect) -> CGRect {
        CGRect(x: area.minX + CGFloat(x) * area.width, y: area.minY + CGFloat(y) * area.height,
               width: CGFloat(width) * area.width, height: CGFloat(height) * area.height)
    }
}

/// Percent controls give VoiceOver and very narrow lines an alternative to dragging.
@MainActor private struct TagFieldPlacement: View {
    @Binding var field: PriceTagElement

    var body: some View {
        control("Left", \.x, maximum: 1 - field.width)
        control("Top", \.y, maximum: 1 - field.height)
        control(field.kind == .verticalLine ? "Thickness" : "Width", \.width,
                minimum: field.kind == .verticalLine ? 0.01 : 0.05, maximum: 1 - field.x)
        control(field.kind == .horizontalLine ? "Thickness" : "Height", \.height,
                minimum: field.kind == .horizontalLine ? 0.01 : 0.05, maximum: 1 - field.y)
    }

    private func control(_ title: String, _ path: WritableKeyPath<PriceTagElement, Double>,
                         minimum: Double = 0, maximum: Double) -> some View {
        let amount = field[keyPath: path]
        return Stepper {
            LabeledContent(title, value: amount.formatted(.percent.precision(.fractionLength(0))))
        } onIncrement: {
            adjust(path, min(maximum, amount + 0.01))
        } onDecrement: {
            adjust(path, max(minimum, amount - 0.01))
        }
    }

    private func adjust(_ path: WritableKeyPath<PriceTagElement, Double>, _ amount: Double) {
        var next = field
        next[keyPath: path] = amount
        next.constrain()
        field = next
    }
}

@MainActor private struct TagDesignCanvas: View {
    @Binding var design: PriceTagDesign
    @Binding var selected: UUID?
    let paper: InventoryLabelSize
    let image: UIImage?
    let hideGuides: Bool
    @State private var drag: FieldDrag?

    private struct FieldDrag {
        let field: PriceTagElement
        let resize: Bool
    }

    var body: some View {
        GeometryReader { space in
            let scale = min(space.size.width / CGFloat(paper.feedDots), space.size.height / CGFloat(paper.headDots))
            let width = CGFloat(paper.feedDots) * scale
            let height = CGFloat(paper.headDots) * scale
            let area = contentArea(scale: scale)
            ZStack(alignment: .topLeading) {
                Color.white
                if let image {
                    Image(uiImage: image).interpolation(.none).resizable()
                        .frame(width: width, height: height)
                }
                if !hideGuides {
                    guides(in: area)
                }
            }
            .frame(width: width, height: height)
            .contentShape(Rectangle())
            .gesture(gesture(in: area), including: hideGuides ? .none : .all)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("Price tag preview")
        .accessibilityValue(design.elements.map { $0.kind.title }.joined(separator: ", "))
        .accessibilityHint("Select a field and use Size & position to adjust its placement.")
        .accessibilityIdentifier("tagDesigner.canvas")
    }

    /// Detected paper can expose just one part of a roll. The upright bitmap is
    /// rotated after decoding, so move the guides to the same visible region.
    private func contentArea(scale: CGFloat) -> CGRect {
        guard let geometry = paper.geometry else {
            return CGRect(x: 0, y: 0, width: CGFloat(paper.feedDots) * scale, height: CGFloat(paper.headDots) * scale)
        }
        let area = geometry.printableArea
        let reversed = geometry.contentRotation == 180
        let x = reversed ? Double(paper.feedDots) - area.x - area.width : area.x
        let y = reversed ? Double(paper.headDots) - area.y - area.height : area.y
        return CGRect(x: CGFloat(x) * scale, y: CGFloat(y) * scale,
                      width: CGFloat(area.width) * scale, height: CGFloat(area.height) * scale)
    }

    @ViewBuilder private func guides(in area: CGRect) -> some View {
        ForEach(design.elements) { element in
            let rect = element.frame(in: area)
            let active = selected == element.id
            let conflict = design.elements.contains { $0.id != element.id && element.overlaps($0) }
            let tint: Color = conflict ? .orange : (active ? .indigo : .black.opacity(0.35))
            Rectangle()
                .fill(active || conflict ? tint.opacity(0.14) : Color.clear)
                .overlay {
                    Rectangle().strokeBorder(tint,
                        style: StrokeStyle(lineWidth: active ? 2 : 1, dash: active ? [] : [3, 3]))
                }
                .overlay {
                    if image == nil && !element.kind.isLine {
                        Text(element.kind.title).font(.caption2).lineLimit(1).foregroundStyle(.black).clipped()
                    }
                }
                .frame(width: rect.width, height: rect.height)
                .position(x: rect.midX, y: rect.midY)
        }
        if let active = design.elements.first(where: { $0.id == selected }) {
            let rect = active.frame(in: area)
            Image(systemName: "arrow.up.left.and.arrow.down.right")
                .font(.caption2.bold()).foregroundStyle(.white)
                .frame(width: 23, height: 23).background(.indigo, in: Circle())
                .overlay { Circle().stroke(.white, lineWidth: 1) }
                .position(x: rect.maxX, y: rect.maxY)
        }
    }

    private func gesture(in area: CGRect) -> some Gesture {
        DragGesture(minimumDistance: 0, coordinateSpace: .local)
            .onChanged { value in
                guard area.width > 0, area.height > 0 else { return }
                if drag == nil {
                    drag = target(at: value.startLocation, in: area)
                    if let drag { selected = drag.field.id }
                }
                guard let drag,
                      let index = design.elements.firstIndex(where: { $0.id == drag.field.id }) else { return }
                let dx = Double(value.translation.width / area.width)
                let dy = Double(value.translation.height / area.height)
                var field = drag.field
                if drag.resize {
                    field.width = min(1 - field.x, field.width + dx)
                    field.height = min(1 - field.y, field.height + dy)
                } else {
                    field.x += dx
                    field.y += dy
                }
                field.constrain()
                if field != design.elements[index] { design.elements[index] = field }
            }
            .onEnded { _ in drag = nil }
    }

    private func target(at point: CGPoint, in area: CGRect) -> FieldDrag? {
        if let active = design.elements.first(where: { $0.id == selected }) {
            let rect = active.frame(in: area)
            if abs(point.x - rect.maxX) < 16 && abs(point.y - rect.maxY) < 16 {
                return FieldDrag(field: active, resize: true)
            }
            // A covered field selected in the menu must still be draggable.
            if rect.contains(point) { return FieldDrag(field: active, resize: false) }
        }
        let top = design.elements.reversed()
        let hit = top.first { $0.frame(in: area).contains(point) }
            ?? top.first { $0.frame(in: area).insetBy(dx: -6, dy: -6).contains(point) }
        return hit.map { FieldDrag(field: $0, resize: false) }
    }
}
