import Darwin
import Foundation
import Testing
@testable import DiskCleanerCore

// MARK: - Helpers

/// Every object below `root` (not following symlinks): exact path → inode.
func snapshot(_ root: String) -> [EntryID: UInt64] {
    var result: [EntryID: UInt64] = [:]
    func walk(_ path: String) {
        guard let names = try? FileManager.default.contentsOfDirectory(atPath: path) else { return }
        for name in names {
            let child = DirNode.join(path, name)
            var info = stat()
            guard lstat(child, &info) == 0 else { continue }
            result[EntryID(child)] = UInt64(info.st_ino)
            if (info.st_mode & S_IFMT) == S_IFDIR { walk(child) }
        }
    }
    walk(root)
    return result
}

func scan(_ path: String) async throws -> DirNode {
    try await DiskScanner(rootPath: path).run().root
}

/// All entries of a scanned tree (every file and folder except the root).
func allEntries(_ root: DirNode) -> [Entry] {
    var result: [Entry] = []
    func visit(_ node: DirNode) {
        for entry in node.entries() {
            result.append(entry)
            if let sub = entry.node { visit(sub) }
        }
    }
    visit(root)
    return result
}

func entry(_ root: DirNode, _ path: String) throws -> Entry {
    try #require(allEntries(root).first { $0.id == EntryID(path) }, "no entry \(path)")
}

func deleted(_ outcome: RemovalOutcome) -> Bool { outcome == .deleted }

/// Deterministic RNG for reproducible random trees.
struct SplitMix64: RandomNumberGenerator {
    var state: UInt64
    mutating func next() -> UInt64 {
        state &+= 0x9E37_79B9_7F4A_7C15
        var z = state
        z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
        z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
        return z ^ (z >> 31)
    }
}

/// Names that tend to break path handling. Distinct even on case- and
/// normalization-insensitive volumes.
let trickyNames = [
    "a", "a ", " a", "a b", "ab", "a.txt", "a.txt.bak", "dir", "dir2", "dir copy", "dir.bak", "é", "ü",
    "日本語", "🙂", "-rf", "--", ".hidden", "..x", "x..", "*", "?", "\\", "'q'", "\"dq\"", "new\nline",
    "tab\tchar", ":colon", "$HOME", "~", "%20", "\u{301}combining-first", "zz\u{200B}zero-width",
]

// MARK: - Targeted cases

@Suite(.serialized) struct RemovalTests {
    @Test func deletesExactlyTheSelectedFileAmongLookalikes() async throws {
        let tree = try TempTree()
        for name in trickyNames { try tree.file(name, bytes: 100 + name.utf8.count) }
        let root = try await scan(tree.root)

        var expected = snapshot(tree.root)
        for name in trickyNames {
            let path = tree.path(name)
            let target = RemovalTarget(try entry(root, path))
            #expect(FileRemover.remove(target, mode: .deletePermanently) == .deleted, "\(name)")
            expected[EntryID(path)] = nil
            #expect(snapshot(tree.root) == expected, "after deleting \(name.debugDescription)")
        }
        #expect(snapshot(tree.root).isEmpty)
    }

    @Test func deletesFolderRecursivelyAndNothingElse() async throws {
        let tree = try TempTree()
        for dir in ["dir", "dir2", "dir copy", "dir.bak", "di"] {
            try tree.dir("\(dir)/inner/deeper")
            try tree.file("\(dir)/f.bin", bytes: 1000)
            try tree.file("\(dir)/inner/deeper/g.bin", bytes: 2000)
        }
        try tree.file("dir.txt", bytes: 10)
        let root = try await scan(tree.root)
        let before = snapshot(tree.root)

        let outcome = FileRemover.remove(RemovalTarget(try entry(root, tree.path("dir"))), mode: .deletePermanently)
        #expect(outcome == .deleted)
        let expected = before.filter { id, _ in
            id != EntryID(tree.path("dir")) && !id.path.utf8.starts(with: (tree.path("dir") + "/").utf8)
        }
        #expect(snapshot(tree.root) == expected)
        #expect(expected.count == before.count - 5) // dir, f.bin, inner, deeper, g.bin
    }

