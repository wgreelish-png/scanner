import SwiftUI

/// Camera controls sit over a dark panel in both appearances. Pair each fill
/// with its own foreground so a toolbar tint cannot hide the button label.
struct ScannerControlStyle: ButtonStyle {
    enum Kind { case capture, finish, secondary, quickAction, finishLink }
    let kind: Kind
    @Environment(\.isEnabled) private var isEnabled

    init(_ kind: Kind) { self.kind = kind }

    private var fill: Color {
        switch kind {
        case .capture: Color(red: 0.04, green: 0.34, blue: 0.77)
        case .finish: .white
        case .finishLink: .clear
        case .secondary, .quickAction: .white.opacity(0.14)
        }
    }

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .font(.subheadline.weight(.semibold))
            .multilineTextAlignment(.center)
            .padding(.horizontal, 6)
            .frame(minWidth: 44, maxWidth: kind == .quickAction || kind == .finishLink ? nil : .infinity,
                   minHeight: kind == .capture ? 48 : 44)
            .foregroundStyle(kind == .finish ? Color.black : Color.white)
            .background(fill, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
            .contentShape(Rectangle())
            .opacity(!isEnabled ? 0.55 : (configuration.isPressed ? 0.75 : 1))
    }
}

/// The bridge scans the full still. Open corners mark the clear part of the
/// preview only. They neither crop the photograph nor require a particular
/// card size. Avoid drawing a tiny target when the scan drawer is expanded.
struct ScannerFramingGuide: View {
    @ObservedObject var provider: TCGTrackingScannerProvider

    nonisolated static func bounds(in size: CGSize) -> CGRect? {
        guard size.width >= 160, size.height >= 160 else { return nil }
        return CGRect(origin: .zero, size: size).insetBy(dx: 14, dy: 10)
    }

    var body: some View {
        if provider.photoState == .framing {
            GeometryReader { proxy in
                if let bounds = Self.bounds(in: proxy.size) {
                    Path { path in
                        for corner in [CGPoint(x: bounds.minX, y: bounds.minY), CGPoint(x: bounds.maxX, y: bounds.minY),
                                       CGPoint(x: bounds.minX, y: bounds.maxY), CGPoint(x: bounds.maxX, y: bounds.maxY)] {
                            let dx: CGFloat = corner.x < bounds.midX ? 1 : -1
                            let dy: CGFloat = corner.y < bounds.midY ? 1 : -1
                            path.move(to: CGPoint(x: corner.x + 24 * dx, y: corner.y))
                            path.addLine(to: CGPoint(x: corner.x + 12 * dx, y: corner.y))
                            path.addQuadCurve(to: CGPoint(x: corner.x, y: corner.y + 12 * dy), control: corner)
                            path.addLine(to: CGPoint(x: corner.x, y: corner.y + 24 * dy))
                        }
                    }
                    .stroke(.white, style: StrokeStyle(lineWidth: 3, lineCap: .round))
                    .shadow(color: .black.opacity(0.8), radius: 2)
                }
            }
            .allowsHitTesting(false)
            .accessibilityHidden(true)
        }
    }
}

/// Both choices stay visible over the preview, even on a narrow screen.
/// Tapping the current side is also a way to recover a misdirected feed.
struct ScannerCameraSelector: View {
    @ObservedObject var provider: TCGTrackingScannerProvider
    let onSelect: (ScannerCameraFacing) -> Void

    private var focusButton: some View {
        let quality = provider.previewQuality
        let title = provider.focusNotice ?? quality.title
        let symbol = provider.focusNotice == nil && quality == .clear ? "checkmark.circle.fill" : "viewfinder"
        let tint: Color = provider.focusNotice != nil ? .white :
            (quality == .clear ? .green : quality == .steady ? .yellow : .white)
        return Button { provider.refocusCamera() } label: {
            ViewThatFits(in: .horizontal) {
                HStack(spacing: 6) {
                    Image(systemName: symbol).foregroundStyle(tint)
                    Text(title).font(.caption.weight(.semibold)).foregroundStyle(.white)
                }
                .fixedSize().padding(.horizontal, 12)
                Image(systemName: symbol).foregroundStyle(tint)
            }
            .frame(minWidth: 44, minHeight: 44)
            .background(.black.opacity(0.8), in: Capsule())
            .contentShape(Capsule())
        }
        .buttonStyle(.plain)
        .accessibilityLabel("Refocus camera")
        .accessibilityValue(title)
        .accessibilityHint("Requests focus at the center of the preview")
        .accessibilityIdentifier("scanner.camera.focus")
        .disabled(!provider.canRefocus)
    }

