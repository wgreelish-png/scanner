import SwiftUI
import UIKit

enum BetaFeedbackArea: String, CaseIterable, Hashable {
    case scan = "Scanning", inventory = "Show inventory", prices = "Prices & research"
    case lists = "Lists", labels = "Price tags & printing", account = "Accounts & setup", other = "Other"
}

enum BetaFeedbackFailure: Error { case missingDescription }

struct BetaFeedbackDraft {
    var area: BetaFeedbackArea = .scan
    var observed = ""
    var expected = ""
    var steps = ""
    var includeDiagnostics = false

    static let fieldLimit = 4_000
    var canPreview: Bool { !observed.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }

    /// Redact common pasted credentials and addressing details before presenting
    /// the precise outgoing text. Free-form prose still needs the sender's review.
    static func redact(_ value: String) -> String {
        let text = String(value.prefix(fieldLimit)).trimmingCharacters(in: .whitespacesAndNewlines)
        let patterns = [
            #"(?im)\b(?:authorization|(?:set-)?cookie|(?:x[-_])?api[-_ ]?key|password|passcode|device[-_ ]?token|access[-_ ]?token|shipper[-_ ]?id|client[-_ ]?secret|username)\b["']?\s*[:=][^\n\r]*"#,
            #"(?i)\bbearer\s+[^\s,;]+"#,
            #"(?i)https?://[^\s<>()]+"#,
            #"(?i)[\w.%+-]+@[\w.-]+\.[a-z]{2,}"#,
            #"[A-Za-z0-9_+/.=-]{32,}"#
        ]
        return patterns.reduce(text) {
            $0.replacingOccurrences(of: $1, with: "[redacted]", options: .regularExpression)
        }
    }

    func report(version: String, build: String, os: String,
                diagnostics: () throws -> String) throws -> BetaFeedbackReport {
        guard canPreview else { throw BetaFeedbackFailure.missingDescription }
        var lines = ["\(AppIdentity.displayName) beta feedback", "Version \(version) (\(build)) · iOS \(os)",
                     "Area: \(area.rawValue)", "", "What happened", Self.redact(observed)]
        let expectation = Self.redact(expected)
        if !expectation.isEmpty { lines.append(contentsOf: ["", "What I expected", expectation]) }
        let reproduction = Self.redact(steps)
        if !reproduction.isEmpty { lines.append(contentsOf: ["", "Steps to reproduce", reproduction]) }
        let summary = lines.joined(separator: "\n")
        return try BetaFeedbackReport(summary: summary, diagnostics: includeDiagnostics ? diagnostics() : nil)
    }
}

struct BetaFeedbackReport: Identifiable {
    let id = UUID()
    let summary: String
    let diagnostics: String?

    var text: String {
        guard let diagnostics else { return summary }
        return summary + "\n\nDiagnostic log\n" + diagnostics
    }
}

@MainActor struct BetaFeedbackView: View {
    @State private var draft = BetaFeedbackDraft()
    @State private var report: BetaFeedbackReport?
    @State private var error: String?
    @FocusState private var editing: Bool

    var body: some View {
        Form {
            Section("Issue or suggestion") {
                Picker("Area", selection: $draft.area) {
                    ForEach(BetaFeedbackArea.allCases, id: \.self) { Text($0.rawValue) }
                }
                .accessibilityIdentifier("betaFeedback.area")
                entry("What happened?", value: $draft.observed, id: "observed")
                entry("What did you expect? (optional)", value: $draft.expected, id: "expected")
                entry("Steps to reproduce (optional)", value: $draft.steps, id: "steps")
            }
            Section {
                Toggle("Include diagnostic log", isOn: $draft.includeDiagnostics)
                    .accessibilityIdentifier("betaFeedback.includeDiagnostics")
            } footer: {
                Text("The log can include recent actions, timings, device health and aggregate inventory and transaction counts. Leave it off to share only your notes, the app build and iOS version.")
            }
            Section {
                Button("Preview Feedback", systemImage: "doc.text.magnifyingglass", action: preview)
                    .disabled(!draft.canPreview).accessibilityIdentifier("betaFeedback.preview")
            } footer: {
                Text("Leave out account details, API keys and customer information. You can review the exact report before sharing.")
            }
        }
        .navigationTitle("Beta Feedback").navigationBarTitleDisplayMode(.inline)
        .sheet(item: $report) { BetaFeedbackPreview(report: $0) }
        .toolbar {
            ToolbarItemGroup(placement: .keyboard) {
                Spacer()
                Button("Done") { editing = false }
            }
        }
        .failureAlert($error)
    }

