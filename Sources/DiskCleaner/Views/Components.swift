import AppKit
import DiskCleanerCore
import SwiftUI
import UniformTypeIdentifiers

/// Colours shared by the chart and the table.
enum Palette {
    private static let hues: [Double] = [0.58, 0.08, 0.36, 0.95, 0.74, 0.14, 0.49, 0.86, 0.02, 0.66]

    static func hue(_ index: Int) -> Double { hues[((index % hues.count) + hues.count) % hues.count] }

    static func color(index: Int, depth: Int, isFile: Bool) -> Color {
        let depthStep = Double(min(depth, 6))
        let saturation = (isFile ? 0.32 : 0.68) - depthStep * 0.06
        let brightness = (isFile ? 0.80 : 0.86) + depthStep * 0.025
        return Color(hue: hue(index), saturation: max(0.12, saturation), brightness: min(1, brightness))
    }

    static let aggregate = Color.gray.opacity(0.35)
}

@MainActor
enum Icons {
    private static let cache = NSCache<NSString, NSImage>()
    private static let folder = NSWorkspace.shared.icon(for: .folder)

    static func icon(for entry: Entry) -> NSImage {
        if entry.isDirectory {
            // Plain folders share one icon; bundles (.app, .photoslibrary…) get their real one.
            guard !(entry.name as NSString).pathExtension.isEmpty else { return folder }
            return cached(entry.path) { NSWorkspace.shared.icon(forFile: entry.path) }
        }
        let ext = (entry.name as NSString).pathExtension.lowercased()
        return cached("ext:" + ext) {
            NSWorkspace.shared.icon(for: UTType(filenameExtension: ext) ?? .data)
        }
    }

    private static func cached(_ key: String, make: () -> NSImage) -> NSImage {
        if let image = cache.object(forKey: key as NSString) { return image }
        let image = make()
        cache.setObject(image, forKey: key as NSString)
        return image
    }
}

struct EntryIcon: View {
    let entry: Entry

    var body: some View {
        Image(nsImage: Icons.icon(for: entry))
            .resizable()
            .interpolation(.high)
            .frame(width: 18, height: 18)
    }
}

/// Horizontal bar showing a fraction, used for "share of folder" and disk usage.
struct ShareBar: View {
    let fraction: Double
    var color: Color = .accentColor
    var height: CGFloat = 6

    var body: some View {
        GeometryReader { proxy in
            ZStack(alignment: .leading) {
                Capsule().fill(.quaternary)
                Capsule()
                    .fill(color)
                    .frame(width: max(fraction > 0 ? 2 : 0, proxy.size.width * min(1, max(0, fraction))))
            }
        }
        .frame(height: height)
    }
}

/// Disk usage: scanned data, data the scan could not see, free space.
struct VolumeUsageBar: View {
    let volume: VolumeInfo
    let scanned: Int64

    var body: some View {
        let total = Double(max(volume.totalCapacity, 1))
        let scannedPart = min(Double(scanned), Double(volume.usedCapacity))
        let other = max(0, Double(volume.usedCapacity) - scannedPart)
        GeometryReader { proxy in
            HStack(spacing: 1) {
                Rectangle().fill(Color.accentColor)
                    .frame(width: proxy.size.width * scannedPart / total)
                Rectangle().fill(Color.gray.opacity(0.55))
                    .frame(width: proxy.size.width * other / total)
                Rectangle().fill(.quaternary)
            }
            .clipShape(RoundedRectangle(cornerRadius: 3))
        }
        .frame(height: 8)
    }
}

struct LegendDot: View {
    let color: Color
    let label: String

    var body: some View {
        HStack(spacing: 5) {
            Circle().fill(color).frame(width: 8, height: 8)
            Text(label)
        }
    }
}

extension VolumeInfo {
    var symbolName: String {
        if isRoot || isInternal { return "internaldrive.fill" }
        return isEjectable ? "externaldrive.fill" : "externaldrive"
    }

    var usageColor: Color {
        usedFraction > 0.9 ? .red : (usedFraction > 0.75 ? .orange : .accentColor)
    }
}
