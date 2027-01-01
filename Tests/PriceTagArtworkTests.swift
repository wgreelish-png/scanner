import XCTest
import UIKit
@testable import CardShowScanner

@MainActor final class PriceTagArtworkTests: XCTestCase {
    private func pixels(_ image: UIImage) throws -> Data {
        let cg = try XCTUnwrap(image.cgImage)
        return try XCTUnwrap(cg.dataProvider?.data) as Data
    }

    private func ink(in raster: LabelRaster, x: Int, y: Int) -> Bool {
        let head = raster.width - 1 - y
        return raster.data[x * 12 + head / 8] & (0x80 >> (head % 8)) != 0
    }

    private func mark(_ color: UIColor?) -> Data {
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        format.opaque = false
        return UIGraphicsImageRenderer(size: CGSize(width: 600, height: 300), format: format).pngData { renderer in
            guard let color else { return }
            renderer.cgContext.setFillColor(color.cgColor)
            renderer.cgContext.fill(CGRect(x: 0, y: 0, width: 300, height: 150))
        }
    }

    func testImportedLogoRetainsOrientationOnPaperAndRejectsUnreadableImages() throws {
        XCTAssertThrowsError(try InventoryLabelRenderer.normalizedLogo(Data([1, 2, 3])))
        XCTAssertThrowsError(try InventoryLabelRenderer.normalizedLogo(mark(nil)))
        for color in [UIColor.black, UIColor.white] {
            let png = try InventoryLabelRenderer.normalizedLogo(mark(color))
            XCTAssertLessThanOrEqual(png.count, 256 * 1024)
            let image = try XCTUnwrap(UIImage(data: png)?.cgImage)
            XCTAssertLessThanOrEqual(image.width, 448)
            XCTAssertEqual(image.width, 2 * image.height)
            var design = PriceTagDesign.branded()
            design.logoPNG = png
            let sticker = try InventoryLabelRenderer.render(design: design, content: .sample, paper: .small30x14)
            // The mark occupies only the top left quadrant of the logo's fitted image.
            XCTAssertTrue(ink(in: sticker.raster, x: 30, y: 35))
            XCTAssertFalse(ink(in: sticker.raster, x: 30, y: 60))
            XCTAssertFalse(ink(in: sticker.raster, x: 80, y: 35))
        }
        var broken = PriceTagDesign.branded()
        broken.logoPNG = Data([137, 80, 78, 71, 13, 10, 26, 10])
        XCTAssertThrowsError(try InventoryLabelRenderer.render(design: broken, content: .sample, paper: .small30x14))
    }

    func testAllStartersPreviewTheFinalPackedBitsOnEveryManualStock() throws {
        for paper in InventoryLabelSize.allCases {
            for design in [PriceTagDesign.branded(), .seller("WG"), .details(), .graded(), .deal()] {
                let preview = try InventoryLabelRenderer.render(design: design, content: .sample, paper: paper)
                let raster = try InventoryLabelRenderer.renderRaster(design: design, content: .sample, paper: paper)
                XCTAssertEqual(preview.raster, raster)
                XCTAssertEqual(raster.height, paper.feedDots)
                XCTAssertEqual(raster.width, 96)
                let previewBits = try pixels(preview.previewImage)
                XCTAssertTrue(previewBits.allSatisfy { $0 == 0 || $0 == 255 })
                XCTAssertEqual(previewBits, try pixels(InventoryLabelRenderer.image(raster: raster, paper: paper)))
            }
        }
    }

    func testSellerMarkLogoPriceAndConditionFitTheSmallD110Roll() throws {
        var design = PriceTagDesign.seller("Will")
        design.logoPNG = try InventoryLabelRenderer.normalizedLogo(mark(.black))
        let content = PriceTagContent(price: "$125", condition: "DMG")
        let raster = try InventoryLabelRenderer.renderRaster(design: design, content: content, paper: .small30x14)
        XCTAssertEqual(raster.width, 96)
        XCTAssertEqual(raster.height, 240)
        // Check ink inside each field, excluding the divider and border.
        for field in design.elements where !field.kind.isLine {
            let columns = Int(field.x * 240)..<Int((field.x + field.width) * 240)
            let rows = Int(field.y * 96)..<Int((field.y + field.height) * 96)
            XCTAssertTrue(columns.contains { x in rows.contains { y in ink(in: raster, x: x, y: y) } },
                          "Missing \(field.kind.title) in the packed dots")
        }
        let caption = try XCTUnwrap(design.elements.firstIndex { $0.kind == .text })
        design.elements[caption].text = "Tim"
        XCTAssertNotEqual(raster, try InventoryLabelRenderer.renderRaster(design: design, content: content,
                                                                           paper: .small30x14))
        design.elements[caption].text = String(repeating: "W", count: 50)
        XCTAssertThrowsError(try InventoryLabelRenderer.renderRaster(design: design, content: content,
                                                                      paper: .small30x14)) { error in
            XCTAssertEqual(error as? PriceTagArtworkFailure, .doesNotFit("Custom text"))
        }
    }

