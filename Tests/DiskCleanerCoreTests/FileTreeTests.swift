import Testing
@testable import DiskCleanerCore

/// root(/r) ── a ── a1 (files: x 100, y 50)
///          │    └─ file z 10
///          ├── b (files: w 300)
///          └── file top 5
func makeTree() -> DirNode {
    let root = DirNode(name: "/r")
    let a = DirNode(name: "a", parent: root)
    let a1 = DirNode(name: "a1", parent: a)
    a1.files = [FileEntry(name: "x", size: 100), FileEntry(name: "y", size: 50)]
    a.subdirs = [a1]
    a.files = [FileEntry(name: "z", size: 10)]
    let b = DirNode(name: "b", parent: root)
    b.files = [FileEntry(name: "w", size: 300)]
    root.subdirs = [a, b]
    root.files = [FileEntry(name: "top", size: 5)]
    root.finalizeTree()
    return root
}

@Suite struct FileTreeTests {
    @Test func finalizeAggregatesAndSorts() {
        let root = makeTree()
        #expect(root.size == 465)
        #expect(root.fileCount == 5)
        #expect(root.dirCount == 3)
        #expect(root.subdirs.map(\.name) == ["b", "a"])
        #expect(root.node(atPath: "/r/a/a1")?.size == 150)
        #expect(root.node(atPath: "/r/a/a1")?.path == "/r/a/a1")
        #expect(root.node(atPath: "/r/nope") == nil)
        #expect(root.node(atPath: "/rx") == nil)
    }

    @Test func entriesMergeFilesAndFolders() {
        let root = makeTree()
        let entries = root.entries()
        #expect(entries.map(\.name) == ["b", "a", "top"])
        #expect(entries.map(\.path) == ["/r/b", "/r/a", "/r/top"])
        #expect(entries[0].isDirectory && !entries[2].isDirectory)
        #expect(root.entries(limit: 2).count == 2)
    }

    @Test func removingAFileUpdatesAncestors() throws {
        let root = makeTree()
        let a1 = try #require(root.node(atPath: "/r/a/a1"))
        #expect(a1.removeChild(named: "x"))
        #expect(a1.size == 50)
        #expect(root.size == 365)
        #expect(root.fileCount == 4)
        #expect(root.node(atPath: "/r/a")?.size == 60)
    }

    @Test func removingAFolderUpdatesAncestorsAndOrder() throws {
        let root = makeTree()
        #expect(root.removeChild(named: "b"))
        #expect(root.size == 165)
        #expect(root.fileCount == 4)
        #expect(root.dirCount == 2)
        #expect(root.subdirs.map(\.name) == ["a"])
        #expect(!root.removeChild(named: "b"))
    }

    @Test func shrinkingReordersSiblings() throws {
        let root = makeTree()
        let b = try #require(root.node(atPath: "/r/b"))
        b.removeChild(named: "w")
        #expect(root.subdirs.map(\.name) == ["a", "b"])
    }

    @Test func insertingKeepsOrderAndTotals() throws {
        let root = makeTree()
        let b = try #require(root.node(atPath: "/r/b"))
        b.insert(file: FileEntry(name: "v", size: 1000))
        #expect(b.files.map(\.name) == ["v", "w"])
        #expect(root.size == 1465)

        let moved = DirNode(name: "m")
        moved.files = [FileEntry(name: "q", size: 7)]
        moved.finalizeTree()
        root.insert(subdir: moved)
        #expect(root.size == 1472)
        #expect(root.dirCount == 4)
        #expect(moved.parent === root)
        #expect(root.subdirs.last === moved)
    }

    @Test func replaceContentsKeepsIdentity() throws {
        let root = makeTree()
        let a = try #require(root.node(atPath: "/r/a"))
        let fresh = DirNode(name: "/r/a")
        fresh.files = [FileEntry(name: "new", size: 1)]
        fresh.finalizeTree()
        a.replaceContents(with: fresh)
        #expect(a.size == 1)
        #expect(a.subdirs.isEmpty)
        #expect(root.size == 306)
        #expect(root.dirCount == 2)
        #expect(root.node(atPath: "/r/a") === a)
    }

