import Foundation

/// A regular file (or symlink, socket, …) inside a scanned directory.
/// Files are stored as plain structs to keep memory low on scans with millions of entries.
public struct FileEntry: Sendable, Equatable {
    public var name: String
    /// Bytes allocated on disk.
    public var size: Int64
    /// The file's inode number as seen during the scan (0 if unknown). Deletion is refused unless
    /// the object found at the path still has this number.
    public var fileID: UInt64
    /// Creation time in nanoseconds since 1970 (0 if unknown); checked where inodes get reused.
    public var birthTime: Int64

    public init(name: String, size: Int64, fileID: UInt64 = 0, birthTime: Int64 = 0) {
        self.name = name
        self.size = size
        self.fileID = fileID
        self.birthTime = birthTime
    }
}

extension StringProtocol {
    /// Byte-for-byte comparison. Swift's `==` treats canonically equivalent strings as equal
    /// ("é" vs "e" + combining accent), but on disk those can be two different files.
    @inlinable
    func sameBytes(as other: some StringProtocol) -> Bool {
        utf8.elementsEqual(other.utf8)
    }
}

/// A directory in the scanned tree.
///
/// The tree is built by `DiskScanner` on worker threads (each node is touched by exactly one
/// worker) and afterwards mutated only from one thread at a time (the UI's main actor).
public final class DirNode: @unchecked Sendable {
    public struct Flags: OptionSet, Sendable {
        public let rawValue: UInt8
        public init(rawValue: UInt8) { self.rawValue = rawValue }
        /// The directory could not be opened or read completely (permissions, TCC, I/O error).
        public static let unreadable = Flags(rawValue: 1 << 0)
    }

    /// For the root node this is the absolute path; for others the last path component.
    public internal(set) var name: String
    public internal(set) weak var parent: DirNode?
    /// Sorted by size, largest first.
    public internal(set) var subdirs: [DirNode] = []
    /// Sorted by size, largest first.
    public internal(set) var files: [FileEntry] = []
    /// Total allocated size including all descendants.
    public internal(set) var size: Int64 = 0
    /// Number of files in this directory and all descendants.
    public internal(set) var fileCount: Int = 0
    /// Number of directories below this one (not counting itself).
    public internal(set) var dirCount: Int = 0
    public internal(set) var flags: Flags = []
    /// Number of unreadable directories in this subtree, this one included.
    public internal(set) var unreadableCount: Int = 0
    /// Inode number seen during the scan (0 if unknown).
    public internal(set) var fileID: UInt64
    /// Root only: the device numbers the scanned objects live on. An object found on any other
    /// device at a scanned path is not the scanned object.
    public internal(set) var devices: Set<Int32> = []
    /// Root only: whether the volume never reuses inode numbers (APFS, HFS+: yes; FAT, exFAT: no).
    public internal(set) var hasPersistentIDs = false
    /// Creation time in nanoseconds since 1970 (0 if unknown).
    public internal(set) var birthTime: Int64

    public init(name: String, parent: DirNode? = nil, fileID: UInt64 = 0, birthTime: Int64 = 0) {
        self.name = name
        self.parent = parent
        self.fileID = fileID
        self.birthTime = birthTime
    }

    public var isRoot: Bool { parent == nil }

    public var path: String {
        guard let parent else { return name }
        return DirNode.join(parent.path, name)
    }

    public var displayName: String {
        guard isRoot else { return name }
        if name == "/" { return "/" }
        return (name as NSString).lastPathComponent
    }

    /// Root first, `self` last.
    public var ancestry: [DirNode] {
        var chain: [DirNode] = []
        var node: DirNode? = self
        while let n = node {
            chain.append(n)
            node = n.parent
        }
        return chain.reversed()
    }

    public var root: DirNode {
        var node = self
        while let p = node.parent { node = p }
        return node
    }

    public func isDescendant(of other: DirNode) -> Bool {
        var node: DirNode? = self
        while let n = node {
            if n === other { return true }
            node = n.parent
        }
        return false
    }

    static func join(_ base: String, _ name: String) -> String {
        base.utf8.last == UInt8(ascii: "/") ? base + name : base + "/" + name
    }
}

// MARK: - Aggregation

extension DirNode {
    /// Recomputes sizes and counts bottom-up and sorts children. Called once after a scan.
    func finalizeTree() {
        var totalSize: Int64 = 0
        var files = self.files.count
        var dirs = subdirs.count
        var unreadable = flags.contains(.unreadable) ? 1 : 0
        for file in self.files { totalSize += file.size }
        for sub in subdirs {
            sub.finalizeTree()
            totalSize += sub.size
            files += sub.fileCount
            dirs += sub.dirCount
            unreadable += sub.unreadableCount
        }
        size = totalSize
        fileCount = files
        dirCount = dirs
        unreadableCount = unreadable
        subdirs.sort { $0.size > $1.size }
        self.files.sort { $0.size > $1.size }
    }

