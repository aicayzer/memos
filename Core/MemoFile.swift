import Foundation

/// The JSON the internal store and a Markdown file's front matter hold memos in, with dates to the millisecond.
enum MemoFile {
    static func decode(_ data: Data) throws -> [Memo] {
        try decoder.decode(File.self, from: data).memos
    }

    static func encode(_ memos: [Memo]) throws -> Data {
        try encoder.encode(File(memos: memos))
    }

    static func decodeTrash(_ data: Data) throws -> [TrashedMemo] {
        try decoder.decode(TrashFile.self, from: data).trash
    }

    static func encodeTrash(_ trash: [TrashedMemo]) throws -> Data {
        try encoder.encode(TrashFile(trash: trash))
    }

    private struct File: Codable {
        var memos: [Memo]
    }

    private struct TrashFile: Codable {
        var trash: [TrashedMemo]
    }

    // Whole seconds would tie memos made within one, and the order is read back from the file every time.
    // The style still reads a date without them, which is what a hand edit or another writer would put.
    private static let dateFormat = Date.ISO8601FormatStyle(includingFractionalSeconds: true)

    // Formatting a parsed Date directly can truncate a millisecond on each round trip. Derive the
    // fraction from rounded integer milliseconds so repeated storage conversions keep dates stable.
    static func dateString(_ date: Date) -> String {
        let milliseconds = (date.timeIntervalSince1970 * 1000).rounded()
        let seconds = floor(milliseconds / 1000)
        let fraction = Int(milliseconds - seconds * 1000)
        let whole = Date(timeIntervalSince1970: seconds).formatted(Date.ISO8601FormatStyle())
        return String(whole.dropLast()) + String(format: ".%03dZ", fraction)
    }

    /// The date as the file gives it back.
    static func canonicalDate(_ date: Date) -> Date {
        // dateString emits the same fixed format this parser accepts.
        try! dateFormat.parse(dateString(date))
    }

    private static let encoder: JSONEncoder = {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .custom { date, encoder in
            var container = encoder.singleValueContainer()
            try container.encode(dateString(date))
        }
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        return encoder
    }()

    private static let decoder: JSONDecoder = {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .custom { decoder in
            let text = try decoder.singleValueContainer().decode(String.self)
            guard let date = try? dateFormat.parse(text) else {
                throw DecodingError.dataCorrupted(.init(codingPath: decoder.codingPath, debugDescription: "not a date: \(text)"))
            }
            return date
        }
        return decoder
    }()
}
