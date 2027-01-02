import Foundation
import UIKit
import XCTest
@testable import CardShowScanner

final class CardImageQualityTests: XCTestCase {
    private func url(_ value: String) throws -> URL { try XCTUnwrap(URL(string: value)) }

    func testKnownCatalogRenditionsChangeInBothDirectionsWithoutChangingIdentity() throws {
        for path in ["517045", "517045_2"] {
            let small = try url("https://cdn.tcgtracking.com/product/\(path)_200w.jpg")
            let detailed = try url("https://cdn.tcgtracking.com/product/\(path)_400w.jpg")
            for context in CardImageContext.allCases {
                XCTAssertEqual(CardImageQuality.low.imageURL(detailed, context: context), small)
                XCTAssertEqual(CardImageQuality.high.imageURL(small, context: context), detailed)
                XCTAssertEqual(CardImageQuality.low.imageURL(small, context: context), small)
                XCTAssertEqual(CardImageQuality.high.imageURL(detailed, context: context), detailed)
                let automatic = context == .thumbnail ? small : detailed
                XCTAssertEqual(CardImageQuality.automatic.imageURL(small, context: context), automatic)
                XCTAssertEqual(CardImageQuality.automatic.imageURL(detailed, context: context), automatic)
            }
        }
    }

    func testResolutionAndSettingsTitlesForEveryQualityAndContext() {
        XCTAssertEqual(CardImageQuality.automatic.pixelWidth(for: .thumbnail), 200)
        XCTAssertEqual(CardImageQuality.automatic.pixelWidth(for: .detail), 400)
        for context in CardImageContext.allCases {
            XCTAssertEqual(CardImageQuality.low.pixelWidth(for: context), 200)
            XCTAssertEqual(CardImageQuality.high.pixelWidth(for: context), 400)
        }
        XCTAssertEqual(CardImageQuality.automatic.settingDetail, "Automatic uses 200 px in lists and 400 px in card details.")
        XCTAssertEqual(CardImageQuality.high.settingDetail, "High uses 400 px images in lists and card details.")
        XCTAssertEqual(CardImageQuality.low.settingDetail, "Low uses 200 px images in lists and card details.")
        XCTAssertEqual(CardImageQuality.automatic.settingTitle, "Automatic")
        XCTAssertEqual(CardImageQuality.low.settingTitle, "Low (200px)")
        XCTAssertEqual(CardImageQuality.high.settingTitle, "High (400px)")
    }

    func testUnrecognizedOrSignedURLsRemainExactlyAsProvided() throws {
        let originals = [
            "https://example.com/product/517045_400w.jpg",
            "https://cdn.tcgtracking.com.example.com/product/517045_400w.jpg",
            "http://cdn.tcgtracking.com/product/517045_400w.jpg",
            "https://cdn.tcgtracking.com:443/product/517045_400w.jpg",
            "https://name@cdn.tcgtracking.com/product/517045_400w.jpg",
            "https://name:password@cdn.tcgtracking.com/product/517045_400w.jpg",
            "https://cdn.tcgtracking.com/product/517045_400w.jpg?signature=fixture",
            "https://cdn.tcgtracking.com/product/517045_400w.jpg#face",
            "https://cdn.tcgtracking.com/product/517045_800w.jpg",
            "https://cdn.tcgtracking.com/product/517045_400w.png",
            "https://cdn.tcgtracking.com/other/517045_400w.jpg",
            "https://cdn.tcgtracking.com/product/0_400w.jpg",
            "https://cdn.tcgtracking.com/product/0517045_400w.jpg",
            "https://cdn.tcgtracking.com/product/517045_0_400w.jpg",
            "https://cdn.tcgtracking.com/product/%35%31%37%30%34%35_400w.jpg"
        ]
        for value in originals {
            let original = try url(value)
            for quality in CardImageQuality.allCases {
                for context in CardImageContext.allCases {
                    XCTAssertEqual(quality.imageURL(original, context: context)?.absoluteString,
                                   original.absoluteString, value)
                }
            }
        }
        for quality in CardImageQuality.allCases {
            for context in CardImageContext.allCases {
                XCTAssertNil(quality.imageURL(nil, context: context))
            }
        }
    }

    func testPreferenceDefaultsToHighAndReadingDoesNotWriteOrChangeOtherSettings() throws {
        let suite = "CardImageQualityTests." + UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        defaults.set("transparent", forKey: "niimbotPaperMode")
        defaults.set(70.0, forKey: "cashPercentage")
        XCTAssertEqual(CardImageQuality.current(defaults: defaults), .high)
        XCTAssertNil(defaults.object(forKey: CardImageQuality.defaultsKey))
        XCTAssertEqual(defaults.string(forKey: "niimbotPaperMode"), "transparent")
        XCTAssertEqual(defaults.double(forKey: "cashPercentage"), 70)
    }