    var body: some View {
        VStack(alignment: .trailing, spacing: 4) {
            HStack(spacing: 6) {
                if provider.cameraAvailability == .ready { focusButton }
                Spacer(minLength: 0)
                HStack(spacing: 3) {
                    ForEach(ScannerCameraFacing.allCases, id: \.rawValue) { facing in
                        let selected = provider.cameraFacing == facing
                        Button { onSelect(facing) } label: {
                            Text(facing.title).font(.subheadline.weight(.semibold))
                                .lineLimit(1).minimumScaleFactor(0.8)
                                .padding(.horizontal, 10).frame(minWidth: 54, minHeight: 44)
                                .foregroundStyle(selected ? Color.black : Color.white)
                                .background(selected ? Color.white : Color.clear, in: Capsule())
                                .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .accessibilityLabel(facing.title + " camera")
                        .accessibilityHint(selected ? "Retry this camera" : "Switch cameras")
                        .accessibilityAddTraits(selected ? .isSelected : [])
                        .accessibilityIdentifier(facing == .rear ? "scanner.camera.rear" : "scanner.camera.front")
                    }
                }
                .padding(3).background(.black.opacity(0.8), in: Capsule())
                .disabled(!provider.canSelectCamera)
                .layoutPriority(1)
            }
            if provider.cameraAvailability == .unavailable {
                Text(provider.cameraGuidance)
                    .font(.caption).foregroundStyle(.white).multilineTextAlignment(.trailing)
                    .padding(8).background(.black.opacity(0.8), in: RoundedRectangle(cornerRadius: 10))
                    .accessibilityIdentifier("scanner.camera.failure")
            }
        }
    }
}

struct ScannerCaptureModeSelector: View {
    @Binding var selection: ScannerCaptureMode
    var blocked = false
    var body: some View {
        Picker("Scan Mode", selection: $selection) {
            Text("Live Scan").tag(ScannerCaptureMode.live)
            Text("Photo Scan").tag(ScannerCaptureMode.photo)
        }.disabled(blocked).accessibilityIdentifier("photoScan.modePicker")
    }
}

struct ScannerCaptureModeMenu: View {
    @ObservedObject var provider: TCGTrackingScannerProvider
    @Binding var selection: ScannerCaptureMode
    var blocked: Bool
    var body: some View {
        ScannerCaptureModeSelector(selection: $selection, blocked: blocked || provider.photoState == .processing || provider.textRecognitionBusy)
    }
}

@MainActor struct ScannerPhotoCaptureControls: View {
    @ObservedObject var provider: TCGTrackingScannerProvider
    let model: ScannerViewModel
    let game: String
    let enabled: Bool
    let isReadingTags: Bool
    let searchEnabled: Bool
    let onRetry: () -> Void
    let onSearch: () -> Void
    @Environment(\.scenePhase) private var scenePhase
    @State private var preview: NSPPhotoRequest?
    @State private var handoff: (request: NSPPhotoRequest, matches: [NSPDetection])?
    private let account = NSPAccount.shared

    private var pack: NSPPack? {
        guard !isReadingTags, !provider.priceTagCaptureEnabled, account.mode != .onDevice,
              let key = TCGGameRegistry.scannerKey(for: game) else { return nil }
        return NSPCatalog.pack(key: key)
    }
    private var cloud: Bool { pack != nil && account.mode == .cloud }

