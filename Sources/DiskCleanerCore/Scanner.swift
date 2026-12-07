import Darwin
import Foundation

public struct ScanOptions: Sendable {
    /// Do not descend into other mounted file systems (external disks, /dev, autofs, …).
    public var skipMountPoints = true
    /// Mount points that are traversed even when `skipMountPoints` is on.
    public var mountPointExceptions: Set<String> = []
    /// Absolute directory paths that are never entered.
    public var excludedPaths: Set<String> = []
    public var threadCount = ScanOptions.defaultThreadCount

    public init() {}

    public static var defaultThreadCount: Int {
        max(4, min(16, ProcessInfo.processInfo.activeProcessorCount))
    }

    /// Options that give a complete, non-overlapping picture of the given root.
    ///
    /// On modern macOS the startup disk is a sealed system volume plus a data volume mounted at
    /// /System/Volumes/Data. Most of the data volume is visible through "firmlinks" (/Users,
    /// /Applications, /Library, …), so when scanning "/" we enter the data volume as well but skip
    /// its firmlinked subtrees: everything is counted exactly once and keeps its familiar path.
    public static func forRoot(_ rootPath: String) -> ScanOptions {
        var options = ScanOptions()
        options.excludedPaths = ["/.nofollow", "/.resolve", "/.vol", "/dev"]
        if rootPath == "/" {
            let dataRoot = "/System/Volumes/Data"
            if FileManager.default.fileExists(atPath: dataRoot) {
                options.mountPointExceptions.insert(dataRoot)
                for target in Firmlinks.targets() {
                    options.excludedPaths.insert(dataRoot + "/" + target)
                }
            }
        }
        return options
    }
}

enum Firmlinks {
    static let fallback = [
        "AppleInternal", "Applications", "Library", "System/Library/Caches", "System/Library/Assets",
        "System/Library/PreinstalledAssets", "System/Library/AssetsV2",
        "System/Library/PreinstalledAssetsV2",
        "System/Library/CoreServices/CoreTypes.bundle/Contents/Library", "System/Library/Speech",
        "Users", "Volumes", "cores", "opt", "pkg", "private", "usr/local", "usr/libexec/cups",
        "usr/share/snmp",
    ]

    /// Firmlink targets relative to the data volume root, from /usr/share/firmlinks.
    static func targets() -> [String] {
        guard let text = try? String(contentsOfFile: "/usr/share/firmlinks", encoding: .utf8) else {
            return fallback
        }
        let parsed = text.split(separator: "\n").compactMap { line -> String? in
            let columns = line.split(separator: "\t")
            guard columns.count >= 2 else { return nil }
            return columns[1].trimmingCharacters(in: .whitespaces)
        }
        return parsed.isEmpty ? fallback : parsed
    }
}

public struct ScanProgress: Sendable, Equatable {
    public var files = 0
    public var directories = 0
    public var bytes: Int64 = 0
    public var unreadable = 0
    public var currentPath = ""

    public init() {}
}

public struct ScanResult: Sendable {
    public let root: DirNode
    public let progress: ScanProgress
    public let duration: TimeInterval
    public let cancelled: Bool
}

public enum ScanError: LocalizedError {
    case notADirectory(String)
    case cannotOpen(String, Int32)

    public var errorDescription: String? {
        switch self {
        case .notADirectory(let path):
            return "«\(path)» не является папкой."
        case .cannotOpen(let path, let code):
            return "Не удалось открыть «\(path)»: \(String(cString: strerror(code)))."
        }
    }
}

/// Parallel directory scanner built on `getattrlistbulk(2)`, which returns names, types and
/// allocated sizes for a whole directory in a few system calls.
public final class DiskScanner: @unchecked Sendable {
    public let rootPath: String
    public let options: ScanOptions

    private struct WorkItem {
        let path: String
        let node: DirNode
    }

    private let lock = NSCondition()
    private var pending: [WorkItem] = []
    private var active = 0
    private var isCancelled = false
    private var stats = ScanProgress()

    private let hardLinkLock = NSLock()
    private var seenHardLinks = Set<UInt64>()