    @Test func symlinkIsRemovedButNeverItsTarget() async throws {
        let tree = try TempTree()
        let outside = try TempTree()
        try outside.dir("precious/sub")
        try outside.file("precious/sub/data.bin", bytes: 5000)
        try outside.file("file.bin", bytes: 5000)
        let outsideBefore = snapshot(outside.root)

        try tree.symlink("link-to-dir", to: outside.path("precious"))
        try tree.symlink("link-to-file", to: outside.path("file.bin"))
        try tree.symlink("dangling", to: "/nonexistent/xyz")
        let root = try await scan(tree.root)

        for name in ["link-to-dir", "link-to-file", "dangling"] {
            let item = try entry(root, tree.path(name))
            #expect(!item.isDirectory)
            #expect(FileRemover.remove(RemovalTarget(item), mode: .deletePermanently) == .deleted)
        }
        #expect(snapshot(tree.root).isEmpty)
        #expect(snapshot(outside.root) == outsideBefore)
    }

    @Test func deletingFolderDoesNotFollowSymlinksInside() async throws {
        let tree = try TempTree()
        let outside = try TempTree()
        try outside.dir("keep/deep")
        try outside.file("keep/deep/x.bin", bytes: 3000)
        try outside.file("keep/y.bin", bytes: 3000)
        let outsideBefore = snapshot(outside.root)

        try tree.dir("victim/sub")
        try tree.file("victim/sub/z.bin", bytes: 3000)
        try tree.symlink("victim/escape", to: outside.path("keep"))
        try tree.symlink("victim/sub/escape-file", to: outside.path("keep/y.bin"))
        let root = try await scan(tree.root)

        #expect(FileRemover.remove(RemovalTarget(try entry(root, tree.path("victim"))), mode: .deletePermanently) == .deleted)
        #expect(snapshot(tree.root).isEmpty)
        #expect(snapshot(outside.root) == outsideBefore)
    }

    @Test func refusesWhenFileWasReplacedAfterScan() async throws {
        let tree = try TempTree()
        try tree.file("doc.txt", bytes: 100)
        let root = try await scan(tree.root)
        let target = RemovalTarget(try entry(root, tree.path("doc.txt")))

        try FileManager.default.removeItem(atPath: tree.path("doc.txt"))
        try tree.file("doc.txt", bytes: 999) // same name, new file
        let before = snapshot(tree.root)

        #expect(FileRemover.remove(target, mode: .deletePermanently) == .refused(.changed))
        #expect(FileRemover.remove(target, mode: .moveToTrash) == .refused(.changed))
        #expect(snapshot(tree.root) == before)
    }

    @Test func refusesWhenPathNowGoesThroughSymlink() async throws {
        let tree = try TempTree()
        let outside = try TempTree()
        try tree.dir("A")
        try tree.file("A/victim.bin", bytes: 100)
        try outside.file("victim.bin", bytes: 100)
        let root = try await scan(tree.root)
        let fileTarget = RemovalTarget(try entry(root, tree.path("A/victim.bin")))

        // After the scan, "A" is renamed and replaced with a link to somewhere else.
        #expect(rename(tree.path("A"), tree.path("A_old")) == 0)
        try tree.symlink("A", to: outside.root)
        let before = snapshot(tree.root), outsideBefore = snapshot(outside.root)

        #expect(FileRemover.remove(fileTarget, mode: .deletePermanently) == .refused(.symlinkInPath))
        #expect(FileRemover.remove(fileTarget, mode: .moveToTrash) == .refused(.symlinkInPath))
        #expect(snapshot(tree.root) == before)
        #expect(snapshot(outside.root) == outsideBefore)
    }

