import Foundation

/// Rules about what may be deleted, independent of the UI.
public enum DeletionPolicy {
    /// Why `path` must not be deleted, or nil when it may be.
    ///
    /// - Parameters:
    ///   - scanRoot: the folder being analysed (it cannot delete itself from its own view).
    ///   - volumeRoots: mount points of all volumes.
    ///   - home: the user's home folder.
    public static func protectionReason(for path: String, scanRoot: String, volumeRoots: [String],
                                        home: String) -> String? {
        let p = EntryID(path)
        if p == EntryID(scanRoot) {
            return "Это папка, которая сейчас анализируется. Выберите элементы внутри неё."
        }
        if volumeRoots.contains(where: { EntryID($0) == p }) || p == EntryID("/") {
            return "Это корень диска."
        }
        // On the startup disk "/System/Volumes/Data/Users/me" is the same folder as "/Users/me"
        // (firmlinks). Judge both spellings, so a scan of the data volume cannot bypass the rules.
        let dataVolume = "/System/Volumes/Data"
        if hasBytePrefix(path, dataVolume + "/") {
            if isDirectChild(path, of: dataVolume) {
                return "Это папка верхнего уровня загрузочного диска. Её удаление может нарушить работу macOS."
            }
            let alias = String(decoding: path.utf8.dropFirst(dataVolume.utf8.count), as: UTF8.self)
            if let reason = rules(for: alias, home: home) { return reason }
            return nil
        }
        return rules(for: path, home: home)
    }

    private static func rules(for path: String, home: String) -> String? {
        let p = EntryID(path)
        let essential = [
            "/System/Volumes/Data", "/private/var", "/private/etc", "/private/tmp", "/Users/Shared",
            home, home + "/Library", home + "/Desktop", home + "/Documents", home + "/Downloads",
            home + "/Pictures", home + "/Music", home + "/Movies", home + "/Public",
            home + "/Applications", home + "/.Trash",
        ]
        if essential.contains(where: { EntryID($0) == p }) {
            return "Это системная или служебная папка macOS. Удаляйте содержимое внутри неё."
        }
        // Top-level folders of the startup disk: /Applications, /Users, /opt…
        if isDirectChild(path, of: "/") {
            return "Это папка верхнего уровня загрузочного диска. Её удаление может нарушить работу macOS."
        }
        for prefix in ["/System/", "/usr/", "/bin/", "/sbin/"] where hasBytePrefix(path, prefix) {
            if hasBytePrefix(path, "/usr/local/") || hasBytePrefix(path, "/System/Volumes/Data/") { continue }
            return "Этот путь защищён системой (SIP), macOS не позволит его изменить."
        }
        return nil
    }

    /// Removes entries that lie inside another selected folder (deleting the folder covers them)
    /// and duplicates; the result is sorted largest first.
    public static func removingNested(_ entries: [Entry]) -> [Entry] {
        var seen = Set<EntryID>()
        let unique = entries.filter { seen.insert($0.id).inserted }
        let folders = unique.filter(\.isDirectory).map { $0.path + "/" }
        return unique
            .filter { entry in !folders.contains { hasBytePrefix(entry.path, $0) } }
            .sorted { $0.size > $1.size }
    }

    static func hasBytePrefix(_ path: String, _ prefix: String) -> Bool {
        path.utf8.starts(with: prefix.utf8)
    }

    static func isDirectChild(_ path: String, of folder: String) -> Bool {
        let prefix = folder.utf8.last == UInt8(ascii: "/") ? folder : folder + "/"
        guard hasBytePrefix(path, prefix) else { return false }
        let rest = path.utf8.dropFirst(prefix.utf8.count)
        return !rest.isEmpty && !rest.contains(UInt8(ascii: "/"))
    }
}