    /// - Parameter resolvingSymlinks: resolve the root to its real path (for a new scan). Pass false
    ///   to rescan a folder of an existing tree at exactly its path; the scan then fails if that
    ///   path now contains a symbolic link.
    public init(rootPath: String, options: ScanOptions? = nil, resolvingSymlinks: Bool = true) {
        let path = resolvingSymlinks ? DiskScanner.canonicalPath(rootPath) : rootPath
        self.rootPath = path
        self.options = options ?? .forRoot(path)
    }

    /// The real path of a directory: symlinks resolved, no "." or "..", "/private" kept.
    /// Every path in the tree is built from it, so none of them goes through a symlink.
    public static func canonicalPath(_ path: String) -> String {
        let expanded = (path as NSString).expandingTildeInPath
        guard let resolved = realpath(expanded, nil) else {
            let standardized = (expanded as NSString).standardizingPath
            return standardized.isEmpty ? "/" : standardized
        }
        defer { free(resolved) }
        return String(cString: resolved)
    }

    public var progress: ScanProgress {
        lock.withLock { stats }
    }

    public func cancel() {
        lock.lock()
        isCancelled = true
        lock.broadcast()
        lock.unlock()
    }

    public func run() async throws -> ScanResult {
        var info = stat()
        // No symlink anywhere in the root path: every path in the tree is then a real path.
        let rootFD = open(rootPath, O_RDONLY | O_NOFOLLOW_ANY | O_CLOEXEC)
        if rootFD < 0 { throw ScanError.cannotOpen(rootPath, errno) }
        defer { close(rootFD) }
        if fstat(rootFD, &info) != 0 { throw ScanError.cannotOpen(rootPath, errno) }
        guard (info.st_mode & S_IFMT) == S_IFDIR else { throw ScanError.notADirectory(rootPath) }

        let start = Date()
        let root = DirNode(name: rootPath, fileID: UInt64(info.st_ino), birthTime: FileRemover.birthTime(of: info))
        root.devices = [info.st_dev]
        root.hasPersistentIDs = DiskScanner.volumeHasPersistentIDs(rootPath)
        for exception in options.mountPointExceptions {
            var other = stat()
            if stat(exception, &other) == 0 { root.devices.insert(other.st_dev) }
        }
        enqueueRoot(root)

        let threadCount = max(1, options.threadCount)
        let cancelled = await withCheckedContinuation { (continuation: CheckedContinuation<Bool, Never>) in
            let group = DispatchGroup()
            for i in 0..<threadCount {
                group.enter()
                let thread = Thread { [self] in
                    workerLoop()
                    group.leave()
                }
                thread.name = "DiskScanner.\(i)"
                thread.qualityOfService = .userInitiated
                thread.stackSize = 1 << 20
                thread.start()
            }
            // Aggregation runs here, off the caller's actor, so a big tree never blocks the UI.
            group.notify(queue: .global(qos: .userInitiated)) { [self] in
                let cancelled = wasCancelled
                if !cancelled {
                    root.finalizeTree()
                }
                continuation.resume(returning: cancelled)
            }
        }
        return ScanResult(root: root, progress: progress, duration: Date().timeIntervalSince(start),
                          cancelled: cancelled)
    }

    // MARK: - Work queue

    private func enqueueRoot(_ root: DirNode) {
        lock.withLock {
            pending = [WorkItem(path: rootPath, node: root)]
        }
    }

    private var wasCancelled: Bool {
        lock.withLock { isCancelled }
    }

    private func next() -> WorkItem? {
        lock.lock()
        defer { lock.unlock() }
        while pending.isEmpty && active > 0 && !isCancelled {
            lock.wait()
        }
        if isCancelled || pending.isEmpty {
            lock.broadcast()
            return nil
        }
        active += 1
        // LIFO keeps the traversal depth-first, which bounds the queue size.
        return pending.removeLast()
    }

    private func finish(_ item: WorkItem, children: [WorkItem], local: ScanProgress) {
        lock.lock()
        pending.append(contentsOf: children)
        active -= 1
        stats.files += local.files
        stats.directories += local.directories
        stats.bytes += local.bytes
        stats.unreadable += local.unreadable
        stats.currentPath = item.path
        if !children.isEmpty || active == 0 {
            lock.broadcast()
        }
        lock.unlock()
    }

