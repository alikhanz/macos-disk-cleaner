import Foundation

/// One arc of the sunburst chart.
public struct SunburstSegment: Sendable, Identifiable {
    public let id: Int
    /// Radians, 0 at 12 o'clock, growing clockwise; `0 ≤ start < end ≤ 2π`.
    public let startAngle: Double
    public let endAngle: Double
    /// 0 is the innermost ring (direct children of the chart's root).
    public let depth: Int
    public let name: String
    public let size: Int64
    /// Nil for aggregated "smaller items" arcs.
    public let path: String?
    /// Set for directories.
    public let node: DirNode?
    /// The folder containing this arc's object.
    public let parent: DirNode
    /// For files: the inode seen during the scan.
    public let fileID: UInt64
    public let isAggregate: Bool
    /// For aggregated arcs: how many items were merged.
    public let aggregateCount: Int
    /// Index of the top-level child this arc belongs to; drives the colour.
    public let colorIndex: Int

    public var isDirectory: Bool { node != nil }
    public var isFile: Bool { node == nil && !isAggregate }
}

/// Computes a sunburst ("ring chart") for a directory: each ring is one level deeper, each arc's
/// angle is proportional to its size. Arcs narrower than `minAngle` are merged per parent.
public struct SunburstLayout: Sendable {
    public let segments: [SunburstSegment]
    public let maxDepth: Int
    public let rootSize: Int64
    private let indicesByDepth: [[Int]]

    public static let fullCircle = 2 * Double.pi

    public init(root: DirNode, maxDepth: Int = 5, minAngle: Double = 0.005) {
        var segments: [SunburstSegment] = []
        let depthLimit = max(1, maxDepth)

        func layout(_ node: DirNode, path: String, start: Double, span: Double, depth: Int, color: Int?) {
            guard node.size > 0, depth < depthLimit, span > 0 else { return }
            let scale = span / Double(node.size)
            var angle = start
            var consumed: Int64 = 0
            var d = 0, f = 0, index = 0
            let dirs = node.subdirs, files = node.files
            while d < dirs.count || f < files.count {
                let takeDir = f >= files.count || (d < dirs.count && dirs[d].size >= files[f].size)
                let size = takeDir ? dirs[d].size : files[f].size
                let arc = Double(size) * scale
                if arc < minAngle { break }
                let colorIndex = color ?? index
                if takeDir {
                    let sub = dirs[d]
                    let subPath = DirNode.join(path, sub.name)
                    segments.append(SunburstSegment(
                        id: segments.count, startAngle: angle, endAngle: angle + arc, depth: depth,
                        name: sub.name, size: size, path: subPath, node: sub, parent: node,
                        fileID: sub.fileID, isAggregate: false, aggregateCount: 0, colorIndex: colorIndex))
                    layout(sub, path: subPath, start: angle, span: arc, depth: depth + 1, color: colorIndex)
                    d += 1
                } else {
                    let file = files[f]
                    segments.append(SunburstSegment(
                        id: segments.count, startAngle: angle, endAngle: angle + arc, depth: depth,
                        name: file.name, size: size, path: DirNode.join(path, file.name), node: nil,
                        parent: node, fileID: file.fileID, isAggregate: false, aggregateCount: 0,
                        colorIndex: colorIndex))
                    f += 1
                }
                angle += arc
                consumed += size
                index += 1
            }
            let restCount = (dirs.count - d) + (files.count - f)
            let restArc = start + span - angle
            if restCount > 0, restArc >= minAngle / 2 {
                segments.append(SunburstSegment(
                    id: segments.count, startAngle: angle, endAngle: start + span, depth: depth,
                    name: "", size: node.size - consumed, path: nil, node: nil, parent: node, fileID: 0,
                    isAggregate: true, aggregateCount: restCount, colorIndex: color ?? index))
            }
        }

        layout(root, path: root.path, start: 0, span: Self.fullCircle, depth: 0, color: nil)

        var byDepth = Array(repeating: [Int](), count: depthLimit)
        for segment in segments {
            byDepth[segment.depth].append(segment.id)
        }
        self.segments = segments
        self.maxDepth = depthLimit
        self.rootSize = root.size
        self.indicesByDepth = byDepth
    }

    /// The arc at a given ring and angle (radians, 0 at 12 o'clock, clockwise).
    public func segment(depth: Int, angle: Double) -> SunburstSegment? {
        guard depth >= 0, depth < indicesByDepth.count else { return nil }
        let ids = indicesByDepth[depth]
        // Arcs within a ring are emitted in increasing angle order.
        var low = 0, high = ids.count - 1
        while low <= high {
            let mid = (low + high) / 2
            let segment = segments[ids[mid]]
            if angle < segment.startAngle {
                high = mid - 1
            } else if angle >= segment.endAngle {
                low = mid + 1
            } else {
                return segment
            }
        }
        return nil
    }
}