    @Test func refusesWhenTypeChanged() async throws {
        let tree = try TempTree()
        try tree.file("thing", bytes: 100)
        try tree.dir("folder")
        let root = try await scan(tree.root)
        let fileTarget = RemovalTarget(try entry(root, tree.path("thing")))
        let dirTarget = RemovalTarget(try entry(root, tree.path("folder")))

        try FileManager.default.removeItem(atPath: tree.path("thing"))
        try tree.dir("thing")
        try FileManager.default.removeItem(atPath: tree.path("folder"))
        try tree.file("folder", bytes: 10)
        let before = snapshot(tree.root)

        #expect(FileRemover.remove(fileTarget, mode: .deletePermanently) == .refused(.changed))
        #expect(FileRemover.remove(dirTarget, mode: .deletePermanently) == .refused(.changed))
        #expect(snapshot(tree.root) == before)
    }

    @Test func refusesForgedTargets() async throws {
        let tree = try TempTree()
        try tree.file("a.bin", bytes: 100)
        try tree.file("b.bin", bytes: 100)
        let root = try await scan(tree.root)
        let a = try entry(root, tree.path("a.bin"))
        let b = try entry(root, tree.path("b.bin"))
        let before = snapshot(tree.root)

        let real = RemovalTarget(a)
        // Path of one file with the identity of another.
        let forged = RemovalTarget(path: a.path, fileID: b.fileID, isDirectory: false, devices: real.devices)
        #expect(FileRemover.remove(forged, mode: .deletePermanently) == .refused(.changed))
        // Wrong device.
        let otherDevice = RemovalTarget(path: a.path, fileID: a.fileID, isDirectory: false, devices: [-12345])
        #expect(FileRemover.remove(otherDevice, mode: .deletePermanently) == .refused(.changed))
        // Wrong creation time.
        let otherBirth = RemovalTarget(path: a.path, fileID: a.fileID, birthTime: real.birthTime + 1,
                                       isDirectory: false, devices: real.devices)
        #expect(FileRemover.remove(otherBirth, mode: .deletePermanently) == .refused(.changed))
        // Unknown identity, unknown volume, or a volume that reuses inodes without a creation time.
        for weak in [
            RemovalTarget(path: a.path, fileID: 0, isDirectory: false, devices: real.devices),
            RemovalTarget(path: a.path, fileID: a.fileID, isDirectory: false, devices: []),
            RemovalTarget(path: a.path, fileID: a.fileID, birthTime: 0, isDirectory: false,
                          devices: real.devices, persistentIDs: false),
        ] {
            #expect(FileRemover.remove(weak, mode: .deletePermanently) == .refused(.unverifiable))
        }
        #expect(real.birthTime != 0 && real.persistentIDs)
        #expect(snapshot(tree.root) == before)
    }

    @Test func refusesMissingAndMalformedPaths() async throws {
        let tree = try TempTree()
        try tree.file("gone.bin", bytes: 100)
        let root = try await scan(tree.root)
        let target = RemovalTarget(try entry(root, tree.path("gone.bin")))
        try FileManager.default.removeItem(atPath: tree.path("gone.bin"))
        #expect(FileRemover.remove(target, mode: .deletePermanently) == .refused(.missing))

        for bad in ["", "relative/x", "/", "//", "/a/../b", "/a/./b", "/a//b", "/a/b/", "/a/b/.", "/a/..",
                    tree.root + "/../" + (tree.root as NSString).lastPathComponent] {
            let forged = RemovalTarget(path: bad, fileID: 1, isDirectory: false, devices: target.devices)
            #expect(FileRemover.remove(forged, mode: .deletePermanently) == .refused(.invalidPath), "\(bad)")
        }
    }

