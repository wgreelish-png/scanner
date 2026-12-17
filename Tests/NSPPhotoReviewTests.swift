import XCTest
import UIKit
import ImageIO
import UniformTypeIdentifiers
@testable import CardShowScanner

@MainActor final class NSPPhotoReviewTests: XCTestCase {
    private func request(_ mode: NSPMode = .cloud, binder: Bool = false) throws -> NSPPhotoRequest {
        let pack = try XCTUnwrap(NSPCatalog.pack(key: "tcgp:3"))
        let photo = NSPPhoto(jpeg: Data([0xff, 0xd8, 0xff, 0xd9]), binder: binder)
        return NSPPhotoRequest(photo: photo, pack: pack, mode: mode)
    }

    private func waitUntil(_ condition: () -> Bool) async throws {
        for _ in 0..<200 {
            if condition() { return }
            try await Task.sleep(for: .milliseconds(5))
        }
        XCTFail("The preview did not reach its expected state")
    }

    func testOnDeviceOrIncorrectCardLimitsNeverStartAnUpload() throws {
        let upload = NSPPhotoUpload()
        for (photo, limit) in [(try request(.onDevice), 1), (try request(), 2),
                               (try request(binder: true), 1), (try request(binder: true), 21)] {
            upload.send(photo, limit: limit) { _, _, _ in XCTFail("Unexpected request"); return [] }
            XCTAssertFalse(upload.busy)
        }
        XCTAssertNil(upload.detections)
    }

    func testOnlyOneExplicitRequestEvenWithDoubleTapAndEmptyResults() async throws {
        let upload = NSPPhotoUpload()
        let photo = try request(binder: true)
        var calls = 0
        let send: @MainActor () -> Void = {
            upload.send(photo, limit: 20) { data, pack, limit in
                calls += 1
                XCTAssertEqual(data, photo.photo.jpeg)
                XCTAssertEqual(pack.key, "tcgp:3")
                XCTAssertEqual(limit, 20)
                return []
            }
        }
        send()
        send()
        XCTAssertTrue(upload.busy)
        try await waitUntil { !upload.busy }
        XCTAssertEqual(upload.detections?.count, 0)
        send()
        XCTAssertFalse(upload.busy)
        XCTAssertEqual(calls, 1)
    }

    func testCancellationDiscardsLateSuccessAndDoesNotRetry() async throws {
        let upload = NSPPhotoUpload()
        let photo = try request(.hybrid)
        var continuation: CheckedContinuation<Void, Never>?
        var finished = false
        upload.send(photo, limit: 1) { _, _, _ in
            await withCheckedContinuation { continuation = $0 }
            finished = true
            return []
        }
        try await waitUntil { continuation != nil }
        upload.cancel()
        continuation?.resume()
        try await waitUntil { finished }
        XCTAssertFalse(upload.busy)
        XCTAssertNil(upload.detections)
        XCTAssertNil(upload.failure)
    }

    func testUnexpectedErrorsDoNotDisplayServerMessages() async throws {
        struct Unexpected: LocalizedError {
            var errorDescription: String? { "sensitive server message" }
        }
        let upload = NSPPhotoUpload()
        upload.send(try request(), limit: 1) { _, _, _ in throw Unexpected() }
        try await waitUntil { !upload.busy }
        XCTAssertEqual(upload.failure, "The photo check could not finish.")
        XCTAssertNil(upload.detections)
    }

    func testPickerReencodesBoundedJPEGWithoutLocationOrCameraMetadata() throws {
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        let size = CGSize(width: 2500, height: 500)
        let image = UIGraphicsImageRenderer(size: size, format: format).image { context in
            UIColor.blue.setFill()
            context.fill(CGRect(origin: .zero, size: size))
        }
        let original = NSMutableData()
        let writer = try XCTUnwrap(CGImageDestinationCreateWithData(original, UTType.jpeg.identifier as CFString, 1, nil))
        let properties: [CFString: Any] = [
            kCGImagePropertyGPSDictionary: [kCGImagePropertyGPSLatitude: 12.34, kCGImagePropertyGPSLatitudeRef: "N"] as [CFString: Any],
            kCGImagePropertyTIFFDictionary: [kCGImagePropertyTIFFMake: "Fixture"]
        ]
        CGImageDestinationAddImage(writer, try XCTUnwrap(image.cgImage), properties as CFDictionary)
        XCTAssertTrue(CGImageDestinationFinalize(writer))
        for (binder, width) in [(false, 1600), (true, 2048)] {
            let jpeg = try NSPPhotoEncoder.jpeg(from: original as Data, page: binder)
            XCTAssertTrue(jpeg.starts(with: [0xff, 0xd8]))
            let source = try XCTUnwrap(CGImageSourceCreateWithData(jpeg as CFData, nil))
            let metadata = try XCTUnwrap(CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any])
            XCTAssertEqual(metadata[kCGImagePropertyPixelWidth] as? Int, width)
            XCTAssertNil(metadata[kCGImagePropertyGPSDictionary])
            let tiff = metadata[kCGImagePropertyTIFFDictionary] as? [CFString: Any]
            XCTAssertNil(tiff?[kCGImagePropertyTIFFMake])
        }
        XCTAssertThrowsError(try NSPPhotoEncoder.jpeg(from: Data("no pixels".utf8), page: false))
    }
}
