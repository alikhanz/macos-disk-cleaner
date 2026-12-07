import Darwin
import Foundation

public enum RemovalMode: Sendable {
    case moveToTrash
    case deletePermanently
}

/// What is to be deleted: a path plus what the scan saw there.
public struct RemovalTarget: Sendable, Equatable {
    public let path: String
    /// Inode number seen during the scan.
    public let fileID: UInt64
    /// Creation time seen during the scan, in nanoseconds since 1970 (0 if unknown).
    public let birthTime: Int64
    public let isDirectory: Bool
    /// Devices the scanned tree lives on (see `DirNode.devices`). Required.
    public let devices: Set<Int32>
    /// Whether the volume keeps inode numbers unique over time. FAT and exFAT reuse them, so there
    /// the creation time must match too.
    public let persistentIDs: Bool

    public init(path: String, fileID: UInt64, birthTime: Int64 = 0, isDirectory: Bool,
                devices: Set<Int32>, persistentIDs: Bool = true) {
        self.path = path
        self.fileID = fileID
        self.birthTime = birthTime
        self.isDirectory = isDirectory
        self.devices = devices
        self.persistentIDs = persistentIDs
    }

    public init(_ entry: Entry) {
        let root = (entry.node ?? entry.parent)?.root
        self.init(path: entry.path, fileID: entry.fileID, birthTime: entry.birthTime,
                  isDirectory: entry.isDirectory, devices: root?.devices ?? [],
                  persistentIDs: root?.hasPersistentIDs ?? false)
    }
}

/// Why a removal was not even attempted. In every case nothing on disk was changed.
public enum RemovalRefusal: Error, Sendable, Equatable {
    /// The path is not a plain absolute path to an object inside a folder.
    case invalidPath
    /// The scan could not record the object's identity, so it cannot be verified.
    case unverifiable
    /// Some component of the path is now a symbolic link.
    case symlinkInPath
    /// Nothing exists at the path any more.
    case missing
    /// Something else is at the path now (replaced, re-created, moved, other volume or type).
    case changed
    /// The containing folder could not be opened or inspected.
    case inaccessible(String)

    public var message: String {
        switch self {
        case .invalidPath:
            return "Некорректный путь."
        case .unverifiable:
            return "Не удалось надёжно опознать объект (например, имя не в UTF-8). Удалите его в Finder."
        case .symlinkInPath:
            return "Путь к объекту теперь проходит через символическую ссылку. Удаление отменено, пересканируйте папку."
        case .missing:
            return "Объекта уже нет на диске."
        case .changed:
            return "Объект на диске не совпадает с просканированным: его заменили, переместили или пересоздали. Удаление отменено, пересканируйте папку."
        case .inaccessible(let reason):
            return "Нет доступа к папке: \(reason)."
        }
    }
}

public enum RemovalOutcome: Sendable, Equatable {
    case deleted
    case trashed(newPath: String?)
    /// macOS put something into the Trash, but it is not the verified object (its path changed
    /// in the instant between the check and the move). Nothing was deleted; the user must look.
    case trashedUnexpected(path: String)
    /// A safety check failed before anything was changed.
    case refused(RemovalRefusal)
    /// macOS does not let this app change the object (owned by root, locked, protected app…).
    /// Nothing was deleted. Finder can still move it to the Trash after asking for Touch ID or an
    /// administrator password (see `FinderTrash`).
    case needsAuthorization(String)
    /// The operation was attempted and failed; a folder may have been emptied partially.
    case failed(message: String, stillExists: Bool)
}

/// Deletes files and folders found by a scan, making sure that what is deleted is the scanned
/// object and nothing outside it.
///
/// 1. The containing folder is opened with `O_NOFOLLOW_ANY`: no symbolic link anywhere in its path.
/// 2. The object's inode, type, volume (and creation time where inode numbers are reused) must
///    match the scan.
/// 3. Permanent deletion first renames the object, inside that open folder, to a unique name
///    (`renameatx_np(RENAME_EXCL)`) and verifies it again under that name — so whatever happens
///    to the original name afterwards, only the verified object is touched. If verification fails
///    the rename is undone.
/// 4. Folders are emptied by a walk that works only through open descriptors (`openat`, `fstatat`,
///    `unlinkat`): no path is ever resolved again, symlinks inside are removed but never followed,
///    and volumes mounted inside are left alone. (`removefile`/`removefileat` are not used: they
///    work on reconstructed absolute paths, which can be redirected while a long deletion runs.)
/// 5. Moving to the Trash goes through `FileManager.trashItem`, which works on paths; the result is
///    therefore verified afterwards and any mismatch is reported loudly.
public enum FileRemover {
    /// Test hook, called at named points of a removal with the folder descriptor at hand and the
    /// target path. Never set in the app.
    typealias Hook = @Sendable (_ point: String, _ folder: Int32, _ target: String) -> Void
    private static let hookLock = NSLock()
    nonisolated(unsafe) private static var hook: Hook?

