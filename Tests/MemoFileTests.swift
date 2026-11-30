import Foundation
import Testing
@testable import Memos

@Suite struct MemoFileTests {
    @Test func datesWithoutFractionsStillRead() throws {
        let json = """
        {"memos": [{"id": "6A3F2C8E-0000-4000-8000-000000000001", "markdown": "Old\\n", "favorite": false,
                    "createdAt": "2026-09-21T00:06:11Z", "updatedAt": "2026-09-21T00:06:11Z"}]}
        """
        let memos = try MemoFile.decode(Data(json.utf8))
        #expect(memos.first?.updatedAt == Date(timeIntervalSince1970: 1_789_949_171))
    }

    @Test func datesKeepTheirMillisecondThroughEveryRoundTrip() throws {
        let date = MemoFile.canonicalDate(Date(timeIntervalSince1970: 1_790_000_000.123))
        var memo = Memo(id: UUID(), markdown: "Kept\n", favorite: true, createdAt: date, updatedAt: date)
        for _ in 0..<5 { memo = try #require(MemoFile.decode(MemoFile.encode([memo])).first) }
        #expect(memo.createdAt == date && memo.updatedAt == date)
        #expect(MemoFile.dateString(date) == "2026-09-21T14:13:20.123Z")
    }
}
