import CoreText
import UIKit

@MainActor struct InventoryLabelBitmap {
    let raster: LabelRaster
    let previewImage: UIImage
}

/// Layout runs horizontally on the sticker, then rotates into the D110's
/// narrow-head feed orientation. The preview is decoded from the final bits.
@MainActor enum InventoryLabelRenderer {
    static func render(_ draft: InventoryLabelDraft) throws -> InventoryLabelBitmap {
        let raster = try renderRaster(draft)
        return InventoryLabelBitmap(raster: raster, previewImage: try image(raster: raster, paper: draft.paperSize))
    }

    /// Queue preparation needs only the exact printer bits. Preview decoding is
    /// reserved for screens that display an image, rather than every batch copy.
    static func renderRaster(_ draft: InventoryLabelDraft) throws -> LabelRaster {
        try draft.validate()
        guard let price = draft.priceText else { throw InventoryLabelFailure.invalidPrice }
        if let design = draft.design {
            let hasNumber = design.elements.contains { $0.kind == .number }
            let title = hasNumber ? titleComponents(name: draft.cardName, number: draft.cardNumber).name : draft.cardName
            let content = PriceTagContent(price: price, name: title, set: draft.cardDetails?.set ?? "",
                                          number: draft.cardNumber, condition: draft.condition)
            return try renderRaster(design: design, content: content, paper: draft.paperSize)
        }
        return try Self.raster(price: price, name: draft.cardName, number: draft.cardNumber,
            condition: draft.condition, style: draft.style, paper: draft.paperSize,
            isBulk: draft.isBulk, pricePosition: draft.pricePosition, sellerName: draft.sellerName)
    }

    static func render(_ draft: CustomPriceTagDraft) throws -> InventoryLabelBitmap {
        let raster = try renderRaster(draft)
        return InventoryLabelBitmap(raster: raster, previewImage: try image(raster: raster, paper: draft.paperSize))
    }

    static func renderRaster(_ draft: CustomPriceTagDraft) throws -> LabelRaster {
        try draft.validate()
        if let design = draft.design {
            return try renderRaster(design: design, content: draft.designContent, paper: draft.paperSize)
        }
        if draft.style == .cardDetails, draft.isBlankPrice, draft.designedTitle == nil {
            throw PriceTagDesignError("Enter a card name, number or condition, or choose PokéDen price for a write-in tag.")
        }
        return try Self.raster(price: draft.priceText, name: draft.fields.name, number: draft.fields.number,
            condition: draft.promotionQuantity == nil ? draft.fields.condition : "",
            style: draft.style, paper: draft.paperSize, isBulk: draft.isBulk,
            pricePosition: draft.pricePosition, sellerName: draft.sellerName)
    }

    private static func raster(price: String, name cardName: String, number cardNumber: String, condition conditionText: String,
                               style: InventoryLabelStyle, paper: InventoryLabelSize, isBulk: Bool = false,
                               pricePosition: LabelPricePosition, sellerName: String?) throws -> LabelRaster {
        let seller = style == .priceOnly ? (sellerName ?? "").trimmingCharacters(in: .whitespacesAndNewlines) : ""
        guard seller.isEmpty || PriceTagDesignStore.normalizedSellerName(seller) != nil else {
            throw InventoryLabelFailure.invalidText
        }
        if let geometry = paper.geometry {
            return try adaptiveRaster(price: price, name: cardName, number: cardNumber, condition: conditionText,
                                      style: style, isBulk: isBulk, pricePosition: pricePosition,
                                      seller: seller, geometry: geometry)
        }
        let width = paper.feedDots, height = paper.headDots
        // Draw the branded vectors at four samples per printer dot, then use
        // area coverage for the final bit decision. Card details retain their
        // established native-dot rendering exactly.
        let samplesPerDot = style == .priceOnly ? 4 : 1
        let sampleWidth = width * samplesPerDot, sampleHeight = height * samplesPerDot
        guard let context = CGContext(data: nil, width: sampleWidth, height: sampleHeight, bitsPerComponent: 8,
            bytesPerRow: sampleWidth, space: CGColorSpaceCreateDeviceGray(), bitmapInfo: CGImageAlphaInfo.none.rawValue),
              let storage = context.data else { throw InventoryLabelFailure.invalidRaster }
        context.setFillColor(gray: 1, alpha: 1)
        context.fill(CGRect(x: 0, y: 0, width: CGFloat(sampleWidth), height: CGFloat(sampleHeight)))
        context.scaleBy(x: CGFloat(samplesPerDot), y: CGFloat(samplesPerDot))
        context.translateBy(x: 0, y: CGFloat(height))
        context.scaleBy(x: 1, y: -1)
        UIGraphicsPushContext(context)
        defer { UIGraphicsPopContext() }
        let margin: CGFloat = 8, available = CGFloat(width) - margin * 2
        switch style {
        case .priceOnly:
            try drawBrandedPrice(price, isBulk: isBulk, width: width, height: height,
                                 pricePosition: pricePosition, seller: seller, condition: conditionText, context: context)
        case .cardDetails:
            let titleFont = UIFont.systemFont(ofSize: 17, weight: .semibold)
            let title = titleComponents(name: cardName, number: cardNumber)
            let line = fittedTitle(name: title.name, number: title.number, font: titleFont, width: available)
            drawCentered(line, font: titleFont, rect: CGRect(x: margin, y: 4, width: available, height: 24))
            let conditionFont = UIFont.systemFont(ofSize: 15, weight: .semibold)
            if price.isEmpty {
                // Keep a clear writing space instead of centering the condition
                // where a price would normally be drawn.
                let condition = truncated(conditionText, font: conditionFont, width: min(66, available / 3))
                let conditionWidth = measured(condition, font: conditionFont)
                drawCentered(condition, font: conditionFont,
                    rect: CGRect(x: CGFloat(width) - margin - conditionWidth, y: 31,
                                 width: conditionWidth, height: 56))
                break
            }
            let minimumPriceWidth = measured(price, font: .monospacedDigitSystemFont(ofSize: 14, weight: .bold))
            let condition = truncated(conditionText, font: conditionFont,
                width: max(0, min(66, available / 3, available - minimumPriceWidth - 9)))
            let conditionWidth = measured(condition, font: conditionFont)
            let gap: CGFloat = condition.isEmpty ? 0 : 9
            let font = try priceFont(price, maximum: 42, minimum: 14, width: available - conditionWidth - gap)
            let priceWidth = measured(price, font: font)
            let left = margin + max(0, (available - priceWidth - conditionWidth - gap) / 2)
            drawCentered(price, font: font, rect: CGRect(x: left, y: 31, width: priceWidth, height: 56))
            drawCentered(condition, font: conditionFont,
                rect: CGRect(x: left + priceWidth + gap, y: 31, width: conditionWidth, height: 56))
        }
        let grayscale = Array(UnsafeBufferPointer(start: storage.assumingMemoryBound(to: UInt8.self), count: sampleWidth * sampleHeight))
        return try Self.raster(grayscale: grayscale, landscapeWidth: width, landscapeHeight: height,
                               samplesPerDot: samplesPerDot)
    }

