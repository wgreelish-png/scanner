import SwiftUI
import PhotosUI
import ImageIO
import UniformTypeIdentifiers
import Observation

/// The preview, game, and destination belong to a single user interaction.
/// The API cannot select an inventory, identify a camera session or commit a card.
struct NSPPhotoRequest: Identifiable {
    let photo: NSPPhoto
    let pack: NSPPack
    let mode: NSPMode
    var sessionID: UUID?
    var reviewID: UUID?
    var id: UUID { photo.id }

    func reviewable(_ detections: [NSPDetection]) -> [NSPDetection] {
        guard let game = pack.localGame else { return [] }
        return detections.filter { detection in
            detection.matches.contains { $0.reviewSuggestion(game: game, pack: pack) != nil }
        }
    }
}

/// Re-encode the pixels, not the original Photos asset or its metadata. Apply
/// orientation here so the preview is exactly the image sent to the service.
enum NSPPhotoEncoder {
    static func jpeg(from data: Data, page: Bool) throws -> Data {
        guard data.count <= 40_000_000 else { throw NSPClientError.imageTooLarge }
        let options: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceThumbnailMaxPixelSize: page ? 2048 : 1600,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceShouldCacheImmediately: true
        ]
        guard let source = CGImageSourceCreateWithData(data as CFData, nil),
              let image = CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary)
        else { throw NSPClientError.invalidImage }
        let output = NSMutableData()
        guard let writer = CGImageDestinationCreateWithData(output, UTType.jpeg.identifier as CFString, 1, nil) else {
            throw NSPClientError.invalidImage
        }
        let settings: [CFString: Any] = [kCGImageDestinationLossyCompressionQuality: 0.9]
        CGImageDestinationAddImage(writer, image, settings as CFDictionary)
        guard CGImageDestinationFinalize(writer) else { throw NSPClientError.invalidImage }
        return output as Data
    }
}

@MainActor @Observable final class NSPPhotoUpload {
    private(set) var busy = false
    private(set) var detections: [NSPDetection]?
    private(set) var failure: String?
    @ObservationIgnored private var pending: Task<Void, Never>?

    /// Invoked only by the upload button in the preview. No retry on timeout,
    /// view appearance, quota update or return from the background.
    func send(_ request: NSPPhotoRequest, limit: Int,
              using scan: @escaping @MainActor (Data, NSPPack, Int) async throws -> [NSPDetection]) {
        guard !busy, detections == nil, request.mode != .onDevice,
              (request.photo.binder ? (2...20).contains(limit) : limit == 1) else { return }
        busy = true
        failure = nil
        pending = Task { [weak self] in
            do {
                try Task.checkCancellation()
                let matches = try await scan(request.photo.jpeg, request.pack, limit)
                try Task.checkCancellation()
                self?.detections = matches
            } catch {
                guard !Task.isCancelled else { return }
                self?.failure = (error as? NSPClientError)?.errorDescription
                    ?? (error as? NSPAccountFailure)?.errorDescription
                    ?? (error as? NSPRecognitionFailure)?.errorDescription
                    ?? "The photo check could not finish."
            }
            self?.busy = false
            self?.pending = nil
        }
    }

    func cancel() {
        pending?.cancel()
        pending = nil
        busy = false
    }
}

/// Shared by the camera and saved-photo lookup. No upload is triggered by
/// selecting an image, changing a game or opening this sheet.
@MainActor struct NSPUploadPreview: View {
    let request: NSPPhotoRequest
    var onReview: (([NSPDetection]) -> Void)? = nil
    @Environment(\.dismiss) private var dismiss
    @Environment(\.scenePhase) private var phase
    @State private var upload = NSPPhotoUpload()
    @State private var requestedLimit: Int?
    @State private var lookupPage: BinderReviewPage?
    @State private var lookupSelection: UUID?
    private var maximum: Int { min(20, max(1, account.usage?.maxCards ?? 20)) }
    private var pageLimit: Int { min(maximum, requestedLimit ?? maximum) }
    private let account = NSPAccount.shared

    private var allowed: Bool {
        phase == .active && account.isConfigured && account.mode == request.mode && account.mode != .onDevice && (!request.photo.binder || maximum >= 2)
    }

