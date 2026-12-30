import ImageIO
import UIKit
import UniformTypeIdentifiers

enum PriceTagArtworkFailure: LocalizedError, Equatable {
    case invalidLogo, blankLogo, blankTag, doesNotFit(String)

    var errorDescription: String? {
        switch self {
        case .invalidLogo: return "Choose a readable logo image smaller than 20 MB."
        case .blankLogo: return "The logo disappears in black and white. Enlarge it or choose a higher-contrast image."
        case .blankTag: return "Nothing would print on this tag. Add a border or logo for a write-in price."
        case .doesNotFit(let field): return "The \(field) field does not fit this label. Enlarge the field or choose a different layout."
        }
    }
}

extension InventoryLabelRenderer {
    /// Downsample first, apply orientation, and keep only clean black-and-white
    /// pixels. Never store the original asset or its Photos/EXIF metadata.
    nonisolated static func normalizedLogo(_ data: Data) throws -> Data {
        let options: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceShouldCacheImmediately: true,
            kCGImageSourceThumbnailMaxPixelSize: 448
        ]
        guard data.count <= 20_000_000,
              let source = CGImageSourceCreateWithData(data as CFData, nil),
              let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
              let width = properties[kCGImagePropertyPixelWidth] as? Int,
              let height = properties[kCGImagePropertyPixelHeight] as? Int,
              (1...32_768).contains(width), (1...32_768).contains(height), width * height <= 100_000_000,
              let image = CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary),
              (1...448).contains(image.width), (1...448).contains(image.height),
              let canvas = CGContext(data: nil, width: image.width, height: image.height, bitsPerComponent: 8,
                bytesPerRow: image.width, space: CGColorSpaceCreateDeviceGray(),
                bitmapInfo: CGImageAlphaInfo.none.rawValue), let pixels = canvas.data else {
            throw PriceTagArtworkFailure.invalidLogo
        }
        let bytes = UnsafeMutableBufferPointer(start: pixels.assumingMemoryBound(to: UInt8.self),
                                               count: image.width * image.height)
        let bounds = CGRect(x: 0, y: 0, width: image.width, height: image.height)
        func composite(onWhite: Bool) -> Bool {
            canvas.setFillColor(gray: onWhite ? 1 : 0, alpha: 1)
            canvas.fill(bounds)
            canvas.draw(image, in: bounds)
            guard let low = bytes.min(), let high = bytes.max(), high - low >= 16 else { return false }
            let midpoint = Int(low) + (Int(high) - Int(low)) / 2
            for i in bytes.indices {
                let dark = Int(bytes[i]) <= midpoint
                bytes[i] = dark == onWhite ? 0 : 255
            }
            return true
        }
        // A white mark on a transparent background needs the opposite polarity.
        guard composite(onWhite: true) || composite(onWhite: false) else { throw PriceTagArtworkFailure.blankLogo }
        let output = NSMutableData()
        guard let clean = canvas.makeImage(),
              let writer = CGImageDestinationCreateWithData(output, UTType.png.identifier as CFString, 1, nil)
        else { throw PriceTagArtworkFailure.invalidLogo }
        CGImageDestinationAddImage(writer, clean, nil)
        guard CGImageDestinationFinalize(writer), output.length <= 256 * 1_024 else { throw PriceTagArtworkFailure.invalidLogo }
        return output as Data
    }

    static func render(design: PriceTagDesign, content: PriceTagContent, paper: InventoryLabelSize) throws -> InventoryLabelBitmap {
        let raster = try renderRaster(design: design, content: content, paper: paper)
        return InventoryLabelBitmap(raster: raster, previewImage: try image(raster: raster, paper: paper))
    }

    static func renderRaster(design: PriceTagDesign, content: PriceTagContent, paper: InventoryLabelSize) throws -> LabelRaster {
        try design.validate()
        let geometry = paper.geometry ?? LabelPrintGeometry(feedDots: paper.feedDots, headDots: paper.headDots,
            printableArea: .init(x: 0, y: 0, width: Double(paper.feedDots), height: Double(paper.headDots)),
            contentRotation: 0, usesFallbackArea: true)
        let area = try printableBounds(for: geometry)
        var requiredInk: [(PriceTagElement.Kind, CGRect)] = []
        let raster: LabelRaster
        do {
            raster = try drawOnStock(geometry) { size, context in
                let page = CGRect(origin: .zero, size: size)
                let border = CGFloat(design.borderWidth)
                if border > 0 {
                    context.setStrokeColor(gray: 0, alpha: 1)
                    context.stroke(page.insetBy(dx: border / 2, dy: border / 2), width: border)
                }
                let inside = page.insetBy(dx: border, dy: border)
                for element in design.elements {
                    let value = content.value(for: element)
                    if element.kind.isText && value.isEmpty { continue }
                    let rect = CGRect(x: CGFloat(element.x) * size.width, y: CGFloat(element.y) * size.height,
                                      width: CGFloat(element.width) * size.width, height: CGFloat(element.height) * size.height)
                    let box = aligned(rect).intersection(inside)
                    guard !box.isNull, box.width >= 1, box.height >= 1 else {
                        throw PriceTagArtworkFailure.doesNotFit(element.kind.title)
                    }
                    context.saveGState()
                    defer { context.restoreGState() }
                    context.clip(to: box)
                    switch element.kind {
                    case .horizontalLine, .verticalLine:
                        context.setFillColor(gray: 0, alpha: 1)
                        context.fill(box)
                    case .logo:
                        try drawDesignedLogo(design.logoPNG, in: box, context: context)
                        requiredInk.append((element.kind, box))
                    default:
                        try drawDesignedText(value, element: element, in: box, pageHeight: size.height)
                        requiredInk.append((element.kind, box))
                    }
                }
            }
        } catch InventoryLabelFailure.invalidRaster where content.price.isEmpty && design.borderWidth == 0 {
            throw PriceTagArtworkFailure.blankTag
        }
        // The one-bit conversion can remove a fine logo or a very small font.
        // Check the final dots, even when the rest of the sticker has plenty of ink.
        for (kind, box) in requiredInk where !hasInk(raster, in: box, area: area, rotated: geometry.contentRotation == 180) {
            if kind == .logo { throw PriceTagArtworkFailure.blankLogo }
            throw PriceTagArtworkFailure.doesNotFit(kind.title)
        }
        return raster
    }

    private static func aligned(_ rect: CGRect) -> CGRect {
        let x = rect.minX.rounded(), y = rect.minY.rounded()
        return CGRect(x: x, y: y, width: max(1, rect.maxX.rounded() - x), height: max(1, rect.maxY.rounded() - y))
    }

    private static func hasInk(_ raster: LabelRaster, in box: CGRect, area: CGRect, rotated: Bool) -> Bool {
        let x = Int(rotated ? area.maxX - box.maxX : area.minX + box.minX)
        let y = Int(rotated ? area.maxY - box.maxY : area.minY + box.minY)
        for column in x..<(x + Int(box.width)) {
            for row in y..<(y + Int(box.height)) {
                let head = raster.width - 1 - row
                if raster.data[column * 12 + head / 8] & (0x80 >> (head % 8)) != 0 { return true }
            }
        }
        return false
    }

    private static func drawDesignedLogo(_ data: Data?, in box: CGRect, context: CGContext) throws {
        func fit(_ source: CGRect) {
            let scale = min(box.width / source.width, box.height / source.height)
            context.translateBy(x: box.midX, y: box.midY)
            context.scaleBy(x: scale, y: -scale)
            context.translateBy(x: -source.midX, y: -source.midY)
        }
        if let data {
            guard let source = CGImageSourceCreateWithData(data as CFData, nil),
                  let image = CGImageSourceCreateImageAtIndex(source, 0, nil),
                  (1...448).contains(image.width), (1...448).contains(image.height) else {
                throw PriceTagArtworkFailure.invalidLogo
            }
            let bounds = CGRect(x: 0, y: 0, width: image.width, height: image.height)
            fit(bounds)
            context.interpolationQuality = .high
            context.draw(image, in: bounds)
        } else {
            guard let page = labelBrandDocument?.page(at: 1) else { throw PriceTagArtworkFailure.invalidLogo }
            let bounds = page.getBoxRect(.mediaBox)
            guard !bounds.isEmpty else { throw PriceTagArtworkFailure.invalidLogo }
            fit(bounds)
            context.drawPDFPage(page)
        }
    }

    private static func drawDesignedText(_ text: String, element: PriceTagElement, in box: CGRect,
                                         pageHeight: CGFloat) throws {
        func font(_ size: CGFloat) -> UIFont {
            let weight: UIFont.Weight = element.bold ? .bold : .regular
            let base = UIFont.systemFont(ofSize: size, weight: weight)
            let design: UIFontDescriptor.SystemDesign
            switch element.font {
            case .system: return base
            case .monospaced: return .monospacedSystemFont(ofSize: size, weight: weight)
            case .serif: design = .serif
            case .rounded: design = .rounded
            }
            guard let descriptor = base.fontDescriptor.withDesign(design) else { return base }
            return UIFont(descriptor: descriptor, size: size)
        }
        let textBox = box.insetBy(dx: 1, dy: 0)
        let canShorten = element.kind == .name || element.kind == .set
        let minimum = min(CGFloat(element.fontSize), canShorten ? 9 : 8)
        var size = min(box.height, max(minimum, CGFloat(element.fontSize) * pageHeight / 96))
        while size >= minimum && box.width > 2 {
            let face = font(size)
            let measured = (text as NSString).size(withAttributes: [.font: face])
            if ceil(measured.height) <= textBox.height {
                if ceil(measured.width) <= textBox.width {
                    drawCentered(text, font: face, rect: textBox)
                    return
                }
                // Only descriptive strings may abbreviate. Prices, promotions,
                // grades, numbers and captions must print in their entirety.
                if size == minimum && canShorten {
                    let short = truncated(text, font: face, width: textBox.width)
                    if !short.isEmpty && short != "…" {
                        drawCentered(short, font: face, rect: textBox)
                        return
                    }
                }
            }
            if size == minimum { break }
            // Estimate the next size from measured glyphs. A long set name
            // should not require measuring every size on every copy.
            let scale = min(textBox.width / max(measured.width, 1), textBox.height / max(measured.height, 1))
            size = max(minimum, min(size - 1, floor(size * scale)))
        }
        throw PriceTagArtworkFailure.doesNotFit(element.kind.title)
    }
}
