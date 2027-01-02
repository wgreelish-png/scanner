import SwiftUI
import ImageIO
import CoreFoundation

/// Accept only a convex pixel quad in an explicit image coordinate space.
/// A bad outline never invalidates the card itself or changes the source order.
struct BinderOutline: Equatable, Sendable {
    let points: [CGPoint]
    let aspect: Double

    static func parse(points raw: Any?, width: Any?, height: Any?) -> Self? {
        func number(_ raw: Any?) -> Double? {
            guard let value = raw as? NSNumber, CFGetTypeID(value) != CFBooleanGetTypeID(),
                  value.doubleValue.isFinite else { return nil }
            return value.doubleValue
        }
        guard let w = number(width), let h = number(height), (16...16384).contains(w),
              (16...16384).contains(h), w.rounded() == w, h.rounded() == h,
              let pairs = raw as? [Any], pairs.count == 4 else { return nil }
        var vertices: [CGPoint] = []
        for pair in pairs {
            guard let xy = pair as? [Any], xy.count == 2, let x = number(xy[0]), let y = number(xy[1]),
                  (0...w).contains(x), (0...h).contains(y) else { return nil }
            vertices.append(CGPoint(x: x / w, y: y / h))
        }
        // Reject unit-space coordinates even if the response also declares pixel dimensions.
        guard vertices.contains(where: { $0.x * CGFloat(w) > 1 }),
              vertices.contains(where: { $0.y * CGFloat(h) > 1 }) else { return nil }
        var turns: [CGFloat] = []
        for i in 0..<4 {
            let a = vertices[i], b = vertices[(i + 1) % 4], c = vertices[(i + 2) % 4]
            turns.append((b.x - a.x) * (c.y - b.y) - (b.y - a.y) * (c.x - b.x))
        }
        guard turns.allSatisfy({ $0 > 0.0001 }) || turns.allSatisfy({ $0 < -0.0001 }),
              abs(turns[0] + turns[2]) > 0.002 else { return nil }
        return Self(points: vertices, aspect: w / h)
    }

    func fits(aspectRatio: Double) -> Bool { abs(aspect / aspectRatio - 1) <= 0.02 }

    static func imageAspect(_ data: Data) -> Double? {
        guard data.starts(with: [0xff, 0xd8]), data.count <= 15_000_000,
              let source = CGImageSourceCreateWithData(data as CFData, nil),
              CGImageSourceGetCount(source) == 1, CGImageSourceGetStatusAtIndex(source, 0) == .statusComplete,
              let info = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
              let width = info[kCGImagePropertyPixelWidth] as? Int, (1...2048).contains(width),
              let height = info[kCGImagePropertyPixelHeight] as? Int, (1...2048).contains(height),
              (info[kCGImagePropertyOrientation] as? Int ?? 1) == 1 else { return nil }
        return Double(width) / Double(height)
    }
}

/// Only the current page holds a full image. Saved rows never contain it.
struct BinderReviewPage {
    struct Pocket: Identifiable {
        enum State { case pending, added, skipped }
        let id: UUID
        var index: Int
        var name: String
        let outline: BinderOutline?
        var check: Bool
        var state = State.pending
        // Existing local recognition crops only. Hosted results share one page
        // photo and must never display that entire page as each pocket.
        var thumbnail: Data? = nil
    }
    let image: UIImage?
    private(set) var pockets: [Pocket]

    init(reviews: [ScanResult], preview: Data?) {
        let aspect = preview.flatMap(BinderOutline.imageAspect)
        image = aspect == nil ? nil : preview.flatMap { UIImage(data: $0) }
        pockets = reviews.enumerated().map { offset, card in
            let outline = card.binderOutline.flatMap { outline in
                aspect.map { outline.fits(aspectRatio: $0) } == true ? outline : nil
            }
            return Pocket(id: card.id, index: card.binderPosition?.slot ?? (offset + 1), name: card.candidates.first?.name ?? "Card",
                          outline: outline, check: card.needsVariantReview || !card.accepted,
                          thumbnail: card.hostedBinderPageImage ? nil : card.capturedImageData)
        }
    }