    static func setTestHook(_ newHook: Hook?) {
        hookLock.withLock { hook = newHook }
    }

    private static func callHook(_ point: String, _ folder: Int32, _ target: String) {
        let current = hookLock.withLock { hook }
        current?(point, folder, target)
    }

    public static func remove(_ target: RemovalTarget, mode: RemovalMode) -> RemovalOutcome {
        raiseDescriptorLimit
        let located: Located
        switch locate(target) {
        case .failure(let refusal): return .refused(refusal)
        case .success(let value): located = value
        }
        defer { close(located.folder) }
        callHook("verified", located.folder, target.path)
        switch mode {
        case .deletePermanently:
            return deletePermanently(target, located)
        case .moveToTrash:
            return moveToTrash(target, located)
        }
    }

    /// The safety checks alone, without changing anything. Nil means the target matches.
    public static func check(_ target: RemovalTarget) -> RemovalRefusal? {
        switch locate(target) {
        case .failure(let refusal):
            return refusal
        case .success(let located):
            close(located.folder)
            return nil
        }
    }

    // MARK: - Verification

    private struct Located {
        let folder: Int32
        let parentPath: String
        let name: String
    }

    private static func locate(_ target: RemovalTarget) -> Result<Located, RemovalRefusal> {
        guard let (parentPath, name) = split(target.path) else { return .failure(.invalidPath) }
        guard target.fileID != 0, !target.devices.isEmpty,
              target.persistentIDs || target.birthTime != 0 else { return .failure(.unverifiable) }

        let folder = open(parentPath, O_RDONLY | O_DIRECTORY | O_NOFOLLOW_ANY | O_CLOEXEC)
        if folder < 0 {
            let code = errno
            switch code {
            case ELOOP: return .failure(.symlinkInPath)
            case ENOENT, ENOTDIR: return .failure(.missing)
            default: return .failure(.inaccessible(describe(code)))
            }
        }
        if let refusal = verify(name, in: folder, target) {
            close(folder)
            return .failure(refusal)
        }
        return .success(Located(folder: folder, parentPath: parentPath, name: name))
    }

    private static func verify(_ name: String, in folder: Int32, _ target: RemovalTarget) -> RemovalRefusal? {
        var info = stat()
        if fstatat(folder, name, &info, AT_SYMLINK_NOFOLLOW) != 0 {
            let code = errno
            return code == ENOENT || code == ENOTDIR ? .missing : .inaccessible(describe(code))
        }
        return matches(info, target) ? nil : .changed
    }

    static func matches(_ info: stat, _ target: RemovalTarget) -> Bool {
        let isDirectory = (info.st_mode & S_IFMT) == S_IFDIR
        guard UInt64(info.st_ino) == target.fileID, isDirectory == target.isDirectory,
              target.devices.contains(info.st_dev) else { return false }
        if target.birthTime != 0, birthTime(of: info) != target.birthTime { return false }
        return true
    }

    static func birthTime(of info: stat) -> Int64 {
        Int64(info.st_birthtimespec.tv_sec) * 1_000_000_000 + Int64(info.st_birthtimespec.tv_nsec)
    }

    // MARK: - Permanent deletion

