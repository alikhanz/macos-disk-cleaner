import Foundation

public struct VolumeInfo: Identifiable, Hashable, Sendable {
    public let path: String
    public let name: String
    public let totalCapacity: Int64
    public let availableCapacity: Int64
    public let isRoot: Bool
    public let isInternal: Bool
    public let isEjectable: Bool

    public var id: String { path }
    public var usedCapacity: Int64 { max(0, totalCapacity - availableCapacity) }
    public var usedFraction: Double {
        totalCapacity > 0 ? Double(usedCapacity) / Double(totalCapacity) : 0
    }

    public init(path: String, name: String, totalCapacity: Int64, availableCapacity: Int64,
                isRoot: Bool, isInternal: Bool, isEjectable: Bool) {
        self.path = path
        self.name = name
        self.totalCapacity = totalCapacity
        self.availableCapacity = availableCapacity
        self.isRoot = isRoot
        self.isInternal = isInternal
        self.isEjectable = isEjectable
    }
}

public enum Volumes {
    private static let keys: [URLResourceKey] = [
        .volumeNameKey, .volumeLocalizedNameKey, .volumeTotalCapacityKey, .volumeAvailableCapacityKey,
        .volumeAvailableCapacityForImportantUsageKey, .volumeIsRootFileSystemKey, .volumeIsInternalKey,
        .volumeIsEjectableKey, .volumeIsLocalKey, .volumeIsBrowsableKey,
    ]

    /// Local, browsable volumes, startup disk first.
    public static func mounted() -> [VolumeInfo] {
        let urls = FileManager.default.mountedVolumeURLs(includingResourceValuesForKeys: keys,
                                                         options: [.skipHiddenVolumes]) ?? []
        let volumes = urls.compactMap { info(for: $0) }
            .filter { !$0.path.hasPrefix("/System/Volumes/") }
        return volumes.sorted { lhs, rhs in
            if lhs.isRoot != rhs.isRoot { return lhs.isRoot }
            return lhs.name.localizedStandardCompare(rhs.name) == .orderedAscending
        }
    }

    public static func info(for url: URL) -> VolumeInfo? {
        guard let values = try? url.resourceValues(forKeys: Set(keys)) else { return nil }
        if values.volumeIsLocal == false || values.volumeIsBrowsable == false { return nil }
        guard let total = values.volumeTotalCapacity, total > 0 else { return nil }
        let available = values.volumeAvailableCapacityForImportantUsage
            ?? values.volumeAvailableCapacity.map(Int64.init) ?? 0
        return VolumeInfo(
            path: url.path,
            name: values.volumeLocalizedName ?? values.volumeName ?? url.lastPathComponent,
            totalCapacity: Int64(total),
            availableCapacity: available,
            isRoot: values.volumeIsRootFileSystem ?? (url.path == "/"),
            isInternal: values.volumeIsInternal ?? false,
            isEjectable: values.volumeIsEjectable ?? false
        )
    }

    /// The volume a path lives on, if it is one of the mounted volumes.
    public static func volume(containing path: String, in volumes: [VolumeInfo]) -> VolumeInfo? {
        volumes
            .filter { v in v.path == "/" || path == v.path || path.hasPrefix(v.path + "/") }
            .max { $0.path.count < $1.path.count }
    }
}
