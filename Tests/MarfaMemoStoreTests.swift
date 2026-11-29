import Foundation
import Marfa
import MarfaTesting
import Synchronization
import Testing
@testable import Memos

/// The fake copy knows only the item types it is given, so the catalog comes from a real copy opened offline.
enum MarfaFixture {
    static func noteType() async throws -> ItemType {
        let root = FileManager.default.temporaryDirectory.appending(path: "marfa-catalog-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let copy = try await WorkingCopy.open(store: root.appending(path: "catalog.marfa"), server: nil)
        let types = try await copy.catalog.itemTypes()
        await copy.close()
        return try #require(types.first { $0.id == MarfaPlace.defaultType })
    }

    static func place() -> MarfaPlace {
        MarfaPlace(server: "https://marfa.invalid", type: MarfaPlace.defaultType, tier: .library,
                   tags: MarfaPlace.defaultTags, store: "")
    }

    static func item(_ body: String, type: String = MarfaPlace.defaultType, tier: Tier = .library,
                     tags: [String] = MarfaPlace.defaultTags) -> Item {
        let at = "2026-11-01T10:00:00.000Z"
        return Item(id: UUID.v7().marfaID, type: type, properties: ["body": .string(body)], state: .active, tier: tier,
                    version: 1, schemaVersion: 1, source: "device", sourceId: nil, occurredAt: at, createdAt: at,
                    updatedAt: at, tags: tags)
    }

    /// A store over a fake copy that drains as if a server were there.
    static func store(items: [Item] = []) async throws -> (MarfaMemoStore, FakeCopy, URL) {
        let fake = WorkingCopy.fake(items: items, itemTypes: [try await noteType()])
        let cache = FileManager.default.temporaryDirectory.appending(path: "marfa-cache-\(UUID().uuidString)")
        let store = try MarfaMemoStore(copy: fake.copy, place: place(), cache: cache, hasServer: true)
        await store.start()
        return (store, fake, cache)
    }

    static let offline = MarfaError.noConnection(message: "The server can't be reached.")

    static let gone = Refusal(reason: "not_found", code: "not_found", message: "The item is in the bin.", trashed: true)

    static func png(_ tail: UInt8) -> Data { Data([0x89, 0x50, 0x4e, 0x47, 0x0d, 0x0a, 0x1a, 0x0a, tail, 2, 3]) }
}

/// Answers whether something has happened yet, from any thread.
final class Flag: Sendable {
    private let value = Mutex(false)
    func raise() { value.withLock { $0 = true } }
    var isRaised: Bool { value.withLock { $0 } }
}

@Suite struct MarfaMemoStoreTests {
    @Test func writesQueueOfflineAndSendWhenMarfaReturns() async throws {
        let (store, fake, cache) = try await MarfaFixture.store()
        defer { try? FileManager.default.removeItem(at: cache) }
        fake.verdict = { _ in nil }
        fake.sendUpdate(CopyUpdate(reread: .everything, connection: .offline(MarfaFixture.offline)))
        let memo = try await store.create(markdown: "Written offline\n")
        _ = try await store.setFavorite(memo.id, true)
        await store.drained()
        #expect(try await store.list(matching: nil).map(\.markdown) == ["Written offline\n"])
        var status = await store.status()
        #expect(status.connection == .offline)
        #expect(status.unsent > 0)

        fake.verdict = { _ in .accepted }
        fake.sendUpdate(CopyUpdate(reread: .everything, connection: .following))
        try await waitUntil { await store.status().unsent == 0 }
        status = await store.status()
        #expect(status.connection == .following)
        #expect(status.problem == nil)
        #expect(try await store.get(memo.id)?.favorite == true)
        #expect(fake.writes.allSatisfy { $0.verdict == .accepted })
    }

    @Test func aSlowServerNeverHoldsUpReadsOrWrites() async throws {
        let (store, fake, cache) = try await MarfaFixture.store()
        defer { try? FileManager.default.removeItem(at: cache) }
        fake.verdict = { _ in
            Thread.sleep(forTimeInterval: 0.8)
            return .accepted
        }
        let first = try await store.create(markdown: "First\n")
        let clock = ContinuousClock()
        let elapsed = try await clock.measure {
            _ = try await store.create(markdown: "Second\n")
            #expect(try await store.list(matching: nil).count == 2)
            _ = try await store.update(first.id, markdown: "First, edited\n")
        }
        #expect(elapsed < .milliseconds(600))
        await store.drained()
        #expect(await store.status().unsent == 0)
        #expect(try await store.get(first.id)?.markdown == "First, edited\n")
    }

