import Foundation
import Observation

enum FeedbackKind: String, CaseIterable, Codable, Sendable {
    case bug = "Bug", idea = "Idea", other = "Other"
}

/// Only these fields leave the phone. The receipt key, local file paths, and
/// inventory profile are never part of the issue body.
struct FeedbackSubmission: Identifiable, Codable, Sendable {
    let id: UUID
    let kind: FeedbackKind
    let screen: String
    let summary: String
    let screenshot: Data?
    let diagnostics: String?

    init(kind: FeedbackKind, screen: String, report: BetaFeedbackReport, screenshot: Data?) {
        self.id = report.id
        self.kind = kind
        self.screen = screen
        self.summary = report.summary
        self.screenshot = screenshot
        self.diagnostics = report.diagnostics
    }
}

struct FeedbackReceipt: Codable, Equatable, Sendable {
    enum State: String, Codable, Sendable { case open, closed }
    let number: Int
    let state: State
}

struct FeedbackRecord: Identifiable, Codable, Sendable {
    var id: UUID { submission.id }
    let submission: FeedbackSubmission
    let key: UUID
    let created: Date
    // A local draft must never start transmitting when a later build adds a server.
    var destination: URL?
    var receipt: FeedbackReceipt?
    var needsAttention = false
    // Optional so reports queued before delivery details were added still decode.
    var lastFailure: FeedbackTransportError?

    var status: String {
        if let receipt {
            return (receipt.state == .closed ? "Closed" : "Submitted") + " #\(receipt.number)"
        }
        if destination == nil { return "Saved on this iPhone" }
        return needsAttention ? "Couldn’t send" : "Queued"
    }

    func deliveryNote(endpoint: URL?) -> String? {
        guard let endpoint else {
            return "This build has no feedback service configured. You can share this report manually."
        }
        guard let destination else { return nil }
        guard destination == endpoint else {
            return "This build uses a different feedback service. The report stays with its original service."
        }
        if let lastFailure {
            if receipt != nil { return "Showing the last known status. " + lastFailure.message }
            if needsAttention { return lastFailure.message }
            return lastFailure.message + " The app will retry while open."
        }
        return needsAttention ? FeedbackTransportError.rejected.message : nil
    }
}

/// Store only local classifications. Never display a response body, URL,
/// exception description, or request headers as the reason for a failure.
enum FeedbackTransportError: String, Error, Codable, Sendable {
    case rejected, accessDenied, wrongEndpoint, invalidReceipt, tooLarge, conflict
    case offline, timedOut, cannotConnect, secureConnection, rateLimited, unavailable
    case configuration, githubAuth, githubAccess, githubRepository, githubRateLimit
    case githubIssue, githubScreenshot, githubUnavailable, receiptPending

    var shouldRetry: Bool {
        switch self {
        case .rejected, .accessDenied, .wrongEndpoint, .invalidReceipt, .tooLarge, .conflict: false
        default: true
        }
    }

    var message: String {
        switch self {
        case .rejected: "The feedback service rejected this request."
        case .accessDenied: "The feedback service denied access to this report."
        case .wrongEndpoint: "The feedback service could not find this address or report."
        case .invalidReceipt: "The feedback service sent an unexpected reply."
        case .tooLarge: "The report is too large. Try a smaller attachment."
        case .conflict: "The feedback service already has a different report under this ID."
        case .offline: "No internet connection. Check Wi-Fi or cellular data."
        case .timedOut: "The feedback request timed out."
        case .cannotConnect: "Couldn’t reach the feedback service. Check the connection and server name."
        case .secureConnection: "Couldn’t establish a secure connection to the feedback service."
        case .rateLimited: "The feedback service received too many requests. Wait a minute."
        case .unavailable: "The feedback service is unavailable."
        case .configuration: "The developer needs to finish configuring the feedback service."
        case .githubAuth: "GitHub rejected the service’s credentials. The developer needs to update them."
        case .githubAccess: "The feedback service lacks permission to access GitHub."
        case .githubRepository: "The developer needs to check the private GitHub repository settings."
        case .githubRateLimit: "GitHub temporarily limited requests from the feedback service."
        case .githubIssue: "GitHub couldn’t create the issue."
        case .githubScreenshot: "The service couldn’t attach the screenshot to GitHub."
        case .githubUnavailable: "The feedback service couldn’t reach GitHub."
        case .receiptPending: "The service is checking whether GitHub created the issue. Keep this report."
        }
    }

