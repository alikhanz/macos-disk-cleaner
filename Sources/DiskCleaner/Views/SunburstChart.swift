import DiskCleanerCore
import SwiftUI

/// Maps the sunburst's rings onto a square area.
struct RingGeometry {
    let center: CGPoint
    let outerRadius: CGFloat
    let innerRadius: CGFloat
    let ringWidth: CGFloat
    let maxDepth: Int

    init(size: CGSize, maxDepth: Int) {
        center = CGPoint(x: size.width / 2, y: size.height / 2)
        outerRadius = max(20, min(size.width, size.height) / 2 - 2)
        innerRadius = outerRadius * 0.27
        self.maxDepth = max(1, maxDepth)
        ringWidth = (outerRadius - innerRadius) / CGFloat(self.maxDepth)
    }

    enum Hit {
        case center
        case ring(depth: Int, angle: Double)
        case outside
    }

    func hit(_ point: CGPoint) -> Hit {
        let dx = Double(point.x - center.x), dy = Double(point.y - center.y)
        let distance = (dx * dx + dy * dy).squareRoot()
        if distance <= Double(innerRadius) { return .center }
        let depth = Int((distance - Double(innerRadius)) / Double(ringWidth))
        guard depth < maxDepth else { return .outside }
        // 0 at 12 o'clock, clockwise (y grows downwards).
        var angle = atan2(dx, -dy)
        if angle < 0 { angle += 2 * .pi }
        return .ring(depth: depth, angle: angle)
    }

    func path(for segment: SunburstSegment) -> Path {
        let inner = innerRadius + CGFloat(segment.depth) * ringWidth
        let outer = inner + ringWidth
        let start = segment.startAngle - .pi / 2
        let delta = segment.endAngle - segment.startAngle
        var path = Path()
        if delta >= 2 * .pi - 1e-9 {
            // A full ring: two circles (filled even-odd), so no seam is drawn at 12 o'clock.
            path.addEllipse(in: CGRect(x: center.x - outer, y: center.y - outer, width: outer * 2, height: outer * 2))
            path.addEllipse(in: CGRect(x: center.x - inner, y: center.y - inner, width: inner * 2, height: inner * 2))
            return path
        }
        path.addRelativeArc(center: center, radius: outer, startAngle: .radians(start), delta: .radians(delta))
        path.addRelativeArc(center: center, radius: inner, startAngle: .radians(start + delta), delta: .radians(-delta))
        path.closeSubpath()
        return path
    }

    var centerCircle: Path {
        Path(ellipseIn: CGRect(x: center.x - innerRadius, y: center.y - innerRadius,
                               width: innerRadius * 2, height: innerRadius * 2))
    }
}

struct SunburstChart: View {
    @Environment(AppModel.self) private var model
    @State private var hoveredID: Int?
    @State private var hoveringCenter = false

    var body: some View {
        if let layout = model.sunburst, let current = model.current {
            VStack(spacing: 8) {
                GeometryReader { proxy in
                    let ring = RingGeometry(size: proxy.size, maxDepth: layout.maxDepth)
                    let hovered = hoveredID.flatMap { id in id < layout.segments.count ? layout.segments[id] : nil }
                    ZStack {
                        SunburstCanvas(layout: layout, layoutID: model.sunburstID, selection: model.selection)
                            .equatable()

                        Canvas { context, size in
                            let ring = RingGeometry(size: size, maxDepth: layout.maxDepth)
                            if let hovered {
                                let path = ring.path(for: hovered)
                                context.fill(path, with: .color(.white.opacity(0.28)), style: FillStyle(eoFill: true))
                                context.stroke(path, with: .color(.primary.opacity(0.8)), lineWidth: 1.5)
                            } else if hoveringCenter, current.parent != nil {
                                context.fill(ring.centerCircle, with: .color(.primary.opacity(0.08)))
                            }
                        }
                        .allowsHitTesting(false)

                        CenterLabel(summary: .init(current), hovered: hovered, hoveringCenter: hoveringCenter)
                            .frame(width: ring.innerRadius * 1.7)
                            .position(ring.center)
                            .allowsHitTesting(false)
                    }
                    .contentShape(Rectangle())
                    .onContinuousHover(coordinateSpace: .local) { phase in
                        switch phase {
                        case .active(let point):
                            switch ring.hit(point) {
                            case .center:
                                hoveredID = nil
                                hoveringCenter = true
                            case .ring(let depth, let angle):
                                hoveredID = layout.segment(depth: depth, angle: angle)?.id
                                hoveringCenter = false
                            case .outside:
                                hoveredID = nil
                                hoveringCenter = false
                            }
                        case .ended:
                            hoveredID = nil
                            hoveringCenter = false
                        }
                    }
                    .onTapGesture(coordinateSpace: .local) { point in
                        switch ring.hit(point) {
                        case .center:
                            model.goUp()
                        case .ring(let depth, let angle):
                            guard let segment = layout.segment(depth: depth, angle: angle) else { return }
                            if let node = segment.node {
                                model.navigate(to: node)
                            } else if !segment.isAggregate {
                                model.select(file: segment.name, in: segment.parent)
                            }
                        case .outside:
                            break
                        }
                        hoveredID = nil
                    }
                    .pointerStyle(isClickable(hovered) ? .link : nil)
                }
                .aspectRatio(1, contentMode: .fit)
                .frame(maxWidth: .infinity, maxHeight: .infinity)

                Text("Сектор — открыть папку или выделить файл · центр — на уровень вверх")
                    .font(.caption)
                    .foregroundStyle(.tertiary)
            }
            .padding(16)
            .onChange(of: model.sunburstID) {
                hoveredID = nil
            }
        } else {
            ContentUnavailableView("Нет данных", systemImage: "chart.pie")
        }
    }