    init(lookup detections: [NSPDetection], preview: Data) {
        let aspect = BinderOutline.imageAspect(preview)
        image = aspect == nil ? nil : UIImage(data: preview)
        pockets = detections.enumerated().map { offset, detection in
            let outline = detection.outline.flatMap { outline in
                aspect.map { outline.fits(aspectRatio: $0) } == true ? outline : nil
            }
            return Pocket(id: detection.id, index: offset + 1, name: detection.matches.first?.name ?? "Card",
                          outline: outline, check: detection.needsVariantReview || !detection.accepted)
        }
    }

    var occupiedNames: [Int: String] {
        Dictionary(uniqueKeysWithValues: pockets.filter { $0.state != .skipped }.map { ($0.index, $0.name) })
    }

    mutating func insert(_ placement: BinderPlacement, rowID: UUID, name: String) {
        pockets.removeAll { $0.index == placement.firstFree && $0.state == .skipped }
        for i in pockets.indices { pockets[i].index = placement.shifted(pockets[i].index) }
        pockets.append(Pocket(id: rowID, index: placement.position.slot, name: name, outline: nil, check: false, state: .added))
        pockets.sort { $0.index < $1.index }
    }

    mutating func update(_ id: UUID, name: String?, check: Bool) {
        guard let i = pockets.firstIndex(where: { $0.id == id }) else { return }
        if let name { pockets[i].name = name }
        pockets[i].check = check
    }

    mutating func complete(_ id: UUID, as state: Pocket.State, name: String? = nil) {
        guard let i = pockets.firstIndex(where: { $0.id == id }) else { return }
        pockets[i].state = state
        update(id, name: name, check: false)
    }
}

private struct PocketShape: Shape {
    let shape: BinderOutline

    func path(in rect: CGRect) -> Path {
        var path = Path()
        for (i, point) in shape.points.enumerated() {
            let p = CGPoint(x: rect.minX + point.x * rect.width, y: rect.minY + point.y * rect.height)
            if i == 0 { path.move(to: p) } else { path.addLine(to: p) }
        }
        path.closeSubpath()
        return path
    }
}

struct BinderPageNavigator: View {
    let page: BinderReviewPage
    let active: UUID
    var compact = false
    let select: (UUID) -> Void
    @State private var expanded = false