    /// Applies a change in this subtree to `self` and every ancestor, keeping siblings sorted.
    func propagate(size dSize: Int64, files dFiles: Int, dirs dDirs: Int, unreadable dUnreadable: Int) {
        var node: DirNode? = self
        while let n = node {
            n.size += dSize
            n.fileCount += dFiles
            n.dirCount += dDirs
            n.unreadableCount += dUnreadable
            if let p = n.parent {
                p.subdirs.sort { $0.size > $1.size }
            }
            node = n.parent
        }
    }
}

// MARK: - Mutation (deletion, moves to Trash, rescans)

extension DirNode {
    /// Removes a direct child directory (matched by identity) and updates all ancestors.
    @discardableResult
    public func remove(subdir child: DirNode) -> Bool {
        guard let i = subdirs.firstIndex(where: { $0 === child }) else { return false }
        subdirs.remove(at: i)
        child.parent = nil
        propagate(size: -child.size, files: -child.fileCount, dirs: -(child.dirCount + 1),
                  unreadable: -child.unreadableCount)
        return true
    }

    /// Removes a direct child file, matched by exact name bytes (and inode, when known).
    @discardableResult
    public func removeFile(named fileName: String, fileID: UInt64 = 0) -> FileEntry? {
        guard let i = fileIndex(named: fileName, fileID: fileID) else { return nil }
        let file = files.remove(at: i)
        propagate(size: -file.size, files: -1, dirs: 0, unreadable: 0)
        return file
    }

    /// Removes the tree node an entry stands for. Returns false if it is not a child of `self`.
    @discardableResult
    public func remove(_ entry: Entry) -> Bool {
        if let node = entry.node {
            if remove(subdir: node) { return true }
            // The node may have been replaced by a rescan: match exact name and inode instead.
            guard let same = subdirs.first(where: {
                $0.name.sameBytes(as: entry.name) && $0.fileID == entry.fileID && entry.fileID != 0
            }) else { return false }
            return remove(subdir: same)
        }
        return removeFile(named: entry.name, fileID: entry.fileID) != nil
    }

    /// Removes a direct child (directory or file) by exact name bytes.
    @discardableResult
    public func removeChild(named childName: String) -> Bool {
        if let child = subdirs.first(where: { $0.name.sameBytes(as: childName) }) {
            return remove(subdir: child)
        }
        return removeFile(named: childName) != nil
    }

    /// Adds a file to this directory (e.g. an item that was just moved into the Trash).
    public func insert(file: FileEntry) {
        let i = files.firstIndex(where: { $0.size < file.size }) ?? files.endIndex
        files.insert(file, at: i)
        propagate(size: file.size, files: 1, dirs: 0, unreadable: 0)
    }

    public func insert(subdir: DirNode) {
        subdir.parent = self
        let i = subdirs.firstIndex(where: { $0.size < subdir.size }) ?? subdirs.endIndex
        subdirs.insert(subdir, at: i)
        propagate(size: subdir.size, files: subdir.fileCount, dirs: subdir.dirCount + 1,
                  unreadable: subdir.unreadableCount)
    }

    /// Replaces this node's contents with a freshly scanned version of the same directory,
    /// keeping the node's identity (so the UI can stay where it is).
    public func replaceContents(with fresh: DirNode) {
        let dSize = fresh.size - size
        let dFiles = fresh.fileCount - fileCount
        let dDirs = fresh.dirCount - dirCount
        let dUnreadable = fresh.unreadableCount - unreadableCount
        subdirs = fresh.subdirs
        for sub in subdirs { sub.parent = self }
        files = fresh.files
        flags = fresh.flags
        if fresh.fileID != 0 {
            fileID = fresh.fileID
            birthTime = fresh.birthTime
        }
        // Own counters are updated by `propagate`, which starts at `self`.
        propagate(size: dSize, files: dFiles, dirs: dDirs, unreadable: dUnreadable)
    }

    /// Moves the object an entry stands for (a direct child of `self`) to another directory of
    /// the same tree, under a new name — e.g. after it was moved into the Trash. A rename keeps
    /// the inode, so the moved object can still be verified before a later deletion.
    @discardableResult
    public func move(_ entry: Entry, to destination: DirNode, as newName: String) -> Bool {
        if let child = entry.node {
            guard subdirs.contains(where: { $0 === child }), !destination.isDescendant(of: child) else { return false }
            remove(subdir: child)
            child.name = newName
            // A folder cannot hold two objects with one name: anything listed there is stale.
            destination.removeChild(named: newName)
            destination.insert(subdir: child)
            return true
        }
        guard let file = removeFile(named: entry.name, fileID: entry.fileID) else { return false }
        destination.removeChild(named: newName)
        destination.insert(file: FileEntry(name: newName, size: file.size, fileID: file.fileID,
                                           birthTime: file.birthTime))
        return true
    }