    @Test func hardLinkRemovesOnlyOneName() async throws {
        let tree = try TempTree()
        try tree.file("original.bin", bytes: 5000)
        try FileManager.default.linkItem(atPath: tree.path("original.bin"), toPath: tree.path("link.bin"))
        let root = try await scan(tree.root)
        #expect(FileRemover.remove(RemovalTarget(try entry(root, tree.path("link.bin"))), mode: .deletePermanently) == .deleted)
        var info = stat()
        #expect(lstat(tree.path("original.bin"), &info) == 0 && info.st_size == 5000)
        #expect(snapshot(tree.root).keys.map(\.path) == [tree.path("original.bin")])
    }

    @Test func scannedIdentityMatchesDisk() async throws {
        let tree = try TempTree()
        try tree.dir("x/y/z")
        for name in trickyNames.prefix(12) { try tree.file("x/y/\(name)", bytes: 50) }
        try tree.symlink("x/link", to: "y")
        let root = try await scan(tree.root)
        let entries = allEntries(root)
        #expect(entries.count == 3 + 12 + 1)
        for item in entries {
            #expect(item.fileID != 0)
            #expect(FileRemover.check(RemovalTarget(item)) == nil, "\(item.path)")
        }
    }

    @Test func scanRootIsCanonical() async throws {
        let tree = try TempTree()
        try tree.dir("real")
        try tree.file("real/f.bin", bytes: 100)
        try tree.symlink("alias", to: tree.path("real"))
        let root = try await scan(tree.path("alias"))
        // The tree is rooted at the real folder, so no deletion path goes through the link.
        #expect(!root.path.contains("alias"))
        #expect(root.path.hasPrefix("/private/"))
        let f = try entry(root, root.path + "/f.bin")
        #expect(FileRemover.check(RemovalTarget(f)) == nil)
    }

    @Test func splitIsByteExact() throws {
        let top = try #require(FileRemover.split("/a"))
        #expect(top.0 == "/" && top.1 == "a")
        let nested = try #require(FileRemover.split("/a/b c/d"))
        #expect(nested.0 == "/a/b c" && nested.1 == "d")
        // "/" followed by a combining mark is a single Character but must still split.
        let (parent, name) = try #require(FileRemover.split("/a/\u{301}x"))
        #expect(parent == "/a")
        #expect(name.utf8.elementsEqual("\u{301}x".utf8))
        #expect(FileRemover.split("/a/\u{301}x/b")?.0.utf8.elementsEqual("/a/\u{301}x".utf8) == true)
    }
}

// MARK: - Randomised: only the selected objects disappear

/// 40 random trees by default; `DISKCLEANER_FUZZ_SEEDS=500 swift test` for a longer run.
func fuzzSeeds() -> ClosedRange<Int> {
    1...(Int(ProcessInfo.processInfo.environment["DISKCLEANER_FUZZ_SEEDS"] ?? "") ?? 40)
}

@Suite struct RandomizedRemovalTests {
    @Test(arguments: fuzzSeeds())
    func onlySelectedObjectsDisappear(seed: Int) async throws {
        var rng = SplitMix64(state: UInt64(seed) &* 7919)
        let tree = try TempTree()
        let outside = try TempTree()
        try outside.dir("sentinel")
        try outside.file("sentinel/keep.bin", bytes: 1000)
        let outsideBefore = snapshot(outside.root)

        func build(_ relative: String, depth: Int) throws {
            for name in trickyNames.shuffled(using: &rng).prefix(Int.random(in: 2...6, using: &rng)) {
                let path = relative.isEmpty ? name : relative + "/" + name
                switch Int.random(in: 0..<10, using: &rng) {
                case 0..<4 where depth < 3:
                    try tree.dir(path)
                    try build(path, depth: depth + 1)
                case 4:
                    let destination = Bool.random(using: &rng) ? outside.path("sentinel") : outside.path("sentinel/keep.bin")
                    try tree.symlink(path, to: destination)
                default:
                    try tree.file(path, bytes: Int.random(in: 0...20_000, using: &rng))
                }
            }
        }
        try build("", depth: 0)

        let root = try await scan(tree.root)
        let before = snapshot(tree.root)
        let candidates = allEntries(root)
        #expect(candidates.count == before.count)

        let picked = (0..<Int.random(in: 1...6, using: &rng)).map { _ in candidates.randomElement(using: &rng)! }
        let plan = DeletionPolicy.removingNested(picked)
        for item in plan {
            #expect(FileRemover.remove(RemovalTarget(item), mode: .deletePermanently) == .deleted, "\(item.path)")
        }

        let expected = before.filter { id, _ in
            !plan.contains { item in
                id == item.id || id.path.utf8.starts(with: (item.path + "/").utf8)
            }
        }
        #expect(snapshot(tree.root) == expected)
        #expect(snapshot(outside.root) == outsideBefore)
    }
}

