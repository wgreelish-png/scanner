import SwiftUI
import PhotosUI

/// A small visual target with a full-size hit area. Toolbar placement lets
/// the navigation bar reserve space instead of covering another control.
struct QuickFeedbackButton: View {
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            Image(systemName: "ladybug.fill")
                .font(.system(size: 15, weight: .semibold))
                .foregroundStyle(.primary)
                .frame(width: 29, height: 29)
                .background(.thinMaterial, in: Circle())
                .overlay(Circle().stroke(.secondary.opacity(0.35), lineWidth: 0.75))
                .frame(width: 44, height: 44).contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel("Quick feedback")
        .accessibilityHint("Report an issue or suggest an idea here.")
        .accessibilityIdentifier("quickFeedback.open")
    }
}

extension View {
    func quickFeedback(_ area: BetaFeedbackArea, screen: String) -> some View {
        modifier(QuickFeedbackPresenter(area: area, screen: screen))
    }
}

private struct QuickFeedbackPresenter: ViewModifier {
    let area: BetaFeedbackArea
    let screen: String
    @State private var showing = false

    func body(content: Content) -> some View {
        content.toolbar {
            ToolbarItem(placement: .topBarTrailing) { QuickFeedbackButton { showing = true } }
        }
        .sheet(isPresented: $showing) { QuickFeedbackSheet(area: area, screen: screen) }
    }
}

@MainActor struct QuickFeedbackSheet: View {
    let area: BetaFeedbackArea
    let screen: String
    @Environment(\.dismiss) private var dismiss
    @State private var kind: FeedbackKind = .bug
    @State private var note = ""
    @State private var selectedImage: PhotosPickerItem?
    @State private var screenshot: Data?
    @State private var log: String?
    @State private var cameraDetailSession: UUID?
    @State private var discarding = false
    @State private var error: String?
    @State private var submittedID: UUID?
    @State private var sharing: FeedbackSubmission?
    @FocusState private var editing: Bool

    private var outbox: FeedbackOutbox { .current }
    private var onlineDelivery: Bool { outbox.service.endpoint != nil }
    private var hasDraft: Bool { !note.isEmpty || screenshot != nil || log != nil || selectedImage != nil }
    private var ready: Bool { !note.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty && selectedImage == nil }

