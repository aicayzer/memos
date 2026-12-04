import Foundation
import Marfa
import MarfaTesting
import Synchronization
import Testing
@testable import Memos

// A memo deleted while Marfa still lacks its text isn't in Marfa's Trash, so a move out carries it into the new Trash.
@Suite struct MarfaDeletedBeforeSentTests {
    private static let server = "https://marfa.invalid"

    private func library(trash: @escaping LibraryStore.Trasher = { try FileManager.default.removeItem(at: $0); return nil }) throws -> (LibraryStore, URL) {
        let root = FileManager.default.temporaryDirectory.appending(path: "marfa-deleted-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        return (LibraryStore(fileURL: root.appending(path: "store.json"), fill: { _ in }, trash: trash), root)
    }

    @Test(.timeLimit(.minutes(1)))
    func aMemoDeletedBeforeItsCreateWasSentIsExported() async throws {
        let (store, _, cache) = try await MarfaFixture.store()
        defer { try? FileManager.default.removeItem(at: cache) }
        await store.holdDrains(true)
        let memo = try await store.create(markdown: "Typed offline\n")
        try await store.delete(memo.id)
        await store.freeze()
        let export = try await store.localExport()
        #expect(export.memos.isEmpty)
        #expect(export.deleted.map(\.id) == [memo.id])
        #expect(export.deleted.map(\.markdown) == ["Typed offline\n"])
        #expect(try await store.textLeftBehind(exportedDeleted: [memo.id]) == nil)
        // A move that left it out would leave the text only in the retired copy.
        #expect(try await store.textLeftBehind() != nil)
    }

    @Test(.timeLimit(.minutes(1)))
    func aMemoMarfaHasIsLeftToMarfasTrash() async throws {
        let (store, _, cache) = try await MarfaFixture.store()
        defer { try? FileManager.default.removeItem(at: cache) }
        let memo = try await store.create(markdown: "Sent before\n")
        await store.drained()
        await store.holdDrains(true)
        try await store.delete(memo.id)
        await store.freeze()
        #expect(try await store.localExport().deleted.isEmpty)
        #expect(try await store.textLeftBehind() == nil)
    }

    // The core queues a put-back after a restored server lost a memo, and the delete follows it.
    @Test(.timeLimit(.minutes(1)), arguments: [false, true])
    func aMemoRecoveredAfterAServerRestoreAndThenDeletedIsExported(putBackAnswered: Bool) async throws {
        let seeded = MarfaFixture.item("Confirmed\n")
        let id = try #require(UUID(uuidString: seeded.id))
        let (store, fake, cache) = try await MarfaFixture.store(items: [seeded])
        defer { try? FileManager.default.removeItem(at: cache) }
        fake.verdict = { write in
            write.body["properties_mode"]?.string == "replace" ? .blocked(reason: .serverRestored) : .accepted
        }
        await store.holdDrains(true)
        let row = try #require(try await fake.copy.items.get(seeded.id))
        _ = try await fake.copy.items.updateAsRead(seeded.id, Edit(properties: ["body": .string("Confirmed\n")],
                                                                    replaceProperties: true, baseVersion: row.version))
        if putBackAnswered {
            _ = try await fake.copy.queue.drain()
            let putBack = try #require(try await fake.copy.queue.all().first { $0.kind == .updateItem })
            #expect(putBack.verdict == .blocked(reason: .serverRestored))
        }
        try await store.delete(id)
        await store.freeze()
        let export = try await store.localExport()
        #expect(export.deleted.map(\.id) == [id])
        #expect(export.deleted.map(\.markdown) == ["Confirmed\n"])
        #expect(try await store.textLeftBehind(exportedDeleted: [id]) == nil)
    }

    @Test(.timeLimit(.minutes(1)))
    func aMemoDeletedOfflineIsInTheTrashAfterMovingOutOfMarfa() async throws {
        let (store, root) = try library()
        defer { try? FileManager.default.removeItem(at: root) }
        _ = try await store.convertToMarfa(server: Self.server)
        let image = try await store.save(MarfaFixture.png(7))
        _ = try await store.create(markdown: "Stays\n")
        let deleted = try await store.create(markdown: "Deleted offline\n\n![](\(image.path))\n")
        try await store.delete(deleted.id)

        let status = try await store.convert(toMarkdown: false)
        #expect(status.mode == .inside)
        let inside = try await store.list(matching: nil)
        #expect(inside.map(\.markdown) == ["Stays\n"] && inside.first?.id != deleted.id)
        let trashed = try await store.trashed()
        #expect(trashed.map(\.memo.markdown) == ["Deleted offline\n\n![](\(image.path))\n"])

        let id = try #require(trashed.first?.id)
        try await store.restore(id)
        #expect(try await store.list(matching: nil).map(\.markdown).sorted() == ["Deleted offline\n\n![](\(image.path))\n", "Stays\n"])
        #expect(try Data(contentsOf: #require(await store.url(for: image.path))) == MarfaFixture.png(7))
        #expect(try await store.trashed().isEmpty)
    }

    @Test(.timeLimit(.minutes(1)))
    func aTrashThatCannotTakeTheMemoStopsTheMoveOutAndKeepsIt() async throws {
        let (store, root) = try library()
        defer { try? FileManager.default.removeItem(at: root) }
        _ = try await store.convertToMarfa(server: Self.server)
        _ = try await store.create(markdown: "Stays\n")
        let deleted = try await store.create(markdown: "Deleted offline\n")
        try await store.delete(deleted.id)

        let blocker = root.appending(path: "store.json.trash.json")
        try FileManager.default.createDirectory(at: blocker, withIntermediateDirectories: true)
        let libraries = root.appending(path: "libraries")
        let generations = { ((try? FileManager.default.contentsOfDirectory(atPath: libraries.path)) ?? []).sorted() }
        let before = generations()
        await #expect(throws: (any Error).self) { _ = try await store.convert(toMarkdown: false) }
        #expect(generations() == before)
        #expect(try await store.marfaStatus() != nil)
        #expect(try await store.list(matching: nil).map(\.markdown) == ["Stays\n"])

        try FileManager.default.removeItem(at: blocker)
        _ = try await store.convert(toMarkdown: false)
        #expect(try await store.trashed().map(\.memo.markdown) == ["Deleted offline\n"])
        #expect(try await store.list(matching: nil).map(\.markdown) == ["Stays\n"])
    }

    @Test(.timeLimit(.minutes(1)))
    func aMemoDeletedOfflineGoesToTheMacsTrashAfterMovingOutToAFolder() async throws {
        let trashed = Mutex<[String]>([])
        let (store, root) = try library(trash: { url in
            let text = try String(contentsOf: url, encoding: .utf8)
            trashed.withLock { $0.append(text) }
            try FileManager.default.removeItem(at: url)
            return nil
        })
        defer { try? FileManager.default.removeItem(at: root) }
        _ = try await store.convertToMarfa(server: Self.server)
        _ = try await store.create(markdown: "Stays\n")
        let deleted = try await store.create(markdown: "Deleted offline\n")
        try await store.delete(deleted.id)

        let status = try await store.convert(toMarkdown: true, parent: root)
        #expect(status.mode == .markdown)
        #expect(try await store.list(matching: nil).map(\.markdown) == ["Stays\n"])
        let moved = trashed.withLock { $0 }
        #expect(moved.count == 1 && moved[0].contains("Deleted offline"))
    }

    @Test(.timeLimit(.minutes(1)))
    func aMemoTheMacsTrashRefusesStaysAsAMemoAfterMovingOutToAFolder() async throws {
        let (store, root) = try library(trash: { _ in throw CocoaError(.featureUnsupported) })
        defer { try? FileManager.default.removeItem(at: root) }
        _ = try await store.convertToMarfa(server: Self.server)
        let deleted = try await store.create(markdown: "Deleted offline\n")
        try await store.delete(deleted.id)

        _ = try await store.convert(toMarkdown: true, parent: root)
        #expect(try await store.list(matching: nil).map(\.markdown) == ["Deleted offline\n"])
    }
}