    @Test func anEndedSignInKeepsTheQueueAndAsksToSignIn() async throws {
        let (store, fake, cache) = try await MarfaFixture.store()
        defer { try? FileManager.default.removeItem(at: cache) }
        fake.verdict = { _ in nil }
        _ = try await store.create(markdown: "Kept\n")
        await store.drained()
        let queued = await store.status().unsent
        #expect(queued > 0)
        fake.sendUpdate(CopyUpdate(reread: .parts(.init(queue: true)), connection: .keyRefused(
            .unauthorized(code: "unauthorized", message: "The key was revoked.", server: nil))))
        try await waitUntil { await store.status().connection == .needsSignIn }
        #expect(await store.status().unsent == queued)
        #expect(try await store.list(matching: nil).map(\.markdown) == ["Kept\n"])
        #expect(fake.writes.allSatisfy { $0.verdict == nil })
    }

    @Test func aConflictedEditIsExplainedAndAStaleEditorIsStopped() async throws {
        let (store, fake, cache) = try await MarfaFixture.store()
        defer { try? FileManager.default.removeItem(at: cache) }
        let memo = try await store.create(markdown: "Shared\n")
        await store.drained()
        fake.verdict = { write in
            write.kind == .updateItem ? .conflicted(siblingId: UUID.v7().marfaID, fields: ["body"]) : .accepted
        }
        _ = try await store.update(memo.id, markdown: "Mine\n", expecting: "Shared\n")
        await store.drained()
        #expect(await store.status().problem
            == "This memo changed in Marfa while you were editing it. Marfa kept both versions, and your edit is in a separate memo.")