    private func workerLoop() {
        let bufferSize = 256 * 1024
        let buffer = UnsafeMutableRawPointer.allocate(byteCount: bufferSize, alignment: 16)
        defer { buffer.deallocate() }
        while let item = next() {
            var local = ScanProgress()
            let children = scan(item, buffer: buffer, bufferSize: bufferSize, stats: &local)
            finish(item, children: children, local: local)
        }
    }

    // MARK: - Reading one directory

    private static let attributes: attrlist = {
        var list = attrlist()
        list.bitmapcount = u_short(ATTR_BIT_MAP_COUNT)
        list.commonattr = attrgroup_t(ATTR_CMN_RETURNED_ATTRS) | attrgroup_t(ATTR_CMN_ERROR)
            | attrgroup_t(ATTR_CMN_NAME) | attrgroup_t(ATTR_CMN_OBJTYPE) | attrgroup_t(ATTR_CMN_CRTIME)
            | attrgroup_t(ATTR_CMN_FILEID)
        list.dirattr = attrgroup_t(ATTR_DIR_MOUNTSTATUS)
        list.fileattr = attrgroup_t(ATTR_FILE_LINKCOUNT) | attrgroup_t(ATTR_FILE_ALLOCSIZE)
        return list
    }()

    private func scan(_ item: WorkItem, buffer: UnsafeMutableRawPointer, bufferSize: Int,
                      stats: inout ScanProgress) -> [WorkItem] {
        let node = item.node
        stats.directories += 1

        let fd = open(item.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW_ANY | O_CLOEXEC)
        if fd < 0 {
            node.flags.insert(.unreadable)
            stats.unreadable += 1
            return []
        }
        defer { close(fd) }

        var children: [WorkItem] = []
        var files: [FileEntry] = []
        var list = DiskScanner.attributes

        while true {
            let count = getattrlistbulk(fd, &list, buffer, bufferSize, 0)
            if count == 0 { break }
            if count < 0 {
                if errno == EINTR { continue }
                node.flags.insert(.unreadable)
                stats.unreadable += 1
                break
            }
            var entry = UnsafeRawPointer(buffer)
            for _ in 0..<count {
                let length = Int(entry.loadUnaligned(as: UInt32.self))
                defer { entry += length }
                var field = entry + MemoryLayout<UInt32>.size

                let returned = field.loadUnaligned(as: attribute_set_t.self)
                field += MemoryLayout<attribute_set_t>.size

                var error: UInt32 = 0
                if returned.commonattr & attrgroup_t(ATTR_CMN_ERROR) != 0 {
                    error = field.loadUnaligned(as: UInt32.self)
                    field += MemoryLayout<UInt32>.size
                }

                guard returned.commonattr & attrgroup_t(ATTR_CMN_NAME) != 0 else { continue }
                let reference = field.loadUnaligned(as: attrreference_t.self)
                let namePointer = (field + Int(reference.attr_dataoffset)).assumingMemoryBound(to: CChar.self)
                field += MemoryLayout<attrreference_t>.size
                if error != 0 { continue }
                // A name that is not valid UTF-8 cannot be turned back into the same bytes. Such an
                // object is listed under a name containing NUL (which no real path can contain, so it
                // never collides with a real sibling) and without a file ID: deleting it is refused.
                let validName = String(validatingCString: namePointer)
                let name = validName ?? DiskScanner.placeholderName(for: namePointer)

                var type: fsobj_type_t = 0
                if returned.commonattr & attrgroup_t(ATTR_CMN_OBJTYPE) != 0 {
                    type = field.loadUnaligned(as: fsobj_type_t.self)
                    field += MemoryLayout<fsobj_type_t>.size
                }
                var birthTime: Int64 = 0
                if returned.commonattr & attrgroup_t(ATTR_CMN_CRTIME) != 0 {
                    let time = field.loadUnaligned(as: timespec.self)
                    birthTime = Int64(time.tv_sec) * 1_000_000_000 + Int64(time.tv_nsec)
                    field += MemoryLayout<timespec>.size
                }
                var fileID: UInt64 = 0
                if returned.commonattr & attrgroup_t(ATTR_CMN_FILEID) != 0 {
                    fileID = field.loadUnaligned(as: UInt64.self)
                    field += MemoryLayout<UInt64>.size
                }
                let verifiableID = validName == nil ? 0 : fileID

                if type == fsobj_type_t(VDIR.rawValue) {
                    var mountStatus: UInt32 = 0
                    if returned.dirattr & attrgroup_t(ATTR_DIR_MOUNTSTATUS) != 0 {
                        mountStatus = field.loadUnaligned(as: UInt32.self)
                    }
                    let childPath = DirNode.join(item.path, name)
                    if options.excludedPaths.contains(childPath) { continue }
                    if mountStatus & UInt32(DIR_MNTSTATUS_TRIGGER) != 0 { continue }
                    if options.skipMountPoints, mountStatus & UInt32(DIR_MNTSTATUS_MNTPOINT) != 0,
                       !options.mountPointExceptions.contains(childPath) {
                        continue
                    }
                    let child = DirNode(name: name, parent: node, fileID: verifiableID, birthTime: birthTime)
                    node.subdirs.append(child)
                    if validName == nil {
                        child.flags.insert(.unreadable) // its contents cannot be addressed by path
                    } else {
                        children.append(WorkItem(path: childPath, node: child))
                    }
                } else {
                    var linkCount: UInt32 = 1
                    if returned.fileattr & attrgroup_t(ATTR_FILE_LINKCOUNT) != 0 {
                        linkCount = field.loadUnaligned(as: UInt32.self)
                        field += MemoryLayout<UInt32>.size
                    }
                    var size: Int64 = 0
                    if returned.fileattr & attrgroup_t(ATTR_FILE_ALLOCSIZE) != 0 {
                        size = field.loadUnaligned(as: Int64.self)
                    }
                    // Hard links share their blocks: count them once.
                    if linkCount > 1, size > 0, !firstSighting(ofHardLink: fileID) {
                        size = 0
                    }
                    files.append(FileEntry(name: name, size: size, fileID: verifiableID, birthTime: birthTime))
                    stats.files += 1
                    stats.bytes += size
                }
            }
        }

        files.sort { $0.size > $1.size }
        node.files = files
        return children
    }

