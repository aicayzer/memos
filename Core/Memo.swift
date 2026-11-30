import Foundation
import Marfa

struct Memo: Identifiable, Codable, Equatable, Sendable {
    let id: UUID
    var markdown: String
    var favorite: Bool
    let createdAt: Date
    var updatedAt: Date

    var title: String { Memo.title(for: markdown) }

    static let untitled = "Untitled"

    /// The order every store lists memos in: favorites first, then most recently updated.
    static func listOrder(_ a: Memo, _ b: Memo) -> Bool {
        if a.favorite != b.favorite { return a.favorite }
        if a.updatedAt != b.updatedAt { return a.updatedAt > b.updatedAt }
        if a.createdAt != b.createdAt { return a.createdAt > b.createdAt }
        return a.id.uuidString < b.id.uuidString
    }

    /// The text added as a paragraph of its own: one blank line between, and the whole ending in a newline.
    static func appending(_ text: String, to markdown: String) -> String {
        var joined = markdown
        while joined.hasSuffix("\n\n") { joined.removeLast() }
        if !joined.isEmpty { joined += joined.hasSuffix("\n") ? "\n" : "\n\n" }
        joined += text
        return joined.hasSuffix("\n") ? joined : joined + "\n"
    }

    /// The title as a file name: path separators become dashes and long titles are cut, with the markdown extension.
    static func fileName(for title: String) -> String {
        var name = title.replacing(/[\/:]/, with: "-").trimmingCharacters(in: .whitespaces)
        // 80 characters reads as a name; the byte bound keeps a run of emoji inside the file system's 255.
        if name.count > 80 { name = String(name.prefix(80)) }
        while name.utf8.count > 200 { name.removeLast() }
        name = name.trimmingCharacters(in: .whitespaces)
        if name.isEmpty || name.first == "." { name = untitled }
        return name + ".md"
    }

    /// A shortened title for confirmation dialogs: at most `limit` characters and an ellipsis. A cut inside a word
    /// falls back to the end of the word before, unless that would give up most of the room.
    static func abbreviated(_ title: String, to limit: Int) -> String {
        guard title.count > limit else { return title }
        var cut = title.prefix(limit)
        if !title[cut.endIndex].isWhitespace, let space = cut.lastIndex(where: \.isWhitespace),
           cut.distance(from: cut.startIndex, to: space) >= limit / 2 {
            cut = cut[..<space]
        }
        return cut.trimmingCharacters(in: .whitespaces) + "…"
    }

    /// The first line as it reads, without its markdown: a quote or a list item titles the memo by its words.
    static func title(for markdown: String) -> String {
        for line in MarkdownDocument.body(of: markdown).split(whereSeparator: \.isNewline) {
            let text = plainText(of: line.prefix(300))
            if !text.isEmpty { return text }
        }
        return untitled
    }

    private static func plainText(of line: Substring) -> String {
        var text = Substring(line.trimmingCharacters(in: .whitespaces))
        // Quotes and lists nest, as in `> - [ ] **Call**`; a heading's text is then plain.
        while let inner = withoutContainerMarker(text) { text = inner }
        if ["<br />", "<br>", "<br >", "<br/>"].contains(String(text)) { return "" }
        if text.hasPrefix("```") || text.hasPrefix("~~~") { return "" }
        if text.first == "#" { text = withoutHeadingMarks(text) }
        if !text.isEmpty, text.allSatisfy({ "-*_".contains($0) }) { return "" }
        return withoutInlineMarks(String(text)).trimmingCharacters(in: .whitespaces)
    }

    private static func withoutContainerMarker(_ text: Substring) -> Substring? {
        guard let first = text.first else { return nil }
        switch first {
        case ">":
            return Substring(text.dropFirst().trimmingCharacters(in: .whitespaces))
        case "-", "*", "+":
            guard text.dropFirst().first == " " else { return nil }
            var inner = Substring(text.dropFirst(2).trimmingCharacters(in: .whitespaces))
            for marker in ["[ ]", "[x]", "[X]"] where inner.hasPrefix(marker) {
                inner = Substring(inner.dropFirst(marker.count).trimmingCharacters(in: .whitespaces))
            }
            return inner
        default:
            let digits = text.prefix(while: { $0.isASCII && $0.isNumber })
            let rest = text.dropFirst(digits.count)
            guard !digits.isEmpty, digits.count <= 9, rest.first == "." || rest.first == ")", rest.dropFirst().first == " " else {
                return nil
            }
            return Substring(rest.dropFirst(2).trimmingCharacters(in: .whitespaces))
        }
    }