    func testSelectedQualityPersistsAcrossDefaultsInstances() throws {
        let suite = "CardImageQualityTests." + UUID().uuidString
        let first = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { first.removePersistentDomain(forName: suite) }
        for quality in CardImageQuality.allCases {
            first.set(quality.rawValue, forKey: CardImageQuality.defaultsKey)
            let reopened = try XCTUnwrap(UserDefaults(suiteName: suite))
            XCTAssertEqual(CardImageQuality.current(defaults: reopened), quality)
        }
    }

    func testStoredRawValuesRemainCompatible() throws {
        let suite = "CardImageQualityTests." + UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        for (rawValue, expected) in [("automatic", CardImageQuality.automatic), ("low", .low), ("high", .high)] {
            defaults.set(rawValue, forKey: CardImageQuality.defaultsKey)
            XCTAssertEqual(CardImageQuality.current(defaults: defaults), expected)
            XCTAssertEqual(defaults.string(forKey: CardImageQuality.defaultsKey), rawValue)
        }
    }

    func testUnknownStoredValuesFallBackToHighWithoutMigratingSettings() throws {
        let suite = "CardImageQualityTests." + UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let invalid: [Any] = ["", "medium", "LOW", "auto", "AUTOMATIC", "400", true, 200, Data([1])]
        for value in invalid {
            defaults.set(value, forKey: CardImageQuality.defaultsKey)
            let before = defaults.persistentDomain(forName: suite) as NSDictionary?
            XCTAssertEqual(CardImageQuality.current(defaults: defaults), .high)
            XCTAssertEqual(defaults.persistentDomain(forName: suite) as NSDictionary?, before)
        }
    }

    func testDisplayResolutionDoesNotMutateTheSavedSourceURL() throws {
        let original = try url("https://cdn.tcgtracking.com/product/517045_400w.jpg")
        let saved = original.absoluteString
        for quality in CardImageQuality.allCases {
            for context in CardImageContext.allCases {
                _ = quality.imageURL(original, context: context)
                XCTAssertEqual(original.absoluteString, saved)
            }
        }
        XCTAssertEqual(CardImageQuality.low.imageURL(original, context: .detail)?.lastPathComponent,
                       "517045_200w.jpg")
        XCTAssertEqual(original.absoluteString, saved)
    }

    func testScannerArtworkUsesTheExactCatalogFaceAndOnlyDerivesKnownProducts() throws {
        let secondFace = try url("https://cdn.tcgtracking.com/product/517045_2_400w.jpg")
        let candidate = match("p:517045", artwork: secondFace)
        let high = try XCTUnwrap(ScannerMatchArtworkRequest(card: candidate, quality: .high))
        XCTAssertEqual(high.preferred, secondFace)
        XCTAssertEqual(high.preview?.lastPathComponent, "517045_2_200w.jpg")
        let automatic = try XCTUnwrap(ScannerMatchArtworkRequest(card: candidate, quality: .automatic))
        XCTAssertEqual(automatic.preferred, high.preview)
        XCTAssertNil(automatic.preview)

        for reference in ["p:517045", "517045"] {
            let derived = try XCTUnwrap(ScannerMatchArtworkRequest(card: match(reference), quality: .low))
            XCTAssertEqual(derived.preferred.absoluteString, "https://cdn.tcgtracking.com/product/517045_200w.jpg")
            XCTAssertNil(derived.preview)
        }
        for reference in ["t:517045", "ts:517045", "u:517045", "p:0", "p:5/17045"] {
            XCTAssertNil(ScannerMatchArtworkRequest(card: match(reference), quality: .high))
        }
        let signed = try url("https://cdn.tcgtracking.com/product/517045_2_400w.jpg?signature=fixture")
        let supplied = try XCTUnwrap(ScannerMatchArtworkRequest(card: match("t:517045", artwork: signed), quality: .low))
        XCTAssertEqual(supplied.preferred, signed)
        XCTAssertNil(supplied.preview)
    }

    func testReferenceArtworkDerivesOnlyCanonicalProductURLs() throws {
        XCTAssertEqual(ScannerReferenceArtwork.url(for: "p:610757"),
                       try url("https://cdn.tcgtracking.com/product/610757_400w.jpg"))
        for invalid in ["610757", "t:610757", "ts:610757", "u:610757", "p:0", "p:0610757", "p:1234567890123",
                        "p:610757\n", "p:610757_2", "p:610757?query", "p:%36", "p:６１０７５７",
                        "https://cdn.tcgtracking.com/product/610757_400w.jpg"] {
            XCTAssertNil(ScannerReferenceArtwork.url(for: invalid), invalid)
        }
    }

