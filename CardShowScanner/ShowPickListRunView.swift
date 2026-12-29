import SwiftUI
import UIKit

struct PickListRunCard {
    let target: ShowPickListTarget
    let position: Int
    let locationTitle: String
    let locationNumber: Int
    let locationCount: Int
    let rowCount: Int
}

struct PickListRunLocation: Identifiable {
    let id: Int
    let title: String
    let pending: Int
    let next: ShowPickListRowID
}

@MainActor struct ShowPickListRunView: View {
    let list: ShowPickList
    let summary: ShowPickListSummary
    let revision: Int
    let current: PickListRunCard?
    let locations: [PickListRunLocation]
    let jump: (ShowPickListRowID) -> Void
    let editCount: (PickListRunCard) -> Void
    let update: (PickListRunCard, ShowPickListProgress) -> Void
    let review: () -> Void
    let chooseDestination: () -> Void
    let finish: () -> Void
    let reopen: () -> Void
    @State private var choosingLocation = false

    var body: some View {
        ScrollViewReader { viewport in
            contents.onChange(of: current?.target.id) { _, _ in
                viewport.scrollTo("showPickList.run.top", anchor: .top)
            }
        }
        .sheet(isPresented: $choosingLocation) {
            NavigationStack {
                List(locations) { location in
                    Button {
                        jump(location.next)
                        choosingLocation = false
                    } label: {
                        LabeledContent(location.title, value: "\(location.pending.formatted()) to pick")
                    }
                    .accessibilityIdentifier("showPickList.run.jump.\(location.id)")
                }
                .navigationTitle("Pick From Location").navigationBarTitleDisplayMode(.inline)
                .quickFeedback(.inventory, screen: "Pick From Location")
                .toolbar { ToolbarItem(placement: .cancellationAction) { Button("Cancel") { choosingLocation = false } } }
            }
        }
    }

    private var contents: some View {
        List {
            Section {
                VStack(alignment: .leading, spacing: 8) {
                    if summary.isComplete {
                        Label("Pick list complete", systemImage: "checkmark.circle.fill")
                            .font(.headline).foregroundStyle(.green).accessibilityIdentifier("showPickList.complete")
                    }
                    Text("\(list.pickedQuantity.formatted()) of \(list.plannedQuantity.formatted()) picked")
                        .font(.headline).accessibilityIdentifier("showPickList.progress")
                    ProgressView(value: Double(list.pickedQuantity), total: Double(list.plannedQuantity))
                        .accessibilityHidden(true)
                    if let destination = list.destination {
                        Text("Destination: \(destination.name)").font(.subheadline)
                    } else {
                        Button("Choose Destination", action: chooseDestination)
                            .accessibilityIdentifier("showPickList.destination.choose")
                    }
                }
                .id("showPickList.run.top")
            }
            if !summary.isComplete, let card = current {
                currentCard(card)
            } else {
                Section(summary.isComplete ? "Results" : "Ready to finish") {
                    LabeledContent("Picked") {
                        Text(list.pickedQuantity.formatted()).accessibilityIdentifier("showPickList.run.pickedCount")
                    }.accessibilityElement(children: .contain)
                    LabeledContent("Skipped") {
                        Text(list.skippedQuantity.formatted()).accessibilityIdentifier("showPickList.run.skippedCount")
                    }.accessibilityElement(children: .contain)
                    LabeledContent("Not in location") {
                        Text(list.missingQuantity.formatted()).accessibilityIdentifier("showPickList.run.missingCount")
                    }.accessibilityElement(children: .contain)
                    if !summary.isComplete {
                        Button("Finish Picking", action: finish)
                            .buttonStyle(.borderedProminent).accessibilityIdentifier("showPickList.run.finish")
                    }
                }
            }
            if summary.isComplete {
                PickListTransferActions(list: list).id(revision)
            }
            Section {
                Button("Review Cards by Location", action: review).accessibilityIdentifier("showPickList.run.review")
                if summary.isComplete {
                    Button("Reopen Picking", action: reopen).accessibilityIdentifier("showPickList.run.reopen")
                }
            }
        }
    }