    var body: some View {
        VStack(spacing: 4) {
            if account.mode == .cloud && pack == nil && provider.photoState == .framing {
                Text("Using on-device recognition for this game or tag check.").font(.caption)
            }
            PhotoScanActionPanel(state: provider.photoState, enabled: enabled,
                canCapture: provider.canCapturePhoto, canRetake: provider.canRetakePhoto,
                onCapture: { capture(binder: false) }, onRetake: provider.retakePhoto, onRetry: onRetry,
                canCaptureBinderPage: !isReadingTags && provider.canCaptureBinderPage,
                onCaptureBinderPage: provider.supportsBinderPage ? { capture(binder: true) } : nil,
                cloudPreview: cloud, skipsPageTags: provider.allowsPageWithoutTags,
                psaGame: provider.lastPhotoWasBinder || provider.preparingHostedPhoto || preview != nil ? nil : game,
                onSearch: onSearch, canSearch: searchEnabled && !isReadingTags && !provider.textRecognitionBusy &&
                    !provider.preparingHostedPhoto && preview == nil)
            if provider.photoState == .noMatch, pack != nil, account.mode == .hybrid {
                Button("Check with NSP", systemImage: "icloud") {
                    provider.prepareHostedPhoto(binder: provider.lastPhotoWasBinder, reuseStill: true)
                }.buttonStyle(ScannerControlStyle(.secondary))
                    .disabled(!enabled || provider.textRecognitionBusy || provider.preparingHostedPhoto || preview != nil)
                    .accessibilityIdentifier("nsp.checkMiss")
            }
        }
        .onChange(of: provider.hostedPhoto?.id) { _, value in
            guard value != nil else { preview = nil; handoff = nil; return }
            guard let photo = provider.hostedPhoto, let pack, enabled, scenePhase == .active,
                  let sessionID = model.session?.id else { provider.clearHostedPhoto(); return }
            preview = NSPPhotoRequest(photo: photo, pack: pack, mode: account.mode, sessionID: sessionID)
        }
        .sheet(item: $preview, onDismiss: finishPreview) { request in
            NSPUploadPreview(request: request) { matches in
                handoff = (request, matches)
            }
        }
    }

    private func capture(binder: Bool) {
        if cloud { provider.prepareHostedPhoto(binder: binder, reuseStill: false) }
        else if binder { provider.captureBinderPage() }
        else { provider.capturePhoto() }
    }

    private func finishPreview() {
        let currentID = provider.hostedPhoto?.id
        provider.clearHostedPhoto()
        defer { handoff = nil }
        guard enabled, scenePhase == .active, currentID != nil else { return }
        guard let handoff else {
            if provider.photoState == .ready { provider.retakePhoto() }
            return
        }
        let request = handoff.request
        guard request.id == currentID, request.sessionID == model.session?.id,
              request.pack == pack, request.mode == account.mode, provider.photoState.isResting else { return }
        if !model.reviewHosted(handoff.matches, photo: request.photo, pack: request.pack, replacing: nil) {
            model.error = "This photo is no longer available for review. Take another photo."
        }
    }
}

struct ScannerTextRecognitionControls: View {
    @ObservedObject var provider: TCGTrackingScannerProvider
    let enabled: Bool

    var body: some View {
        VStack(spacing: 6) {
            if provider.textRecognitionBusy {
                ProgressView("Reading card text…")
                    .accessibilityIdentifier("scanner.textRecognitionProgress")
            } else {
                if provider.captureMode == .live {
                    Button(action: provider.readCardText) {
                        Label("Read Card Text", systemImage: "text.viewfinder").frame(minHeight: 44)
                    }.buttonStyle(ScannerControlStyle(.secondary))
                        .disabled(!enabled || !provider.canReadCardText)
                        .accessibilityIdentifier("scanner.readCardText")
                }
                if let message = provider.textRecognitionMessage {
                    Text(message).font(.caption).foregroundStyle(.secondary)
                        .accessibilityIdentifier("scanner.textRecognitionMessage")
                }
            }
        }
    }
}

/// Presentation is shared with a synthetic UI fixture; camera/recognition state
/// and command availability come from the nonce-fenced provider in production.
struct PhotoScanActionPanel: View {
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    @State private var showingPSA = false
    let state: PhotoScanState
    let enabled: Bool
    let canCapture: Bool
    let canRetake: Bool
    let onCapture: () -> Void
    let onRetake: () -> Void
    var onRetry: (() -> Void)? = nil
    var canCaptureBinderPage = false
    var onCaptureBinderPage: (() -> Void)? = nil
    var cloudPreview = false
    var skipsPageTags = false
    var psaGame: String? = nil
    var onSearch: (() -> Void)? = nil
    var canSearch = false

