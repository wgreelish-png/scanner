import Foundation
import WebKit

/// A single sheet of collector-number crops from a settled card. This uses
/// Vision on device, independent of the manual text search and sticker readers.
@MainActor final class ScannerCollectorHandler: NSObject, WKScriptMessageHandlerWithReply {
    private let isActiveNonce: @MainActor (String) -> Bool
    private struct Pending: Sendable {
        let id: UUID
        let operation: Task<Void, Never>
        let deadline: Task<Void, Never>
        let reply: ScannerRecognitionReply
    }
    private var pending: Pending?

    init(isActiveNonce: @escaping @MainActor (String) -> Bool) {
        self.isActiveNonce = isActiveNonce
        super.init()
    }

    deinit {
        if let pending {
            pending.operation.cancel()
            pending.deadline.cancel()
            Task { @MainActor in pending.reply.finish() }
        }
    }

    nonisolated static func collectorLines(_ observations: [ScannerTextObservation]) -> [String] {
        observations.filter { $0.isUsable && $0.confidence >= 0.65 }
            .prefix(32).map { String($0.text.prefix(100)) }
    }

    func userContentController(_ userContentController: WKUserContentController,
                               didReceive message: WKScriptMessage,
                               replyHandler: @escaping (Any?, String?) -> Void) {
        let reply = ScannerRecognitionReply(replyHandler)
        let frame = message.frameInfo
        let origin = frame.securityOrigin
        guard pending == nil, frame.isMainFrame, frame.request.url == LocalScannerServer.pageURL, origin.protocol == "http",
              origin.host == "127.0.0.1", origin.port == Int(LocalScannerServer.port),
              let body = message.body as? [String: String], body.count == 2, let nonce = body["nonce"],
              isActiveNonce(nonce), let encoded = body["jpeg"], encoded.utf8.count <= 700_000,
              let data = Data(base64Encoded: encoded), !data.isEmpty else {
            reply.finish()
            return
        }
        let id = UUID()
        let operation = Task { [weak self] in
            let rows = try? await ScannerTextRecognizer().recognize(data)
            guard let self else { reply.finish(); return }
            guard let request = self.pending, request.id == id else { return }
            self.pending = nil
            request.deadline.cancel()
            guard !Task.isCancelled, let rows, self.isActiveNonce(nonce) else {
                reply.finish()
                return
            }
            reply.finish(Self.collectorLines(rows))
        }
        let deadline = Task { [weak self] in
            do { try await Task.sleep(for: .milliseconds(1200)) } catch { return }
            guard let self, self.pending?.id == id else { return }
            self.cancel()
        }
        pending = Pending(id: id, operation: operation, deadline: deadline, reply: reply)
    }

    func cancel() {
        guard let pending else { return }
        self.pending = nil
        pending.deadline.cancel()
        pending.operation.cancel()
        pending.reply.finish()
    }
}
