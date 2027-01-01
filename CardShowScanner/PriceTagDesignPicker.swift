import SwiftUI

/// All print routes read the same profile selection. Location assignments remain intact.
@MainActor struct PriceTagDesignPicker: View {
    @State private var saveError: String?
    let location: ShowInventoryLocation?
    let multipleLocations: Bool
    @State private var store = PriceTagDesignStore.shared

    init(location: ShowInventoryLocation?, multipleLocations: Bool = false) {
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
            Picker("Template", selection: Binding(get: { store.choice }, set: { choice in
                do { try store.setChoice(choice) }
                catch { saveError = error.localizedDescription }
            })) {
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
        .failureAlert($saveError)
        if !store.designs.isEmpty && store.error == nil {
            Text(store.choice == .automatic
                 ? "New labels use this profile’s defaults and location settings."
                 : "This template is used for new labels across this profile, including other locations.")
                .font(.caption).foregroundStyle(.secondary)
        }
    }
}

@MainActor struct PriceTagStylePicker: View {
    let identifier: String
    @State private var store = PriceTagDesignStore.shared
    @State private var saveError: String?

    var body: some View {
        Picker("Style", selection: Binding(get: { store.style }, set: { value in
            do { try store.setStyle(value) }
            catch { saveError = error.localizedDescription }
        })) {
            ForEach(InventoryLabelStyle.allCases) { value in
                Text(value.title).tag(value).accessibilityIdentifier(identifier + "." + value.rawValue)
            }
        }
        .pickerStyle(.menu)
        .accessibilityValue(store.style.title)
        .accessibilityIdentifier(identifier)
        .failureAlert($saveError)
    }
}