    private var isRetake: Bool { state == .ready || state == .noMatch || state == .failed }
    private var needsRetry: Bool { state == .failed && !canRetake && onRetry != nil }
    private var actionLayout: AnyLayout {
        dynamicTypeSize >= .xxLarge
            ? AnyLayout(VStackLayout(spacing: 8)) : AnyLayout(HStackLayout(spacing: 8))
    }
    private var photoActionTitle: String {
        if needsRetry { return "Retry Scanner" }
        if state == .noMatch { return "Retake Photo" }
        return isRetake ? "Take Another Photo" : "Take Photo"
    }

    private var message: String? {
        switch state {
        case .off: return "Preparing Photo Scan…"
        case .framing:
            if cloudPreview { return "Cloud · Preview your photo before sending it to NSP." }
            if skipsPageTags { return "Only single-card photos read price tags." }
            return nil
        case .processing: return cloudPreview ? "Preparing photo preview…" : "Scanning photo · Camera is off"
        case .ready: return "Photo scanned · Camera is off"
        case .noMatch: return "No confident match. Retake or search manually."
        case .failed: return "Photo scan interrupted. Retake or search manually."
        case .cooling: return "Camera paused while your iPhone cools."
        }
    }
    var body: some View {
        VStack(spacing: 8) {
            if let message {
                Text(message).font(.caption).multilineTextAlignment(.center)
                    .accessibilityIdentifier("photoScan.status")
            }
            if state == .processing {
                ProgressView().tint(.white).accessibilityLabel("Scanning photo")
                    .accessibilityIdentifier("photoScan.processing")
            } else if state == .framing {
                framingControls
            } else if state == .noMatch, psaGame != nil {
                actionLayout {
                    photoButton
                    Button("Look Up PSA Slab") { showingPSA = true }
                        .buttonStyle(ScannerControlStyle(.secondary))
                        .disabled(!enabled || !canRetake)
                        .accessibilityIdentifier("photoScan.psaFallback")
                }
            } else {
                photoButton
            }
            if state != .framing, state != .processing, let onSearch {
                searchButton(onSearch)
            }
        }
        // A push would stop the scanner. Keep the unmatched still available
        // for retake, manual search or an optional NSP check.
        .sheet(isPresented: $showingPSA) {
            NavigationStack {
                PSAResearchFlow(initialGame: psaGame)
                    .toolbar {
                        ToolbarItem(placement: .cancellationAction) {
                            Button("Done") { showingPSA = false }
                                .accessibilityIdentifier("photoScan.psaDone")
                        }
                    }
            }
        }
    }

