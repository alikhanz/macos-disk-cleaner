import Testing
@testable import DiskCleanerCore

@Suite struct DeletionPolicyTests {
    let home = "/Users/tester"
    let volumes = ["/", "/Volumes/External"]

    func reason(_ path: String, root: String = "/") -> String? {
        DeletionPolicy.protectionReason(for: path, scanRoot: root, volumeRoots: volumes, home: home)
    }

    @Test func protectsSystemAndStructuralFolders() {
        let protected = [
            "/", "/Users", "/Applications", "/Library", "/System", "/usr", "/bin", "/sbin", "/private", "/opt",
            "/pkg", "/cores", "/Volumes", "/AppleInternal", "/anything-at-top-level",
            "/System/Library", "/System/Library/Caches/x", "/usr/bin/ls", "/usr/local", "/bin/sh", "/sbin/x",
            "/System/Volumes/Data", "/System/Volumes/Data/Users", "/System/Volumes/Data/MobileSoftwareUpdate",
            "/private/var", "/private/etc", "/private/tmp", "/Users/Shared",
            home, home + "/Library", home + "/Desktop", home + "/Documents", home + "/Downloads",
            home + "/Pictures", home + "/Music", home + "/Movies", home + "/.Trash",
            "/Volumes/External",
        ]
        for path in protected {
            #expect(reason(path) != nil, "\(path) must be protected")
        }
    }

    @Test func allowsOrdinaryContent() {
        let allowed = [
            "/Applications/Some.app", "/usr/local/bin/tool", "/usr/local/Cellar", home + "/Downloads/movie.mkv",
            home + "/Library/Caches/com.example", home + "/Documents/old", home + "/.Trash/file",
            "/Volumes/External/Backups", "/System/Volumes/Data/MobileSoftwareUpdate/x",
            "/private/var/folders/xx/cache", "/Library/Caches/x",
        ]
        for path in allowed {
            #expect(reason(path) == nil, "\(path) should be deletable")
        }
    }

    @Test func dataVolumeSpellingsAreJudgedLikeTheirFirmlinkedPaths() {
        let data = "/System/Volumes/Data"
        for path in [data + "/Users", data + home, data + home + "/Documents", data + home + "/Library",
                     data + "/private/var", data + "/System/Library", data + "/usr/libexec",
                     data + "/Applications", data + "/MobileSoftwareUpdate"] {
            #expect(reason(path, root: data) != nil, "\(path) must be protected")
        }
        for path in [data + home + "/Documents/old.zip", data + "/usr/local/bin/x",
                     data + "/private/var/folders/cache", data + "/MobileSoftwareUpdate/x"] {
            #expect(reason(path, root: data) == nil, "\(path) should be deletable")
        }
    }

    @Test func protectsTheScanRootItself() {
        #expect(reason(home + "/Projects", root: home + "/Projects") != nil)
        #expect(reason(home + "/Projects/a", root: home + "/Projects") == nil)
    }

    @Test func lookalikePrefixesAreNotConfused() {
        // "/usr/localx" is not "/usr/local/…"; "/Systemx" is a top-level folder anyway.
        #expect(reason("/usr/localx/a") != nil) // still under /usr/
        #expect(reason(home + "/Library2") == nil)
        #expect(reason(home + "/Library ") == nil)
    }

    @Test func nestedSelectionsAreDroppedByPathBoundary() {
        let root = DirNode(name: "/r")
        let dir = DirNode(name: "dir", parent: root, fileID: 1)
        let dir2 = DirNode(name: "dir2", parent: root, fileID: 2)
        dir.files = [FileEntry(name: "x", size: 5, fileID: 3)]
        dir2.files = [FileEntry(name: "y", size: 7, fileID: 4)]
        root.subdirs = [dir, dir2]
        root.finalizeTree()

        let picked = [
            Entry(directory: dir), Entry(file: dir.files[0], in: dir),   // inside "dir" → dropped
            Entry(file: dir2.files[0], in: dir2),                         // "dir2/…" is NOT inside "dir"
            Entry(directory: dir),                                        // duplicate → dropped
        ]
        let plan = DeletionPolicy.removingNested(picked)
        #expect(plan.map(\.path).sorted() == ["/r/dir", "/r/dir2/y"])
    }
}

@Suite struct ByteExactIdentityTests {
    let nfc = "\u{E9}"        // é as one code point
    let nfd = "e\u{301}"      // e + combining acute

    @Test func swiftStringsConsiderThemEqualButIDsDoNot() {
        #expect(nfc == nfd) // the trap: Swift's == uses canonical equivalence
        #expect(EntryID("/a/" + nfc) != EntryID("/a/" + nfd))
        #expect(Set([EntryID("/a/" + nfc), EntryID("/a/" + nfd)]).count == 2)
        #expect(EntryID("/a/" + nfc) == EntryID("/a/\u{E9}"))
    }

    @Test func treeOperationsPickTheExactName() throws {
        // Such siblings cannot exist on APFS, but can on other file systems (network shares…).
        let root = DirNode(name: "/r")
        let composed = DirNode(name: nfc, parent: root, fileID: 10)
        let decomposed = DirNode(name: nfd, parent: root, fileID: 11)
        composed.files = [FileEntry(name: "c", size: 1, fileID: 12)]
        decomposed.files = [FileEntry(name: "d", size: 2, fileID: 13)]
        root.subdirs = [composed, decomposed]
        root.files = [FileEntry(name: "f" + nfc, size: 3, fileID: 14), FileEntry(name: "f" + nfd, size: 4, fileID: 15)]
        root.finalizeTree()

        #expect(root.node(atPath: "/r/" + nfc) === composed)
        #expect(root.node(atPath: "/r/" + nfd) === decomposed)
        #expect(root.node(atPath: "/r/" + nfd + "/") == nil)

        let entries = root.entries()
        #expect(Set(entries.map(\.id)).count == 4)
        let decomposedFile = try #require(entries.first { !$0.isDirectory && $0.name.utf8.elementsEqual(("f" + nfd).utf8) })
        #expect(decomposedFile.fileID == 15)

        #expect(root.remove(decomposedFile))
        #expect(root.files.map(\.fileID) == [14])
        #expect(root.removeChild(named: nfd))
        #expect(root.subdirs.map { $0 === composed } == [true])
    }

    @Test func removeFileChecksInodeWhenKnown() {
        let root = DirNode(name: "/r")
        root.files = [FileEntry(name: "f", size: 1, fileID: 7)]
        #expect(root.removeFile(named: "f", fileID: 8) == nil)
        #expect(root.removeFile(named: "f", fileID: 7)?.fileID == 7)
    }
}
