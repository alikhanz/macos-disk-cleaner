import Darwin
import Foundation
import Testing
@testable import DiskCleanerCore

/// Objects this process may not change must be reported as needing authorization, with nothing
/// deleted at all (never a half-deleted app bundle).
@Suite(.serialized) struct AuthorizationTests {
    func needsAuthorization(_ outcome: RemovalOutcome) -> Bool {
        if case .needsAuthorization = outcome { return true }
        return false
    }

    @Test func folderWithReadOnlySubfolderIsLeftWhole() async throws {
        let tree = try TempTree()
        try tree.dir("App.app/Contents/MacOS")
        try tree.dir("App.app/Contents/Resources")
        try tree.file("App.app/Contents/Info.plist", bytes: 100)
        try tree.file("App.app/Contents/Resources/icon.icns", bytes: 100)
        try tree.file("App.app/Contents/MacOS/App", bytes: 100)
        chmod(tree.path("App.app/Contents/MacOS"), 0o555) // like a root-owned part of a bundle
        defer { chmod(tree.path("App.app/Contents/MacOS"), 0o755) }
        let root = try await scan(tree.root)
        let before = snapshot(tree.root)

        let outcome = FileRemover.remove(RemovalTarget(try entry(root, tree.path("App.app"))), mode: .deletePermanently)
        #expect(needsAuthorization(outcome), "\(outcome)")
        #expect(snapshot(tree.root) == before)
    }

    @Test func unreadableSubfolderIsLeftWhole() async throws {
        let tree = try TempTree()
        try tree.dir("data/secret")
        try tree.file("data/secret/x.bin", bytes: 100)
        try tree.file("data/visible.bin", bytes: 100)
        let root = try await scan(tree.root)
        chmod(tree.path("data/secret"), 0o000)
        defer { chmod(tree.path("data/secret"), 0o755) }
        let before = snapshot(tree.root)

        let outcome = FileRemover.remove(RemovalTarget(try entry(root, tree.path("data"))), mode: .deletePermanently)
        #expect(needsAuthorization(outcome), "\(outcome)")
        #expect(snapshot(tree.root) == before)
    }

    @Test func fileInReadOnlyFolder() async throws {
        let tree = try TempTree()
        try tree.dir("ro")
        try tree.file("ro/f.bin", bytes: 100)
        let root = try await scan(tree.root)
        chmod(tree.path("ro"), 0o555)
        defer { chmod(tree.path("ro"), 0o755) }
        let before = snapshot(tree.root)

        let outcome = FileRemover.remove(RemovalTarget(try entry(root, tree.path("ro/f.bin"))), mode: .deletePermanently)
        #expect(needsAuthorization(outcome), "\(outcome)")
        #expect(snapshot(tree.root) == before)
    }

    @Test func lockedFilesNeedAuthorization() async throws {
        let tree = try TempTree()
        try tree.dir("folder")
        try tree.file("folder/locked.bin", bytes: 100)
        try tree.file("folder/free.bin", bytes: 100)
        try tree.file("alone-locked.bin", bytes: 100)
        #expect(chflags(tree.path("folder/locked.bin"), UInt32(UF_IMMUTABLE)) == 0)
        #expect(chflags(tree.path("alone-locked.bin"), UInt32(UF_IMMUTABLE)) == 0)
        defer {
            chflags(tree.path("folder/locked.bin"), 0)
            chflags(tree.path("alone-locked.bin"), 0)
        }
        let root = try await scan(tree.root)
        let before = snapshot(tree.root)

        for path in ["folder", "alone-locked.bin"] {
            let outcome = FileRemover.remove(RemovalTarget(try entry(root, tree.path(path))), mode: .deletePermanently)
            #expect(needsAuthorization(outcome), "\(path): \(outcome)")
        }
        #expect(snapshot(tree.root) == before)
    }

    @Test func ordinaryObjectsNeedNothing() async throws {
        let tree = try TempTree()
        try tree.dir("a/b")
        try tree.file("a/b/c.bin", bytes: 100)
        let root = try await scan(tree.root)
        let folder = open(tree.root, O_RDONLY | O_DIRECTORY)
        defer { close(folder) }
        #expect(FileRemover.preflight("a", in: folder) == nil)
        #expect(FileRemover.remove(RemovalTarget(try entry(root, tree.path("a"))), mode: .deletePermanently) == .deleted)
    }

    @Test func finderIsNotAskedWhenNothingVerifies() async throws {
        let tree = try TempTree()
        try tree.file("a.bin", bytes: 100)
        try tree.file("b.bin", bytes: 100)
        let root = try await scan(tree.root)
        let a = RemovalTarget(try entry(root, tree.path("a.bin")))
        let forged = RemovalTarget(path: tree.path("b.bin"), fileID: a.fileID, birthTime: a.birthTime,
                                   isDirectory: false, devices: a.devices)
        try FileManager.default.removeItem(atPath: tree.path("a.bin"))
        let before = snapshot(tree.root)

        let outcomes = FinderTrash.moveToTrash([a, forged])
        #expect(outcomes == [.refused(.missing), .refused(.changed)])
        #expect(snapshot(tree.root) == before)
    }

    @Test func finderOutputParsing() {
        #expect(FinderTrash.parseQuotedLines("'/Users/x/.Trash/A.app/'\n") == ["/Users/x/.Trash/A.app/"])
        #expect(FinderTrash.parseQuotedLines("'/a b/c'\n'/d'\\''e'\n") == ["/a b/c", "/d'e"])
        #expect(FinderTrash.parseQuotedLines("'/new\nline'\n") == ["/new\nline"])
        #expect(FinderTrash.parseQuotedLines("") == [])
    }

    @Test func finderErrorsAreExplained() {
        #expect(FinderTrash.explain("execution error: User canceled. (-128)") == "Отменено.")
        #expect(FinderTrash.explain("execution error: Not authorized to send Apple events to Finder. (-1743)")
            .contains("Автоматизация"))
        #expect(FinderTrash.explain("boom (-50)").hasPrefix("Finder:"))
    }
}
