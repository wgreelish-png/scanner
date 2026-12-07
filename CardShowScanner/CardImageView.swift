import ImageIO
import SwiftUI
import UIKit

/// One preference-aware artwork loader for card-display surfaces. It changes
/// only the requested rendition, preserving each caller's layout and placeholder.
struct CardImageView<Content: View>: View {
    let url: URL?
    let context: CardImageContext
    private let content: (AsyncImagePhase) -> Content
    @AppStorage(CardImageQuality.defaultsKey) private var storedQuality = CardImageQuality.defaultValue.rawValue

    init(url: URL?, context: CardImageContext, @ViewBuilder content: @escaping (AsyncImagePhase) -> Content) {
        self.url = url
        self.context = context
        self.content = content
    }

    var body: some View {
        let quality = CardImageQuality(rawValue: storedQuality) ?? .defaultValue
        AsyncImage(url: quality.imageURL(url, context: context), content: content)
    }
}

/// Match reviews reuse decoded artwork and in-flight requests for exact URLs.
@MainActor final class ScannerMatchArtworkCache {
    typealias Fetch = @Sendable (URL) async throws -> Data
    static let shared = ScannerMatchArtworkCache()

    private let fetch: Fetch
    private let images = NSCache<NSURL, UIImage>()
    private struct Pending {
        let id: UUID
        let task: Task<UIImage?, Never>
        var speculative: Bool
    }
    private var pending: [URL: Pending] = [:]

    init(fetch: @escaping Fetch = { try await ScannerArtworkTransport.data(for: $0) }) {
        self.fetch = fetch
        images.countLimit = 40
        images.totalCostLimit = 12 * 1_024 * 1_024
    }

    func cached(_ url: URL) -> UIImage? { images.object(forKey: url as NSURL) }

    func prefetch(_ candidates: [CardCandidate], quality: CardImageQuality) {
        let urls = candidates.prefix(5).compactMap { card -> URL? in
            guard let request = ScannerMatchArtworkRequest(card: card, quality: quality),
                  cached(request.preferred) == nil else { return nil }
            return request.preview ?? request.preferred
        }
        let wanted = Set(urls)
        for (url, request) in pending.filter({ $0.value.speculative && !wanted.contains($0.key) }) {
            pending[url] = nil
            request.task.cancel()
        }
        for url in urls where pending.count < 5 {
            start(url, speculative: true)
        }
    }

    func image(for url: URL) async -> UIImage? {
        guard !Task.isCancelled else { return nil }
        if let saved = cached(url) { return saved }
        return await start(url, speculative: false)?.value
    }

    func loadVisible(_ request: ScannerMatchArtworkRequest, onImage: (URL, UIImage) -> Void) async {
        guard !Task.isCancelled else { return }
        guard let preview = request.preview else {
            if let image = await image(for: request.preferred), !Task.isCancelled { onImage(request.preferred, image) }
            return
        }
        if let preferred = await cachedPreferredImage(for: request.preferred) {
            if !Task.isCancelled { onImage(request.preferred, preferred) }
            return
        }
        guard !Task.isCancelled else { return }
        await withTaskGroup(of: (URL, UIImage?).self) { group in
            group.addTask { (request.preferred, await self.image(for: request.preferred)) }
            group.addTask { (preview, await self.image(for: preview)) }
            for await (url, image) in group {
                guard !Task.isCancelled else { break }
                guard let image else { continue }
                onImage(url, image)
                if url == request.preferred { break }
            }
            group.cancelAll()
        }
    }

    private func cachedPreferredImage(for url: URL) async -> UIImage? {
        if let saved = cached(url) { return saved }
        guard let bytes = await ScannerArtworkTransport.cachedData(for: url),
              let decoded = await Self.decodeImage(bytes) else { return nil }
        return remember(decoded, for: url)
    }