    private static func deletePermanently(_ target: RemovalTarget, _ located: Located) -> RemovalOutcome {
        let folder = located.folder
        // Find out first whether everything can be deleted, so that a root-owned app bundle is
        // not left half-deleted when its first protected file is reached.
        switch preflight(located.name, in: folder) {
        case .none: break
        case .needsAuthorization(let reason): return .needsAuthorization(reason)
        case .impossible(let reason): return .failed(message: reason, stillExists: true)
        }
        let temporary = "DiskCleaner-deleting-" + String(UInt64.random(in: 0...UInt64.max), radix: 36)

        // Take the object out of reach of its old name, then check that it is the right one.
        let renamed = renameExclusively(from: located.name, to: temporary, in: folder)
        let current = renamed ? temporary : located.name
        callHook("renamed", folder, target.path)
        if let refusal = verify(current, in: folder, target) {
            if renamed, !renameExclusively(from: temporary, to: located.name, in: folder) {
                return .failed(message: "Вместо выбранного объекта на его месте оказался другой. Он не удалён, но остался под именем «\(temporary)» в папке «\(located.parentPath)»: переименуйте его обратно.", stillExists: true)
            }
            return .refused(refusal)
        }

        var failure: Int32 = 0
        if target.isDirectory {
            failure = removeDirectory(named: current, in: folder, target)
        } else if unlinkat(folder, current, 0) != 0 {
            failure = errno
        }
        if failure == 0 { return .deleted }

        // Failed (possibly part-way): give the rest of the object its name back.
        var info = stat()
        let stillExists = fstatat(folder, current, &info, AT_SYMLINK_NOFOLLOW) == 0
        var message = describe(failure)
        if renamed, stillExists, !renameExclusively(from: temporary, to: located.name, in: folder) {
            message += ". Остаток объекта находится под именем «\(temporary)»."
            return .failed(message: message, stillExists: stillExists)
        }
        if stillExists, failure == EACCES || failure == EPERM {
            return .needsAuthorization(message)
        }
        return .failed(message: message, stillExists: stillExists)
    }

    /// Renames within one open folder, failing if the destination exists. Returns false if the
    /// volume or permissions do not allow it (the deletion then proceeds without the rename).
    private static func renameExclusively(from old: String, to new: String, in folder: Int32) -> Bool {
        if renameatx_np(folder, old, folder, new, UInt32(RENAME_EXCL)) == 0 { return true }
        guard errno == ENOTSUP || errno == EINVAL else { return false }
        // No exclusive rename on this volume (e.g. FAT): the new name is random, check it is free.
        var info = stat()
        guard fstatat(folder, new, &info, AT_SYMLINK_NOFOLLOW) != 0, errno == ENOENT else { return false }
        return renameat(folder, old, folder, new) == 0
    }