    var body: some View {
        NavigationStack {
            Group {
                if let submittedID {
                    receipt(for: submittedID)
                } else {
                    composer
                }
            }
            .navigationTitle("Quick Feedback")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    if submittedID == nil {
                        Button("Cancel") {
                            editing = false
                            if hasDraft { discarding = true } else { dismiss() }
                        }.accessibilityIdentifier("quickFeedback.cancel")
                    }
                }
                ToolbarItem(placement: .confirmationAction) {
                    if submittedID != nil {
                        Button("Done") { dismiss() }
                    } else {
                        NavigationLink { FeedbackHistoryView() } label: {
                            Label("My Feedback", systemImage: "clock")
                        }.accessibilityIdentifier("quickFeedback.history")
                    }
                }
            }
            .confirmationDialog("Discard this report?", isPresented: $discarding, titleVisibility: .visible) {
                Button("Discard Draft", role: .destructive) { dismiss() }
                Button("Keep Editing", role: .cancel) {}
            }
            .failureAlert($error)
            .sheet(item: $sharing) { submission in FeedbackShareSheet(submission: submission) }
        }
        .presentationDetents([.large])
        .presentationBackground(Color(uiColor: .systemBackground))
        .presentationDragIndicator(.visible)
        .interactiveDismissDisabled(submittedID == nil && hasDraft)
        .task(id: selectedImage) {
            guard let item = selectedImage else { return }
            defer { if !Task.isCancelled { selectedImage = nil } }
            do {
                guard let data = try await item.loadTransferable(type: Data.self) else {
                    throw FeedbackTransportError.unavailable
                }
                try Task.checkCancellation()
                // Downsample and re-encode only the image explicitly picked.
                // Never capture the underlying screen, camera, or location data.
                let jpeg = try await Task.detached(priority: .userInitiated) {
                    let encoded = try NSPPhotoEncoder.jpeg(from: data, page: false)
                    guard encoded.count > 500 * 1024, let image = UIImage(data: encoded) else { return encoded }
                    return image.jpegData(compressionQuality: 0.58) ?? encoded
                }.value
                try Task.checkCancellation()
                guard jpeg.count <= 500 * 1024 else {
                    error = "This image is too large. Crop it to the affected area and try again."
                    return
                }
                screenshot = jpeg
            } catch {
                if !Task.isCancelled { self.error = "Couldn’t prepare the screenshot. Try a different image." }
            }
        }
    }

    private var composer: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 14) {
                Text(screen).font(.subheadline.weight(.semibold)).foregroundStyle(.secondary)
                    .accessibilityIdentifier("quickFeedback.context")
                Picker("Feedback type", selection: $kind) {
                    ForEach(FeedbackKind.allCases, id: \.self) { Text($0.rawValue).tag($0) }
                }.pickerStyle(.segmented)
                TextField(kind == .idea ? "What would make this easier?" : "What happened?",
                          text: Binding(get: { note }, set: { note = String($0.prefix(BetaFeedbackDraft.fieldLimit)) }),
                          axis: .vertical)
                    .focused($editing).lineLimit(3...7)
                    .padding(12).background(Color(uiColor: .secondarySystemBackground), in: RoundedRectangle(cornerRadius: 12))
                    .accessibilityIdentifier("quickFeedback.note")
                attachments
                Text(onlineDelivery
                    ? "Save keeps the report on this iPhone. Send shares the note, screen, build, iOS version and chosen attachments with the developer’s private GitHub inbox. Offline sends retry while the app is active."
                    : "Save keeps this report on your iPhone. Share sends it only to the recipient you choose.")
                    .font(.subheadline).foregroundStyle(.secondary)
            }.padding(.horizontal, 20).padding(.vertical, 12)
        }
        .scrollDismissesKeyboard(.interactively)
        .safeAreaInset(edge: .bottom, spacing: 0) {
            VStack(spacing: 4) {
                Button { commit(send: false) } label: {
                    Text("Save on iPhone").frame(maxWidth: .infinity)
                }
                .controlSize(.large).buttonStyle(.borderedProminent)
                .accessibilityIdentifier("quickFeedback.submit")
                if onlineDelivery {
                    Button("Send to developer", systemImage: "paperplane") { commit(send: true) }
                        .frame(minHeight: 44).accessibilityIdentifier("quickFeedback.send")
                } else {
                    Button("Share Report", systemImage: "square.and.arrow.up") {
                        editing = false
                        sharing = prepare()
                    }.frame(minHeight: 44).accessibilityIdentifier("quickFeedback.share")
                }
            }
            .disabled(!ready)
            .padding(.horizontal, 20).padding(.top, 10)
            .background(Color(uiColor: .systemBackground))
        }
    }

    @ViewBuilder private var attachments: some View {
        VStack(spacing: 0) {
            attachmentButtons
        }
        .background(Color(uiColor: .secondarySystemBackground), in: RoundedRectangle(cornerRadius: 12))
        if log == nil, area == .scan || area == .prices, DiagnosticLog.shared.hasRecentCameraDetails {
            Button("Add camera details", systemImage: "camera") {
                editing = false
                guard let details = try? DiagnosticLog.shared.recentCameraDetails() else {
                    error = "Camera details are no longer available."
                    return
                }
                cameraDetailSession = InventoryProfiles.shared.resources.generation
                log = details
            }
            .frame(minHeight: 44)
            .accessibilityIdentifier("quickFeedback.cameraDetails")
            .accessibilityHint("Include camera direction, focus requests, retries and failure categories from the last 10 minutes in this profile.")
        }
        if selectedImage != nil { ProgressView("Preparing screenshot…") }
        if let screenshot, let image = UIImage(data: screenshot) {
            Image(uiImage: image).resizable().scaledToFit().frame(maxHeight: 180)
                .accessibilityLabel("Attached screenshot")
            Text(onlineDelivery
                 ? "Check for private details. Sent images stay in the private repository’s history."
                 : "Check the screenshot for private details before sharing.")
                .font(.caption).foregroundStyle(.secondary)
        }
        if let log {
            Text(cameraDetailSession == nil
                ? "Recent diagnostics may include activity and counts from other profiles on this device."
                : "Includes this profile’s camera direction, focus requests and retries from the last 10 minutes. Screenshots are separate.")
                .font(.caption).foregroundStyle(.secondary)
            DisclosureGroup("Review attached diagnostics") {
                Text(verbatim: log).font(.caption.monospaced()).textSelection(.enabled)
            }
        }
    }

    private func attachmentRow(_ title: String, symbol: String) -> some View {
        Label(title, systemImage: symbol)
            .frame(maxWidth: .infinity, minHeight: 50, alignment: .leading)
            .padding(.horizontal, 14)
            .contentShape(Rectangle())
    }

    @ViewBuilder private var attachmentButtons: some View {
        if screenshot == nil {
            PhotosPicker(selection: $selectedImage, matching: .images) {
                attachmentRow("Add screenshot", symbol: "photo.badge.plus")
            }.disabled(selectedImage != nil).accessibilityIdentifier("quickFeedback.screenshot")
        } else {
            Button { screenshot = nil } label: {
                attachmentRow("Remove image", symbol: "xmark.circle")
            }.accessibilityIdentifier("quickFeedback.removeImage")
        }
        Divider().padding(.leading, 14)
        Button {
            editing = false
            if log != nil { log = nil; cameraDetailSession = nil; return }
            do {
                let url = try DiagnosticLog.shared.export()
                defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
                let data = try Data(contentsOf: url)
                let tail = data.suffix(16_000)
                // Keep complete recent lines, including any UTF-8 characters.
                let lines = data.count == tail.count ? tail : tail.drop(while: { $0 != 10 }).dropFirst()
                guard !lines.isEmpty else { throw FeedbackTransportError.unavailable }
                log = String(decoding: lines, as: UTF8.self)
            } catch { self.error = "Couldn’t attach recent diagnostics." }
        } label: {
            attachmentRow(log == nil ? "Add diagnostics" : "Remove diagnostics",
                          symbol: log == nil ? "doc.badge.plus" : "xmark.circle")
        }.accessibilityIdentifier("quickFeedback.diagnostics")
    }

    private func prepare() -> FeedbackSubmission? {
        if let session = cameraDetailSession,
           session != InventoryProfiles.shared.resources.generation || !DiagnosticLog.shared.enabled {
            log = nil
            cameraDetailSession = nil
            error = "Camera details were removed because the profile or diagnostic settings changed. Review your report before continuing."
            return nil
        }
        do {
            let draft = BetaFeedbackDraft(area: area, observed: note, includeDiagnostics: log != nil)
            let report = try draft.report(
                version: Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "unknown",
                build: Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String ?? "unknown",
                os: UIDevice.current.systemVersion, diagnostics: { log ?? "" })
            guard report.summary.unicodeScalars.count <= 6000 else {
                error = "Shorten your note and try again."
                return nil
            }
            return FeedbackSubmission(kind: kind, screen: screen, report: report, screenshot: screenshot)
        } catch { self.error = "Enter a short note before continuing."; return nil }
    }

    private func commit(send: Bool) {
        guard submittedID == nil, ready, let submission = prepare() else { return }
        editing = false
        do {
            try outbox.add(submission, send: send)
            submittedID = submission.id
        } catch { self.error = "Couldn’t save your report. Your draft is still here." }
    }

    private func receipt(for id: UUID) -> some View {
        let record = outbox.records.first { $0.id == id }
        return ScrollView {
            VStack(spacing: 14) {
                Image(systemName: record?.receipt != nil ? "checkmark.circle.fill" : "tray.and.arrow.down")
                    .font(.largeTitle).foregroundStyle(Color.accentColor)
                Text(record?.status ?? "Report unavailable").font(.headline)
                if let record, record.receipt == nil {
                    FeedbackDeliveryState(record: record, outbox: outbox)
                    Button("Share Report", systemImage: "square.and.arrow.up") { sharing = record.submission }
                }
                Text("Find this report in My Feedback.").foregroundStyle(.secondary)
            }.frame(maxWidth: .infinity).multilineTextAlignment(.center).padding()
        }
    }
}