    var body: some View {
        VStack(alignment: .leading, spacing: 5) {
            if compact, page.image != nil {
                Button {
                    expanded.toggle()
                } label: {
                    Label(expanded ? "Hide full page" : "Show full page", systemImage: "rectangle.grid.3x2")
                        .font(.subheadline.weight(.medium)).frame(minHeight: 44)
                }
                .accessibilityIdentifier("scanReview.fullPage")
            }
            if let image = page.image, !compact || expanded {
                Image(uiImage: image).resizable().scaledToFit()
                    .accessibilityLabel("Captured binder card page")
                    .accessibilityIdentifier(compact ? "scanReview.binderFullPage" : "scanReview.binderCapturedCard")
                    .overlay {
                        GeometryReader { proxy in
                            ForEach(page.pockets) { pocket in
                                if let outline = pocket.outline {
                                    overlay(pocket, outline: outline, size: proxy.size)
                                }
                            }
                        }
                    }
                    .clipShape(RoundedRectangle(cornerRadius: 8))
                    .frame(maxWidth: .infinity, maxHeight: 226)
            }
            ScrollViewReader { proxy in
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 4) {
                        ForEach(page.pockets) { pocket in
                            Button { select(pocket.id) } label: {
                                if compact {
                                    pocketTile(pocket)
                                } else {
                                    badge(pocket).frame(minWidth: 44, minHeight: 44).contentShape(Rectangle())
                                }
                            }.buttonStyle(.plain)
                                .disabled(pocket.state != .pending || active == pocket.id)
                                .accessibilityLabel(label(pocket))
                                .accessibilityIdentifier("scanReview.pocket.\(pocket.index)")
                                .accessibilityAddTraits(pocket.id == active ? .isSelected : [])
                                .id(pocket.id)
                        }
                    }
                }
                .onChange(of: active, initial: true) { _, id in proxy.scrollTo(id, anchor: .center) }
            }
        }
    }

    private func pocketTile(_ pocket: BinderReviewPage.Pocket) -> some View {
        let selected = pocket.id == active
        let status = switch pocket.state {
        case .added: "Added"
        case .skipped: "Skipped"
        case .pending: selected ? "Selected" : (pocket.check ? "Check" : "To review")
        }
        return VStack(spacing: 4) {
            HStack(spacing: 4) {
                if let crop = pocket.thumbnail, let image = UIImage(data: crop) {
                    Image(uiImage: image).resizable().scaledToFit().frame(width: 27, height: 38)
                        .clipShape(RoundedRectangle(cornerRadius: 3)).accessibilityHidden(true)
                }
                badge(pocket)
            }
            Text(status).font(.caption.weight(.semibold)).fixedSize()
        }
        .padding(6).frame(minWidth: 74, minHeight: 60)
        .background(selected ? Color.accentColor.opacity(0.12) : Color.secondary.opacity(0.08),
                    in: RoundedRectangle(cornerRadius: 12))
        .overlay { if selected { RoundedRectangle(cornerRadius: 12).strokeBorder(Color.accentColor, lineWidth: 2) } }
        .contentShape(Rectangle())
    }

    private func label(_ pocket: BinderReviewPage.Pocket) -> String {
        let status = switch pocket.state {
        case .pending: pocket.check ? "Check variant" : "To review"
        case .added: "Added"
        case .skipped: "Skipped"
        }
        return "Card \(pocket.index), \(pocket.name), \(status)"
    }

    private func badge(_ pocket: BinderReviewPage.Pocket) -> some View {
        HStack(spacing: 2) {
            if pocket.state == .added { Image(systemName: "checkmark") }
            else if pocket.state == .skipped { Image(systemName: "minus") }
            else if pocket.check { Image(systemName: "exclamationmark") }
            Text("\(pocket.index)").monospacedDigit()
        }
        .font(.caption.bold()).fixedSize()
        .padding(.horizontal, 6).padding(.vertical, 3)
        .foregroundStyle(pocket.id == active ? Color.black : .white)
        .background(pocket.id == active ? Color.white : Color.black.opacity(0.8), in: Capsule())
        .overlay { Capsule().stroke(color(pocket), lineWidth: 2) }
    }

    private func color(_ pocket: BinderReviewPage.Pocket) -> Color {
        if pocket.state == .added { return .green }
        if pocket.state == .skipped { return .gray }
        if pocket.check { return .orange }
        return .cyan
    }

    private func overlay(_ pocket: BinderReviewPage.Pocket, outline: BinderOutline, size: CGSize) -> some View {
        let current = active == pocket.id
        let shape = PocketShape(shape: outline)
        let center = outline.points.reduce(CGPoint.zero) { CGPoint(x: $0.x + $1.x / 4, y: $0.y + $1.y / 4) }
        return Button { select(pocket.id) } label: {
            ZStack {
                shape.fill(Color.black.opacity(pocket.state == .pending ? 0.001 : 0.50))
                shape.stroke(current ? Color.white : color(pocket),
                             style: StrokeStyle(lineWidth: current ? 3 : 1.5, dash: pocket.check && !current ? [5, 3] : []))
                badge(pocket).dynamicTypeSize(...DynamicTypeSize.large)
                    .position(x: center.x * size.width, y: center.y * size.height)
            }.contentShape(shape)
        }.buttonStyle(.plain)
            .allowsHitTesting(!current && pocket.state == .pending)
            .accessibilityHidden(true) // The numbered buttons provide the same actions with larger targets.
    }
}