    @discardableResult private func start(_ url: URL, speculative: Bool) -> Task<UIImage?, Never>? {
        if let active = pending[url] {
            if !speculative { pending[url]?.speculative = false }
            return active.task
        }
        guard cached(url) == nil else { return nil }
        let id = UUID()
        let fetch = self.fetch
        let task = Task(priority: speculative ? .utility : .userInitiated) { [weak self] () -> UIImage? in
            let image: UIImage?
            if let data = try? await fetch(url), !Task.isCancelled {
                image = await Self.decodeImage(data)
            } else {
                image = nil
            }
            guard let self, self.pending[url]?.id == id else { return nil }
            self.pending[url] = nil
            return image.map { self.remember($0, for: url) }
        }
        pending[url] = Pending(id: id, task: task, speculative: speculative)
        return task
    }

    private func remember(_ image: UIImage, for url: URL) -> UIImage {
        if let saved = cached(url) { return saved }
        if let raster = image.cgImage {
            images.setObject(image, forKey: url as NSURL, cost: raster.bytesPerRow * raster.height)
        }
        return image
    }

    nonisolated private static func decodeImage(_ data: Data) async -> UIImage? {
        let options: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceShouldCacheImmediately: true,
            kCGImageSourceThumbnailMaxPixelSize: 512
        ]
        guard data.count <= 4 * 1_024 * 1_024,
              let source = CGImageSourceCreateWithData(data as CFData, nil),
              let image = CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary) else { return nil }
        return UIImage(cgImage: image)
    }
}

private enum ScannerArtworkTransport {
    private static let session: URLSession = {
        let config = URLSessionConfiguration.default
        config.urlCache = .shared
        config.httpCookieStorage = nil
        config.urlCredentialStorage = nil
        config.timeoutIntervalForRequest = 6
        config.timeoutIntervalForResource = 10
        return URLSession(configuration: config)
    }()

    static func data(for url: URL) async throws -> Data {
        let (bytes, response) = try await session.data(for: request(url))
        guard accepts(response) else { throw URLError(.badServerResponse) }
        return bytes
    }

    static func cachedData(for url: URL) async -> Data? {
        guard let response = URLCache.shared.cachedResponse(for: request(url)),
              accepts(response.response) else { return nil }
        return response.data
    }

    private static func request(_ url: URL) -> URLRequest {
        URLRequest(url: url, cachePolicy: .returnCacheDataElseLoad, timeoutInterval: 6)
    }

    private static func accepts(_ response: URLResponse) -> Bool {
        guard let http = response as? HTTPURLResponse else { return false }
        return (200..<300).contains(http.statusCode) && http.url?.scheme?.lowercased() == "https"
    }
}

@MainActor struct ScannerMatchArtworkView: View {
    let card: CardCandidate
    let cache: ScannerMatchArtworkCache
    @AppStorage(CardImageQuality.defaultsKey) private var storedQuality = CardImageQuality.defaultValue.rawValue
    @State private var displayed: DisplayedImage?

    private struct DisplayedImage {
        let url: URL
        let image: UIImage
    }

    var body: some View {
        let quality = CardImageQuality(rawValue: storedQuality) ?? .defaultValue
        let request = ScannerMatchArtworkRequest(card: card, quality: quality)
        Group {
            if let request, let image = visibleImage(for: request) {
                Image(uiImage: image).resizable().scaledToFit()
            } else {
                Image(systemName: "rectangle.portrait").font(.title2).foregroundStyle(.secondary)
            }
        }
        .task(id: request) {
            guard let request else { return }
            await cache.loadVisible(request) { url, image in
                guard url == request.preferred || displayed?.url != request.preferred else { return }
                displayed = DisplayedImage(url: url, image: image)
            }
        }
    }

    private func visibleImage(for request: ScannerMatchArtworkRequest) -> UIImage? {
        if displayed?.url == request.preferred { return displayed?.image }
        if let preferred = cache.cached(request.preferred) { return preferred }
        guard let preview = request.preview else { return nil }
        if displayed?.url == preview { return displayed?.image }
        return cache.cached(preview)
    }
}
