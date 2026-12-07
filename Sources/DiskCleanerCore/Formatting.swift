import Foundation

public enum Format {
    public static func bytes(_ value: Int64) -> String {
        value.formatted(.byteCount(style: .file))
    }

    public static func count(_ value: Int) -> String {
        value.formatted(.number)
    }

    public static func percent(_ fraction: Double) -> String {
        if fraction > 0, fraction < 0.001 {
            return "<" + 0.001.formatted(.percent.precision(.fractionLength(1)))
        }
        return fraction.formatted(.percent.precision(.fractionLength(fraction < 0.1 ? 1 : 0)))
    }

    public static func duration(_ seconds: TimeInterval) -> String {
        Duration.seconds(seconds).formatted(.units(allowed: [.minutes, .seconds], width: .abbreviated,
                                                   fractionalPart: .show(length: seconds < 10 ? 1 : 0)))
    }

    /// A file name with invisible characters made visible, so that e.g. "a" and "a " or a name
    /// containing a line break cannot be mistaken for another in the UI.
    public static func visibleName(_ name: String) -> String {
        // Placeholder for a name that is not valid UTF-8 (see DiskScanner.placeholderName).
        if let nul = name.utf8.firstIndex(of: 0) {
            return visibleName(String(name[..<nul])) + " ⟨имя не в UTF-8⟩"
        }
        var result = ""
        for scalar in name.unicodeScalars {
            switch scalar {
            case "\n", "\r": result += "⏎"
            case "\t": result += "⇥"
            case _ where scalar.properties.generalCategory == .control: result += "�"
            case "\u{200B}", "\u{FEFF}", "\u{2060}": result += "·"
            // Bidirectional controls can make a name display reversed or disguised.
            case "\u{202A}"..."\u{202E}", "\u{2066}"..."\u{2069}", "\u{200E}", "\u{200F}", "\u{061C}":
                result += "⟨U+" + String(scalar.value, radix: 16, uppercase: true) + "⟩"
            default: result.unicodeScalars.append(scalar)
            }
        }
        // Leading and trailing spaces.
        let leading = result.prefix { $0 == " " }.count
        let trailing = result.reversed().prefix { $0 == " " }.count
        if leading == result.count { return String(repeating: "␣", count: leading) }
        if leading > 0 || trailing > 0 {
            result = String(repeating: "␣", count: leading)
                + result.dropFirst(leading).dropLast(trailing)
                + String(repeating: "␣", count: trailing)
        }
        return result
    }

    /// Russian plural form: 1 файл, 2 файла, 5 файлов.
    public static func plural(_ n: Int, _ one: String, _ few: String, _ many: String) -> String {
        let mod10 = n % 10, mod100 = n % 100
        let word: String
        if mod10 == 1 && mod100 != 11 {
            word = one
        } else if (2...4).contains(mod10) && !(12...14).contains(mod100) {
            word = few
        } else {
            word = many
        }
        return "\(count(n)) \(word)"
    }
}