    /// Deletes a directory and everything in it, working only through open descriptors.
    private static func removeDirectory(named name: String, in parent: Int32, _ target: RemovalTarget) -> Int32 {
        let directory = openat(parent, name, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        if directory < 0 { return errno }
        var info = stat()
        guard fstat(directory, &info) == 0, matches(info, target) else {
            close(directory)
            return ESTALE
        }
        let result = empty(directory, device: info.st_dev, target: target.path)
        close(directory)
        if result != 0 { return result }

        // The (now empty) directory must still be the one we emptied.
        var current = stat()
        guard fstatat(parent, name, &current, AT_SYMLINK_NOFOLLOW) == 0,
              current.st_ino == info.st_ino, current.st_dev == info.st_dev else { return ESTALE }
        return unlinkat(parent, name, AT_REMOVEDIR) == 0 ? 0 : errno
    }

    /// Removes the contents of an open directory. Returns 0 or the first error met; keeps going
    /// past errors so that as much as possible is removed, like Finder.
    ///
    /// Iterative (an explicit stack of open directories) so that deep trees cannot overflow the
    /// thread's stack.
    private static func empty(_ top: Int32, device: Int32, target: String) -> Int32 {
        struct Frame {
            let descriptor: Int32
            let names: [[CChar]]
            var next = 0
            /// Name inside the parent frame's directory; nil for `top`, which the caller owns.
            let nameInParent: [CChar]?
        }
        var firstError: Int32 = 0
        func record(_ code: Int32) { if firstError == 0 { firstError = code } }

        var stack: [Frame] = []
        switch entryNames(of: top) {
        case .success(let names): stack.append(Frame(descriptor: top, names: names, nameInParent: nil))
        case .failure(let error): return error.code
        }
        callHook("listed", top, target)

        while let last = stack.indices.last {
            guard stack[last].next < stack[last].names.count else {
                // Finished this directory: close it and remove it from its parent.
                let frame = stack.removeLast()
                if let name = frame.nameInParent, let parent = stack.last {
                    close(frame.descriptor)
                    if unlinkat(parent.descriptor, name, AT_REMOVEDIR) != 0, errno != ENOENT { record(errno) }
                }
                continue
            }
            let directory = stack[last].descriptor
            let name = stack[last].names[stack[last].next]
            stack[last].next += 1

            var info = stat()
            guard fstatat(directory, name, &info, AT_SYMLINK_NOFOLLOW) == 0 else {
                if errno != ENOENT { record(errno) }
                continue
            }
            guard (info.st_mode & S_IFMT) == S_IFDIR else {
                // Files, symlinks (the link itself), sockets…
                if unlinkat(directory, name, 0) != 0, errno != ENOENT { record(errno) }
                continue
            }
            // Another volume mounted here: never descend into it.
            guard info.st_dev == device else {
                record(EBUSY)
                continue
            }
            let child = openat(directory, name, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
            guard child >= 0 else {
                record(errno)
                continue
            }
            var opened = stat()
            guard fstat(child, &opened) == 0, opened.st_dev == device, opened.st_ino == info.st_ino else {
                close(child)
                record(ESTALE)
                continue
            }
            switch entryNames(of: child) {
            case .success(let names):
                stack.append(Frame(descriptor: child, names: names, nameInParent: name))
                callHook("listed", child, target)
            case .failure(let error):
                close(child)
                record(error.code)
            }
        }
        return firstError
    }

    /// Raw names (exact bytes, NUL-terminated) of a directory's entries, except "." and "..".
    private struct SystemError: Error {
        let code: Int32
    }

    private static func entryNames(of directory: Int32) -> Result<[[CChar]], SystemError> {
        // fdopendir takes ownership of the descriptor it is given.
        let duplicate = dup(directory)
        guard duplicate >= 0 else { return .failure(SystemError(code: errno)) }
        guard let stream = fdopendir(duplicate) else {
            let code = errno
            close(duplicate)
            return .failure(SystemError(code: code))
        }
        defer { closedir(stream) }
        rewinddir(stream)
        var names: [[CChar]] = []
        errno = 0
        while let entry = readdir(stream) {
            let length = Int(entry.pointee.d_namlen)
            let name: [CChar] = withUnsafeBytes(of: entry.pointee.d_name) { raw in
                Array(raw.bindMemory(to: CChar.self).prefix(length)) + [0]
            }
            if name == [46, 0] || name == [46, 46, 0] { continue } // "." and ".."
            names.append(name)
        }
        return errno == 0 ? .success(names) : .failure(SystemError(code: errno))
    }

    // MARK: - Trash

    private static func moveToTrash(_ target: RemovalTarget, _ located: Located) -> RemovalOutcome {
        // Built from the exact path bytes, so no Unicode normalization can change the target.
        let url = URL(fileURLWithFileSystemRepresentation: target.path, isDirectory: target.isDirectory,
                      relativeTo: nil)
        do {
            var resulting: NSURL?
            try FileManager.default.trashItem(at: url, resultingItemURL: &resulting)
            guard let newPath = resulting?.path else { return .trashed(newPath: nil) }
            // trashItem works on paths: make sure what landed in the Trash is the verified object.
            var info = stat()
            if lstat(newPath, &info) == 0, matches(info, target) {
                return .trashed(newPath: newPath)
            }
            return .trashedUnexpected(path: newPath)
        } catch {
            let nsError = error as NSError
            let message = nsError.localizedFailureReason ?? nsError.localizedDescription
            var info = stat()
            let stillExists = fstatat(located.folder, located.name, &info, AT_SYMLINK_NOFOLLOW) == 0
            if stillExists, isPermissionError(nsError) {
                return .needsAuthorization(message)
            }
            return .failed(message: message, stillExists: stillExists)
        }
    }

    // MARK: - Permissions

    enum Preflight: Equatable {
        case needsAuthorization(String)
        /// Not even an administrator can delete this (SIP, system immutable flags, a mounted volume).
        case impossible(String)
    }

    private static let systemFlags = UInt32(SF_RESTRICTED | SF_NOUNLINK | SF_IMMUTABLE | SF_APPEND)
    private static let userLockFlags = UInt32(UF_IMMUTABLE | UF_APPEND)

    /// Read-only walk: can this process delete `name` (in `folder`) and everything inside it?
    static func preflight(_ name: String, in folder: Int32) -> Preflight? {
        var item = stat()
        guard fstatat(folder, name, &item, AT_SYMLINK_NOFOLLOW) == 0 else { return nil }
        if let problem = removable(item, inFolder: folder) { return problem }
        guard (item.st_mode & S_IFMT) == S_IFDIR else { return nil }

        let device = item.st_dev
        let top = openat(folder, name, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        if top < 0 {
            return errno == EACCES || errno == EPERM ? .needsAuthorization(describe(errno)) : nil
        }
        var pending: [Int32] = [top]
        defer { pending.forEach { close($0) } }
        while let directory = pending.popLast() {
            defer { close(directory) }
            switch entryNames(of: directory) {
            case .failure(let error):
                if error.code == EACCES || error.code == EPERM { return .needsAuthorization(describe(error.code)) }
                return nil // other errors surface during the deletion itself
            case .success(let names):
                for child in names {
                    var info = stat()
                    guard fstatat(directory, child, &info, AT_SYMLINK_NOFOLLOW) == 0 else { continue }
                    if let problem = removable(info, inFolder: directory) { return problem }
                    guard (info.st_mode & S_IFMT) == S_IFDIR else { continue }
                    guard info.st_dev == device else {
                        return .impossible("Внутри смонтирован другой том. Сначала извлеките его.")
                    }
                    let sub = openat(directory, child, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
                    if sub < 0 {
                        if errno == EACCES || errno == EPERM { return .needsAuthorization(describe(errno)) }
                        continue
                    }
                    pending.append(sub)
                }
            }
        }
        return nil
    }

    /// Whether one object can be unlinked from the directory `folder` by this process.
    private static func removable(_ info: stat, inFolder folder: Int32) -> Preflight? {
        if info.st_flags & systemFlags != 0 {
            return .impossible("Объект защищён системой (SIP или системный флаг): удалить его нельзя даже администратору.")
        }
        if info.st_flags & userLockFlags != 0 {
            return .needsAuthorization("Объект заблокирован («Защита» в свойствах Finder).")
        }
        var folderInfo = stat()
        guard fstat(folder, &folderInfo) == 0 else { return nil }
        if folderInfo.st_flags & (systemFlags | userLockFlags) != 0 {
            return .needsAuthorization("Папка, в которой он лежит, защищена от изменений.")
        }
        // Removing an entry needs write and search permission on its folder…
        if faccessat(folder, ".", W_OK | X_OK, AT_EACCESS) != 0 {
            return .needsAuthorization("Нет прав на изменение папки (владелец: \(owner(folderInfo.st_uid))).")
        }
        // …and, in a sticky folder such as /private/tmp, owning the entry or the folder.
        let me = geteuid()
        if folderInfo.st_mode & S_ISVTX != 0, info.st_uid != me, folderInfo.st_uid != me, me != 0 {
            return .needsAuthorization("Объект принадлежит другому пользователю (\(owner(info.st_uid))).")
        }
        // A folder's own contents are covered by the walk: each of its children is checked against
        // it as `folder` above (write and search, ACLs included), and listing needs read access.
        return nil
    }

    private static func owner(_ uid: uid_t) -> String {
        guard let entry = getpwuid(uid), let name = entry.pointee.pw_name else { return "uid \(uid)" }
        return String(cString: name)
    }

    private static func isPermissionError(_ error: NSError) -> Bool {
        if error.domain == NSCocoaErrorDomain,
           [NSFileWriteNoPermissionError, NSFileReadNoPermissionError].contains(error.code) { return true }
        if error.domain == NSPOSIXErrorDomain, error.code == Int(EACCES) || error.code == Int(EPERM) { return true }
        if let underlying = error.userInfo[NSUnderlyingErrorKey] as? NSError { return isPermissionError(underlying) }
        return false
    }

    // MARK: - Helpers

    /// Splits "/a/b/c" into ("/a/b", "c"). Rejects anything that is not a plain absolute path.
    /// Works on UTF-8 bytes: a "/" followed by a combining mark is one `Character` in Swift and
    /// would not be split correctly as text.
    static func split(_ path: String) -> (String, String)? {
        let slash = UInt8(ascii: "/"), dot = UInt8(ascii: ".")
        let bytes = Array(path.utf8)
        guard bytes.first == slash, !bytes.contains(0) else { return nil }
        let parts = bytes.dropFirst().split(separator: slash, omittingEmptySubsequences: false)
        guard !parts.isEmpty, !parts.contains(where: { part in
            part.isEmpty || part.elementsEqual([dot]) || part.elementsEqual([dot, dot])
        }) else { return nil }
        let name = String(decoding: parts.last!, as: UTF8.self)
        let parent = parts.count == 1
            ? "/"
            : "/" + parts.dropLast().map { String(decoding: $0, as: UTF8.self) }.joined(separator: "/")
        return (parent, name)
    }

    /// Deep folders need one descriptor per level; GUI apps start with a limit of 256.
    private static let raiseDescriptorLimit: Void = {
        var limit = rlimit()
        guard getrlimit(RLIMIT_NOFILE, &limit) == 0 else { return }
        let wanted = min(limit.rlim_max, rlim_t(10_240))
        if limit.rlim_cur < wanted {
            limit.rlim_cur = wanted
            setrlimit(RLIMIT_NOFILE, &limit)
        }
    }()

    private static func describe(_ code: Int32) -> String {
        switch code {
        case ESTALE: return "объект изменился во время удаления"
        case EBUSY: return "внутри смонтирован другой том, он не тронут"
        default: return String(cString: strerror(code))
        }
    }
}