    static func placeholderName(for raw: UnsafePointer<CChar>) -> String {
        let bytes = UnsafeBufferPointer(start: raw, count: strlen(raw)).map { UInt8(bitPattern: $0) }
        let readable = String(decoding: bytes, as: UTF8.self)
        let hex = bytes.map { String(format: "%02X", $0) }.joined()
        return readable + "\u{0}" + hex
    }

    /// Whether the volume keeps object IDs unique over time (`VOL_CAP_FMT_PERSISTENTOBJECTIDS`).
    static func volumeHasPersistentIDs(_ path: String) -> Bool {
        var list = attrlist()
        list.bitmapcount = u_short(ATTR_BIT_MAP_COUNT)
        list.volattr = attrgroup_t(ATTR_VOL_INFO) | attrgroup_t(ATTR_VOL_CAPABILITIES)
        struct Reply {
            var length: UInt32 = 0
            var capabilities = vol_capabilities_attr_t()
        }
        var reply = Reply()
        let result = withUnsafeMutableBytes(of: &reply) { buffer in
            getattrlist(path, &list, buffer.baseAddress, buffer.count, 0)
        }
        guard result == 0 else { return false }
        let format = Int(VOL_CAPABILITIES_FORMAT)
        let flag = UInt32(VOL_CAP_FMT_PERSISTENTOBJECTIDS)
        let caps = withUnsafeBytes(of: reply.capabilities.capabilities) { $0.bindMemory(to: UInt32.self) }
        let valid = withUnsafeBytes(of: reply.capabilities.valid) { $0.bindMemory(to: UInt32.self) }
        return caps[format] & valid[format] & flag != 0
    }

    private func firstSighting(ofHardLink fileID: UInt64) -> Bool {
        hardLinkLock.lock()
        defer { hardLinkLock.unlock() }
        return seenHardLinks.insert(fileID).inserted
    }
}