    static func classify(_ error: Error) -> Self {
        if let failure = error as? Self { return failure }
        guard let network = error as? URLError else { return .unavailable }
        switch network.code {
        case .notConnectedToInternet, .dataNotAllowed, .internationalRoamingOff: return .offline
        case .timedOut: return .timedOut
        case .secureConnectionFailed, .serverCertificateUntrusted, .serverCertificateHasBadDate,
             .serverCertificateNotYetValid, .serverCertificateHasUnknownRoot: return .secureConnection
        default: return .cannotConnect
        }
    }
}

struct FeedbackService: Sendable {
    let endpoint: URL?
    var deliver: @Sendable (URLRequest) async throws -> FeedbackReceipt = { request in
        let configuration = URLSessionConfiguration.ephemeral
        configuration.httpShouldSetCookies = false
        configuration.urlCredentialStorage = nil
        configuration.urlCache = nil
        let session = URLSession(configuration: configuration, delegate: NoRedirects(), delegateQueue: nil)
        defer { session.finishTasksAndInvalidate() }
        let (data, response) = try await session.data(for: request)
        guard let http = response as? HTTPURLResponse, http.url == request.url else {
            throw FeedbackTransportError.rejected
        }
        return try FeedbackService.parse(status: http.statusCode, data: data)
    }

    static func parse(status: Int, data: Data) throws -> FeedbackReceipt {
        switch status {
        case 200, 201: break
        case 401, 403: throw FeedbackTransportError.accessDenied
        case 404: throw FeedbackTransportError.wrongEndpoint
        case 408: throw FeedbackTransportError.timedOut
        case 409: throw FeedbackTransportError.conflict
        case 413: throw FeedbackTransportError.tooLarge
        case 429: throw FeedbackTransportError.rateLimited
        case 500...599:
            struct Failure: Decodable { let code: String }
            guard data.count < 4096, let failure = try? JSONDecoder().decode(Failure.self, from: data)
            else { throw FeedbackTransportError.unavailable }
            switch failure.code {
            case "configuration": throw FeedbackTransportError.configuration
            case "github_auth": throw FeedbackTransportError.githubAuth
            case "github_access": throw FeedbackTransportError.githubAccess
            case "github_repository": throw FeedbackTransportError.githubRepository
            case "github_rate_limit": throw FeedbackTransportError.githubRateLimit
            case "github_issue": throw FeedbackTransportError.githubIssue
            case "github_screenshot": throw FeedbackTransportError.githubScreenshot
            case "github_unavailable": throw FeedbackTransportError.githubUnavailable
            case "receipt_pending": throw FeedbackTransportError.receiptPending
            default: throw FeedbackTransportError.unavailable
            }
        default: throw FeedbackTransportError.rejected
        }
        guard data.count < 4096,
              let receipt = try? JSONDecoder().decode(FeedbackReceipt.self, from: data), receipt.number > 0
        else { throw FeedbackTransportError.invalidReceipt }
        return receipt
    }

    static var configured: Self {
        let host = Bundle.main.object(forInfoDictionaryKey: "FeedbackServiceHost") as? String
        return Self(endpoint: endpoint(forHost: host))
    }

    static func endpoint(forHost host: String?) -> URL? {
        guard let host, host.count <= 253,
              host.range(of: #"^(?:[a-zA-Z0-9](?:[a-zA-Z0-9-]{0,61}[a-zA-Z0-9])?\.)+[a-zA-Z]{2,63}\z"#,
                         options: .regularExpression) != nil,
              let url = URL(string: "https://\(host)/v1/feedback"), url.host == host else { return nil }
        return url
    }