    func testDetectedRotatedStockUsesOnlyItsPrintableRegionAndTurnsPreviewUpright() throws {
        let product = try NiimbotLabelProduct(code: "880080", width: 40, height: 12, rotation: 270,
            paperType: 1, inputAreas: [.init(x: 2, y: 1, width: 32, height: 10)])
        let paper = try InventoryLabelSize(product: product)
        let sticker = try InventoryLabelRenderer.render(design: .branded(), content: .sample, paper: paper)
        let allowed = product.geometry.printableArea
        let raster = sticker.raster
        let rendered = try pixels(sticker.previewImage)
        XCTAssertTrue(rendered.contains(0))
        for x in 0..<raster.height {
            for y in 0..<raster.width where ink(in: raster, x: x, y: y) {
                guard Double(x) >= allowed.x, Double(x) < allowed.maxX,
                      Double(y) >= allowed.y, Double(y) < allowed.maxY,
                      rendered[(raster.width - 1 - y) * raster.height + raster.height - 1 - x] == 0
                else { return XCTFail("Output at \(x), \(y) is outside the printable area or differs from preview") }
            }
        }
    }

    func testCardFieldsUseTheActualLotAndCollapseRepeatedCollectorCode() throws {
        let card = CardCandidate(identity: .init(game: "Pokémon", productID: "test", printing: "Holofoil",
                                                condition: "Near Mint"),
            name: "Blastoise - 002/130", set: "Base Set 2", number: "002/130", marketPrice: 25,
            confidence: 100, printings: ["Holofoil"])
        var draft = InventoryLabelDraft(savedRowID: UUID(), card: card)
        draft.askingPriceText = "25"
        draft.isBulk = false
        draft.design = .details()
        let actual = try InventoryLabelRenderer.renderRaster(draft)
        XCTAssertEqual(actual, try InventoryLabelRenderer.renderRaster(design: .details(), content: .sample,
                                                                       paper: draft.paperSize))
        draft.askingPriceText = "26"
        XCTAssertNotEqual(actual, try InventoryLabelRenderer.renderRaster(draft))
    }

    func testCustomGradesAndBundlePricesAreResolvedFromEachDraft() throws {
        var tag = CustomPriceTagDraft(priceCents: 2_500, copies: 3, paperSize: .medium40x12)
        tag.design = .graded()
        tag.fields = .sample
        let initial = try InventoryLabelRenderer.renderRaster(tag)
        tag.fields.grade = "PSA 9"
        XCTAssertNotEqual(initial, try InventoryLabelRenderer.renderRaster(tag))
        tag.fields.grade = ""
        XCTAssertNotEqual(initial, try InventoryLabelRenderer.renderRaster(tag))
        var promotion = CustomPriceTagDraft(priceCents: 500, copies: 2, paperSize: .small30x14,
                                             promotionQuantity: 3)
        let builtin = try InventoryLabelRenderer.renderRaster(promotion)
        promotion.design = .deal()
        let designed = try InventoryLabelRenderer.renderRaster(promotion)
        XCTAssertNotEqual(builtin, designed)
        XCTAssertEqual(designed, try InventoryLabelRenderer.renderRaster(design: .deal(),
            content: .init(price: "3 for $5"), paper: promotion.paperSize))
        promotion.promotionQuantity = 4
        XCTAssertNotEqual(designed, try InventoryLabelRenderer.renderRaster(promotion))
    }

    func testWriteInLabelsCannotBeBlankAndAmountsCannotBeTruncated() throws {
        var design = PriceTagDesign.deal()
        design.borderWidth = 0
        XCTAssertThrowsError(try InventoryLabelRenderer.render(design: design, content: .init(price: ""),
                                                                paper: .small30x14)) { error in
            XCTAssertEqual(error as? PriceTagArtworkFailure, .blankTag)
        }
        design.borderWidth = 2
        let empty = try InventoryLabelRenderer.render(design: design, content: .init(price: ""), paper: .small30x14)
        XCTAssertTrue(ink(in: empty.raster, x: 0, y: 48))
        XCTAssertFalse(ink(in: empty.raster, x: 120, y: 48))
        design.elements[0].width = 0.05
        XCTAssertThrowsError(try InventoryLabelRenderer.render(design: design, content: .init(price: "$999999999"),
                                                                paper: .small30x14)) { error in
            XCTAssertEqual(error as? PriceTagArtworkFailure, .doesNotFit("Price"))
        }
    }

    func testFontAndRuleEditsChangeThePrinterBits() throws {
        var design = PriceTagDesign(name: "Shop", elements: [.init(kind: .price), .init(kind: .text)])
        func bits(_ layout: PriceTagDesign) throws -> LabelRaster {
            try InventoryLabelRenderer.renderRaster(design: layout, content: .sample, paper: .medium40x12)
        }
        let original = try bits(design)
        design.elements[0].font = .monospaced
        design.elements[0].fontSize = 23
        design.elements[0].bold = false
        let edited = try bits(design)
        XCTAssertNotEqual(edited, original)
        design.elements.append(.init(kind: .horizontalLine))
        let divided = try bits(design)
        XCTAssertFalse(ink(in: edited, x: 50, y: 48))
        XCTAssertTrue(ink(in: divided, x: 50, y: 48))
    }

    func testDescriptiveNamesMayAbbreviateButGradesMustFitCompletely() throws {
        var content = PriceTagContent.sample
        content.name = String(repeating: "Long card title ", count: 20)
        content.set = String(repeating: "Long set ", count: 20)
        XCTAssertNoThrow(try InventoryLabelRenderer.render(design: .details(), content: content, paper: .small30x14))
        content.grade = String(repeating: "W", count: 45)
        XCTAssertThrowsError(try InventoryLabelRenderer.render(design: .graded(), content: content, paper: .small30x14)) { error in
            XCTAssertEqual(error as? PriceTagArtworkFailure, .doesNotFit("Grade"))
        }
    }
}