    /// A detected roll supplies physical geometry, never finished artwork.
    /// Draw into one usable region so a queue copy still produces one design.
    private static func adaptiveRaster(price: String, name: String, number: String, condition: String,
                                       style: InventoryLabelStyle, isBulk: Bool,
                                       pricePosition: LabelPricePosition, seller: String,
                                       geometry: LabelPrintGeometry) throws -> LabelRaster {
        try drawOnStock(geometry) { size, context in
            switch style {
            case .priceOnly:
                try drawAdaptivePrice(price, isBulk: isBulk, size: size,
                                      pricePosition: pricePosition, seller: seller, condition: condition, context: context)
            case .cardDetails:
                try drawAdaptiveDetails(price: price, name: name, number: number, condition: condition, size: size)
            }
        }
    }

    static func printableBounds(for geometry: LabelPrintGeometry) throws -> CGRect {
        let width = geometry.feedDots, height = geometry.headDots
        let area = geometry.printableArea
        guard (1...800).contains(width), height == 96,
              [area.x, area.y, area.width, area.height].allSatisfy({ $0.isFinite }) else {
            throw InventoryLabelFailure.invalidRaster
        }
        // Whole-dot containment prevents a partially covered printer dot from
        // crossing the supplied region or the physical print-head boundary.
        let left = ceil(max(0, area.x)), top = ceil(max(0, area.y))
        let right = floor(min(Double(width), area.x + area.width))
        let bottom = floor(min(Double(height), area.y + area.height))
        let bounds = CGRect(x: CGFloat(left), y: CGFloat(top), width: CGFloat(right - left), height: CGFloat(bottom - top))
        guard right - left >= 24, bottom - top >= 16 else { throw InventoryLabelFailure.invalidRaster }
        return bounds
    }

    /// Draw in local printable dots. Both designed and built-in labels use the same
    /// whole-dot clip, stock rotation, coverage threshold and one-bit printer packer.
    static func drawOnStock(_ geometry: LabelPrintGeometry,
                            draw: (CGSize, CGContext) throws -> Void) throws -> LabelRaster {
        let width = geometry.feedDots, height = geometry.headDots, samples = 4
        let bounds = try printableBounds(for: geometry)
        guard let context = CGContext(data: nil, width: width * samples, height: height * samples,
                bitsPerComponent: 8, bytesPerRow: width * samples, space: CGColorSpaceCreateDeviceGray(),
                bitmapInfo: CGImageAlphaInfo.none.rawValue), let storage = context.data else {
            throw InventoryLabelFailure.invalidRaster
        }
        context.setFillColor(gray: 1, alpha: 1)
        context.fill(CGRect(x: 0, y: 0, width: CGFloat(width * samples), height: CGFloat(height * samples)))
        context.scaleBy(x: CGFloat(samples), y: CGFloat(samples))
        context.translateBy(x: 0, y: CGFloat(height))
        context.scaleBy(x: 1, y: -1)
        UIGraphicsPushContext(context)
        defer { UIGraphicsPopContext() }
        context.clip(to: bounds)
        context.translateBy(x: bounds.minX, y: bounds.minY)
        if geometry.contentRotation == 180 {
            context.translateBy(x: bounds.width, y: bounds.height)
            context.scaleBy(x: -1, y: -1)
        }
        try draw(bounds.size, context)
        let count = width * height * samples * samples
        let grayscale = Array(UnsafeBufferPointer(start: storage.assumingMemoryBound(to: UInt8.self), count: count))
        return try Self.raster(grayscale: grayscale, landscapeWidth: width, landscapeHeight: height, samplesPerDot: samples)
    }