    var body: some View {
        NavigationStack {
            List {
                Section {
                    if let lookupPage, let lookupSelection {
                        BinderPageNavigator(page: lookupPage, active: lookupSelection) { id in
                            self.lookupSelection = id
                        }
                    } else if let image = UIImage(data: request.photo.jpeg) {
                        Image(uiImage: image).resizable().scaledToFit()
                            .frame(maxWidth: .infinity, maxHeight: 260)
                            .accessibilityLabel("Photo for New Scan Plus")
                    }
                    LabeledContent("Game", value: request.pack.name)
                    if request.photo.binder {
                        if maximum < 2 {
                            Text("Your account allows one card per photo. Use on-device scanning for this page.")
                                .foregroundStyle(.secondary)
                        } else if upload.detections == nil {
                            Picker("Maximum cards", selection: Binding(get: { pageLimit }, set: { requestedLimit = $0 })) {
                                ForEach(2...maximum, id: \.self) { Text(String($0)).tag($0) }
                            }.disabled(upload.busy)
                        }
                    }
                }
                if let detections = upload.detections {
                    results(detections)
                } else {
                    permission
                }
            }
            .navigationTitle(upload.detections == nil ? "Check with NSP" : "NSP Results")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button(upload.busy ? "Cancel" : "Close") { upload.cancel(); dismiss() }
                }
            }
        }
        .interactiveDismissDisabled(upload.busy)
        .onChange(of: upload.detections?.first?.id) { _, firstID in
            guard onReview == nil, request.photo.binder, let firstID,
                  let detections = upload.detections else { return }
            lookupPage = BinderReviewPage(lookup: detections, preview: request.photo.jpeg)
            lookupSelection = firstID
        }
        .onChange(of: phase) { _, value in
            // A camera permission alert in the completed PSA fallback can briefly make the scene inactive.
            if value == .background || (value == .inactive && upload.detections?.isEmpty != true) {
                upload.cancel(); dismiss()
            }
        }
        .onChange(of: account.mode) { _, _ in upload.cancel(); dismiss() }
        .onDisappear { upload.cancel() }
    }

    private var permission: some View {
        Section {
            Label("New Scan Plus stores matched images to improve recognition. Only send a card photo with no personal details in view.",
                  systemImage: "hand.raised").font(.subheadline)
            Text("This upload uses your NSP account and may count toward its quota. Cancelling cannot recall an image already sent.")
                .font(.footnote).foregroundStyle(.secondary)
            if let remaining = account.usage?.dailyRemaining {
                Text("Last reported daily requests remaining · \(remaining)").font(.caption)
            }
            if let failure = upload.failure {
                Label(failure, systemImage: "exclamationmark.triangle").foregroundStyle(.red)
            }
            if upload.busy {
                ProgressView("Checking photo…")
            } else if UIImage(data: request.photo.jpeg) != nil {
                Button {
                    guard allowed else { return }
                    upload.send(request, limit: request.photo.binder ? pageLimit : 1) { jpeg, pack, limit in
                        try await account.scan(jpeg: jpeg, pack: pack, maxCards: limit)
                    }
                } label: {
                    Label("Upload This Photo", systemImage: "icloud.and.arrow.up").frame(maxWidth: .infinity, minHeight: 36)
                }
                .buttonStyle(.borderedProminent).disabled(!allowed)
                .accessibilityIdentifier("nsp.uploadPhoto")
            } else {
                Text("Preview unavailable. Choose another photo.")
            }
        }
    }

    @ViewBuilder private func results(_ detections: [NSPDetection]) -> some View {
        if detections.isEmpty {
            Section {
                Label("No usable NSP matches. Try another photo or search manually.", systemImage: "magnifyingglass")
                if !request.photo.binder { PSANoMatchLink(game: request.pack.localGame) }
            }
        } else {
            let reviewable = request.reviewable(detections)
            Section {
                if let onReview {
                    if reviewable.count < detections.count {
                        Text("\(detections.count - reviewable.count) of \(detections.count) results lack a compatible product. Check those cards manually.")
                    }
                    if !reviewable.isEmpty {
                        Button(request.reviewID == nil ? "Review \(reviewable.count) in Scanner" : "Compare with Local Matches") {
                            guard allowed else { return }
                            onReview(reviewable)
                            dismiss()
                        }
                        .disabled(!allowed)
                        .accessibilityIdentifier("nsp.reviewResults")
                    }
                    let flagged = reviewable.filter(\.needsVariantReview).count
                    if flagged > 0 {
                        Label("\(flagged) to check for a different printing or edition", systemImage: "exclamationmark.triangle")
                            .foregroundStyle(.orange)
                    }
                    Text("Confirm the product, printing and condition in the scanner before adding.")
                        .font(.footnote).foregroundStyle(.secondary)
                } else {
                    Text("Lookup only. These results do not change inventory or printed prices.")
                }
                if request.photo.binder {
                    Text("Check for missed pockets. You can review cards in any order.")
                        .font(.footnote).foregroundStyle(.secondary)
                }
            }
            ForEach(Array(detections.enumerated()), id: \.element.id) { index, detection in
                if lookupSelection == nil || detection.id == lookupSelection {
                    detectionSection(detection, index: index)
                }
            }
        }
    }

    private func detectionSection(_ detection: NSPDetection, index: Int) -> some View {
        Section {
            ForEach(detection.matches) { match in
                VStack(alignment: .leading, spacing: 3) {
                    Text(match.name).font(.headline)
                    Text(match.set).font(.subheadline)
                    if let number = match.number { Text(number).font(.caption.monospacedDigit()) }
                    if match.printing == nil {
                        Text(onReview == nil ? "Printing unresolved" : "Choose a printing in review")
                            .font(.caption).foregroundStyle(.secondary)
                    }
                    if let finish = match.printing {
                        Text(finish).foregroundStyle(.secondary)
                    }
                    Text("Product \(String(match.productID))").font(.caption.monospacedDigit())
                }
            }
        } header: {
            HStack {
                Text("Result \(index + 1)")
                Spacer()
                Text(detection.needsVariantReview ? "Check edition" : detection.accepted ? "Accepted" : "Check match")
                if let score = detection.confidence { Text("\(score.formatted(.number.precision(.fractionLength(0...1))))%") }
            }
        }
    }
}