// MARK: - Races: the file system changes while a deletion runs

/// Installs a hook that only reacts to removals below `root`, and removes it afterwards.
func withHook(below root: String, _ body: @escaping @Sendable (String, Int32, String) -> Void,
              run: () throws -> Void) rethrows {
    FileRemover.setTestHook { point, folder, target in
        if target.utf8.starts(with: (root + "/").utf8) { body(point, folder, target) }
    }
    defer { FileRemover.setTestHook(nil) }
    try run()
}

/// Fires once.
final class Once: @unchecked Sendable {
    private let lock = NSLock()
    private var fired = false
    func callAsFunction(_ action: () -> Void) {
        let first = lock.withLock { () -> Bool in
            defer { fired = true }
            return !fired
        }
        if first { action() }
    }
}

@Suite(.serialized) struct RaceTests {
    /// The attack found in review: while a folder is being emptied, an ancestor is renamed and
    /// replaced by a symlink to a look-alike tree. Nothing outside the selected folder may go.
    @Test func ancestorSwappedForSymlinkDuringFolderDeletion() async throws {
        let tree = try TempTree()
        let outside = try TempTree()
        for base in [tree, outside] {
            try base.dir("P/victim/sub")
            try base.dir("P/victim/more")
            try base.file("P/victim/sub/a.txt", bytes: 100)
            try base.file("P/victim/more/b.txt", bytes: 100)
        }
        try outside.file("P/victim/PRECIOUS.txt", bytes: 100)
        let outsideBefore = snapshot(outside.root)
        let root = try await scan(tree.root)
        let target = RemovalTarget(try entry(root, tree.path("P/victim")))

        let once = Once()
        let treeRoot = tree.root, outsideRoot = outside.root
        var outcome: RemovalOutcome?
        withHook(below: tree.root, { point, _, _ in
            guard point == "listed" else { return }
            once {
                rename(treeRoot + "/P", treeRoot + "/P_old")
                symlink(outsideRoot + "/P", treeRoot + "/P")
            }
        }) {
            outcome = FileRemover.remove(target, mode: .deletePermanently)
        }
        #expect(outcome == .deleted)
        #expect(snapshot(outside.root) == outsideBefore)
        // The selected folder (now under P_old) is gone entirely; P is the attacker's symlink.
        #expect(snapshot(tree.root).keys.map(\.path).sorted() == [tree.path("P"), tree.path("P_old")])
    }

    @Test func fileReplacedRightAfterTheCheck() async throws {
        let tree = try TempTree()
        try tree.file("doc.txt", bytes: 100)
        let root = try await scan(tree.root)
        let target = RemovalTarget(try entry(root, tree.path("doc.txt")))
        let path = tree.path("doc.txt")
        var outcome: RemovalOutcome?
        withHook(below: tree.root, { point, _, _ in
            guard point == "verified" else { return }
            unlink(path)
            let fd = open(path, O_CREAT | O_WRONLY, 0o644)
            close(fd)
        }) {
            outcome = FileRemover.remove(target, mode: .deletePermanently)
        }
        #expect(outcome == .refused(.changed))
        // The replacement is still there, under its own name.
        var info = stat()
        #expect(lstat(path, &info) == 0)
        #expect(snapshot(tree.root).count == 1)
    }