    static func adaptiveBrandedPriceLayout(width: CGFloat, height: CGFloat, price: String,
                                           pricePosition: LabelPricePosition) -> BrandedPriceLayout {
        let padding = max(2, min(6, height * 0.07))
        // Long prices may borrow room from the logo, keeping the entire amount
        // intact rather than cutting off digits on shorter decorative labels.
        let minimumPriceWidth = measured(price, font: .monospacedDigitSystemFont(ofSize: 6, weight: .bold))
        let priceWidth = max(width * 0.44, min(width * 0.66, minimumPriceWidth + padding * 3))
        let divider = floor(width - priceWidth)
        let logo = CGRect(x: padding * 1.5, y: padding * 2,
                          width: divider - padding * 3, height: height - padding * 4)
        let amount = CGRect(x: divider + padding, y: padding,
                            width: width - divider - padding * 2, height: height - padding * 2)
        guard pricePosition == .left else {
            return BrandedPriceLayout(dividerX: divider, logoArea: logo, priceArea: amount)
        }
        return BrandedPriceLayout(dividerX: width - divider,
            logoArea: CGRect(x: width - logo.maxX, y: logo.minY, width: logo.width, height: logo.height),
            priceArea: CGRect(x: width - amount.maxX, y: amount.minY, width: amount.width, height: amount.height))
    }

    private static func drawAdaptivePrice(_ price: String, isBulk: Bool, size: CGSize,
                                          pricePosition: LabelPricePosition, seller: String,
                                          condition: String, context: CGContext) throws {
        let text = isBulk && size.width < 270 ? "2/$1" : price
        let layout = adaptiveBrandedPriceLayout(width: size.width, height: size.height, price: text, pricePosition: pricePosition)
        let frame = adaptiveBrandedPriceFrame(size: size)
        let maximum: CGFloat = isBulk ? min(44, size.height * 0.6) : min(64, size.height * 0.75)
        let font: UIFont? = text.isEmpty ? nil : (try fittedPriceFont(text, maximum: maximum, rect: layout.priceArea))
        try drawBrand(layout: layout, frame: frame, price: text, font: font, seller: seller,
                      condition: isBulk ? "" : condition, context: context)
    }

    struct BrandedPriceFrame {
        let border: CGRect
        let lineWidth: CGFloat
        let cornerRadius: CGFloat
        let dividerInset: CGFloat
        var phase: CGFloat { lineWidth == 1 ? 0.5 : 0 }
    }

    /// Detected printable bounds already have integer dot edges. Align rules
    /// inside those bounds so fractional stroke coverage cannot change their
    /// thickness from one row or stock size to the next. Text boxes stay fixed.
    static func adaptiveBrandedPriceFrame(size: CGSize) -> BrandedPriceFrame {
        let padding = max(2, min(6, size.height * 0.07))
        let lineWidth = max(1, min(2, (size.height / 48).rounded()))
        let phase: CGFloat = lineWidth == 1 ? 0.5 : 0
        let inset = (padding / 2 - phase).rounded() + phase
        return BrandedPriceFrame(
            border: CGRect(origin: .zero, size: size).insetBy(dx: inset, dy: inset),
            lineWidth: lineWidth,
            cornerRadius: min(10, size.height / 8).rounded(),
            dividerInset: (padding * 2).rounded())
    }

