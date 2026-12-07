import Darwin
import Foundation
import Testing
@testable import DiskCleanerCore

/// Builds a throw-away directory tree and removes it afterwards.
final class TempTree {
    let root: String

    init() throws {
        let path = (NSTemporaryDirectory() as NSString)
            .appendingPathComponent("DiskCleanerTests-\(UUID().uuidString)")
        try FileManager.default.createDirectory(atPath: path, withIntermediateDirectories: true)
        // The temporary folder lives under /var, a symlink to /private/var; use the real path,
        // as the scanner does.
        root = DiskScanner.canonicalPath(path)
    }

    deinit { try? FileManager.default.removeItem(atPath: root) }

    /// Plain concatenation: NSString path helpers may rewrite unusual names.
    func path(_ relative: String) -> String { root + "/" + relative }

    /// Creates folders with POSIX calls so names keep their exact bytes (Foundation may
    /// decompose Unicode names when creating files).
    func dir(_ relative: String) throws {
        var current = root
        for component in relative.split(separator: "/") {
            current += "/" + component
            if mkdir(current, 0o755) != 0 && errno != EEXIST {
                throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
            }
        }
    }

    func file(_ relative: String, bytes: Int) throws {
        let fd = open(path(relative), O_CREAT | O_EXCL | O_WRONLY, 0o644)
        guard fd >= 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        defer { close(fd) }
        let data = [UInt8]((0..<bytes).map { UInt8(truncatingIfNeeded: $0 &* 31 &+ 7) })
        guard data.isEmpty || write(fd, data, data.count) == data.count else {
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }
    }

    func symlink(_ relative: String, to destination: String) throws {
        guard Darwin.symlink(destination, path(relative)) == 0 else {
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }
    }

    func allocated(_ relative: String) throws -> Int64 {
        let values = try URL(fileURLWithPath: path(relative)).resourceValues(forKeys: [.totalFileAllocatedSizeKey])
        return Int64(values.totalFileAllocatedSize ?? 0)
    }
}

@Suite struct ScannerTests {
    @Test func scansSizesAndCounts() async throws {
        let tree = try TempTree()
        try tree.dir("a/b/c")
        try tree.dir("empty")
        try tree.file("top.bin", bytes: 10_000)
        try tree.file("a/one.bin", bytes: 300_000)
        try tree.file("a/b/two.bin", bytes: 50_000)
        try tree.file("a/b/c/three.bin", bytes: 1_000_000)

        let result = try await DiskScanner(rootPath: tree.root).run()
        let root = result.root

        let expected = try ["top.bin", "a/one.bin", "a/b/two.bin", "a/b/c/three.bin"]
            .map(tree.allocated).reduce(0, +)
        #expect(root.size == expected)
        #expect(root.fileCount == 4)
        #expect(root.dirCount == 4)
        #expect(result.progress.files == 4)
        #expect(result.progress.bytes == expected)
        #expect(root.subdirs.map(\.name) == ["a", "empty"])

        let c = try #require(root.node(atPath: tree.path("a/b/c")))
        #expect(c.size == (try tree.allocated("a/b/c/three.bin")))
        #expect(c.path == tree.path("a/b/c"))
        #expect(c.ancestry.map(\.name).last == "c")
    }

    @Test func doesNotFollowSymlinksAndCountsHardLinksOnce() async throws {
        let tree = try TempTree()
        try tree.dir("data")
        try tree.file("data/big.bin", bytes: 400_000)
        try FileManager.default.createSymbolicLink(atPath: tree.path("loop"), withDestinationPath: tree.root)
        try FileManager.default.linkItem(atPath: tree.path("data/big.bin"), toPath: tree.path("hardlink.bin"))

        let root = try await DiskScanner(rootPath: tree.root).run().root
        #expect(root.size == (try tree.allocated("data/big.bin")))
        #expect(root.fileCount == 3) // big.bin, hardlink.bin, loop (symlink)
        #expect(root.subdirs.map(\.name) == ["data"])
    }

    @Test func excludedPathsAreSkipped() async throws {
        let tree = try TempTree()
        try tree.dir("keep")
        try tree.dir("skip")
        try tree.file("keep/a.bin", bytes: 5_000)
        try tree.file("skip/b.bin", bytes: 5_000)

        var options = ScanOptions.forRoot(tree.root)
        options.excludedPaths.insert(tree.path("skip"))
        let root = try await DiskScanner(rootPath: tree.root, options: options).run().root
        #expect(root.subdirs.map(\.name) == ["keep"])
        #expect(root.fileCount == 1)
    }

    @Test func unreadableDirectoriesAreFlagged() async throws {
        let tree = try TempTree()
        try tree.dir("locked")
        try tree.file("locked/secret.bin", bytes: 5_000)
        try FileManager.default.setAttributes([.posixPermissions: 0o000], ofItemAtPath: tree.path("locked"))
        defer { try? FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: tree.path("locked")) }

        let root = try await DiskScanner(rootPath: tree.root).run().root
        let locked = try #require(root.subdirs.first)
        #expect(locked.flags.contains(.unreadable))
        #expect(root.unreadableCount == 1)
    }

    @Test func rejectsFiles() async throws {
        let tree = try TempTree()
        try tree.file("f.bin", bytes: 10)
        await #expect(throws: ScanError.self) {
            _ = try await DiskScanner(rootPath: tree.path("f.bin")).run()
        }
    }

    @Test func rootOptionsSkipFirmlinkedDataVolume() {
        let options = ScanOptions.forRoot("/")
        #expect(options.excludedPaths.contains("/.nofollow"))
        if FileManager.default.fileExists(atPath: "/System/Volumes/Data") {
            #expect(options.mountPointExceptions.contains("/System/Volumes/Data"))
            #expect(options.excludedPaths.contains("/System/Volumes/Data/Users"))
            #expect(options.excludedPaths.contains("/System/Volumes/Data/Applications"))
        }
        #expect(ScanOptions.forRoot("/Users").mountPointExceptions.isEmpty)
    }
}