    @Test func folderReplacedRightAfterTheCheck() async throws {
        let tree = try TempTree()
        try tree.dir("folder/inner")
        try tree.file("folder/inner/x.bin", bytes: 100)
        let root = try await scan(tree.root)
        let target = RemovalTarget(try entry(root, tree.path("folder")))
        let treeRoot = tree.root
        var outcome: RemovalOutcome?
        withHook(below: tree.root, { point, _, _ in
            guard point == "verified" else { return }
            rename(treeRoot + "/folder", treeRoot + "/folder-moved")
            mkdir(treeRoot + "/folder", 0o755)
            let fd = open(treeRoot + "/folder/new-important.txt", O_CREAT | O_WRONLY, 0o644)
            close(fd)
        }) {
            outcome = FileRemover.remove(target, mode: .deletePermanently)
        }
        #expect(outcome == .refused(.changed))
        #expect(Set(snapshot(tree.root).keys.map(\.path)) == [
            tree.path("folder"), tree.path("folder/new-important.txt"),
            tree.path("folder-moved"), tree.path("folder-moved/inner"), tree.path("folder-moved/inner/x.bin"),
        ])
    }

    @Test func newObjectAtTheOldNameAfterRenameIsUntouched() async throws {
        let tree = try TempTree()
        try tree.file("doc.txt", bytes: 100)
        let root = try await scan(tree.root)
        let target = RemovalTarget(try entry(root, tree.path("doc.txt")))
        let path = tree.path("doc.txt")
        var outcome: RemovalOutcome?
        withHook(below: tree.root, { point, _, _ in
            guard point == "renamed" else { return }
            let fd = open(path, O_CREAT | O_EXCL | O_WRONLY, 0o644)
            close(fd)
        }) {
            outcome = FileRemover.remove(target, mode: .deletePermanently)
        }
        #expect(outcome == .deleted)
        #expect(snapshot(tree.root).keys.map(\.path) == [path])
    }

    @Test func failedFolderDeletionKeepsItsName() async throws {
        let tree = try TempTree()
        try tree.dir("project/sub")
        try tree.file("project/sub/a.bin", bytes: 100)
        try tree.file("project/b.bin", bytes: 100)
        let root = try await scan(tree.root)
        let target = RemovalTarget(try entry(root, tree.path("project")))
        let once = Once()
        var outcome: RemovalOutcome?
        withHook(below: tree.root, { point, folder, _ in
            guard point == "listed" else { return }
            // Something new appears inside while deleting: the folder cannot be removed at the end.
            once {
                let fd = openat(folder, "late-arrival.txt", O_CREAT | O_WRONLY, 0o644)
                close(fd)
            }
        }) {
            outcome = FileRemover.remove(target, mode: .deletePermanently)
        }
        guard case .failed(_, let stillExists) = outcome else {
            Issue.record("unexpected \(String(describing: outcome))")
            return
        }
        #expect(stillExists)
        // What is left is back under the original name, not under a temporary one.
        let left = Set(snapshot(tree.root).keys.map(\.path))
        #expect(left.contains(tree.path("project")))
        #expect(!left.contains { $0.contains("DiskCleaner-deleting-") })
    }

    @Test func veryDeepFolder() async throws {
        let tree = try TempTree()
        var relative = "deep"
        for i in 0..<250 { relative += "/d\(i % 10)" }
        try tree.dir(relative)
        try tree.file(relative + "/leaf.bin", bytes: 10)
        try tree.file("sibling.bin", bytes: 10)
        let root = try await scan(tree.root)
        #expect(FileRemover.remove(RemovalTarget(try entry(root, tree.path("deep"))), mode: .deletePermanently) == .deleted)
        #expect(snapshot(tree.root).keys.map(\.path) == [tree.path("sibling.bin")])
    }
}

