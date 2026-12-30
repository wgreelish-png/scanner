import SwiftUI

/// The override is local to the current print job. Only the designer writes defaults.
@MainActor struct PriceTagDesignPicker: View {
    @Binding var selection: PriceTagDesignChoice
    let location: ShowInventoryLocation?
    let multipleLocations: Bool
    @State private var store = PriceTagDesignStore.shared

    init(selection: Binding<PriceTagDesignChoice>, location: ShowInventoryLocation?, multipleLocations: Bool = false) {
        _selection = selection
        self.location = location
        self.multipleLocations = multipleLocations
    }

    private var automaticTitle: String {
        if store.error != nil { return "Templates unavailable" }
        if multipleLocations { return "By location" }
        return store.preferred(for: location).map { "Default · " + $0.name } ?? "Default · Built-in"
    }

    var body: some View {
        if let error = store.error {
            Text(error).font(.footnote).foregroundStyle(.orange)
            Button("Reload Templates") { store.reload() }
        }
        if !store.designs.isEmpty || store.error != nil {
            Picker("Template", selection: $selection) {
                Text(automaticTitle).tag(PriceTagDesignChoice.automatic)
                Text("Built-in").tag(PriceTagDesignChoice.builtIn)
                ForEach(store.designs) { design in
                    Text(design.name).tag(PriceTagDesignChoice.template(design.id))
                }
            }
            .pickerStyle(.menu)
            .accessibilityIdentifier("priceTags.template")
        }
        NavigationLink {
            PriceTagDesignerView()
        } label: {
            Label("Price Tag Designer", systemImage: "pencil.and.ruler")
        }
        .accessibilityIdentifier("priceTags.designer")
        .onChange(of: store.designs.map(\.id)) { _, ids in
            if case let .template(id) = selection, !ids.contains(id) { selection = .automatic }
        }
    }
}