        await #expect(throws: StorageError.self) {
            _ = try await store.update(memo.id, markdown: "From an old editor\n", expecting: "Shared\n")
        }
        #expect(try await store.get(memo.id)?.markdown == "Mine\n")
    }

    @Test func anEditOfAMemoDeletedElsewhereBecomesANewMemo() async throws {
        let seeded = MarfaFixture.item("Open in the editor\n")
        let (store, fake, cache) = try await MarfaFixture.store(items: [seeded])
        defer { try? FileManager.default.removeItem(at: cache) }
        let id = try #require(UUID(uuidString: seeded.id))
        _ = try #require(try await store.get(id))
        fake.verdict = { write in
            write.kind == .updateItem
                ? .refused(Refusal(reason: "not_found", code: "not_found", message: "The item is in the bin.", trashed: true))
                : .accepted
        }
        _ = try await store.update(id, markdown: "Open in the editor, with an unsaved edit\n")
        await store.drained()
        await store.drained()
        let memos = try await store.list(matching: nil)
        #expect(memos.contains { $0.id != id && $0.markdown == "Open in the editor, with an unsaved edit\n" })
        #expect(await store.status().problem?.hasPrefix("“Open in the editor, with an unsaved edit” was deleted in Marfa") == true)

        let other = try await store.create(markdown: "Deleted while open\n")
        _ = try await fake.copy.items.delete(other.id.marfaID)
        await #expect(throws: MemoStoreError.self) {
            _ = try await store.update(other.id, markdown: "Edited after the delete\n", expecting: "Deleted while open\n")
        }
    }

    @Test func twoMemosEditedBeforeADrainBothArrive() async throws {
        let (store, fake, cache) = try await MarfaFixture.store()
        defer { try? FileManager.default.removeItem(at: cache) }
        let first = try await store.create(markdown: "One\n")
        let second = try await store.create(markdown: "Two\n")
        await store.drained()
        fake.verdict = { _ in nil }
        _ = try await store.update(first.id, markdown: "One, edited\n")
        _ = try await store.update(second.id, markdown: "Two, edited\n")
        _ = try await store.update(first.id, markdown: "One, edited twice\n")
        await store.drained()
        #expect(await store.status().unsent >= 2)

        fake.verdict = { _ in .accepted }
        await store.requestDrain()
        await store.drained()
        #expect(await store.status().unsent == 0)
        let sent = fake.writes.filter { $0.kind == .updateItem }
        #expect(Set(sent.compactMap(\.itemId)) == [first.id.marfaID, second.id.marfaID])
        #expect(sent.allSatisfy { $0.verdict == .accepted })
        #expect(try await store.get(first.id)?.markdown == "One, edited twice\n")
        #expect(try await store.get(second.id)?.markdown == "Two, edited\n")
    }

    @Test func aRefusedWriteIsShownInWords() async throws {
        let (store, fake, cache) = try await MarfaFixture.store()
        defer { try? FileManager.default.removeItem(at: cache) }
        fake.verdict = { _ in .refused(Refusal(reason: "validation", code: "too_large", message: "The memo is too long.")) }
        _ = try await store.create(markdown: "Too long\n")
        await store.drained()
        #expect(await store.status().problem == "Marfa didn't accept a change: The memo is too long.")
    }

    @Test func onlyItemsOfTheTypeTierAndTagsAreMemos() async throws {
        let memo = MarfaFixture.item("A memo\n")
        let (store, _, cache) = try await MarfaFixture.store(items: [
            memo,
            MarfaFixture.item("A note without the tag\n", tags: []),
            MarfaFixture.item("A note in the feed\n", tier: .feed),
            MarfaFixture.item("A favorite note without the tag\n", tags: [MarfaPlace.favoriteTag]),
        ])
        defer { try? FileManager.default.removeItem(at: cache) }
        #expect(try await store.list(matching: nil).map(\.markdown) == ["A memo\n"])
        let created = try await store.create(markdown: "New\n")
        #expect(try await store.list(matching: nil).count == 2)
        #expect(try await store.get(created.id) != nil)
    }

    @Test func newMemosCarryTheDefaultTagAndNoTitle() async throws {
        let (store, fake, cache) = try await MarfaFixture.store()
        defer { try? FileManager.default.removeItem(at: cache) }
        let memo = try await store.create(markdown: "# Heading\n\nBody\n")
        let item = try #require(try await fake.copy.items.get(memo.id.marfaID))
        #expect(item.tags == ["memo"])
        #expect(item.properties["title"] == nil)
        #expect(item.properties["body"]?.string == "# Heading\n\nBody\n")
        #expect(UUID(uuidString: item.id)?.isVersion7 == true)
    }

    @Test func changesFromMarfaAreTold() async throws {
        let (store, fake, cache) = try await MarfaFixture.store()
        defer { try? FileManager.default.removeItem(at: cache) }
        let events = await store.events()
        fake.sendUpdate(CopyUpdate(reread: .everything, connection: .following))
        var iterator = events.makeAsyncIterator()
        let told: Void? = await iterator.next()
        #expect(told != nil)
    }

    @Test func severalRefusedEditsOfADeletedMemoBecomeOneMemoWithTheNewest() async throws {
        let seeded = MarfaFixture.item("Open in the editor\n")
        let (store, fake, cache) = try await MarfaFixture.store(items: [seeded])
        defer { try? FileManager.default.removeItem(at: cache) }
        let id = try #require(UUID(uuidString: seeded.id))
        _ = try #require(try await store.get(id))
        fake.verdict = { _ in nil }
        _ = try await store.update(id, markdown: "First edit\n")
        try await Task.sleep(for: .milliseconds(5))
        _ = try await store.update(id, markdown: "Second edit\n")
        try await Task.sleep(for: .milliseconds(5))
        _ = try await store.update(id, markdown: "Third edit\n")
        await store.drained()

        fake.verdict = { write in write.kind == .updateItem ? .refused(MarfaFixture.gone) : .accepted }
        await store.requestDrain()
        await store.drained()
        await store.drained()
        let memos = try await store.list(matching: nil)
        let recovered = memos.filter { $0.id != id }
        #expect(recovered.map(\.markdown) == ["Third edit\n"])
        #expect(await store.status().problem == "“Third edit” was deleted in Marfa, so your changes were saved as a new memo.")
        let refusedLeft = try await fake.copy.queue.all().filter { $0.kind == .updateItem && $0.itemId == seeded.id }
        #expect(refusedLeft.isEmpty)
    }

    @Test func aDrainRunningWhenAConversionFreezesTheCopyFinishesBeforeTheRead() async throws {
        let seeded = MarfaFixture.item("Before the move\n")
        let (store, fake, cache) = try await MarfaFixture.store(items: [seeded])
        defer { try? FileManager.default.removeItem(at: cache) }
        let id = try #require(UUID(uuidString: seeded.id))
        _ = try #require(try await store.get(id))
        let sending = Flag()
        fake.verdict = { write in
            guard write.kind == .updateItem else { return .accepted }
            sending.raise()
            Thread.sleep(forTimeInterval: 0.5)
            return .refused(MarfaFixture.gone)
        }
        _ = try await store.update(id, markdown: "Edited while it was deleted elsewhere\n")
        try await waitUntil { sending.isRaised }
        await store.freeze()
        let read = try await store.allMemos()
        #expect(read.contains { $0.id != id && $0.markdown == "Edited while it was deleted elsewhere\n" })
        await #expect(throws: StorageError.self) { _ = try await store.create(markdown: "While frozen\n") }
    }

    @Test func aFrozenCopyKeepsALostEditOnlyOnceThawed() async throws {
        let seeded = MarfaFixture.item("Kept for later\n")
        let (store, fake, cache) = try await MarfaFixture.store(items: [seeded])
        defer { try? FileManager.default.removeItem(at: cache) }
        let id = try #require(UUID(uuidString: seeded.id))
        _ = try #require(try await store.get(id))
        fake.verdict = { _ in nil }
        _ = try await store.update(id, markdown: "Edited, then frozen\n")
        await store.drained()
        await store.freeze()
        fake.verdict = { write in write.kind == .updateItem ? .refused(MarfaFixture.gone) : .accepted }
        await store.requestDrain()
        await store.drained()
        #expect(try await store.allMemos().map(\.id) == [id])

        await store.thaw()
        try await waitUntil { try await store.list(matching: nil).contains { $0.id != id } }
        #expect(try await store.list(matching: nil).filter { $0.id != id }.map(\.markdown) == ["Edited, then frozen\n"])
    }

    @Test func anImageAddedBackToAMemoIsNotAttachedAgain() async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: "marfa-images-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        var place = MarfaFixture.place()
        place.store = root.appending(path: "copy/memos.marfa").path
        let store = try await MarfaMemoStore.open(place: place, server: nil, cache: root.appending(path: "cache"))
        let image = try await store.save(MarfaFixture.png(7))
        let memo = try await store.create(markdown: "With an image\n\n![](\(image.path))\n")
        _ = try await store.update(memo.id, markdown: "Image removed\n")
        _ = try await store.update(memo.id, markdown: "Image added back\n\n![](\(image.path))\n")
        _ = try await store.bring(Memo(id: memo.id, markdown: "Brought again\n\n![](\(image.path))\n", favorite: false,
                                       createdAt: memo.createdAt, updatedAt: memo.updatedAt), as: memo.id)
        let files = try await store.copy.items.list(ListFilters(types: [MarfaPlace.imageType])).rows
        let edges = try await store.copy.edges.to(memo.id.marfaID).filter { $0.edgeType == "attached-to" }
        let references = try await store.copy.edges.from(memo.id.marfaID).filter { $0.edgeType == "references" }
        await store.close()
        #expect(files.count == 1)
        #expect(edges.count == 1)
        // The embed makes the copy write a references edge of its own, so the grant needs edge.references:write.
        #expect(references.map(\.toId) == files.map(\.id))
        #expect(place.scopes.contains("edge.references:write"))
    }

    @Test func tagsThatWouldListEveryNoteAreRefused() async throws {
        #expect(MarfaPlace.tags(from: "") == MarfaPlace.defaultTags)
        #expect(MarfaPlace.tags(from: " , favorite ,") == MarfaPlace.defaultTags)
        #expect(MarfaPlace.tags(from: "work, memo, work") == ["work", "memo"])
        let fake = WorkingCopy.fake(items: [], itemTypes: [try await MarfaFixture.noteType()])
        let cache = FileManager.default.temporaryDirectory.appending(path: "marfa-cache-\(UUID().uuidString)")
        for tags in [[], [MarfaPlace.favoriteTag], ["memo", MarfaPlace.favoriteTag], [" "]] {
            var place = MarfaFixture.place()
            place.tags = tags
            #expect(throws: StorageError.self) { _ = try MarfaMemoStore(copy: fake.copy, place: place, cache: cache, hasServer: true) }
            await #expect(throws: StorageError.self) { _ = try await MarfaMemoStore.open(place: place, server: nil, cache: cache) }
        }
    }

    @Test func aSignInCountsOnlyWhenItApprovedEveryScope() throws {
        let server = try #require(URL(string: "https://marfa.invalid"))
        let type = MarfaPlace.defaultType
        let needed = MarfaFixture.place().scopes
        let narrow = MemoryKeychain()
        _ = try narrow.signIn(to: server, service: MarfaAccount.service, scopes: Array(needed.dropLast()))
        #expect(MarfaAccount.credential(server: server, type: type, keychain: narrow.keychain) == nil)

        let full = MemoryKeychain()
        _ = try full.signIn(to: server, service: MarfaAccount.service, scopes: needed + ["offline_access"])
        #expect(MarfaAccount.credential(server: server, type: type, keychain: full.keychain) != nil)
        #expect(MarfaAccount.credential(server: server, type: "core.task", keychain: full.keychain) == nil)
    }
}

/// Polls an actor's state that a background task settles.
func waitUntil(timeout: Duration = .seconds(10), _ condition: @Sendable () async throws -> Bool) async throws {
    let deadline = ContinuousClock.now + timeout
    while try await !condition() {
        guard ContinuousClock.now < deadline else {
            Issue.record("condition not met in \(timeout)")
            return
        }
        try await Task.sleep(for: .milliseconds(50))
    }
}
