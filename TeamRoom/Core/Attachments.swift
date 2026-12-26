import Foundation

/// A file a message names (1.6): one line `Attached: <path> (<type>, <size>)`, the same as in the web room
/// (team-console/public/files.mjs), so every teammate, the web page and this app read it alike.
struct Attachment: Identifiable, Hashable {
    let path: String
    let type: String
    let size: String

    var id: String { path }
    /// The file's own name again, without the time the PC puts in front of it.
    var name: String {
        let last = path.split(separator: "/").last.map(String.init) ?? path
        return last.replacingOccurrences(of: "^[0-9]{6}-", with: "", options: .regularExpression)
    }
    var ext: String { (name as NSString).pathExtension.lowercased() }
}

enum Attachments {
    static let perMessage = 50
    static let largest: Int64 = 1 << 30
    private static let expression = try? NSRegularExpression(pattern: #"^Attached: (\S+) \(([^(),\s]+), ([^()]+)\)$"#)

    static func line(path: String, type: String, size: Int64) -> String {
        "Attached: \(path) (\(type.isEmpty ? "application/octet-stream" : type), \(sizeText(size)))"
    }

    /// The words of a message and below them its files.
    static func join(_ words: String, _ lines: [String]) -> String {
        [words.trimmingCharacters(in: .whitespacesAndNewlines), lines.joined(separator: "\n")]
            .filter { !$0.isEmpty }
            .joined(separator: "\n\n")
    }

    /// A message as it is shown: its words without these lines, and the files they name.
    static func split(_ text: String) -> (words: String, files: [Attachment]) {
        guard let expression, text.contains("Attached: ") else { return (text, []) }
        var words: [String] = []
        var files: [Attachment] = []
        for line in text.components(separatedBy: "\n") {
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            let whole = trimmed as NSString
            if let match = expression.firstMatch(in: trimmed, range: NSRange(location: 0, length: whole.length)) {
                files.append(Attachment(path: whole.substring(with: match.range(at: 1)),
                                        type: whole.substring(with: match.range(at: 2)),
                                        size: whole.substring(with: match.range(at: 3))))
            } else {
                words.append(line)
            }
        }
        guard !files.isEmpty else { return (text, []) }
        return (words.joined(separator: "\n").trimmingCharacters(in: .whitespacesAndNewlines), files)
    }

    /// 512 bytes, 34 KB, 2.4 MB, 1 GB: the same words as in the web room and on the PC.
    static func sizeText(_ bytes: Int64) -> String {
        let units: [(Double, String)] = [(1_073_741_824, "GB"), (1_048_576, "MB"), (1024, "KB")]
        guard let (unit, name) = units.first(where: { Double(bytes) >= $0.0 }) else { return "\(bytes) bytes" }
        let value = Double(bytes) / unit
        if name == "GB" || (name == "MB" && value < 10) {
            let tenths = (value * 10).rounded() / 10
            return tenths == tenths.rounded() ? "\(Int(tenths)) \(name)" : String(format: "%.1f", tenths) + " \(name)"
        }
        return "\(Int(value.rounded())) \(name)"
    }
}