    @ViewBuilder private func currentCard(_ card: PickListRunCard) -> some View {
        let target = card.target
        let stock = target.stock.card
        Section {
            VStack(alignment: .leading, spacing: 6) {
                Text(verbatim: card.locationTitle).font(.title3.bold())
                    .accessibilityIdentifier("showPickList.run.location")
                Text("Location \(card.locationNumber) of \(card.locationCount) · Card \(card.position + 1) of \(card.rowCount)")
                    .font(.caption).foregroundStyle(.secondary)
                if locations.count > 1 {
                    Button("Change Location") { choosingLocation = true }
                        .buttonStyle(.borderless).accessibilityIdentifier("showPickList.run.chooseLocation")
                }
            }
        } header: { Text("Pick from") }
        Section {
            VStack(alignment: .leading, spacing: 6) {
                Text(verbatim: stock.name).font(.title2.bold()).accessibilityIdentifier("showPickList.run.current")
                let number = stock.number.isEmpty || stock.number.hasPrefix("#") ? stock.number : "#" + stock.number
                Text(verbatim: [stock.set, number].filter { !$0.isEmpty }.joined(separator: " · "))
                Text(verbatim: [stock.identity.game, stock.identity.printing, stock.identity.condition, stock.identity.language]
                    .filter { !$0.isEmpty }.joined(separator: " · ")).font(.subheadline).foregroundStyle(.secondary)
                if let price = stock.marketPrice { Text("\(price.money) each").font(.subheadline) }
                Text("\(target.pickedQuantity.formatted()) picked · \(target.pendingQuantity.formatted()) to find")
                    .font(.headline).accessibilityIdentifier("showPickList.run.targetCounts")
            }
            Button {
                update(card, .init(pickedQuantity: target.plannedQuantity))
            } label: {
                Label(target.pendingQuantity == 1 ? "Pick 1 Copy" : "Pick \(target.pendingQuantity.formatted()) Copies",
                      systemImage: "checkmark")
            }
            .buttonStyle(.borderedProminent).accessibilityIdentifier("showPickList.run.pick")
            Button("Set Picked Quantity") { editCount(card) }.accessibilityIdentifier("showPickList.run.partial")
            Button(target.pickedQuantity > 0 ? "Skip Remaining Copies" : "Skip for Now") {
                update(card, .init(pickedQuantity: target.pickedQuantity, disposition: .skipped))
            }.accessibilityIdentifier("showPickList.run.skip")
            Button(target.pickedQuantity > 0 ? "Remaining Copies Not in Location" : "Not in This Location") {
                update(card, .init(pickedQuantity: target.pickedQuantity, disposition: .missing))
            }.accessibilityIdentifier("showPickList.run.missing")
        }
    }
}

@MainActor private struct PickListTransferActions: View {
    let list: ShowPickList
    @State private var file: ShowPickListTransferFile?
    @State private var sharing: ShowPickListTransferFile?
    @State private var saving: ShowPickListTransferFile?
    @State private var failure: String?
    @State private var saveFailure: String?
    @State private var canRetry = false
    @State private var attempt = 0

    var body: some View {
        Section {
            if list.pickedQuantity == 0 {
                Text("No copies were picked for transfer.")
            } else if list.destination == nil {
                Text("Choose a destination to prepare the transfer CSV.")
            } else if let file {
                Text("\(file.pickedQuantity.formatted()) picked \(file.pickedQuantity == 1 ? "copy" : "copies") in \(file.rowCount.formatted()) transfer \(file.rowCount == 1 ? "row" : "rows")")
                    .accessibilityIdentifier("showPickList.transfer.counts")
                if file.alreadyAtDestinationQuantity > 0 {
                    Text("\(file.alreadyAtDestinationQuantity.formatted()) picked copies were already at the destination.")
                }
                Text(verbatim: file.url.lastPathComponent)
                    .font(.caption).foregroundStyle(.secondary).accessibilityIdentifier("showPickList.transfer.filename")
                Button("Save CSV to Files") {
                    if readable(file) { saving = file }
                }.accessibilityIdentifier("showPickList.transfer.save")
                Button("Share CSV") {
                    if readable(file) { sharing = file }
                }.accessibilityIdentifier("showPickList.transfer.share")
            } else if let failure {
                Text(failure)
                if canRetry { Button("Retry CSV") { attempt += 1 }.accessibilityIdentifier("showPickList.transfer.prepare") }
            } else {
                ProgressView("Preparing transfer CSV…")
            }
        } header: { Text("Transfer CSV") } footer: {
            if file != nil { Text("Use this file to move the picked copies manually in TCGTracking.") }
        }
        .task(id: attempt) { await prepare() }
        .sheet(item: $sharing) { shared in
            TransferShareSheet(file: shared, failed: { saveFailure = $0 })
        }
        .sheet(item: $saving) { picked in
            TransferSaveSheet(file: picked) { saving = nil }
        }
        .failureAlert($saveFailure)
    }

    private func prepare() async {
        guard let destination = list.destination, list.pickedQuantity > 0, file == nil else { return }
        failure = nil
        canRetry = false
        let list = list
        let work = Task.detached(priority: .userInitiated) {
            try ShowPickListTransferCSV.write(list: list, destination: destination, temporaryRoot: FileManager.default.temporaryDirectory)
        }
        do {
            let ready = try await withTaskCancellationHandler(operation: { try await work.value }, onCancel: { work.cancel() })
            if !Task.isCancelled { file = ready }
        } catch {
            if !Task.isCancelled {
                canRetry = !(error is ShowPickListTransferCSV.Failure)
                failure = error.localizedDescription
            }
        }
    }

