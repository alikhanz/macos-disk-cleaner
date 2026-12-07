import Darwin
import Foundation

/// Moves objects to the Trash through Finder, for objects this app is not allowed to change
/// (owned by root, locked, apps protected by macOS). Finder asks for Touch ID or an administrator
/// password itself, exactly as when deleting by hand, and "Put Back" works afterwards.
///
/// Safety: every target is verified (`FileRemover.check`) right before Finder is asked, and every
/// path Finder reports back is matched by inode, volume and creation time; anything else that
/// landed in the Trash is reported as `.trashedUnexpected`.
public enum FinderTrash {
    /// The AppleScript run by `osascript`; the paths arrive as arguments, never inside the script.
    static let script = [
        "on run argv",
        "  set targets to {}",
        "  repeat with p in argv",
        "    set end of targets to (POSIX file (p as text)) as alias",
        "  end repeat",
        "  with timeout of 3600 seconds",
        "    tell application \"Finder\" to set trashed to delete targets",
        "  end timeout",
        "  if class of trashed is not list then set trashed to {trashed}",
        "  set out to \"\"",
        "  repeat with t in trashed",
        "    set out to out & (quoted form of POSIX path of (t as alias)) & linefeed",
        "  end repeat",
        "  return out",
        "end run",
    ]

    public static func moveToTrash(_ targets: [RemovalTarget]) -> [RemovalOutcome] {
        var outcomes = [RemovalOutcome?](repeating: nil, count: targets.count)
        var batch: [Int] = []
        for (index, target) in targets.enumerated() {
            if let refusal = FileRemover.check(target) {
                outcomes[index] = .refused(refusal)
            } else {
                batch.append(index)
            }
        }
        guard !batch.isEmpty else { return outcomes.map { $0! } }

        let result = runOsascript(batch.map { targets[$0].path })
        switch result {
        case .failure(let error):
            let message = error.message
            for index in batch {
                // Finder may have moved some items before failing: look where each one is now.
                outcomes[index] = FileRemover.check(targets[index]) == .missing
                    ? .trashed(newPath: nil)
                    : .failed(message: message, stillExists: true)
            }
        case .success(let reported):
            // First match every reported path to a verified target by inode, volume and creation time.
            var unmatched = Set(batch)
            var foreign: [String] = []
            for path in reported {
                var info = stat()
                if lstat(path, &info) == 0,
                   let index = unmatched.sorted().first(where: { FileRemover.matches(info, targets[$0]) }) {
                    outcomes[index] = .trashed(newPath: path)
                    unmatched.remove(index)
                } else {
                    foreign.append(path)
                }
            }
            // Then account for the rest. A path that matches no target means Finder moved something
            // other than what was verified: every such path is reported.
            for index in unmatched.sorted() {
                let moved = FileRemover.check(targets[index]) == .missing
                if let path = foreign.popLast() {
                    outcomes[index] = .trashedUnexpected(path: path)
                } else {
                    outcomes[index] = moved
                        ? .trashed(newPath: nil)
                        : .failed(message: "Finder не переместил объект.", stillExists: true)
                }
            }
            if !foreign.isEmpty, let last = batch.last {
                // More foreign paths than targets left: keep them visible too.
                outcomes[last] = .trashedUnexpected(path: foreign.joined(separator: "\n"))
            }
        }
        return outcomes.map { $0 ?? .failed(message: "Нет результата.", stillExists: true) }
    }

    private struct ScriptError: Error {
        let message: String
    }

    private static func runOsascript(_ paths: [String]) -> Result<[String], ScriptError> {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/osascript")
        process.arguments = script.flatMap { ["-e", $0] } + paths
        let output = Pipe(), errors = Pipe()
        process.standardOutput = output
        process.standardError = errors
        do {
            try process.run()
        } catch {
            return .failure(ScriptError(message: error.localizedDescription))
        }
        let data = output.fileHandleForReading.readDataToEndOfFile()
        let errorData = errors.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        guard process.terminationStatus == 0 else {
            return .failure(ScriptError(message: explain(String(decoding: errorData, as: UTF8.self))))
        }
        return .success(parseQuotedLines(String(decoding: data, as: UTF8.self)).map(trimmingTrailingSlash))
    }

    static func explain(_ stderr: String) -> String {
        let code = stderr.range(of: #"\((-?\d+)\)\s*$"#, options: .regularExpression)
            .flatMap { Int(stderr[$0].trimmingCharacters(in: CharacterSet(charactersIn: "() \n"))) }
        switch code {
        case -128:
            return "Отменено."
        case -1743:
            return "Нет разрешения управлять Finder. Включите его: Системные настройки → Конфиденциальность и безопасность → Автоматизация → Disk Cleaner → Finder."
        case -1712:
            return "Finder не ответил вовремя."
        default:
            let text = stderr.trimmingCharacters(in: .whitespacesAndNewlines)
            return text.isEmpty ? "Finder не смог переместить объекты." : "Finder: \(text)"
        }
    }

    /// Splits output made of shell-quoted paths (`'a'\''b'`), one per line. Newlines inside quotes
    /// belong to the path.
    static func parseQuotedLines(_ text: String) -> [String] {
        var result: [String] = []
        var current = "", inQuotes = false, hasToken = false
        var iterator = text.makeIterator()
        while let character = iterator.next() {
            if inQuotes {
                if character == "'" { inQuotes = false } else { current.append(character) }
                continue
            }
            switch character {
            case "'":
                inQuotes = true
                hasToken = true
            case "\\":
                if let next = iterator.next() { current.append(next) }
                hasToken = true
            case "\n", "\r\n":
                if hasToken { result.append(current) }
                current = ""
                hasToken = false
            default:
                current.append(character)
                hasToken = true
            }
        }
        if hasToken { result.append(current) }
        return result
    }

    private static func trimmingTrailingSlash(_ path: String) -> String {
        path.count > 1 && path.hasSuffix("/") ? String(path.dropLast()) : path
    }
}