    @MainActor func testReferenceArtworkRequiresDecodedBoundedJPEGOrPNG() async throws {
        let jpeg = sampleArtwork()
        let png = UIGraphicsImageRenderer(size: CGSize(width: 8, height: 12)).pngData {
            $0.fill(CGRect(x: 0, y: 0, width: 8, height: 12))
        }
        XCTAssertEqual(ScannerReferenceArtwork.dataURL(jpeg, mimeType: "image/jpeg"),
                       "data:image/jpeg;base64," + jpeg.base64EncodedString())
        XCTAssertEqual(ScannerReferenceArtwork.dataURL(png, mimeType: "image/png"),
                       "data:image/png;base64," + png.base64EncodedString())
        XCTAssertNil(ScannerReferenceArtwork.dataURL(jpeg, mimeType: "image/png"))
        XCTAssertNil(ScannerReferenceArtwork.dataURL(png, mimeType: "image/svg+xml"))
        XCTAssertNil(ScannerReferenceArtwork.dataURL(Data(jpeg.prefix(10)), mimeType: "image/jpeg"))
        XCTAssertNil(ScannerReferenceArtwork.dataURL(Data(repeating: 0, count: ScannerReferenceArtwork.maximumBytes + 1),
                                                     mimeType: "image/jpeg"))

        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        let large = UIGraphicsImageRenderer(size: CGSize(width: 1025, height: 2), format: format).pngData {
            $0.fill(CGRect(x: 0, y: 0, width: 1025, height: 2))
        }
        XCTAssertNil(ScannerReferenceArtwork.dataURL(large, mimeType: "image/png"))
    }

    @MainActor func testCanceledRecognitionReplyCompletesOnlyOnce() async {
        var replies: [Any?] = []
        let reply = ScannerRecognitionReply { value, error in
            XCTAssertNil(error)
            replies.append(value)
        }
        reply.finish()
        reply.finish(["late collector result"])
        XCTAssertEqual(replies.count, 1)
        XCTAssertTrue((replies.first ?? nil) is NSNull)
    }

    @MainActor func testMatchArtStartsAtRecognitionSharesPendingRequestsAndKeepsThePreviewOffline() async throws {
        let first = match("p:517045"), second = match("p:517046")
        let firstURL = try url("https://cdn.tcgtracking.com/product/517045_200w.jpg")
        let secondURL = try url("https://cdn.tcgtracking.com/product/517046_200w.jpg")
        let highURL = try url("https://cdn.tcgtracking.com/product/517045_400w.jpg")
        let fetcher = MatchArtworkFetchFixture(expected: [firstURL, secondURL, highURL])
        let cache = ScannerMatchArtworkCache(fetch: { try await fetcher.data(for: $0) })
        let model = ScannerViewModel(provider: MockScannerProvider(), pricing: StockCountPricing(), matchArtwork: cache)
        model.receive(.init(id: UUID(), candidates: [first, second], accepted: true, same: false))
        XCTAssertEqual(model.selected?.identity.productID, first.identity.productID)

        // Both artwork requests must start even when no match tiles are rendered.
        for _ in 0..<200 {
            let count = await fetcher.requests.count
            if count >= 2 { break }
            try await Task.sleep(for: .milliseconds(5))
        }
        let initialRequests = await fetcher.requests
        XCTAssertEqual(Set(initialRequests), [firstURL, secondURL])
        cache.prefetch([first, second], quality: .high)
        let firstTile = Task { await cache.image(for: firstURL) }
        let secondTile = Task { await cache.image(for: firstURL) }

        let thumbnail = sampleArtwork()
        await fetcher.finish(firstURL, with: .success(thumbnail))
        await fetcher.finish(secondURL, with: .success(thumbnail))
        await fetcher.finish(highURL, with: .failure(URLError(.notConnectedToInternet)))
        let preview = await firstTile.value
        let sharedPreview = await secondTile.value
        XCTAssertNotNil(preview)
        XCTAssertTrue(preview === sharedPreview)
        let high = await cache.image(for: highURL)
        XCTAssertNil(high)
        XCTAssertTrue(cache.cached(firstURL) === preview)
        _ = await cache.image(for: secondURL)
        let finalRequests = await fetcher.requests
        XCTAssertEqual(finalRequests.filter { $0 == firstURL }.count, 1)
        XCTAssertEqual(finalRequests.filter { $0 == secondURL }.count, 1)
        XCTAssertEqual(finalRequests.filter { $0 == highURL }.count, 1)
    }