    private static func drawAdaptiveDetails(price: String, name: String, number: String,
                                            condition: String, size: CGSize) throws {
        let padding = max(2, min(6, size.height * 0.07)), available = size.width - padding * 2
        let titleRect = CGRect(x: padding, y: padding, width: available, height: size.height * 0.28)
        var titleSize = min(17, titleRect.height * 0.75)
        while UIFont.systemFont(ofSize: titleSize, weight: .semibold).lineHeight > titleRect.height && titleSize > 4 {
            titleSize -= 0.5
        }
        let titleFont = UIFont.systemFont(ofSize: titleSize, weight: .semibold)
        let title = titleComponents(name: name, number: number)
        drawCentered(fittedTitle(name: title.name, number: title.number, font: titleFont, width: available),
                     font: titleFont, rect: titleRect)
        let row = CGRect(x: padding, y: size.height * 0.36, width: available, height: size.height * 0.56)
        let conditionFont = UIFont.systemFont(ofSize: min(15, size.height * 0.18), weight: .semibold)
        let minimumPriceWidth = measured(price, font: .monospacedDigitSystemFont(ofSize: 5, weight: .bold))
        let conditionText = truncated(condition, font: conditionFont,
            width: max(0, min(available * 0.3, available - minimumPriceWidth - padding)))
        let conditionWidth = measured(conditionText, font: conditionFont)
        let gap = conditionText.isEmpty ? 0 : padding
        let priceArea = CGRect(x: row.minX, y: row.minY, width: row.width - conditionWidth - gap, height: row.height)
        if !price.isEmpty {
            let font = try fittedPriceFont(price, maximum: min(42, size.height * 0.54), rect: priceArea, minimum: 5)
            drawCentered(price, font: font, rect: priceArea)
        }
        drawCentered(conditionText, font: conditionFont,
            rect: CGRect(x: priceArea.maxX + gap, y: row.minY, width: conditionWidth, height: row.height))
    }

    private static func fittedPriceFont(_ text: String, maximum: CGFloat, rect: CGRect, minimum: CGFloat = 6) throws -> UIFont {
        var size = floor(maximum * 2) / 2
        while size >= minimum {
            let font = UIFont.monospacedDigitSystemFont(ofSize: size, weight: .bold)
            if measured(text, font: font) <= rect.width && font.lineHeight <= rect.height { return font }
            size -= 0.5
        }
        throw InventoryLabelFailure.invalidPrice
    }

    struct BrandedPriceLayout {
        let dividerX: CGFloat
        let logoArea: CGRect
        let priceArea: CGRect
    }

    static func brandedPriceLayout(width: Int, height: Int, pricePosition: LabelPricePosition) -> BrandedPriceLayout {
        let dividerX = floor(CGFloat(width) * 0.56)
        let logoArea = CGRect(x: 12, y: 14, width: dividerX - 24, height: CGFloat(height) - 28)
        let priceArea = CGRect(x: dividerX + 8, y: 8, width: CGFloat(width) - dividerX - 18,
                               height: CGFloat(height) - 16)
        guard pricePosition == .left else {
            return BrandedPriceLayout(dividerX: dividerX, logoArea: logoArea, priceArea: priceArea)
        }
        // Reflect only the content boxes. Each block keeps its dimensions and
        // draws normally at its new origin, so letters and digits stay readable.
        return BrandedPriceLayout(dividerX: CGFloat(width) - dividerX,
            logoArea: CGRect(x: CGFloat(width) - logoArea.maxX, y: logoArea.minY,
                             width: logoArea.width, height: logoArea.height),
            priceArea: CGRect(x: CGFloat(width) - priceArea.maxX, y: priceArea.minY,
                              width: priceArea.width, height: priceArea.height))
    }

    private static func drawBrandedPrice(_ price: String, isBulk: Bool, width: Int, height: Int,
                                         pricePosition: LabelPricePosition, seller: String,
                                         condition: String, context: CGContext) throws {
        let layout = brandedPriceLayout(width: width, height: height, pricePosition: pricePosition)
        let frame = BrandedPriceFrame(border: CGRect(x: 4, y: 4, width: CGFloat(width) - 8, height: CGFloat(height) - 8),
                                      lineWidth: 2, cornerRadius: 10, dividerInset: 13)
        let text = isBulk ? (width == 240 ? "2/$1" : "2 FOR $1") : price
        let maximum: CGFloat = isBulk ? (width == 240 ? 44 : 32) : 64
        let font: UIFont? = text.isEmpty ? nil : (try priceFont(text, maximum: maximum, minimum: 9, width: layout.priceArea.width))
        try drawBrand(layout: layout, frame: frame, price: text, font: font, seller: seller,
                      condition: isBulk ? "" : condition, context: context)
    }