    private var framingControls: some View {
        VStack(spacing: 4) {
            HStack(spacing: 10) {
                Group {
                    if let onCaptureBinderPage {
                        Button(action: onCaptureBinderPage) {
                            sideLabel("Binder page", icon: "rectangle.grid.3x2")
                        }
                        .buttonStyle(.plain)
                        .disabled(!enabled || !canCaptureBinderPage)
                        .accessibilityLabel("Scan Binder Page")
                        .accessibilityHint("Keep the whole page visible.")
                        .accessibilityIdentifier("photoScan.captureBinderPage")
                    } else {
                        Color.clear.frame(height: 44).accessibilityHidden(true)
                    }
                }.frame(maxWidth: .infinity)
                Button(action: onCapture) {
                    ZStack {
                        Circle().strokeBorder(.white, lineWidth: 3)
                        Circle().fill(.white).padding(6)
                        Image(systemName: "camera.fill").font(.title2).foregroundStyle(.black)
                    }
                    .frame(width: 70, height: 70).contentShape(Circle())
                }
                .buttonStyle(.plain)
                .disabled(!enabled || !canCapture)
                .accessibilityLabel("Take Photo")
                .accessibilityHint("Center one card with all four corners visible.")
                .accessibilityIdentifier("photoScan.capture")
                Group {
                    if let onSearch {
                        searchButton(onSearch)
                    } else {
                        Color.clear.frame(height: 44).accessibilityHidden(true)
                    }
                }.frame(maxWidth: .infinity)
            }
            if onSearch != nil && !dynamicTypeSize.isAccessibilitySize {
                Text("Keep all four corners visible")
                    .font(.caption).foregroundStyle(.white.opacity(0.92))
                    .accessibilityIdentifier("photoScan.framingHint")
            }
        }
        .padding(.vertical, 2)
        .background(.black.opacity(0.82), in: RoundedRectangle(cornerRadius: 16))
    }

    private func searchButton(_ search: @escaping () -> Void) -> some View {
        Button(action: search) {
            sideLabel("Search", icon: "magnifyingglass")
        }
        .buttonStyle(.plain)
        .disabled(!canSearch)
        .accessibilityLabel("Search Manually")
        .accessibilityIdentifier("scanner.manualSearch")
    }

    private func sideLabel(_ text: String, icon: String) -> some View {
        VStack(spacing: 4) {
            Image(systemName: icon).font(.title2)
            if !dynamicTypeSize.isAccessibilitySize {
                Text(text).font(.caption.weight(.medium)).multilineTextAlignment(.center)
            }
        }
        .frame(minWidth: 44, maxWidth: .infinity, minHeight: 54)
        .foregroundStyle(.white).contentShape(Rectangle())
    }

    private var photoButton: some View {
        Button(action: needsRetry ? (onRetry ?? {}) : isRetake ? onRetake : onCapture) {
            Label(photoActionTitle, systemImage: isRetake ? "camera.rotate" : "camera.fill")
        }.buttonStyle(ScannerControlStyle(.capture))
            .disabled(!enabled || (!needsRetry && (isRetake ? !canRetake : !canCapture)))
            .accessibilityLabel(photoActionTitle)
            .accessibilityIdentifier(needsRetry ? "photoScan.retry" : isRetake ? "photoScan.retake" : "photoScan.capture")
    }
}

#if DEBUG
@MainActor struct PhotoScanFixtureScreen: View {
    @AppStorage private var mode: ScannerCaptureMode
    @State private var state = PhotoScanState.framing
    init() {
        let args = ProcessInfo.processInfo.arguments
        let id = args.first(where: { $0.hasPrefix("--photo-fixture-id=") }) ?? "--photo-fixture-id=default"
        let suite = "PhotoScanFixture." + id
        let defaults = UserDefaults(suiteName: suite)!
        if args.contains("--photo-fixture-reset") { defaults.removePersistentDomain(forName: suite) }
        _mode = AppStorage(wrappedValue: .live, "scannerCaptureMode", store: defaults)
    }
    var body: some View {
        NavigationStack {
            VStack(spacing: 24) {
                ScannerCaptureModeSelector(selection: $mode, blocked: state == .processing).pickerStyle(.segmented)
                if mode == .photo {
                    PhotoScanActionPanel(state: state, enabled: true,
                        canCapture: state == .framing, canRetake: state == .noMatch,
                        onCapture: {
                            state = .processing
                            Task { @MainActor in
                                try? await Task.sleep(for: .milliseconds(200))
                                state = .noMatch
                            }
                        }, onRetake: { state = .framing }, psaGame: "Magic: The Gathering")
                }
                Spacer()
            }.padding().navigationTitle("Photo Scan Fixture")
                .onChange(of: mode) { _, _ in state = .framing }
        }
    }
}
#endif