    private static func withoutHeadingMarks(_ text: Substring) -> Substring {
        let marks = text.prefix(while: { $0 == "#" })
        // As in CommonMark, one to six marks open a heading only when a space, a tab or the line's end follows.
        guard marks.count <= 6, text.dropFirst(marks.count).first.map({ $0 == " " || $0 == "\t" }) ?? true else {
            return text
        }
        var inner = text.dropFirst(marks.count)
        // A closing run of marks only counts when a space precedes it, as in CommonMark.
        let closing = inner.reversed().prefix(while: { $0 == "#" }).count
        if closing > 0, inner.dropLast(closing).last == " " { inner = inner.dropLast(closing) }
        return Substring(inner.trimmingCharacters(in: .whitespaces))
    }

    /// Compiled once: a regex literal inside a function is compiled again on every call. Regex is not marked
    /// Sendable, but it never changes after it is built and stores its compiled program atomically.
    nonisolated(unsafe) private static let escapedPunctuation = /\\([!-\/:-@\[-`{-~])/
    nonisolated(unsafe) private static let codeSpan = /`([^`]+)`/
    nonisolated(unsafe) private static let inlineLink = /(!?)\[([^\[\]]*)\]\(([^()\s]*)\)/
    nonisolated(unsafe) private static let imageWidth = /\|\d{1,5}$/
    nonisolated(unsafe) private static let autolink = /<(https?:\/\/[^<>\s]+)>/
    nonisolated(unsafe) private static let strongOrStruck = /(\*\*|__|~~)([^*_~]+)\1/
    nonisolated(unsafe) private static let starEmphasis = /\*([^*\s][^*]*)\*/
    nonisolated(unsafe) private static let underscoreEmphasis = /\b_([^_\s][^_]*)_\b/
    nonisolated(unsafe) private static let characterReference = /&#(x[0-9A-Fa-f]{1,6}|[0-9]{1,7});/

    private static func withoutInlineMarks(_ text: String) -> String {
        // Escaped punctuation and code span contents are literal; they sit out the stripping as private-use characters.
        var plain = text.replacing(escapedPunctuation) { shielded($0.1) }
        plain = plain.replacing(codeSpan) { shielded($0.1) }
        plain = plain.replacing(inlineLink) { match in
            let text = String(match.2)
            // An image's width rides in its alt text; the title is the words alone.
            return match.1 == "!" ? text.replacing(imageWidth, with: "") : text
        }
        plain = plain.replacing(autolink) { String($0.1) }
        plain = plain.replacing(strongOrStruck) { String($0.2) }
        plain = plain.replacing(starEmphasis) { String($0.1) }
        plain = plain.replacing(underscoreEmphasis) { String($0.1) }
        // A backslash ending the line is a hard break.
        if plain.hasSuffix("\\") { plain.removeLast() }
        // remark writes a character that would otherwise change the parse, such as a space ending the line or a
        // letter beside an emphasis marker, as a numeric reference; the only kind the store holds, since `&` is
        // otherwise escaped.
        plain = plain.replacing(characterReference) { match in
            let reference = match.1
            let value = reference.first == "x" ? UInt32(reference.dropFirst(), radix: 16) : UInt32(reference)
            return value.flatMap(Unicode.Scalar.init).map(String.init) ?? String(match.0)
        }
        return String(String.UnicodeScalarView(plain.unicodeScalars.map(unshielded)))
    }

    private static func shielded(_ text: Substring) -> String {
        String(String.UnicodeScalarView(text.unicodeScalars.map { scalar in
            scalar.value >= 0x21 && scalar.value <= 0x7E ? Unicode.Scalar(scalar.value + 0xE000)! : scalar
        }))
    }

    private static func unshielded(_ scalar: Unicode.Scalar) -> Unicode.Scalar {
        scalar.value >= 0xE021 && scalar.value <= 0xE07E ? Unicode.Scalar(scalar.value - 0xE000)! : scalar
    }
}

extension UUID {
    /// Memo IDs are UUIDs on disk. The SDK generates their canonical UUIDv7 strings.
    static func memoID(at date: Date = .now) -> UUID {
        UUID(uuidString: ItemID.make(at: date))!
    }

    var isVersion7: Bool { ItemID.isValid(marfaID) }
    var marfaID: String { uuidString.lowercased() }
}