    /// Finds a directory by absolute path (exact bytes), if it is part of this (root) node's tree.
    public func node(atPath target: String) -> DirNode? {
        let base = path
        if target.sameBytes(as: base) { return self }
        let prefix = base.utf8.last == UInt8(ascii: "/") ? base : base + "/"
        guard target.utf8.starts(with: prefix.utf8) else { return nil }
        let rest = target.utf8.dropFirst(prefix.utf8.count)
        var node = self
        for component in rest.split(separator: UInt8(ascii: "/"), omittingEmptySubsequences: false) {
            guard !component.isEmpty,
                  let next = node.subdirs.first(where: { $0.name.utf8.elementsEqual(component) }) else { return nil }
            node = next
        }
        return node
    }

    public func file(named fileName: String) -> FileEntry? {
        fileIndex(named: fileName, fileID: 0).map { files[$0] }
    }

    private func fileIndex(named fileName: String, fileID: UInt64) -> Int? {
        files.firstIndex { $0.name.sameBytes(as: fileName) && (fileID == 0 || $0.fileID == fileID) }
    }
}

// MARK: - Entries (flat view of a directory's children)

/// Identifies an entry by its exact path bytes.
///
/// Swift's `String ==` and hashing use Unicode canonical equivalence, so two different files whose
/// names differ only in normalization would collide as `String` keys. Selection and lookups use
/// this type instead, so a selected row can never stand for a different file.
public struct EntryID: Hashable, Sendable, CustomStringConvertible {
    public let path: String

    public init(_ path: String) {
        self.path = path
    }

    public static func == (lhs: EntryID, rhs: EntryID) -> Bool {
        lhs.path.utf8.elementsEqual(rhs.path.utf8)
    }

    public func hash(into hasher: inout Hasher) {
        var copy = path
        copy.withUTF8 { hasher.combine(bytes: UnsafeRawBufferPointer($0)) }
    }

    public var description: String { path }
}

/// One row in the explorer: either a directory (with `node`) or a file.
public struct Entry: Identifiable, Hashable, Sendable {
    public let path: String
    public let name: String
    public let size: Int64
    /// Files contained (1 for a plain file).
    public let fileCount: Int
    /// Inode number seen during the scan (0 if unknown).
    public let fileID: UInt64
    /// Creation time seen during the scan (0 if unknown).
    public let birthTime: Int64
    /// Set for directories.
    public let node: DirNode?
    /// The directory containing this entry (nil only for the scan root).
    public let parent: DirNode?

    public var id: EntryID { EntryID(path) }
    public var isDirectory: Bool { node != nil }
    public var isUnreadable: Bool { node?.flags.contains(.unreadable) ?? false }

    public init(directory: DirNode) {
        self.node = directory
        self.parent = directory.parent
        self.path = directory.path
        self.name = directory.isRoot ? directory.displayName : directory.name
        self.size = directory.size
        self.fileCount = directory.fileCount
        self.fileID = directory.fileID
        self.birthTime = directory.birthTime
    }

    public init(file: FileEntry, in parent: DirNode, parentPath: String? = nil) {
        self.node = nil
        self.parent = parent
        self.path = DirNode.join(parentPath ?? parent.path, file.name)
        self.name = file.name
        self.size = file.size
        self.fileCount = 1
        self.fileID = file.fileID
        self.birthTime = file.birthTime
    }

    public static func == (lhs: Entry, rhs: Entry) -> Bool {
        lhs.id == rhs.id && lhs.fileID == rhs.fileID && lhs.size == rhs.size && lhs.fileCount == rhs.fileCount
    }

    public func hash(into hasher: inout Hasher) {
        hasher.combine(id)
    }
}

extension DirNode {
    /// Children merged into a single list, largest first.
    public func entries(limit: Int = .max) -> [Entry] {
        let base = path
        var result: [Entry] = []
        result.reserveCapacity(min(limit, subdirs.count + files.count))
        var d = 0, f = 0
        while result.count < limit, d < subdirs.count || f < files.count {
            if f >= files.count || (d < subdirs.count && subdirs[d].size >= files[f].size) {
                result.append(Entry(directory: subdirs[d]))
                d += 1
            } else {
                result.append(Entry(file: files[f], in: self, parentPath: base))
                f += 1
            }
        }
        return result
    }

    public var childCount: Int { subdirs.count + files.count }

    /// The `limit` largest files anywhere in this subtree, largest first.
    public func largestFiles(limit: Int) -> [Entry] {
        guard limit > 0 else { return [] }
        var top: [(size: Int64, dir: DirNode, index: Int)] = []
        var threshold: Int64 = -1

        func visit(_ node: DirNode) {
            for (i, file) in node.files.enumerated() {
                // Files are sorted, so nothing further in this directory can make it.
                if file.size <= threshold { break }
                top.append((file.size, node, i))
                if top.count >= limit * 2 {
                    top.sort { $0.size > $1.size }
                    top.removeLast(top.count - limit)
                    threshold = top[limit - 1].size
                }
            }
            for sub in node.subdirs {
                if sub.size <= threshold { break }
                visit(sub)
            }
        }
        visit(self)
        top.sort { $0.size > $1.size }
        return top.prefix(limit).map { Entry(file: $0.dir.files[$0.index], in: $0.dir) }
    }
}