    /// Both stock paths have already chosen the price font against their original
    /// price box. The seller strip and illustration only spend space on the logo side.
    private static func drawBrand(layout: BrandedPriceLayout, frame: BrandedPriceFrame, price: String,
                                  font: UIFont?, seller: String, condition: String, context: CGContext) throws {
        guard let page = labelBrandDocument?.page(at: 1) else { throw InventoryLabelFailure.invalidRaster }
        let bounds = page.getBoxRect(.mediaBox)
        guard bounds.width > 0, bounds.height > 0, layout.logoArea.width > 0, layout.logoArea.height > 0 else {
            throw InventoryLabelFailure.invalidRaster
        }
        context.saveGState()
        defer { context.restoreGState() }
        context.setStrokeColor(gray: 0, alpha: 1)
        context.setLineWidth(frame.lineWidth)
        let border = UIBezierPath(roundedRect: frame.border, cornerRadius: frame.cornerRadius)
        context.addPath(border.cgPath)
        context.strokePath()
        // One-dot rules need half-dot centres, two-dot rules need integer centres.
        let divider = (layout.dividerX - frame.phase).rounded() + frame.phase
        context.move(to: CGPoint(x: divider, y: frame.dividerInset))
        context.addLine(to: CGPoint(x: divider, y: 2 * frame.border.midY - frame.dividerInset))
        context.strokePath()

        var logo = layout.logoArea
        if !seller.isEmpty {
            let onLeft = layout.logoArea.midX < divider
            let panel = CGRect(x: onLeft ? frame.border.minX : divider, y: frame.border.minY,
                               width: onLeft ? divider - frame.border.minX : frame.border.maxX - divider,
                               height: frame.border.height)
            logo = try drawSeller(seller, panel: panel, onLeft: onLeft, border: border, context: context)
        }
        if !logo.isEmpty {
            context.saveGState()
            let scale = min(logo.width / bounds.width, logo.height / bounds.height)
            context.translateBy(x: logo.midX, y: logo.midY)
            context.scaleBy(x: scale, y: -scale)
            context.translateBy(x: -bounds.midX, y: -bounds.midY)
            context.drawPDFPage(page)
            context.restoreGState()
        }

        // Keep the full writing area on a blank tag. A missing condition is
        // ordinary for custom labels and deals and never implies Near Mint.
        guard let font else { return }
        let area = layout.priceArea
        guard !seller.isEmpty, !condition.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            drawCentered(price, font: font, rect: area)
            return
        }
        // A one-digit price needs nearly the entire height at 64 dots. Use actual
        // ink bounds (including the $) and tighten the gap and condition first.
        let amount = Ink(price, font: font)
        let available = CGSize(width: area.width, height: area.height - amount.bounds.height - 2)
        let grade = try Ink.fitted(InventoryLabelDraft.shortCondition(condition), in: available,
                                   field: "condition", maximum: min(17, max(9, font.pointSize * 0.7)))
        let gap = min(8, area.height - amount.bounds.height - grade.bounds.height)
        amount.draw(x: area.midX, y: area.midY - (grade.bounds.height + gap) / 2, in: context)
        grade.draw(x: area.midX, y: area.midY + (amount.bounds.height + gap) / 2, in: context)
    }

    /// A named tag must identify the entire seller. Never truncate two similar
    /// names to the same prefix or fit a condition by distorting the amount.
    @MainActor private struct Ink {
        let line: CTLine
        let bounds: CGRect

        init(_ value: String, font: UIFont, color: UIColor = .black) {
            let text = NSAttributedString(string: value, attributes: [.font: font, .foregroundColor: color])
            let line = CTLineCreateWithAttributedString(text as CFAttributedString)
            self.line = line
            bounds = CTLineGetBoundsWithOptions(line, .useGlyphPathBounds)
        }

        static func fitted(_ value: String, in size: CGSize, field: String,
                           maximum: CGFloat = 17, color: UIColor = .black) throws -> Ink {
            for pointSize in stride(from: floor(maximum), through: 8, by: -1) {
                let ink = Ink(value, font: .systemFont(ofSize: pointSize, weight: .bold), color: color)
                if !ink.bounds.isEmpty, ink.bounds.width <= size.width, ink.bounds.height <= size.height {
                    return ink
                }
            }
            throw PriceTagArtworkFailure.doesNotFit(field)
        }

        func draw(x: CGFloat, y: CGFloat, in context: CGContext) {
            context.saveGState()
            let prior = context.textMatrix
            context.translateBy(x: x, y: y)
            context.scaleBy(x: 1, y: -1)
            context.textMatrix = .identity
            context.textPosition = CGPoint(x: -bounds.midX, y: -bounds.midY)
            CTLineDraw(line, context)
            context.textMatrix = prior
            context.restoreGState()
        }
    }

    /// On the standard 240 × 96 canvas the strip occupies x=4…30, the artwork
    /// uses x=34…130 and the divider stays at 134. Swap sides without mirroring.
    private static func drawSeller(_ name: String, panel: CGRect, onLeft: Bool,
                                   border: UIBezierPath, context: CGContext) throws -> CGRect {
        context.saveGState()
        defer { context.restoreGState() }
        context.addPath(border.cgPath)
        context.clip()
        let width = min(26, floor(panel.width * 0.32))
        let room = CGSize(width: panel.height - 10, height: width - 6)
        // A particularly wide 12-letter name can be set slightly narrower at
        // the minimum size without taking any of the price or artwork space.
        let wide = CGSize(width: room.width / 0.75, height: room.height)
        guard let text = (try? Ink.fitted(name, in: room, field: "seller name", color: .white))
                ?? (try? Ink.fitted(name, in: wide, field: "seller name", maximum: 8, color: .white)) else {
            // Some detected rolls are too shallow to turn the name vertically.
            // Reserve the logo panel for a horizontal seller before giving up.
            let text = try Ink.fitted(name, in: panel.insetBy(dx: 5, dy: 4).size, field: "seller name")
            text.draw(x: panel.midX, y: panel.midY, in: context)
            return .zero
        }
        let strip = CGRect(x: onLeft ? panel.minX : panel.maxX - width, y: panel.minY,
                           width: width, height: panel.height)
        context.setFillColor(gray: 0, alpha: 1)
        context.fill(strip)
        context.saveGState()
        context.translateBy(x: strip.midX, y: strip.midY)
        context.rotate(by: -.pi / 2)
        context.scaleBy(x: min(1, room.width / text.bounds.width), y: 1)
        text.draw(x: 0, y: 0, in: context)
        context.restoreGState()

        let space = CGRect(x: onLeft ? strip.maxX : panel.minX, y: panel.minY,
                           width: panel.width - width, height: panel.height).insetBy(dx: 4, dy: 6)
        guard space.width >= 36, space.height >= 12 else { return .zero }
        let wordmarkHeight = min(space.width * 0.34, space.height * 0.56)
        let iconHeight = min(space.width * 0.8, space.height - wordmarkHeight)
        guard iconHeight >= 29 else { return space }
        let y = space.midY - (iconHeight + wordmarkHeight) / 2
        context.translateBy(x: space.midX, y: y)
        context.scaleBy(x: iconHeight / 43, y: iconHeight / 43)
        drawDen(in: context)
        return CGRect(x: space.minX, y: y + iconHeight, width: space.width, height: wordmarkHeight)
    }

    /// One-color PokéDen mark: house, hanging plant, boxes and overlapping cards.
    /// All edges pass through the existing four-sample thermal rasterizer.
    private static func drawDen(in c: CGContext) {
        c.setLineJoin(.round)
        c.saveGState()
        c.scaleBy(x: 1.1, y: 1)
        c.setLineWidth(3.4)
        c.move(to: CGPoint(x: -22, y: 41))
        c.addLine(to: CGPoint(x: -22, y: 19.3))
        c.addQuadCurve(to: CGPoint(x: -18.9, y: 13.7), control: CGPoint(x: -22, y: 15.8))
        c.addLine(to: CGPoint(x: -3.6, y: 3.7))
        c.addQuadCurve(to: CGPoint(x: 3.6, y: 3.7), control: CGPoint(x: 0, y: 1.2))
        c.addLine(to: CGPoint(x: 18.9, y: 13.7))
        c.addQuadCurve(to: CGPoint(x: 22, y: 19.3), control: CGPoint(x: 22, y: 15.8))
        c.addLine(to: CGPoint(x: 22, y: 41))
        c.closePath()
        c.strokePath()
        c.restoreGState()

        c.fill(CGRect(x: -9.95, y: 7.5, width: 2.5, height: 8.5))
        c.move(to: CGPoint(x: -13.1, y: 15.5))
        c.addLine(to: CGPoint(x: -4.4, y: 15.5))
        c.addLine(to: CGPoint(x: -5.9, y: 21.4))
        c.addLine(to: CGPoint(x: -11.7, y: 21.4))
        c.fillPath()
        c.move(to: CGPoint(x: -12.4, y: 17))
        c.addQuadCurve(to: CGPoint(x: -17.7, y: 22.6), control: CGPoint(x: -17.7, y: 16.9))
        c.addQuadCurve(to: CGPoint(x: -12.4, y: 17), control: CGPoint(x: -12, y: 21.9))
        c.move(to: CGPoint(x: -12.3, y: 22))
        c.addQuadCurve(to: CGPoint(x: -16, y: 29), control: CGPoint(x: -17.3, y: 24))
        c.addQuadCurve(to: CGPoint(x: -12.3, y: 22), control: CGPoint(x: -10.7, y: 26.6))
        c.move(to: CGPoint(x: -4.8, y: 16.4))
        c.addQuadCurve(to: CGPoint(x: -0.2, y: 21.5), control: CGPoint(x: 0.2, y: 16.6))
        c.addQuadCurve(to: CGPoint(x: -4.8, y: 16.4), control: CGPoint(x: -5.2, y: 21.4))
        c.fillPath()
        c.fill(CGRect(x: -16.8, y: 34, width: 16.8, height: 6))
        c.fill(CGRect(x: -13, y: 30, width: 9, height: 4))
        c.setFillColor(gray: 1, alpha: 1)
        c.fill(CGRect(x: -10.5, y: 32.1, width: 4, height: 2))
        c.fill(CGRect(x: -7.9, y: 36.1, width: 5.9, height: 3.5))

        func card(_ rect: CGRect, radius: CGFloat, white: Bool) {
            c.setFillColor(gray: white ? 1 : 0, alpha: 1)
            c.addPath(UIBezierPath(roundedRect: rect, cornerRadius: radius).cgPath)
            c.fillPath()
        }
        c.saveGState()
        c.translateBy(x: 14.5, y: 31)
        c.rotate(by: 14 * .pi / 180)
        card(CGRect(x: -5, y: -6.7, width: 10, height: 13.4), radius: 1.2, white: false)
        c.restoreGState()
        c.translateBy(x: 6.5, y: 29.8)
        c.rotate(by: -12 * .pi / 180)
        let face = CGRect(x: -6.5, y: -8.4, width: 13, height: 16.8)
        card(face.insetBy(dx: -2, dy: -2), radius: 2.86, white: true)
        card(face, radius: 1.56, white: false)
        c.setFillColor(gray: 1, alpha: 1)
        c.move(to: CGPoint(x: 0, y: -4.8))
        c.addQuadCurve(to: CGPoint(x: 4.8, y: 0), control: CGPoint(x: 1, y: -1))
        c.addQuadCurve(to: CGPoint(x: 0, y: 4.8), control: CGPoint(x: 1, y: 1))
        c.addQuadCurve(to: CGPoint(x: -4.8, y: 0), control: CGPoint(x: -1, y: 1))
        c.addQuadCurve(to: CGPoint(x: 0, y: -4.8), control: CGPoint(x: -1, y: -1))
        c.fillPath()
    }

    /// The supplied reference lettering is bundled as outlined vector paths,
    /// avoiding app-icon crops, bitmap enlargement and font substitution.
    static let labelBrandDocument: CGPDFDocument? = {
        guard let data = NSDataAsset(name: "PokeDenWordmark")?.data,
              let provider = CGDataProvider(data: data as CFData) else { return nil }
        return CGPDFDocument(provider)
    }()

    static func bitmap(grayscale: [UInt8], landscapeWidth: Int, landscapeHeight: Int,
                       samplesPerDot: Int = 1) throws -> InventoryLabelBitmap {
        let raster = try Self.raster(grayscale: grayscale, landscapeWidth: landscapeWidth, landscapeHeight: landscapeHeight,
                                     samplesPerDot: samplesPerDot)
        return InventoryLabelBitmap(raster: raster, previewImage: try image(raster: raster))
    }

    private static func raster(grayscale: [UInt8], landscapeWidth: Int, landscapeHeight: Int,
                               samplesPerDot: Int = 1) throws -> LabelRaster {
        guard landscapeHeight == 96, (1...800).contains(landscapeWidth),
              [1, 4].contains(samplesPerDot),
              grayscale.count == landscapeWidth * landscapeHeight * samplesPerDot * samplesPerDot else {
            throw InventoryLabelFailure.invalidRaster
        }
        var packed = [UInt8](repeating: 0, count: landscapeWidth * 12)
        let sampleWidth = landscapeWidth * samplesPerDot
        let threshold = 128 * samplesPerDot * samplesPerDot
        for x in 0..<landscapeWidth {
            for y in 0..<landscapeHeight {
                var coverage = 0
                for sampleY in 0..<samplesPerDot {
                    let row = (y * samplesPerDot + sampleY) * sampleWidth + x * samplesPerDot
                    for sampleX in 0..<samplesPerDot { coverage += Int(grayscale[row + sampleX]) }
                }
                if coverage < threshold {
                    let head = landscapeHeight - 1 - y
                    packed[x * 12 + head / 8] |= 0x80 >> (head % 8)
                }
            }
        }
        let raster = LabelRaster(width: landscapeHeight, height: landscapeWidth, data: Data(packed))
        try raster.validate()
        return raster
    }

    /// Some catalog titles already end in their collector code. Remove only an
    /// exact, separately delimited copy for this sticker; saved names and numbers
    /// remain untouched. Plain name numbers need explicit metadata decoration.
    static func titleComponents(name: String, number: String) -> (name: String, number: String) {
        let name = InventoryLabelDraft.singleLine(name, maximumCharacters: 500)
        let number = InventoryLabelDraft.singleLine(number, maximumCharacters: 100)
            .trimmingCharacters(in: .whitespacesAndNewlines.union(CharacterSet(charactersIn: "#")))
        guard !number.isEmpty, number.rangeOfCharacter(from: .decimalDigits) != nil else { return (name, number) }

        let code = NSRegularExpression.escapedPattern(for: number)
        // A slash, dash, underscore or decimal can be part of a larger code;
        // letters/digits on either side likewise make a match incidental.
        let tokenCharacters = #"[\p{L}\p{N}_/\.\-]"#
        let endBoundary = "(?!" + tokenCharacters + ")"
        let wrapped = #"(?:\(\s*#?\s*"# + code + #"\s*\)|\[\s*#?\s*"# + code + #"\s*\])"#
        let hashtag = #"#\s*"# + code + endBoundary
        let structured = number.rangeOfCharacter(from: .letters.union(CharacterSet(charactersIn: "/-_."))) != nil
        let standalone = structured
            ? "(?<!" + tokenCharacters + ")" + code + endBoundary
            : #"\s+[-–—·|:]\s*"# + code + endBoundary + #"(?=\s*$)"#
        guard let expression = try? NSRegularExpression(pattern: wrapped + "|" + hashtag + "|" + standalone,
                                                         options: .caseInsensitive) else { return (name, number) }
        let range = NSRange(name.startIndex..<name.endIndex, in: name)
        let matches = expression.matches(in: name, range: range)
        guard let first = matches.first, let last = matches.last,
              let firstRange = Range(first.range, in: name), let lastRange = Range(last.range, in: name) else { return (name, number) }
        let removedAtStart = name[..<firstRange.lowerBound].trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        let removedAtEnd = name[lastRange.upperBound...].trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        var cleaned = expression.stringByReplacingMatches(in: name, range: range, withTemplate: " ")
        if removedAtStart {
            cleaned = cleaned.replacingOccurrences(of: #"^(?:\s*[-–—·|:;,]\s*)+"#, with: "", options: .regularExpression)
        }
        if removedAtEnd {
            cleaned = cleaned.replacingOccurrences(of: #"(?:\s*[-–—·|:;,]\s*)+$"#, with: "", options: .regularExpression)
        }
        // Keep meaningful surrounding metadata when the code was nested inside
        // it, while removing whitespace left just inside a closing bracket.
        cleaned = cleaned.replacingOccurrences(of: #"\s+([\)\]])"#, with: "$1", options: .regularExpression)
        cleaned = cleaned.replacingOccurrences(of: #"([-–—·|:;,])(?:\s+\1)+"#, with: "$1", options: .regularExpression)
        return (InventoryLabelDraft.singleLine(cleaned, maximumCharacters: 500), number)
    }

    static func image(raster: LabelRaster, paper: InventoryLabelSize? = nil) throws -> UIImage {
        try image(raster: raster, rotated: paper?.geometry?.contentRotation == 180)
    }

    static func image(raster: LabelRaster, rotated: Bool) throws -> UIImage {
        try raster.validate()
        let landscapeWidth = raster.height, landscapeHeight = raster.width
        let packed = Array(raster.data)
        // Reconstruct from the packed raster rather than from the source canvas.
        var preview = [UInt8](repeating: 255, count: landscapeWidth * landscapeHeight)
        for row in 0..<raster.height {
            for head in 0..<raster.width where packed[row * 12 + head / 8] & (0x80 >> (head % 8)) != 0 {
                preview[(landscapeHeight - 1 - head) * landscapeWidth + row] = 0
            }
        }
        // The 270-degree stock uses the opposite feed orientation. The saved
        // printer bits stay untouched; only its decoded preview turns upright.
        if rotated { preview.reverse() }
        guard let provider = CGDataProvider(data: Data(preview) as CFData),
              let image = CGImage(width: landscapeWidth, height: landscapeHeight, bitsPerComponent: 8,
                bitsPerPixel: 8, bytesPerRow: landscapeWidth, space: CGColorSpaceCreateDeviceGray(),
                bitmapInfo: CGBitmapInfo(rawValue: 0), provider: provider, decode: nil, shouldInterpolate: false,
                intent: .defaultIntent) else { throw InventoryLabelFailure.invalidRaster }
        return UIImage(cgImage: image)
    }

    private static func priceFont(_ text: String, maximum: CGFloat, minimum: CGFloat, width: CGFloat) throws -> UIFont {
        var size = maximum
        while size >= minimum {
            let font = UIFont.monospacedDigitSystemFont(ofSize: size, weight: .bold)
            if measured(text, font: font) <= width { return font }
            size -= 1
        }
        throw InventoryLabelFailure.invalidPrice
    }
    private static func measured(_ text: String, font: UIFont) -> CGFloat {
        ceil((text as NSString).size(withAttributes: [.font: font]).width)
    }
    static func drawCentered(_ text: String, font: UIFont, rect: CGRect) {
        let size = (text as NSString).size(withAttributes: [.font: font])
        let origin = CGPoint(x: rect.midX - size.width / 2, y: rect.midY - size.height / 2)
        (text as NSString).draw(at: origin, withAttributes: [.font: font, .foregroundColor: UIColor.black])
    }
    private static func fittedTitle(name: String, number: String, font: UIFont, width: CGFloat) -> String {
        let full = number.isEmpty ? name : name.isEmpty ? "#" + number : name + " · #" + number
        if measured(full, font: font) <= width { return full }
        guard !number.isEmpty else { return truncated(name, font: font, width: width) }
        guard !name.isEmpty else { return truncated("#" + number, font: font, width: width) }
        let suffix = truncated("#" + number, font: font, width: width * 0.45)
        let prefix = truncated(name, font: font, width: max(0, width - measured(" · " + suffix, font: font)))
        return prefix.isEmpty ? suffix : prefix + " · " + suffix
    }
    static func truncated(_ text: String, font: UIFont, width: CGFloat) -> String {
        if measured(text, font: font) <= width { return text }
        let chars = Array(text), suffix = "…"
        guard measured(suffix, font: font) <= width else { return "" }
        var low = 0, high = chars.count
        while low < high {
            let middle = (low + high + 1) / 2
            if measured(String(chars.prefix(middle)) + suffix, font: font) <= width { low = middle }
            else { high = middle - 1 }
        }
        return String(chars.prefix(low)) + suffix
    }
}