    @MainActor func testVisibleMatchArtworkLoadsWhileOlderRequestsAreStillPending() async throws {
        let older = try (1...20).map { try url("https://cdn.tcgtracking.com/product/\($0)_200w.jpg") }
        let current = try url("https://cdn.tcgtracking.com/product/100_200w.jpg")
        let fetcher = MatchArtworkFetchFixture(expected: Set(older + [current]))
        let cache = ScannerMatchArtworkCache(fetch: { try await fetcher.data(for: $0) })
        let olderTiles = older.map { url in Task { await cache.image(for: url) } }
        for _ in 0..<200 {
            let count = await fetcher.requests.count
            if count == older.count { break }
            try? await Task.sleep(for: .milliseconds(5))
        }
        let oldRequests = await fetcher.requests
        XCTAssertEqual(Set(oldRequests), Set(older))

        // Warm-up is full, but a newly visible tile must still load its own URL.
        cache.prefetch([match("p:100")], quality: .low)
        let newTile = Task { await cache.image(for: current) }
        for _ in 0..<200 {
            let requests = await fetcher.requests
            if requests.contains(current) { break }
            try? await Task.sleep(for: .milliseconds(5))
        }
        let activeRequests = await fetcher.requests
        XCTAssertEqual(activeRequests.filter { $0 == current }.count, 1)
        await fetcher.finish(current, with: .success(sampleArtwork()))
        for url in older { await fetcher.finish(url, with: .failure(URLError(.timedOut))) }
        let displayed = await newTile.value
        XCTAssertNotNil(displayed)
        for tile in olderTiles { _ = await tile.value }
    }

    @MainActor func testPreferredMatchArtworkShowsBeforeSlowPreviewAndNeverDowngrades() async throws {
        let request = try XCTUnwrap(ScannerMatchArtworkRequest(card: match("p:999987654321"), quality: .high))
        let preview = try XCTUnwrap(request.preview)
        let fetcher = MatchArtworkFetchFixture(expected: [preview, request.preferred])
        let cache = ScannerMatchArtworkCache(fetch: { try await fetcher.data(for: $0) })
        var presented: [URL] = []
        let load = Task {
            await cache.loadVisible(request) { url, _ in presented.append(url) }
        }
        for _ in 0..<200 {
            let count = await fetcher.requests.count
            if count >= 2 { break }
            try? await Task.sleep(for: .milliseconds(5))
        }
        let activeRequests = await fetcher.requests
        XCTAssertEqual(Set(activeRequests), [preview, request.preferred])
        let sample = sampleArtwork()
        await fetcher.finish(request.preferred, with: .success(sample))
        for _ in 0..<200 {
            if !presented.isEmpty { break }
            try? await Task.sleep(for: .milliseconds(5))
        }
        XCTAssertEqual(presented, [request.preferred], "A pending thumbnail cannot hold up the preferred image")

        await fetcher.finish(preview, with: .success(sample))
        await load.value
        XCTAssertEqual(presented, [request.preferred], "A late thumbnail cannot replace the preferred image")
    }

    @MainActor private func sampleArtwork() -> Data {
        UIGraphicsImageRenderer(size: CGSize(width: 8, height: 12)).jpegData(withCompressionQuality: 1) {
            $0.cgContext.setFillColor(UIColor.blue.cgColor)
            $0.cgContext.fill(CGRect(x: 0, y: 0, width: 8, height: 12))
        }
    }

    private func match(_ productID: String, artwork: URL? = nil) -> CardCandidate {
        CardCandidate(identity: .init(game: "Pokémon", productID: productID, printing: "Normal"),
            name: "Example", set: "Example set", number: "1", imageURL: artwork, confidence: 95, printings: ["Normal"])
    }
}

private actor MatchArtworkFetchFixture {
    let expected: Set<URL>
    private(set) var requests: [URL] = []
    private var resolved: [URL: Result<Data, URLError>] = [:]
    private var pending: [URL: [CheckedContinuation<Data, Error>]] = [:]

    init(expected: Set<URL>) { self.expected = expected }

    func data(for url: URL) async throws -> Data {
        requests.append(url)
        guard expected.contains(url) else { throw URLError(.resourceUnavailable) }
        if let result = resolved[url] { return try result.get() }
        return try await withCheckedThrowingContinuation { continuation in
            pending[url, default: []].append(continuation)
        }
    }

    func finish(_ url: URL, with result: Result<Data, URLError>) {
        resolved[url] = result
        for continuation in pending.removeValue(forKey: url) ?? [] {
            continuation.resume(with: result.mapError { $0 as Error })
        }
    }
}