// MARK: - Disk images: FAT, exFAT, nested mounts, Trash (opt-in)

/// Run with `DISKCLEANER_IMAGE_TESTS=1 swift test --filter DiskImageTests`. Creates small disk
/// images and attaches them hidden (`hdiutil attach -nobrowse`); the user's own Trash and disks
/// are never touched.
@Suite(.serialized, .enabled(if: ProcessInfo.processInfo.environment["DISKCLEANER_IMAGE_TESTS"] == "1"))
struct DiskImageTests {
    final class Image {
        let mountPoint: String
        init(fs: String, in work: TempTree, name: String, mountPoint: String? = nil) throws {
            let image = work.path("\(name).dmg")
            try DiskImageTests.run("/usr/bin/hdiutil", ["create", "-size", "40m", "-fs", fs, "-volname", name, image])
            var arguments = ["attach", "-nobrowse", "-plist", image]
            if let mountPoint { arguments += ["-mountpoint", mountPoint] }
            let plist = try DiskImageTests.run("/usr/bin/hdiutil", arguments)
            let parsed = try PropertyListSerialization.propertyList(from: plist, format: nil) as? [String: Any]
            let entities = parsed?["system-entities"] as? [[String: Any]] ?? []
            guard let mount = entities.compactMap({ $0["mount-point"] as? String }).first else {
                throw NSError(domain: "hdiutil", code: 1)
            }
            self.mountPoint = DiskScanner.canonicalPath(mount)
        }
        func detach() { _ = try? DiskImageTests.run("/usr/bin/hdiutil", ["detach", "-force", mountPoint]) }
    }