@MainActor private struct FeedbackDeliveryState: View {
    let record: FeedbackRecord
    let outbox: FeedbackOutbox

    var body: some View {
        let endpoint = outbox.service.endpoint
        if let host = (record.destination ?? endpoint)?.host {
            Text(verbatim: host).font(.caption).foregroundStyle(.secondary)
                .accessibilityIdentifier("quickFeedback.host")
        }
        if outbox.inFlight.contains(record.id) {
            ProgressView("Contacting feedback service…")
        } else {
            if let note = record.deliveryNote(endpoint: endpoint) {
                Text(note).font(.subheadline).accessibilityIdentifier("quickFeedback.deliveryNote")
            }
            let waiting = record.lastFailure == .rateLimited || record.lastFailure == .githubRateLimit
            if let endpoint, record.destination == endpoint, !waiting || record.receipt != nil {
                Button(record.receipt == nil ? "Retry Now" : "Refresh Status") {
                    Task { await outbox.update(record.id) }
                }.accessibilityIdentifier("quickFeedback.retry")
            }
        }
    }
}

@MainActor struct FeedbackHistoryView: View {
    private var outbox: FeedbackOutbox { .current }
    var body: some View {
        List {
            if let warning = outbox.warning { Text(warning).foregroundStyle(.secondary) }
            if outbox.records.isEmpty { ContentUnavailableView("No reports yet", systemImage: "ladybug") }
            ForEach(outbox.records) { record in
                NavigationLink {
                    FeedbackDetailView(id: record.id)
                } label: {
                    VStack(alignment: .leading, spacing: 5) {
                        Text(record.submission.kind.rawValue + " · " + record.submission.screen).font(.headline)
                        Text(record.submission.summary.components(separatedBy: "What happened\n").last ?? "")
                            .lineLimit(2)
                        Text(record.status + " · " + record.created.formatted(date: .abbreviated, time: .shortened))
                            .foregroundStyle(.secondary).font(.caption)
                    }
                }
            }
        }.navigationTitle("My Feedback").navigationBarTitleDisplayMode(.inline)
    }
}