    private func isClickable(_ segment: SunburstSegment?) -> Bool {
        if let segment { return !segment.isAggregate }
        return hoveringCenter && model.canGoUp
    }
}

/// The static part of the chart. Equatable so that hovering never redraws thousands of arcs.
private struct SunburstCanvas: View, Equatable {
    let layout: SunburstLayout
    let layoutID: Int
    let selection: Set<EntryID>

    nonisolated static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.layoutID == rhs.layoutID && lhs.selection == rhs.selection
    }

    var body: some View {
        Canvas { context, size in
            let ring = RingGeometry(size: size, maxDepth: layout.maxDepth)
            let separator = Color(nsColor: .windowBackgroundColor)
            context.fill(ring.centerCircle, with: .color(.primary.opacity(0.04)))
            for segment in layout.segments {
                let path = ring.path(for: segment)
                let color = segment.isAggregate
                    ? Palette.aggregate
                    : Palette.color(index: segment.colorIndex, depth: segment.depth, isFile: segment.isFile)
                context.fill(path, with: .color(color), style: FillStyle(eoFill: true))
                context.stroke(path, with: .color(separator), lineWidth: 0.7)
            }
            if !selection.isEmpty {
                for segment in layout.segments {
                    guard let path = segment.path, selection.contains(EntryID(path)) else { continue }
                    context.stroke(ring.path(for: segment), with: .color(.primary), lineWidth: 2.5)
                }
            }
        }
    }
}

/// Plain values (not the tree node) so SwiftUI notices when sizes change after a deletion.
private struct FolderSummary: Equatable {
    let name: String
    let size: Int64
    let fileCount: Int
    let parentName: String?

    init(_ node: DirNode) {
        name = node.displayName
        size = node.size
        fileCount = node.fileCount
        parentName = node.parent?.displayName
    }
}

private struct CenterLabel: View {
    let summary: FolderSummary
    let hovered: SunburstSegment?
    let hoveringCenter: Bool

    var body: some View {
        VStack(spacing: 3) {
            if let hovered {
                Text(hovered.isAggregate
                     ? Format.plural(hovered.aggregateCount, "мелкий объект", "мелких объекта", "мелких объектов")
                     : hovered.name)
                    .font(.headline)
                Text(Format.bytes(hovered.size))
                    .font(.title3.weight(.semibold).monospacedDigit())
                    .lineLimit(1)
                Text(Format.percent(Double(hovered.size) / Double(max(summary.size, 1))) + " от папки")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                if let node = hovered.node {
                    Text(Format.plural(node.fileCount, "файл", "файла", "файлов"))
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            } else if hoveringCenter, let parentName = summary.parentName {
                Image(systemName: "arrow.up.circle.fill")
                    .font(.title2)
                    .foregroundStyle(.tint)
                Text("Наверх")
                    .font(.headline)
                Text(parentName)
                    .font(.caption)
                    .foregroundStyle(.secondary)
            } else {
                Text(summary.name)
                    .font(.headline)
                Text(Format.bytes(summary.size))
                    .font(.title3.weight(.semibold).monospacedDigit())
                    .lineLimit(1)
                Text(Format.plural(summary.fileCount, "файл", "файла", "файлов"))
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        }
        .lineLimit(2)
        .truncationMode(.middle)
        .multilineTextAlignment(.center)
        .minimumScaleFactor(0.6)
    }
}