    @discardableResult
    static func run(_ tool: String, _ arguments: [String]) throws -> Data {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: tool)
        process.arguments = arguments
        let pipe = Pipe()
        process.standardOutput = pipe
        process.standardError = FileHandle.nullDevice
        try process.run()
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        guard process.terminationStatus == 0 else { throw NSError(domain: tool, code: Int(process.terminationStatus)) }
        return data
    }

    func write(_ path: String, bytes: Int = 4096) throws {
        try Data(count: bytes).write(to: URL(fileURLWithPath: path))
    }

    /// FAT and exFAT reuse inode numbers: a replacement at the same path must still be refused.
    @Test(arguments: ["MS-DOS FAT32", "ExFAT"])
    func replacedObjectOnVolumeThatReusesInodes(fs: String) async throws {
        let work = try TempTree()
        let image = try Image(fs: fs, in: work, name: "DCFAT")
        defer { image.detach() }
        let base = image.mountPoint
        try FileManager.default.createDirectory(atPath: base + "/Backup/old", withIntermediateDirectories: true)
        try write(base + "/Backup/old/junk.bin")
        try write(base + "/keep.bin")

        let root = try await scan(base)
        #expect(!root.hasPersistentIDs)
        let folderTarget = RemovalTarget(try entry(root, base + "/Backup/old"))
        let fileTarget = RemovalTarget(try entry(root, base + "/keep.bin"))
        #expect(folderTarget.birthTime != 0)

        // Replace both after the scan, a little later (FAT timestamps are coarse).
        try await Task.sleep(for: .milliseconds(2100))
        try FileManager.default.removeItem(atPath: base + "/Backup/old")
        try FileManager.default.createDirectory(atPath: base + "/Backup/old", withIntermediateDirectories: false)
        try write(base + "/Backup/old/NEW-IMPORTANT.txt")
        try FileManager.default.removeItem(atPath: base + "/keep.bin")
        try write(base + "/keep.bin", bytes: 8192)
        let before = snapshot(base)

        #expect(FileRemover.remove(folderTarget, mode: .deletePermanently) == .refused(.changed))
        #expect(FileRemover.remove(fileTarget, mode: .deletePermanently) == .refused(.changed))
        #expect(snapshot(base) == before)

        // An unchanged object on the same volume is deleted normally (no exclusive rename there).
        let fresh = try await scan(base)
        #expect(FileRemover.remove(RemovalTarget(try entry(fresh, base + "/Backup/old")), mode: .deletePermanently) == .deleted)
        #expect(FileManager.default.fileExists(atPath: base + "/keep.bin"))
        #expect(!FileManager.default.fileExists(atPath: base + "/Backup/old"))
    }

    @Test func volumeMountedInsideAFolderIsNotTouched() async throws {
        let work = try TempTree()
        try work.dir("victim/mnt")
        try work.file("victim/own.bin", bytes: 100)
        let inner = try Image(fs: "APFS", in: work, name: "DCInner", mountPoint: work.path("victim/mnt"))
        defer { inner.detach() }
        try write(inner.mountPoint + "/precious.bin")
        let innerBefore = snapshot(inner.mountPoint)

        let root = try await scan(work.root)
        let outerBefore = snapshot(work.path("victim"))
        let outcome = FileRemover.remove(RemovalTarget(try entry(root, work.path("victim"))), mode: .deletePermanently)
        guard case .failed(let message, let stillExists) = outcome else {
            Issue.record("unexpected \(outcome)")
            return
        }
        // Detected before deleting anything: the folder and the mounted volume are both intact.
        #expect(stillExists)
        #expect(message.contains("смонтирован"))
        #expect(snapshot(inner.mountPoint) == innerBefore)
        #expect(snapshot(work.path("victim")) == outerBefore)
    }

    @Test func trashWithoutPermissionNeedsAuthorization() async throws {
        let work = try TempTree()
        let image = try Image(fs: "APFS", in: work, name: "DCTrashRO")
        defer { image.detach() }
        let base = image.mountPoint + "/data"
        try FileManager.default.createDirectory(atPath: base + "/ro/folder", withIntermediateDirectories: true)
        try write(base + "/ro/file.bin")
        try write(base + "/ro/folder/inner.bin")
        let root = try await scan(base)
        chmod(base + "/ro", 0o555)
        defer { chmod(base + "/ro", 0o755) }
        let before = snapshot(base)
        for path in [base + "/ro/file.bin", base + "/ro/folder"] {
            let outcome = FileRemover.remove(RemovalTarget(try entry(root, path)), mode: .moveToTrash)
            guard case .needsAuthorization = outcome else {
                Issue.record("\(path): \(outcome)")
                continue
            }
        }
        #expect(snapshot(base) == before)
    }

    @Test func movesExactlyTheSelectedItemsToTheVolumeTrash() async throws {
        let work = try TempTree()
        let image = try Image(fs: "APFS", in: work, name: "DCTrash")
        defer { image.detach() }
        let base = image.mountPoint + "/data"
        for dir in ["dir", "dir2", "dir copy"] {
            try FileManager.default.createDirectory(atPath: base + "/" + dir + "/sub", withIntermediateDirectories: true)
            try write(base + "/" + dir + "/sub/f.bin")
        }
        for name in ["a", "a ", "ab", "-rf"] { try write(base + "/" + name, bytes: 2048) }
        let root = try await scan(base)
        let before = snapshot(base)

        var expected = before
        for item in [try entry(root, base + "/dir"), try entry(root, base + "/a")] {
            let outcome = FileRemover.remove(RemovalTarget(item), mode: .moveToTrash)
            guard case .trashed(let newPath?) = outcome else {
                Issue.record("unexpected outcome \(outcome) for \(item.path)")
                continue
            }
            #expect(newPath.hasPrefix(image.mountPoint + "/.Trashes/"))
            var info = stat()
            #expect(lstat(newPath, &info) == 0 && UInt64(info.st_ino) == item.fileID)
            expected = expected.filter { id, _ in id != item.id && !id.path.utf8.starts(with: (item.path + "/").utf8) }
        }
        #expect(snapshot(base) == expected)
    }
}