@MainActor private struct FeedbackDetailView: View {
    let id: UUID
    @Environment(\.dismiss) private var dismiss
    @State private var deleting = false
    @State private var error: String?
    @State private var sharing: FeedbackSubmission?
    private var outbox: FeedbackOutbox { .current }

    var body: some View {
        Form {
            if let record = outbox.records.first(where: { $0.id == id }) {
                Section(record.status) {
                    FeedbackDeliveryState(record: record, outbox: outbox)
                    Text(record.submission.kind.rawValue + " · " + record.submission.screen)
                    Text(verbatim: record.submission.summary).textSelection(.enabled)
                    if let jpeg = record.submission.screenshot, let image = UIImage(data: jpeg) {
                        Image(uiImage: image).resizable().scaledToFit()
                    }
                    if let log = record.submission.diagnostics {
                        DisclosureGroup("Attached diagnostics") { Text(verbatim: log).font(.caption.monospaced()) }
                    }
                }
                Section {
                    if record.destination == nil, outbox.service.endpoint != nil {
                        Text("Send this report and its attachments to the developer’s private GitHub inbox. Sent screenshots remain in repository history.")
                            .font(.footnote).foregroundStyle(.secondary)
                        Button("Send to developer") {
                            Task {
                                do { try await outbox.submitSaved(id) }
                                catch { self.error = "Couldn’t queue this report." }
                            }
                        }
                    }
                    Button("Share Report", systemImage: "square.and.arrow.up") { sharing = record.submission }
                    Button("Delete from iPhone", role: .destructive) { deleting = true }
                        .disabled(outbox.inFlight.contains(id))
                }
            }
        }.navigationTitle("Feedback").navigationBarTitleDisplayMode(.inline)
            .sheet(item: $sharing) { submission in FeedbackShareSheet(submission: submission) }
            .confirmationDialog("Remove the local copy and stop retries? Submitted issues stay with the developer.",
                                isPresented: $deleting, titleVisibility: .visible) {
                Button("Delete from iPhone", role: .destructive) {
                    do { try outbox.remove(id); dismiss() }
                    catch { self.error = "Couldn’t remove this report. Try again in a moment." }
                }
            }.failureAlert($error)
    }
}

private struct FeedbackShareSheet: UIViewControllerRepresentable {
    let submission: FeedbackSubmission
    func makeUIViewController(context: Context) -> UIActivityViewController {
        var text = "\(submission.kind.rawValue) · \(submission.screen)\n\(submission.summary)"
        if let log = submission.diagnostics { text += "\n\nRecent diagnostics\n" + log }
        var items: [Any] = [text]
        if let data = submission.screenshot, let image = UIImage(data: data) { items.append(image) }
        return UIActivityViewController(activityItems: items, applicationActivities: nil)
    }
    func updateUIViewController(_ controller: UIActivityViewController, context: Context) {}
}