    func request(for record: FeedbackRecord) throws -> URLRequest {
        guard let endpoint, endpoint == record.destination else { throw FeedbackTransportError.rejected }
        let creating = record.receipt == nil
        let url = creating ? endpoint : endpoint.appendingPathComponent(record.id.uuidString)
        var request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 20)
        request.setValue("Bearer " + record.key.uuidString, forHTTPHeaderField: "Authorization")
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        if creating {
            request.httpMethod = "POST"
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
            request.httpBody = try encoder.encode(record.submission)
        }
        return request
    }

    private final class NoRedirects: NSObject, URLSessionTaskDelegate, @unchecked Sendable {
        func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                        newRequest request: URLRequest, completionHandler: @escaping (URLRequest?) -> Void) {
            completionHandler(nil)
        }
    }
}

@MainActor @Observable final class FeedbackOutbox {
    static var current: FeedbackOutbox { InventoryProfiles.shared.resources.feedback }
    private let directory: URL
    let service: FeedbackService
    private(set) var records: [FeedbackRecord] = []
    private(set) var inFlight = Set<UUID>()
    private(set) var warning: String?
    private static let refreshWarning = "Couldn’t refresh the issue. Showing its last known status."

    init(directory: URL, service: FeedbackService = .configured) {
        self.directory = directory
        self.service = service
        do {
            guard FileManager.default.fileExists(atPath: directory.path) else { return }
            let files = try FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)
            for file in files where file.pathExtension == "json" {
                guard let record = try? JSONDecoder().decode(FeedbackRecord.self, from: Data(contentsOf: file)),
                      file.lastPathComponent == record.id.uuidString + ".json" else {
                    warning = "A saved report could not be read. Its file was kept."
                    continue
                }
                records.append(record)
            }
            records.sort { $0.created > $1.created }
        } catch { warning = "Couldn’t read saved feedback." }
    }

    private func file(_ id: UUID) -> URL { directory.appendingPathComponent(id.uuidString + ".json") }

    private func save(_ record: FeedbackRecord) throws {
        var folder = directory
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        var resources = URLResourceValues()
        resources.isExcludedFromBackup = true
        try folder.setResourceValues(resources)
        try JSONEncoder().encode(record).write(to: file(record.id), options: [.atomic, .completeFileProtection])
        if let index = records.firstIndex(where: { $0.id == record.id }) { records[index] = record }
        else { records.insert(record, at: 0) }
    }

    func add(_ submission: FeedbackSubmission, send: Bool) throws {
        guard !records.contains(where: { $0.id == submission.id }),
              (submission.screenshot?.count ?? 0) <= 500 * 1024,
              (submission.diagnostics?.utf8.count ?? 0) <= 16_000,
              !send || service.endpoint != nil else { throw FeedbackTransportError.rejected }
        let record = FeedbackRecord(submission: submission, key: UUID(), created: Date(),
                                    destination: send ? service.endpoint : nil)
        try save(record)
        if send { Task { await update(record.id) } }
    }

    func remove(_ id: UUID) throws {
        guard !inFlight.contains(id) else { throw FeedbackTransportError.unavailable }
        try FileManager.default.removeItem(at: file(id))
        records.removeAll { $0.id == id }
    }

    /// Send a saved draft only after a separate explicit tap. Retries reuse
    /// both the original report ID and its random, per-report receipt key.
    func submitSaved(_ id: UUID) async throws {
        guard let destination = service.endpoint,
              var record = records.first(where: { $0.id == id }), record.destination == nil else { return }
        record.destination = destination
        try save(record)
        await update(id)
    }

    func update(_ id: UUID) async {
        guard var record = records.first(where: { $0.id == id }),
              let destination = record.destination, destination == service.endpoint,
              inFlight.insert(id).inserted else { return }
        defer { inFlight.remove(id) }
        do {
            let receipt = try await service.deliver(service.request(for: record))
            guard record.receipt == nil || record.receipt?.number == receipt.number else {
                throw FeedbackTransportError.rejected
            }
            record.receipt = receipt
            record.needsAttention = false
            record.lastFailure = nil
            if warning == Self.refreshWarning { warning = nil }
        } catch {
            if Task.isCancelled || (error as? URLError)?.code == .cancelled { return }
            let reason = FeedbackTransportError.classify(error)
            record.lastFailure = reason
            if record.receipt != nil {
                if warning == nil { warning = Self.refreshWarning }
            } else {
                record.needsAttention = !reason.shouldRetry
            }
        }
        do { try save(record) }
        catch { warning = "Couldn’t save delivery status. A retry will use the same report ID." }
    }

    var hasPendingDelivery: Bool {
        guard let endpoint = service.endpoint else { return false }
        return records.contains { $0.destination == endpoint && $0.receipt == nil && !$0.needsAttention }
    }

    func retryQueued() async {
        guard let endpoint = service.endpoint else { return }
        for record in records where record.destination == endpoint && record.receipt == nil && !record.needsAttention {
            guard !Task.isCancelled else { return }
            await update(record.id)
        }
    }
}