/// Lets the owner use every documented hosted pack, including games for which
/// the phone has no local database, SKU lookup or inventory mapping.
@MainActor struct NSPPhotoLookupView: View {
    @State private var selection: PhotosPickerItem?
    @State private var packKey = "tcgp:3"
    @State private var binder = false
    @State private var request: NSPPhotoRequest?
    @State private var loading = false
    @State private var failure: String?
    private let account = NSPAccount.shared

    var body: some View {
        Form {
            Section {
                Picker("Game", selection: $packKey) {
                    ForEach(NSPCatalog.packs) { pack in Text(pack.name).tag(pack.key) }
                }
                Toggle("Binder page or multiple cards", isOn: $binder)
            } footer: {
                Text("Look up a saved photo in any supported game without adding cards to a list. Choose the game shown on the cards.")
            }.disabled(loading)
            Section {
                PhotosPicker(selection: $selection, matching: .images) {
                    Label("Choose Photo", systemImage: "photo")
                }.disabled(loading || account.mode == .onDevice || !account.isConfigured)
                if loading { ProgressView("Preparing photo…") }
                if let failure { Text(failure).foregroundStyle(.red) }
            } footer: {
                Text("You can check the preview before uploading. NSP stores matched images.")
            }
        }
        .navigationTitle("NSP Photo Lookup")
        .task(id: selection) {
            guard let selection else { return }
            loading = true
            failure = nil
            defer { self.selection = nil; loading = false }
            do {
                guard let pack = NSPCatalog.pack(key: packKey),
                      let data = try await selection.loadTransferable(type: Data.self) else {
                    throw NSPClientError.invalidImage
                }
                try Task.checkCancellation()
                let page = binder
                let jpeg = try await Task.detached(priority: .userInitiated) {
                    try NSPPhotoEncoder.jpeg(from: data, page: page)
                }.value
                try Task.checkCancellation()
                guard account.mode != .onDevice, account.isConfigured else { return }
                request = NSPPhotoRequest(photo: NSPPhoto(jpeg: jpeg, binder: page), pack: pack, mode: account.mode)
            } catch {
                if !Task.isCancelled { failure = "Could not prepare that photo. Choose a smaller, readable card image." }
            }
        }
        .sheet(item: $request) { NSPUploadPreview(request: $0) }
    }
}
