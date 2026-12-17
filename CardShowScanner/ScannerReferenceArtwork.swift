import Foundation
import ImageIO

/// The local resolver can request public 400px catalog artwork by product reference.
/// Unlike display artwork, this response crosses into the bundled scanner document.
enum ScannerReferenceArtwork {
    static let maximumBytes = 512 * 1024
    private static let maximumDimension = 1024
    // Leave part of the bridge's 1.2 second review window for decoding and comparison.
    private static let requestTimeout: TimeInterval = 1
    private static let session: URLSession = {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.urlCache = nil
        configuration.httpShouldSetCookies = false
        configuration.httpCookieStorage = nil
        configuration.urlCredentialStorage = nil
        configuration.timeoutIntervalForRequest = requestTimeout
        configuration.timeoutIntervalForResource = requestTimeout
        configuration.httpMaximumConnectionsPerHost = 6
        return URLSession(configuration: configuration, delegate: ReferenceRedirectBlocker(), delegateQueue: nil)
    }()

    static func url(for ref: String) -> URL? {
        guard ref.hasPrefix("p:") else { return nil }
        let digits = ref.utf8.dropFirst(2)
        guard (1...12).contains(digits.count), let first = digits.first, (49...57).contains(first),
              digits.allSatisfy({ (48...57).contains($0) }) else { return nil }
        return URL(string: "https://cdn.tcgtracking.com/product/\(ref.dropFirst(2))_400w.jpg")
    }

    static func load(ref: String) async -> String? {
        guard let url = url(for: ref) else { return nil }
        do {
            var request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: requestTimeout)
            request.httpMethod = "GET"
            request.setValue("image/jpeg, image/png", forHTTPHeaderField: "Accept")
            let (bytes, response) = try await session.bytes(for: request)
            defer { bytes.task.cancel() }
            guard let http = response as? HTTPURLResponse, http.statusCode == 200, http.url == url,
                  let mimeType = http.mimeType?.lowercased(), format(for: mimeType) != nil,
                  http.expectedContentLength <= Int64(maximumBytes) else { return nil }
            var data = Data()
            if http.expectedContentLength > 0 { data.reserveCapacity(Int(http.expectedContentLength)) }
            for try await byte in bytes {
                try Task.checkCancellation()
                guard data.count < maximumBytes else { return nil }
                data.append(byte)
            }
            try Task.checkCancellation()
            return dataURL(data, mimeType: mimeType)
        } catch {
            return nil
        }
    }

    static func dataURL(_ data: Data, mimeType: String) -> String? {
        guard data.count <= maximumBytes, let type = format(for: mimeType),
              let source = CGImageSourceCreateWithData(data as CFData, nil),
              CGImageSourceGetType(source) as String? == type, CGImageSourceGetCount(source) == 1,
              let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
              let width = properties[kCGImagePropertyPixelWidth] as? NSNumber,
              let height = properties[kCGImagePropertyPixelHeight] as? NSNumber,
              (1...maximumDimension).contains(width.intValue), (1...maximumDimension).contains(height.intValue),
              CGImageSourceGetStatusAtIndex(source, 0) == .statusComplete,
              CGImageSourceCreateImageAtIndex(source, 0, [kCGImageSourceShouldCacheImmediately: true] as CFDictionary) != nil else {
            return nil
        }
        return "data:\(mimeType);base64,\(data.base64EncodedString())"
    }

    private static func format(for mimeType: String) -> String? {
        switch mimeType {
        case "image/jpeg": return "public.jpeg"
        case "image/png": return "public.png"
        default: return nil
        }
    }
}

private final class ReferenceRedirectBlocker: NSObject, URLSessionTaskDelegate, @unchecked Sendable {
    func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest, completionHandler: @escaping (URLRequest?) -> Void) { completionHandler(nil) }
}