/// A profile's automatic reports never enter My Feedback or its manual retry loop.
/// Keep the report ID and receipt key until the service acknowledges delivery.
@MainActor final class FailureDelivery {
    private static let capacity = 8
    private let file: URL
    private let service: FeedbackService
    private let wait: @Sendable (Duration) async throws -> Void
    private var pending: [FeedbackRecord] = []
    private var active = false
    private var upload: Task<Void, Never>?

    var endpoint: URL? { service.endpoint?.scheme == "https" ? service.endpoint : nil }
    var pendingCount: Int { pending.count }

    init(directory: URL, service: FeedbackService = .configured,
         wait: @escaping @Sendable (Duration) async throws -> Void = { try await Task.sleep(for: $0) }) {
        self.file = directory.appendingPathComponent("pending.json")
        self.service = service
        self.wait = wait
    }

    deinit { upload?.cancel() }

    private static func accepts(_ submission: FeedbackSubmission) -> Bool {
        submission.kind == .bug && submission.screenshot == nil &&
            (1...16_000).contains(submission.diagnostics?.utf8.count ?? 0)
    }

    /// Active requires foreground use, local recording and consent for this profile.
    func setActive(_ value: Bool) {
        guard value != active else { return }
        active = value
        guard active, let endpoint else {
            upload?.cancel()
            upload = nil
            return
        }
        if pending.isEmpty, let data = try? Data(contentsOf: file),
           let saved = try? JSONDecoder().decode([FeedbackRecord].self, from: data) {
            pending = saved.suffix(Self.capacity).filter {
                $0.destination == endpoint && $0.receipt == nil && Self.accepts($0.submission)
            }
        }
        schedule()
    }

    func clear() {
        upload?.cancel()
        upload = nil
        pending.removeAll()
        try? FileManager.default.removeItem(at: file)
    }

    func enqueue(_ submission: FeedbackSubmission) throws {
        guard active, let endpoint, Self.accepts(submission),
              !pending.contains(where: { $0.id == submission.id }) else { throw FeedbackTransportError.rejected }
        var next = pending
        // Preserve the first record, which may already be in flight.
        if next.count == Self.capacity { next.remove(at: 1) }
        next.append(FeedbackRecord(submission: submission, key: UUID(), created: Date(), destination: endpoint))
        try persist(next)
        pending = next
        schedule()
    }

    private func persist(_ records: [FeedbackRecord]) throws {
        if records.isEmpty { try FileManager.default.removeItem(at: file); return }
        var folder = file.deletingLastPathComponent()
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        var resources = URLResourceValues()
        resources.isExcludedFromBackup = true
        try folder.setResourceValues(resources)
        try JSONEncoder().encode(records).write(to: file, options: [.atomic, .completeFileProtection])
    }

    private func schedule(after seconds: Int = 0) {
        guard active, upload == nil, let record = pending.first else { return }
        upload = Task { [weak self, service, wait] in
            if seconds > 0 {
                do { try await wait(.seconds(seconds)) } catch { return }
            }
            guard !Task.isCancelled else { return }
            do {
                _ = try await service.deliver(service.request(for: record))
            } catch {
                guard !Task.isCancelled else { return }
                if FeedbackTransportError.classify(error).shouldRetry {
                    self?.upload = nil
                    self?.schedule(after: min(900, max(60, seconds * 2)))
                    return
                }
            }
            // A cancelled request may still finish after opt-out or a profile switch.
            guard !Task.isCancelled, let self, self.pending.first?.id == record.id else { return }
            self.upload = nil
            self.pending.removeFirst()
            try? self.persist(self.pending)
            self.schedule()
        }
    }
}