    private func readable(_ current: ShowPickListTransferFile) -> Bool {
        guard FileManager.default.isReadableFile(atPath: current.url.path) else {
            file = nil
            failure = "The temporary CSV is no longer available. Prepare it again."
            canRetry = true
            return false
        }
        return true
    }

    private struct TransferSaveSheet: UIViewControllerRepresentable {
        let file: ShowPickListTransferFile
        let finished: @MainActor () -> Void

        func makeCoordinator() -> Coordinator { Coordinator(file: file, finished: finished) }

        func makeUIViewController(context: Context) -> UIDocumentPickerViewController {
            let picker = UIDocumentPickerViewController(forExporting: [file.url], asCopy: true)
            picker.delegate = context.coordinator
            return picker
        }
        func updateUIViewController(_ controller: UIDocumentPickerViewController, context: Context) {}

        @MainActor final class Coordinator: NSObject, UIDocumentPickerDelegate {
            let file: ShowPickListTransferFile
            let finished: @MainActor () -> Void
            init(file: ShowPickListTransferFile, finished: @escaping @MainActor () -> Void) {
                self.file = file; self.finished = finished
            }
            func documentPicker(_ controller: UIDocumentPickerViewController, didPickDocumentsAt urls: [URL]) { finished() }
            func documentPickerWasCancelled(_ controller: UIDocumentPickerViewController) { finished() }
        }
    }

    /// The activity can outlive navigation. Keep its temporary file until UIKit finishes reading.
    private struct TransferShareSheet: UIViewControllerRepresentable {
        let file: ShowPickListTransferFile
        let failed: @MainActor (String) -> Void
        func makeUIViewController(context: Context) -> UIActivityViewController {
            let activity = UIActivityViewController(activityItems: [file.url], applicationActivities: nil)
            let shared = file
            activity.completionWithItemsHandler = { _, _, _, error in
                withExtendedLifetime(shared) {}
                if let message = error?.localizedDescription { Task { @MainActor in failed(message) } }
            }
            return activity
        }
        func updateUIViewController(_ controller: UIActivityViewController, context: Context) {}
    }
}

@MainActor struct PickListDestinationChooser: View {
    @Environment(\.dismiss) private var dismiss
    @State private var provider: any ShowPickInventoryProviding
    @State private var locations: [CardShowInventoryLocation]?
    @State private var failure: String?
    @State private var saveFailure: String?
    @State private var attempt = 0
    @State private var needsSignIn = false
    @State private var signingIn = false
    @State private var path: [String] = []
    @State private var search = ""
    let select: (CardShowInventoryLocation) throws -> Void

    init(provider: (any ShowPickInventoryProviding)?, select: @escaping (CardShowInventoryLocation) throws -> Void) {
        _provider = State(initialValue: provider ?? CardShowInventoryWebsiteClient())
        self.select = select
    }

    var body: some View {
        NavigationStack {
            List {
                if let locations {
                    if locations.isEmpty { Text("No active TCGTracking locations were found.") }
                    WebsiteLocationBrowserRows(locations: locations, path: $path, search: $search) { location, title in
                        Button(title) {
                            do { try select(location) }
                            catch { saveFailure = error.localizedDescription }
                        }.accessibilityIdentifier("showPickList.destination.\(location.id)")
                    }
                } else if let failure {
                    Text(failure)
                    if needsSignIn {
                        Button("Sign In to TCGTracking") { signingIn = true }
                            .accessibilityIdentifier("showPickList.destination.signIn")
                    }
                    Button("Retry") { attempt += 1 }
                } else {
                    ProgressView("Loading website locations…")
                }
            }
            .searchable(text: $search, prompt: "Search website locations")
            .navigationTitle("Choose Destination").navigationBarTitleDisplayMode(.inline)
            .toolbar { ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } } }
            .failureAlert($saveFailure)
        }
        .fullScreenCover(isPresented: $signingIn, onDismiss: { attempt += 1 }) {
            TCGTrackingConnectionView(continueTitle: "Return to Pick List") { signingIn = false }
        }
        .task(id: attempt) {
            failure = nil
            needsSignIn = false
            do {
                let loaded = try await provider.locations()
                try Task.checkCancellation()
                locations = loaded
            } catch {
                if !Task.isCancelled {
                    needsSignIn = (error as? CardShowInventoryFailure) == .signInRequired
                    failure = error.localizedDescription
                }
            }
        }
        .onDisappear { provider.cancel() }
    }
}