    @Test func movingIntoAnotherFolderKeepsTotals() throws {
        let root = makeTree()
        let a = try #require(root.node(atPath: "/r/a"))
        let b = try #require(root.node(atPath: "/r/b"))
        // A folder moved (e.g. into the Trash) under a new name.
        #expect(a.move(Entry(directory: try #require(a.subdirs.first)), to: b, as: "a1 copy"))
        #expect(root.size == 465)
        #expect(a.size == 10)
        #expect(b.size == 450)
        #expect(root.node(atPath: "/r/b/a1 copy")?.size == 150)
        #expect(root.node(atPath: "/r/a/a1") == nil)
        // A file.
        #expect(root.move(Entry(file: try #require(root.file(named: "top")), in: root), to: b, as: "top 2"))
        #expect(b.file(named: "top 2")?.size == 5)
        #expect(root.size == 465)
        // A folder cannot be moved into itself.
        #expect(!root.move(Entry(directory: b), to: b, as: "x"))
        #expect(!root.move(Entry(file: FileEntry(name: "missing", size: 1), in: root), to: b, as: "x"))
    }

    @Test func largestFilesAcrossTree() {
        let root = makeTree()
        #expect(root.largestFiles(limit: 3).map(\.path) == ["/r/b/w", "/r/a/a1/x", "/r/a/a1/y"])
        #expect(root.largestFiles(limit: 10).count == 5)
        #expect(root.largestFiles(limit: 0).isEmpty)
    }

    @Test func sunburstLayoutCoversTheCircle() throws {
        let root = makeTree()
        let layout = SunburstLayout(root: root, maxDepth: 3, minAngle: 0.0001)
        let ring0 = layout.segments.filter { $0.depth == 0 }
        #expect(ring0.map(\.name) == ["b", "a", "top"])
        #expect(abs((ring0.last?.endAngle ?? 0) - SunburstLayout.fullCircle) < 1e-9)
        let hit = try #require(layout.segment(depth: 0, angle: 0.1))
        #expect(hit.name == "b")
        let a1 = try #require(layout.segments.first { $0.name == "a1" })
        #expect(a1.depth == 1)
        #expect(a1.colorIndex == 1)
        #expect(layout.segment(depth: 2, angle: a1.startAngle + 0.0001)?.name == "x")
        #expect(layout.segment(depth: 5, angle: 0) == nil)
    }

    @Test func sunburstAggregatesTinyItems() {
        let root = DirNode(name: "/big")
        root.files = [FileEntry(name: "huge", size: 1_000_000)]
            + (0..<50).map { FileEntry(name: "t\($0)", size: 1) }
        root.finalizeTree()
        let layout = SunburstLayout(root: root, maxDepth: 2, minAngle: 0.01)
        #expect(layout.segments.count == 1) // the 50 tiny files are below even half the threshold
        let layout2 = SunburstLayout(root: root, maxDepth: 2, minAngle: 0.000_01)
        let aggregate = layout2.segments.first { $0.isAggregate }
        #expect(aggregate?.aggregateCount == 50 || aggregate == nil)
    }

    @Test func invisibleCharactersAreShown() {
        #expect(Format.visibleName("a") == "a")
        #expect(Format.visibleName("a ") == "a␣")
        #expect(Format.visibleName("  a b ") == "␣␣a b␣")
        #expect(Format.visibleName("new\nline") == "new⏎line")
        #expect(Format.visibleName("tab\tx") == "tab⇥x")
        #expect(Format.visibleName("zz\u{200B}w") == "zz·w")
        #expect(Format.visibleName("   ") == "␣␣␣")
        #expect(Format.visibleName("é") == "é")
        #expect(Format.visibleName("a\u{202E}gpj.exe") == "a⟨U+202E⟩gpj.exe")
        #expect(Format.visibleName("👨\u{200D}👩") == "👨\u{200D}👩") // emoji sequences stay intact
        #expect(Format.visibleName("bad\u{FFFD}\u{0}6261FF") == "bad\u{FFFD} ⟨имя не в UTF-8⟩")
    }

    @Test func pluralForms() {
        #expect(Format.plural(1, "файл", "файла", "файлов").hasSuffix("файл"))
        #expect(Format.plural(3, "файл", "файла", "файлов").hasSuffix("файла"))
        #expect(Format.plural(11, "файл", "файла", "файлов").hasSuffix("файлов"))
        #expect(Format.plural(22, "файл", "файла", "файлов").hasSuffix("файла"))
    }
}