    private func entry(_ title: String, value: Binding<String>, id: String) -> some View {
        TextField(title, text: Binding(get: { value.wrappedValue }, set: {
            value.wrappedValue = String($0.prefix(BetaFeedbackDraft.fieldLimit))
        }), axis: .vertical)
        .focused($editing).lineLimit(2...6).accessibilityIdentifier("betaFeedback." + id)
    }

    private func preview() {
        editing = false
        do {
            let info = Bundle.main.infoDictionary
            report = try draft.report(version: info?["CFBundleShortVersionString"] as? String ?? "unknown",
                                      build: info?["CFBundleVersion"] as? String ?? "unknown",
                                      os: UIDevice.current.systemVersion) {
                let file = try DiagnosticLog.shared.export()
                defer { try? FileManager.default.removeItem(at: file.deletingLastPathComponent()) }
                return try String(contentsOf: file, encoding: .utf8)
            }
        } catch { self.error = "The report could not be prepared. Try again or turn off the diagnostic log." }
    }
}

@MainActor private struct BetaFeedbackPreview: View {
    let report: BetaFeedbackReport
    @Environment(\.dismiss) private var dismiss
    @State private var file: BetaFeedbackShareFile?
    @State private var copied = false
    @State private var error: String?

    var body: some View {
        NavigationStack {
            Form {
                Section("Report") {
                    Text(verbatim: report.summary).textSelection(.enabled)
                        .accessibilityIdentifier("betaFeedback.summary")
                    if let diagnostics = report.diagnostics {
                        NavigationLink {
                            BetaFeedbackTextPreview(text: diagnostics)
                                .navigationTitle("Diagnostic Log").navigationBarTitleDisplayMode(.inline)
                        } label: { Label("Review Attached Log", systemImage: "doc.text") }
                        .accessibilityIdentifier("betaFeedback.logPreview")
                    }
                }
                Section("Send with TestFlight") {
                    Text("Copy your summary, open TestFlight, choose \(AppIdentity.displayName) and tap Send Beta Feedback.")
                    Button(copied ? "Summary Copied" : "Copy Summary", systemImage: "doc.on.doc") {
                        UIPasteboard.general.setItems([["public.utf8-plain-text": report.summary]],
                                                      options: [.localOnly: true, .expirationDate: Date().addingTimeInterval(600)])
                        copied = true
                    }
                    .accessibilityIdentifier("betaFeedback.copy")
                }
                Section {
                    Button("Share Report File", systemImage: "square.and.arrow.up") {
                        do { file = try BetaFeedbackShareFile(report: report) }
                        catch { self.error = "The report file could not be prepared." }
                    }
                    .accessibilityIdentifier("betaFeedback.share")
                } footer: {
                    Text("Choose a destination in the share sheet. Copy Summary includes only the feedback text.")
                }
            }
            .navigationTitle("Preview Feedback").navigationBarTitleDisplayMode(.inline)
            .toolbar { ToolbarItem(placement: .topBarTrailing) { Button("Done") { dismiss() } } }
            .sheet(item: $file) { ShareSheet(url: $0.url) }
            .failureAlert($error)
        }
    }
}

/// An immutable log can be several hundred KB. UIKit lays out the visible
/// portion and lets the sender select or scroll through the actual attachment.
private struct BetaFeedbackTextPreview: UIViewRepresentable {
    let text: String

    func makeUIView(context: Context) -> UITextView {
        let view = UITextView()
        view.isEditable = false
        view.adjustsFontForContentSizeCategory = true
        view.font = .preferredFont(forTextStyle: .body)
        view.text = text
        return view
    }

    func updateUIView(_ view: UITextView, context: Context) {}
}

private final class BetaFeedbackShareFile: Identifiable {
    let id = UUID()
    let url: URL

    init(report: BetaFeedbackReport) throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("BetaFeedback-" + id.uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        url = folder.appendingPathComponent("\(AppIdentity.displayName)-feedback.txt")
        do { try Data(report.text.utf8).write(to: url, options: [.atomic, .completeFileProtection]) }
        catch { try? FileManager.default.removeItem(at: folder); throw error }
    }

    deinit { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
}
