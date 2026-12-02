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
        return try #require(types.first { $0.id == MarfaPlace.noteType })
    }

    static func place(tags: [String] = MarfaPlace.defaultTags) -> MarfaPlace {
        MarfaPlace(server: "https://marfa.invalid", tier: .library, tags: tags, store: "")
    }

    /// When every seeded item last changed in Marfa.
    static let changed = "2026-11-01T10:00:00.000Z"

    static func item(_ body: String, id: UUID = .memoID(), type: String = MarfaPlace.noteType, tier: Tier = .library,
                     state: ItemState = .active, tags: [String] = [], title: String? = nil) -> Item {
        var properties: JSONObject = ["body": .string(body)]
        if let title { properties["title"] = .string(title) }
        return Item(id: id.marfaID, type: type, properties: properties, state: state, tier: tier,
             version: 1, schemaVersion: 1, source: "device", sourceId: nil, occurredAt: changed, createdAt: changed,
             updatedAt: changed, tags: tags)
    }

    static func date(_ text: String) throws -> Date { try Date(text, strategy: .iso8601) }

    /// A store over a fake copy that drains as if a server were there.
    static func store(items: [Item] = [], place: MarfaPlace = place(),
                      calls: MarfaMemoStore.CopyCalls = .copy) async throws -> (MarfaMemoStore, FakeCopy, URL) {
        let fake = WorkingCopy.fake(items: items, itemTypes: [try await noteType()])
        let cache = FileManager.default.temporaryDirectory.appending(path: "marfa-cache-\(UUID().uuidString)")
        let store = try MarfaMemoStore(copy: fake.copy, place: place, cache: cache, hasServer: true, calls: calls)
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
    @Test func aDraftHeldForAnotherInstanceIsNeverQueuedAgain() async throws {
        let note = MarfaFixture.item("Confirmed")
        let id = try #require(UUID(uuidString: note.id))
        let (store, fake, cache) = try await MarfaFixture.store(items: [note])
        defer { try? FileManager.default.removeItem(at: cache) }
        fake.verdict = { $0.kind == .updateItem ? .blocked(reason: .instanceChanged) : .accepted }
        _ = try await store.update(id, markdown: "Old instance only", expecting: "Confirmed")
        await store.drained()
        await store.freeze()
        await #expect(throws: StorageError.self) { _ = try await store.localExport() }
        await store.thaw()
        await store.drained()
        let queue = try await fake.copy.queue.all()
        #expect(queue.count == 1)
        #expect(queue.first?.verdict == .blocked(reason: .instanceChanged))
        #expect(fake.writes.allSatisfy { $0.kind == .updateItem })
        await store.close()
    }

    // The input comes from the real core's queue-held-for-instance scenario. The read servers serve
    // its replacement slice, the same slice under a different identity, and one at a later cursor.
    @Test(.enabled(if: ProcessInfo.processInfo.environment["MEMOS_INSTANCE_COPY"] != nil))
    func movingHeldDraftsReadsTheMatchingInstanceAndOnlyWritesLocally() async throws {
        let env = ProcessInfo.processInfo.environment
        let source = URL(fileURLWithPath: try #require(env["MEMOS_INSTANCE_COPY"]))
        let key = try #require(env["MEMOS_INSTANCE_TEST_KEY"])
        func server(_ name: String) throws -> Server {
            try Server(url: #require(env[name].flatMap(URL.init(string:))), key: key)
        }
        let replacement = try server("MEMOS_REPLACEMENT_URL")
        let wrongIdentity = try server("MEMOS_OTHER_INSTANCE_URL")
        let laterCursor = try server("MEMOS_LATER_CURSOR_URL")
        let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        let cache = root.appending(path: "cache")
        defer { try? FileManager.default.removeItem(at: root) }
        let readServer = Mutex<Server?>(nil)
        let library = LibraryStore(fileURL: root.appending(path: "store.json"), fill: { _ in }, open: { place, _, _ in
            let url = URL(fileURLWithPath: place.store)
            try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            if !FileManager.default.fileExists(atPath: url.path) {
                try FileManager.default.copyItem(at: source, to: url)
            }
            let reader = readServer.withLock { $0 }
            let copy = try await WorkingCopy.open(store: url, server: reader == nil ? nil : replacement)
            return try MarfaMemoStore(copy: copy, place: place, cache: cache, hasServer: reader != nil, server: reader)
        })
        _ = try await library.convertToMarfa(server: replacement.url.absoluteString)
        let initialStore = try #require(try await library.marfaStore())
        let initial = Set(try await initialStore.copy.queue.all())
        try #require(initial.count == 2 && initial.allSatisfy { $0.verdict == .blocked(reason: .instanceChanged) })
        for reader in [nil, wrongIdentity, replacement] {
            readServer.withLock { $0 = reader }
            await library.reconnectMarfa()
            let store = try #require(try await library.marfaStore())
            await store.requestDrain()
            await store.drained()
            if reader == replacement {
                // The missing destination stops the move after it has read all bodies. Thaw drains again.
                await #expect(throws: StorageError.self) { _ = try await library.convert(toMarkdown: true, parent: nil) }
            } else {
                await #expect(throws: StorageError.self) { _ = try await library.convert(toMarkdown: false) }
            }
            await store.drained()
            #expect(Set(try await store.copy.queue.all()) == initial)
            let files = (try? FileManager.default.contentsOfDirectory(atPath: cache.path)) ?? []
            #expect(!files.contains { $0.hasPrefix("replacement-read-") })
        }
        // The replacement at a later event position takes the move: it reads the same identity, so the held drafts are copied.
        readServer.withLock { $0 = laterCursor }
        await library.reconnectMarfa()
        let later = try #require(try await library.marfaStore())
        await later.requestDrain()
        await later.drained()
        _ = try await library.convert(toMarkdown: false)
        let moved = try await library.list(matching: nil).map(\.markdown).sorted()
        #expect(moved == ["Old instance only", "held", "waiting"])
        let files = try FileManager.default.contentsOfDirectory(atPath: cache.path)
        #expect(!files.contains { $0.hasPrefix("replacement-read-") })
    }

    // Use a copy exported after hydration in Marfa's server-restored-live test for a refused edit.
    // Its synthetic core.note carries distinct Markdown bodies in the edit and its reconstruction.
    @Test(.enabled(if: ProcessInfo.processInfo.environment["MEMOS_RESTORED_COPY"] != nil))
    func movingARestoredCopyKeepsBothTheConfirmedBodyAndItsHiddenEdit() async throws {
        let path = try #require(ProcessInfo.processInfo.environment["MEMOS_RESTORED_COPY"])
        let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let library = LibraryStore(fileURL: root.appending(path: "store.json"), fill: { _ in }, open: { place, _, cache in
            let url = URL(fileURLWithPath: place.store)
            try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            if !FileManager.default.fileExists(atPath: url.path) {
                try FileManager.default.copyItem(at: URL(fileURLWithPath: path), to: url)
            }
            return try await MarfaMemoStore.open(place: place, server: nil, cache: cache)
        })
        _ = try await library.convertToMarfa(server: MarfaFixture.place().server)
        let store = try #require(try await library.marfaStore())
        let writes = try await store.copy.queue.all()
        let create = try #require(writes.first { $0.kind == .createItem })
        let edit = try #require(writes.first { $0.kind == .updateItem && $0.dependsOn.contains(create.id) })
        let original = try #require(Self.body(of: create))
        let draft = try #require(Self.body(of: edit))
        try #require(edit.seq < create.seq && original != draft)
        _ = try await library.convert(toMarkdown: false)
        let moved = try await library.list(matching: nil)
        #expect(moved.map(\.markdown).sorted() == [original, draft].sorted())
    }

    @Test func concurrentEditsFromOneReadKeepEveryDraftAfterRefusal() async throws {
        let base = "Text from Marfa"
        let note = MarfaFixture.item(base)
        let id = try #require(UUID(uuidString: note.id))
        let (store, fake, cache) = try await MarfaFixture.store(items: [note])
        defer { try? FileManager.default.removeItem(at: cache) }
        await store.holdDrains(true)
        fake.verdict = { $0.kind == .updateItem ? .refused(MarfaFixture.gone) : .accepted }
        let drafts = (1...16).map { "Independent draft \($0)" }
        try await withThrowingTaskGroup(of: Void.self) { group in
            for draft in drafts {
                group.addTask {
                    do {
                        _ = try await store.update(id, markdown: draft, expecting: base)
                    } catch StorageError.conflict {
                        _ = try await store.create(markdown: draft)
                    }
                }
            }
            try await group.waitForAll()
        }
        _ = try await fake.copy.queue.drain()
        await store.freeze()
        #expect(try await Set(store.allMemos().map(\.markdown)) == Set(drafts + [base]))
        #expect(try await store.textLeftBehind() == nil)
        await store.close()
    }

    @Test func simultaneousAppendsKeepEveryParagraphAfterRefusal() async throws {
        let note = MarfaFixture.item("Original")
        let id = try #require(UUID(uuidString: note.id))
        let (store, fake, cache) = try await MarfaFixture.store(items: [note])
        defer { try? FileManager.default.removeItem(at: cache) }
        await store.holdDrains(true)
        fake.verdict = { $0.kind == .updateItem ? .refused(MarfaFixture.gone) : .accepted }
        let paragraphs = (1...16).map { "Paragraph \($0)." }
        try await withThrowingTaskGroup(of: Void.self) { group in
            for paragraph in paragraphs {
                group.addTask { _ = try await MemoIntents.append(paragraph, to: id, in: store) }
            }
            try await group.waitForAll()
        }
        _ = try await fake.copy.queue.drain()
        await store.freeze()
        let saved = try await store.allMemos().flatMap { $0.markdown.components(separatedBy: .newlines) }
        #expect(Set(paragraphs + ["Original"]).isSubset(of: Set(saved)))
        await store.close()
    }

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
            write.kind == .updateItem ? .conflicted(siblingId: ItemID.make(), fields: ["body"]) : .accepted
        }
        _ = try await store.update(memo.id, markdown: "Mine\n", expecting: "Shared\n")
        await store.drained()
        #expect(await store.status().problem
            == "This memo changed in Marfa while you were editing it. Marfa kept both versions, and your edit is in a separate memo.")

        let answer = try #require(fake.writes.last { $0.kind == .updateItem })
        guard case .conflicted(let sibling?, _, _)? = answer.verdict else {
            Issue.record("Expected the server to keep the edit on a sibling.")
            return
        }
        #expect(sibling != memo.id.marfaID && Self.body(of: answer) == "Mine\n")
        await #expect(throws: StorageError.self) {
            _ = try await store.update(memo.id, markdown: "From an old editor\n", expecting: "Mine\n")
        }
        #expect(try await store.get(memo.id)?.markdown == "Shared\n")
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
        let recovered = try #require(memos.first { $0.id != id && $0.markdown == "Open in the editor, with an unsaved edit\n" })
        #expect(await store.status().problem?.hasPrefix("“Open in the editor, with an unsaved edit” was deleted in Marfa") == true)
        #expect(await store.takeRecreated() == [id: recovered.id])
        #expect(await store.takeRecreated().isEmpty)

        let other = try await store.create(markdown: "Deleted while open\n")
        _ = try await fake.copy.items.delete(other.id.marfaID)
        await #expect(throws: MemoStoreError.self) {
            _ = try await store.update(other.id, markdown: "Edited after the delete\n", expecting: "Deleted while open\n")
        }
    }

    /// Marfa bins the images attached to a memo with it, so a delete that finds its item already in the bin, or gone,
    /// has done what it was for: it is no problem, no change left unsent, and leaves the queue.
    @Test func aDeleteOfAnItemAlreadyInTheBinIsNoProblem() async throws {
        let seeded = MarfaFixture.item("Binned in another app\n")
        let (store, fake, cache) = try await MarfaFixture.store(items: [seeded])
        defer { try? FileManager.default.removeItem(at: cache) }
        let id = try #require(UUID(uuidString: seeded.id))
        let other = try await store.create(markdown: "Gone from Marfa\n")
        await store.drained()
        fake.verdict = { write in
            guard write.kind == .deleteItem else { return .accepted }
            return write.itemId == seeded.id ? .refused(MarfaFixture.gone) : .refused(Refusal(reason: "not_found", code: "not_found"))
        }
        try await store.delete(id)
        try await store.delete(other.id)
        await store.drained()
        await store.drained()
        let status = await store.status()
        #expect(status.problem == nil)
        #expect(status.stuck.isEmpty)
        #expect(status.unsent == 0)
        #expect(try await store.copy.queue.all().filter { $0.kind == .deleteItem }.isEmpty)

        // A delete refused for any other reason is still told.
        let kept = try await store.create(markdown: "Kept by Marfa\n")
        await store.drained()
        fake.verdict = { write in
            write.kind == .deleteItem ? .refused(Refusal(reason: "forbidden", code: "forbidden", message: "Deleting isn't allowed.")) : .accepted
        }
        try await store.delete(kept.id)
        await store.drained()
        #expect(await store.status().problem == "Marfa didn't accept a change: Deleting isn't allowed.")
        #expect(await store.status().stuck == [.refused: 1])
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
        #expect(await store.status().problem == "Marfa didn't accept “Too long”: The memo is too long. It stays in Memos on this Mac.")
    }

    @Test func everyActiveNoteOfTheTierIsAMemoWhateverItsTags() async throws {
        let (store, _, cache) = try await MarfaFixture.store(items: [
            MarfaFixture.item("Untagged\n"),
            MarfaFixture.item("Made by another app\n", tags: ["reading"]),
            MarfaFixture.item("A favorite\n", tags: [MarfaPlace.favoriteTag]),
            MarfaFixture.item("In the feed\n", tier: .feed),
            MarfaFixture.item("Archived\n", state: .archived),
        ], place: MarfaFixture.place(tags: ["memo"]))
        defer { try? FileManager.default.removeItem(at: cache) }
        #expect(Set(try await store.list(matching: nil).map(\.markdown)) == ["Untagged\n", "Made by another app\n", "A favorite\n"])
        let created = try await store.create(markdown: "New\n")
        #expect(try await store.list(matching: nil).count == 4)
        #expect(try await store.get(created.id) != nil)
    }

    @Test func newMemosCarryTheirTitleCreationDateAndTheTagsForNewMemos() async throws {
        let (store, fake, cache) = try await MarfaFixture.store(place: MarfaFixture.place(tags: ["work"]))
        defer { try? FileManager.default.removeItem(at: cache) }
        let memo = try await store.create(markdown: "# Heading\n\nBody\n")
        var item = try #require(try await fake.copy.items.get(memo.id.marfaID))
        #expect(item.tags == ["work"])
        #expect(item.properties["title"]?.string == "Heading")
        #expect(item.properties["body"]?.string == "# Heading\n\nBody\n")
        #expect(item.occurredDate.map(MemoFile.canonicalDate) == memo.createdAt)
        #expect(UUID(uuidString: item.id)?.isVersion7 == true)

        _ = try await store.update(memo.id, markdown: "Renamed\n\nBody\n")
        item = try #require(try await fake.copy.items.get(memo.id.marfaID))
        #expect(item.properties["title"]?.string == "Renamed")
        _ = try await store.setFavorite(memo.id, true)
        #expect(try await fake.copy.items.get(memo.id.marfaID)?.tags == ["work", MarfaPlace.favoriteTag])
    }

    /// With no record of the text Marfa had when the memos left, a different text is kept apart whichever side's
    /// time is later, so neither side is written over. Marfa last changed each seeded item at `MarfaFixture.changed`.
    @Test func withNoBaseADifferentTextIsAlwaysKeptApart() async throws {
        let older = try MarfaFixture.date("2026-10-01T10:00:00Z")
        let newer = try MarfaFixture.date("2026-12-01T10:00:00Z")
        let items = (0..<6).map { MarfaFixture.item("Edited in Marfa \($0)\n") }
        let ids = try items.map { try #require(UUID(uuidString: $0.id)) }
        let feed = MarfaFixture.item("In the feed\n", tier: .feed)
        let (store, fake, cache) = try await MarfaFixture.store(items: items + [feed])
        defer { try? FileManager.default.removeItem(at: cache) }
        func mac(_ index: Int, _ body: String, favorite: Bool = false, at updated: Date) -> Memo {
            Memo(id: ids[index], markdown: body, favorite: favorite, createdAt: older, updatedAt: updated)
        }

        // Untouched on this Mac since the memos left Marfa: Marfa's text stays and nothing is added.
        #expect(try await store.bring(mac(0, "As it left Marfa\n", at: older), base: "As it left Marfa\n") == .keptMarfa)
        // The same text, and a favorite Marfa doesn't have: Marfa's version wins, favorite included.
        #expect(try await store.bring(mac(1, "Edited in Marfa 1\n", favorite: true, at: newer), base: nil) == .keptMarfa)
        // Changed on both: Marfa's version stays and this Mac's text becomes a separate memo.
        guard case .keptBoth(let apart)? = try? await store.bring(mac(2, "Edited on this Mac\n", favorite: true, at: older),
                                                                 base: "As it left Marfa\n") else {
            Issue.record("both changed, but the memo wasn't kept apart")
            return
        }
        // No base, and this Mac's time is earlier, later, or as it left Marfa: both are kept every time.
        for (index, body, updated) in [(3, "Older here\n", older), (4, "# Later here\n", newer), (5, "As it left Marfa\n", older)] {
            guard case .keptBoth? = try? await store.bring(mac(index, body, at: updated), base: nil) else {
                Issue.record("“\(body)” with no base wasn't kept apart")
                return
            }
        }

        let memos = try await store.list(matching: nil)
        for (index, item) in items.enumerated() {
            #expect(memos.first { $0.id == ids[index] }.map { [$0.markdown, "\($0.favorite)"] } == [item.properties["body"]?.string, "false"])
        }
        let separate = try #require(memos.first { $0.id == apart })
        #expect(separate.markdown == "Edited on this Mac\n" && separate.favorite && separate.createdAt == older)
        for body in ["Older here\n", "# Later here\n", "As it left Marfa\n"] { #expect(memos.contains { $0.markdown == body }) }
        #expect(memos.count == items.count + 4)
        #expect(try await !fake.copy.queue.all().contains { $0.kind == .updateItem })
    }

    /// With the body Marfa had when the memos left, each side's change is judged by its text, never by its time:
    /// a file's time can move without its text changing, and Marfa's time is when it took a write.
    @Test func aBaseDecidesByTextWhateverTheTimes() async throws {
        let older = try MarfaFixture.date("2026-10-01T10:00:00Z")
        let newer = try MarfaFixture.date("2026-12-01T10:00:00Z")
        let bodies = ["B\n", "B\n", "A\n", "A\n", "B\n"]
        let items = bodies.map { MarfaFixture.item($0) }
        let ids = try items.map { try #require(UUID(uuidString: $0.id)) }
        let (store, fake, cache) = try await MarfaFixture.store(items: items)
        defer { try? FileManager.default.removeItem(at: cache) }
        func mac(_ index: Int, _ body: String, favorite: Bool = false, at updated: Date) -> Memo {
            Memo(id: ids[index], markdown: body, favorite: favorite, createdAt: older, updatedAt: updated)
        }

        // Both changed, and this Mac's later: Marfa's stays and this Mac's text is a memo of its own.
        guard case .keptBoth(let apart)? = try? await store.bring(mac(0, "A2\n", at: newer), base: "A\n") else {
            Issue.record("both changed, but the memo wasn't kept apart")
            return
        }
        // Only Marfa changed, and this Mac's time moved on: Marfa's stays and nothing is sent.
        #expect(try await store.bring(mac(1, "A\n", favorite: true, at: newer), base: "A\n") == .keptMarfa)
        // Only this Mac changed, though Marfa's time is later: this Mac's text goes to Marfa.
        #expect(try await store.bring(mac(2, "A, edited here\n", at: older), base: "A\n") == .updated)
        // Neither changed, and this Mac's time moved on, as a Markdown file's does when it is touched: nothing is sent.
        #expect(try await store.bring(mac(3, "A\n", favorite: true, at: newer), base: "A\n") == .keptMarfa)
        // Both changed to the same text: nothing to keep apart, and nothing to send.
        #expect(try await store.bring(mac(4, "B\n", at: newer), base: "A\n") == .keptMarfa)

        let memos = try await store.list(matching: nil)
        #expect(memos.first { $0.id == ids[0] }?.markdown == "B\n")
        #expect(memos.first { $0.id == apart }?.markdown == "A2\n")
        #expect(memos.first { $0.id == ids[1] }.map { [$0.markdown, "\($0.favorite)"] } == ["B\n", "false"])
        #expect(memos.first { $0.id == ids[2] }?.markdown == "A, edited here\n")
        #expect(memos.first { $0.id == ids[3] }.map { [$0.markdown, "\($0.favorite)"] } == ["A\n", "false"])
        #expect(memos.count == items.count + 1)
        let writes = try await fake.copy.queue.all()
        #expect(writes.filter { $0.kind == .updateItem }.compactMap(\.itemId) == [ids[2].marfaID])
        #expect(!writes.contains { [ids[0], ids[1], ids[3], ids[4]].map(\.marfaID).contains($0.itemId ?? "") })
    }

    /// Memos keeps the title it wrote in step with the body, and leaves alone one another app set.
    @Test func aTitleSetByAnotherAppIsLeftAlone() async throws {
        let chosen = MarfaFixture.item("First line\n\nMore\n", title: "Chosen in another app")
        let ours = MarfaFixture.item("First line\n\nMore\n", title: "First line")
        let untitled = MarfaFixture.item("First line\n\nMore\n")
        let brought = MarfaFixture.item("First line\n\nMore\n", title: "Also chosen elsewhere")
        let ids = try [chosen, ours, untitled, brought].map { try #require(UUID(uuidString: $0.id)) }
        let (store, fake, cache) = try await MarfaFixture.store(items: [chosen, ours, untitled, brought])
        defer { try? FileManager.default.removeItem(at: cache) }
        for id in ids.dropLast() { _ = try await store.update(id, markdown: "Renamed\n\nMore\n", expecting: "First line\n\nMore\n") }
        let mac = Memo(id: ids[3], markdown: "Renamed\n\nMore\n", favorite: false, createdAt: .now, updatedAt: .now)
        #expect(try await store.bring(mac, base: "First line\n\nMore\n") == .updated)

        func title(_ id: UUID) async throws -> String? { try await fake.copy.items.get(id.marfaID)?.properties["title"]?.string }
        #expect(try await title(ids[0]) == "Chosen in another app")
        #expect(try await title(ids[1]) == "Renamed")
        #expect(try await title(ids[2]) == "Renamed")
        #expect(try await title(ids[3]) == "Also chosen elsewhere")
        for id in ids { #expect(try await fake.copy.items.get(id.marfaID)?.properties["body"]?.string == "Renamed\n\nMore\n") }
    }

    @Test func aMemoMarfaDoesNotHoldAsThisPlacesMemoGetsANewID() async throws {
        let feed = MarfaFixture.item("In the feed\n", tier: .feed)
        let archived = MarfaFixture.item("Archived\n", state: .archived)
        let (store, fake, cache) = try await MarfaFixture.store(items: [feed, archived])
        defer { try? FileManager.default.removeItem(at: cache) }
        let created = try MarfaFixture.date("2026-09-01T10:00:00.123Z")
        for id in try [feed.id, archived.id].map({ try #require(UUID(uuidString: $0)) }) + [UUID.memoID(), UUID()] {
            let memo = Memo(id: id, markdown: "From this Mac\n", favorite: true, createdAt: created, updatedAt: .now)
            guard case .created(let new)? = try? await store.bring(memo, base: nil) else {
                Issue.record("\(id) wasn't created under a new ID")
                continue
            }
            #expect(new != id && new.isVersion7)
            let item = try #require(try await fake.copy.items.get(new.marfaID))
            #expect(item.occurredDate.map(MemoFile.canonicalDate) == created)
            #expect(item.tags == [MarfaPlace.favoriteTag])
        }
        #expect(try await fake.copy.items.get(feed.id)?.properties["body"]?.string == "In the feed\n")
        #expect(try await !fake.copy.queue.all().contains { $0.itemId == feed.id || $0.itemId == archived.id })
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
        _ = try await store.update(id, markdown: "Second edit\n")
        _ = try await store.update(id, markdown: "Third edit\n")
        await store.drained()

        fake.verdict = { write in write.kind == .updateItem ? .refused(MarfaFixture.gone) : .accepted }
        await store.requestDrain()
        await store.drained()
        await store.drained()
        let memos = try await store.list(matching: nil)
        let recovered = memos.filter { $0.id != id }
        #expect(recovered.map(\.markdown) == ["Third edit\n"])
        #expect(await store.status().problem == "“Third edit” was deleted in Marfa, so your changes are in a new memo.")
        let refusedLeft = try await fake.copy.queue.all().filter { $0.kind == .updateItem && $0.itemId == seeded.id }
        #expect(refusedLeft.isEmpty)
        // The answers the drains read are let go, so the queue holds no history.
        #expect(try await fake.copy.queue.all().allSatisfy { $0.verdict == nil })
    }

    @Test(.timeLimit(.minutes(1)))
    func aLostEditIsKeptOnceWhileAWriteWaitsBehindIt() async throws {
        let seeded = MarfaFixture.item("Open in the editor\n")
        let (store, fake, cache) = try await MarfaFixture.store(items: [seeded])
        defer { try? FileManager.default.removeItem(at: cache) }
        let id = try #require(UUID(uuidString: seeded.id))
        _ = try #require(try await store.get(id))
        fake.verdict = { _ in nil }
        _ = try await store.update(id, markdown: "Typed here\n")
        _ = try await store.setFavorite(id, true)
        await store.drained()

        // The edit is refused and the favorite behind it goes unanswered, so the queue can't let go of the edit.
        fake.verdict = { write in write.kind == .updateItem ? .refused(MarfaFixture.gone) : nil }
        for _ in 0..<3 {
            await store.requestDrain()
            await store.drained()
        }
        #expect(try await store.list(matching: nil).filter { $0.markdown == "Typed here\n" }.count == 1)
        #expect(try await store.textLeftBehind() == nil)

        fake.verdict = { _ in .accepted }
        await store.requestDrain()
        await store.drained()
        #expect(try await store.list(matching: nil).filter { $0.markdown == "Typed here\n" }.count == 1)
        #expect(try await fake.copy.queue.all().filter { $0.kind == .updateItem }.isEmpty)
    }

    /// An edit Marfa gave up on, to a memo another app archived, is kept as one memo, and stays one when Memos opens
    /// the copy again, whether or not the queue could let go of the edit.
    @Test(.timeLimit(.minutes(1)), arguments: [Verdict.dead, .blocked(reason: .failingAlone)])
    func aHeldEditIsKeptOnceAcrossARelaunch(held: Verdict) async throws {
        let seeded = MarfaFixture.item("Seeded\n")
        let (store, fake, cache) = try await MarfaFixture.store(items: [seeded])
        defer { try? FileManager.default.removeItem(at: cache) }
        let id = try #require(UUID(uuidString: seeded.id))
        _ = try #require(try await store.get(id))
        fake.verdict = { write in write.kind == .updateItem ? held : .accepted }
        _ = try await store.update(id, markdown: "Typed here\n")
        await store.drained()
        _ = try await fake.copy.items.transition(seeded.id, to: .archived)
        for _ in 0..<3 {
            await store.requestDrain()
            await store.drained()
        }
        #expect(try await store.list(matching: nil).map(\.markdown) == ["Typed here\n"])
        #expect(await store.status().problem == "A change to “Typed here” couldn't be sent to Marfa, so your changes are in a new memo.")
        let carrier = try #require(fake.writes.first { $0.kind == .updateItem })
        let keptID = ItemID.make(at: try MarfaFixture.date(carrier.queuedAt), seed: carrier.id)
        #expect(try await store.list(matching: nil).map { $0.id.marfaID } == [keptID])
        // Closing the store would close the fake copy, so freezing stands for quitting.
        await store.freeze()

        let again = try MarfaMemoStore(copy: fake.copy, place: MarfaFixture.place(), cache: cache, hasServer: true)
        await again.start()
        for _ in 0..<3 {
            await again.requestDrain()
            await again.drained()
        }
        #expect(try await again.list(matching: nil).map(\.markdown) == ["Typed here\n"])
        await again.freeze()
        #expect(try await again.textLeftBehind() == nil)
    }

    /// An edit Marfa holds back until it is sent again, to a memo the copy still shows, is kept as a memo of its own,
    /// and the memo goes back to the text Marfa holds once the queue lets go of the edit.
    @Test(.timeLimit(.minutes(1)), arguments: [BlockedReason.ancestorUnavailable, .conflictUnresolved, .failingAlone])
    func aHeldEditToAShownMemoBecomesItsOwnMemo(reason: BlockedReason) async throws {
        let seeded = MarfaFixture.item("Seeded\n")
        let (store, fake, cache) = try await MarfaFixture.store(items: [seeded])
        defer { try? FileManager.default.removeItem(at: cache) }
        let id = try #require(UUID(uuidString: seeded.id))
        _ = try #require(try await store.get(id))
        fake.verdict = { write in write.kind == .updateItem ? .blocked(reason: reason) : .accepted }
        _ = try await store.update(id, markdown: "Typed here\n")
        await store.drained()
        await store.requestDrain()
        await store.drained()
        #expect(Set(try await store.list(matching: nil).map(\.markdown)) == ["Seeded\n", "Typed here\n"])
        #expect(try await store.get(id)?.markdown == "Seeded\n")
        #expect(try await fake.copy.queue.all().filter { $0.kind == .updateItem }.isEmpty)
    }

    /// An edit Marfa holds back, typed before Marfa's refusal of the edit ahead of it came back, was typed over the
    /// refused text, so only the held edit is kept, and the refused one is let go of without a word.
    @Test(.timeLimit(.minutes(1)))
    func aHeldEditTypedOverARefusedOneIsKeptAlone() async throws {
        let seeded = MarfaFixture.item("Seeded\n")
        let (store, fake, cache) = try await MarfaFixture.store(items: [seeded])
        defer { try? FileManager.default.removeItem(at: cache) }
        let id = try #require(UUID(uuidString: seeded.id))
        _ = try #require(try await store.get(id))
        fake.verdict = { _ in nil }
        _ = try await store.update(id, markdown: "Refused here\n")
        _ = try await store.update(id, markdown: "Held here\n")
        await store.drained()

        fake.verdict = { write in
            switch write.kind == .updateItem ? Self.body(of: write) : nil {
            case "Refused here\n"?: .refused(Refusal(reason: "invalid_properties", code: "invalid_properties", message: "The body is not allowed."))
            case "Held here\n"?: .blocked(reason: .failingAlone)
            default: .accepted
            }
        }
        await store.requestDrain()
        await store.drained()
        await store.drained()
        #expect(try await store.list(matching: nil).filter { $0.id != id }.map(\.markdown) == ["Held here\n"])
        #expect(try await store.get(id)?.markdown == "Seeded\n")
        let problem = await store.status().problem
        #expect(problem == "A change to “Held here” couldn't be sent to Marfa, so your changes are in a new memo.")
        #expect(try await fake.copy.queue.all().filter { $0.kind == .updateItem }.isEmpty)
    }

    /// Two edits to one memo that Marfa doesn't take, each refused or held back. The copy drains by itself, as the
    /// follow does, so both answers are in the queue when Memos reads it, here at the freeze before a move out. An
    /// edit typed after the first's refusal came back was typed over Marfa's text, so both texts are kept; one typed
    /// before it, or while the copy still showed a held text, holds the first text, so only it is kept.
    @Test(.timeLimit(.minutes(1)), arguments: [
        (Verdict.refused(MarfaMemoStoreTests.refusals[0]), Verdict.refused(MarfaMemoStoreTests.refusals[0]), true, ["First\n", "Second\n"]),
        (.refused(MarfaMemoStoreTests.refusals[0]), .refused(MarfaMemoStoreTests.refusals[0]), false, ["Second\n"]),
        (.refused(MarfaMemoStoreTests.refusals[0]), .blocked(reason: .failingAlone), true, ["First\n", "Second\n"]),
        (.refused(MarfaMemoStoreTests.refusals[0]), .blocked(reason: .failingAlone), false, ["Second\n"]),
        (.blocked(reason: .failingAlone), .refused(MarfaMemoStoreTests.refusals[0]), true, ["Second\n"]),
        (.blocked(reason: .failingAlone), .refused(MarfaMemoStoreTests.refusals[0]), false, ["Second\n"]),
        (.dead, .refused(MarfaMemoStoreTests.refusals[0]), true, ["Second\n"]),
        (.refused(MarfaMemoStoreTests.refusals[0]), .dead, true, ["First\n", "Second\n"]),
    ])
    func twoEditsMarfaDoesntTakeAreKeptUnlessTheSecondWasTypedOverTheFirst(
        first: Verdict, second: Verdict, typedAfterTheAnswer: Bool, kept: [String]
    ) async throws {
        let seeded = MarfaFixture.item("Seeded\n")
        let fake = WorkingCopy.fake(items: [seeded], itemTypes: [try await MarfaFixture.noteType()])
        let cache = FileManager.default.temporaryDirectory.appending(path: "marfa-cache-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: cache) }
        // Without a server the store never drains, so only the copy's own drains answer.
        let store = try MarfaMemoStore(copy: fake.copy, place: MarfaFixture.place(), cache: cache, hasServer: false)
        await store.start()
        let id = try #require(UUID(uuidString: seeded.id))
        _ = try #require(try await store.get(id))
        fake.verdict = { write in
            switch write.kind == .updateItem ? Self.body(of: write) : nil {
            case "First\n"?: first
            case "Second\n"?: second
            default: .accepted
            }
        }
        _ = try await store.update(id, markdown: "First\n", expecting: "Seeded\n")
        if typedAfterTheAnswer {
            _ = try await fake.copy.queue.drain()
            let shown = try #require(try await store.get(id)).markdown
            #expect(shown == (Self.answer(first) == .refused ? "Seeded\n" : "First\n"))
            _ = try await store.update(id, markdown: "Second\n", expecting: shown)
        } else {
            _ = try await store.update(id, markdown: "Second\n", expecting: "First\n")
        }
        _ = try await fake.copy.queue.drain()

        let edits = fake.writes.filter { $0.kind == .updateItem }
        let a = try #require(edits.first)
        let b = try #require(edits.last)
        let boundary = try #require(a.answeredAfterSeq)
        #expect(a.seq < b.seq)
        #expect(typedAfterTheAnswer ? b.seq > boundary : b.seq == boundary)
        await store.freeze()
        #expect(Set(try await store.list(matching: nil).filter { $0.id != id }.map(\.markdown)) == Set(kept))
        #expect(try await store.get(id)?.markdown == "Seeded\n")
        #expect(try await fake.copy.queue.all().filter { $0.kind == .updateItem }.isEmpty)
        #expect(try await store.textLeftBehind() == nil)
    }

    private static func answer(_ verdict: Verdict) -> TextRule.Answer {
        if case .refused = verdict { return .refused }
        return .held
    }

    /// A held edit stays in the queue, counted and told, while the later edit typed over it hasn't reached Marfa, so
    /// withdrawing it can't put Marfa's older text back over that edit. Once Marfa takes the later edit, the held one
    /// is withdrawn without a new memo, since nothing was lost.
    @Test(.timeLimit(.minutes(1)))
    func aHeldEditIsWithdrawnOnceMarfaTakesTheEditAfterIt() async throws {
        let seeded = MarfaFixture.item("Seeded\n")
        let (store, fake, cache) = try await MarfaFixture.store(items: [seeded])
        defer { try? FileManager.default.removeItem(at: cache) }
        let id = try #require(UUID(uuidString: seeded.id))
        _ = try #require(try await store.get(id))
        fake.verdict = { _ in nil }
        _ = try await store.update(id, markdown: "Held here\n")
        _ = try await store.update(id, markdown: "Typed after\n")
        await store.drained()

        // The core sends the later edit in the pass that holds the first back; here it doesn't arrive.
        fake.verdict = { write in Self.body(of: write) == "Held here\n" ? .blocked(reason: .failingAlone) : nil }
        await store.requestDrain()
        await store.drained()
        #expect(try await fake.copy.queue.all().contains { Self.body(of: $0) == "Held here\n" })
        #expect(try await store.list(matching: nil).map(\.markdown) == ["Typed after\n"])
        let held = await store.status()
        #expect(held.problem == "Marfa is holding back a change until it can take it.")
        #expect(held.stuck == [.heldBack: 1])

        fake.verdict = { _ in .accepted }
        await store.requestDrain()
        await store.drained()
        await store.drained()
        #expect(try await store.list(matching: nil).map(\.markdown) == ["Typed after\n"])
        #expect(try await fake.copy.queue.all().filter { $0.kind == .updateItem }.isEmpty)
        #expect(await store.status().stuck.isEmpty)
    }

    /// Behind a held edit the core sends the later edit in the same pass, and Marfa takes it; nothing is kept apart
    /// and nothing is told.
    @Test(.timeLimit(.minutes(1)), arguments: [Verdict.blocked(reason: .failingAlone), .dead])
    func anEditTakenBehindAHeldOneLeavesNothingBehind(held: Verdict) async throws {
        let seeded = MarfaFixture.item("Seeded\n")
        let (store, fake, cache) = try await MarfaFixture.store(items: [seeded])
        defer { try? FileManager.default.removeItem(at: cache) }
        let id = try #require(UUID(uuidString: seeded.id))
        _ = try #require(try await store.get(id))
        fake.verdict = { _ in nil }
        _ = try await store.update(id, markdown: "Held here\n")
        _ = try await store.update(id, markdown: "Typed after\n")
        await store.drained()

        fake.verdict = { write in Self.body(of: write) == "Held here\n" ? held : .accepted }
        await store.requestDrain()
        await store.drained()
        #expect(try await store.list(matching: nil).map(\.markdown) == ["Typed after\n"])
        #expect(try await fake.copy.queue.all().filter { $0.kind == .updateItem }.isEmpty)
        let status = await store.status()
        #expect(status.problem == nil)
        #expect(status.stuck.isEmpty)
    }

    /// A lost edit's new memo is queued before its images are attached, so an image that can't be attached leaves the
    /// text saved, and the words say only what failed.
    @Test(.timeLimit(.minutes(1)))
    func aLostEditWhoseImageCantBeAttachedIsStillInANewMemo() async throws {
        let png = MarfaFixture.png(9)
        let path = "\(ImageReference.folder)/\(MarfaMemoStore.digest(png)).png"
        let seeded = MarfaFixture.item("With an image\n\n![](\(path))\n")
        let (store, fake, cache) = try await MarfaFixture.store(items: [seeded])
        defer { try? FileManager.default.removeItem(at: cache) }
        #expect(try await store.save(png).path == path)
        let id = try #require(UUID(uuidString: seeded.id))
        _ = try #require(try await store.get(id))
        // The fake copy attaches no file, so the new memo's image can't be attached.
        fake.verdict = { write in write.kind == .updateItem ? .refused(MarfaFixture.gone) : .accepted }
        let edited = "Edited\n\n![](\(path))\n"
        _ = try await store.update(id, markdown: edited)
        await store.drained()
        await store.drained()
        #expect(try await store.list(matching: nil).contains { $0.id != id && $0.markdown == edited })
        let problem = try #require(await store.status().problem)
        #expect(problem.hasPrefix("“Edited” was deleted in Marfa, so your changes are in a new memo. Its images couldn't be added to Marfa:"))
        #expect(!problem.contains("couldn't be saved"))
        #expect(try await fake.copy.queue.all().filter { $0.kind == .updateItem }.isEmpty)
    }

    /// A change that stays in the queue because Marfa refused it, holds it back for a reason only a release clears, or
    /// waits for the person to sign in again is counted by why, with the changes waiting behind it, and said in words.
    /// One on a spent key is none of these: Memos releases it at once, so it is not counted as stuck.
    @Test(.timeLimit(.minutes(1)), arguments: [
        (Verdict.refused(MarfaMemoStoreTests.refusals[0]), [MarfaStatus.Stuck.refused: 2], ["Marfa didn't accept 2 changes. Their memos stay on this Mac, marked as not sent, and are sent again when you change them."]),
        (.blocked(reason: .failingAlone), [.heldBack: 2], ["2 changes couldn't be sent to Marfa. Memos keeps their text on this Mac."]),
        // The edit behind a dead create is refused unsent, and kept as a memo of its own.
        (.dead, [.heldBack: 1], ["1 change couldn't be sent to Marfa. Memos keeps its text on this Mac."]),
        (.blocked(reason: .credentialRefused), [.signIn: 2], ["2 changes are waiting. Sign in again to send them."]),
        (.blocked(reason: .keySpent), [:], []),
    ])
    func changesThatCantBeSentAreCountedByWhy(create: Verdict, stuck: [MarfaStatus.Stuck: Int], lines: [String]) async throws {
        let (store, fake, cache) = try await MarfaFixture.store()
        defer { try? FileManager.default.removeItem(at: cache) }
        fake.verdict = { _ in nil }
        let memo = try await store.create(markdown: "Not sent\n")
        _ = try await store.update(memo.id, markdown: "Not sent, edited\n")
        await store.drained()
        #expect(await store.status().stuck.isEmpty)

        fake.verdict = { write in write.kind == .createItem && Self.body(of: write) == "Not sent\n" ? create : .accepted }
        await store.requestDrain()
        await store.drained()
        await store.drained()
        let status = await store.status()
        #expect(status.stuck == stuck)
        #expect(status.stuckLines == lines)
    }

    /// A delete or a restore held for another instance holds no text, and the instance now there never gets it, so
    /// Settings must not say Memos keeps its text.
    @Test(.timeLimit(.minutes(1)), arguments: [WriteKind.deleteItem, .restoreItem])
    func aHeldDeleteOrRestoreIsNotSaidToHoldText(kind: WriteKind) async throws {
        let seeded = MarfaFixture.item("Confirmed\n")
        let (store, fake, cache) = try await MarfaFixture.store(items: [seeded])
        defer { try? FileManager.default.removeItem(at: cache) }
        let id = try #require(UUID(uuidString: seeded.id))
        _ = try #require(try await store.get(id))
        fake.verdict = { $0.kind == kind ? .blocked(reason: .instanceChanged) : .accepted }
        try await store.delete(id)
        if kind == .restoreItem { try await store.restore(id) }
        await store.drained()
        await store.drained()
        let lines = await store.status().stuckLines
        #expect(lines == ["1 change was made for another Marfa instance and won't be sent to the one now there."])
        #expect(!lines.joined().contains("keeps"))
    }

    @Test func eachReasonChangesCantBeSentIsSaidInWords() {
        func lines(_ stuck: [MarfaStatus.Stuck: Int]) -> [String] {
            MarfaStatus(connection: .following, unsent: 0, problem: nil, stuck: stuck).stuckLines
        }
        #expect(lines([:]).isEmpty)
        #expect(lines([.refused: 1]) == ["Marfa didn't accept 1 change. Its memo stays on this Mac, marked as not sent, and is sent again when you change it."])
        #expect(lines([.refused: 2]) == ["Marfa didn't accept 2 changes. Their memos stay on this Mac, marked as not sent, and are sent again when you change them."])
        #expect(lines([.heldBack: 1]) == ["1 change couldn't be sent to Marfa. Memos keeps its text on this Mac."])
        #expect(lines([.heldBack: 3]) == ["3 changes couldn't be sent to Marfa. Memos keeps their text on this Mac."])
        #expect(lines([.signIn: 1]) == ["1 change is waiting. Sign in again to send it."])
        #expect(lines([.signIn: 2]) == ["2 changes are waiting. Sign in again to send them."])
        #expect(lines([.signIn: 1, .refused: 2, .heldBack: 0])
            == ["Marfa didn't accept 2 changes. Their memos stay on this Mac, marked as not sent, and are sent again when you change them.", "1 change is waiting. Sign in again to send it."])
    }

    private static func body(of write: QueuedWrite) -> String? { write.body["properties"]?.object?["body"]?.string }

    /// A text waiting for the person to sign in again, or under a spent key, stays the memo's text: it is not kept apart.
    @Test(.timeLimit(.minutes(1)), arguments: [BlockedReason.credentialRefused, .keySpent])
    func anEditWaitingOnTheKeyStaysTheMemosText(reason: BlockedReason) async throws {
        let seeded = MarfaFixture.item("Seeded\n")
        let (store, fake, cache) = try await MarfaFixture.store(items: [seeded])
        defer { try? FileManager.default.removeItem(at: cache) }
        let id = try #require(UUID(uuidString: seeded.id))
        _ = try #require(try await store.get(id))
        fake.verdict = { write in write.kind == .updateItem ? .blocked(reason: reason) : .accepted }
        _ = try await store.update(id, markdown: "Typed here\n")
        await store.drained()
        await store.requestDrain()
        await store.drained()
        #expect(try await store.list(matching: nil).map(\.markdown) == ["Typed here\n"])
    }

    /// A spent key holds an answer that applied none of the write (`queue-and-verdicts/release-fresh-key`), so the
    /// store releases the write as soon as a drain answers it so, with no sign-in, and drains again. Until the drain
    /// sends it, it counts as a change that can still go, not as one waiting for a sign-in.
    @Test(.timeLimit(.minutes(1)))
    func aWriteOnASpentKeyIsReleasedAtOnceAndDrainedAgain() async throws {
        let (store, fake, cache) = try await MarfaFixture.store()
        defer { try? FileManager.default.removeItem(at: cache) }
        let attempts = Mutex<[String]>([])
        fake.verdict = { write in
            attempts.withLock { keys in
                keys.append(write.idempotencyKey)
                return keys.count == 1 ? .blocked(reason: .keySpent) : .accepted
            }
        }
        _ = try await store.create(markdown: "On a spent key\n")
        await store.drained()
        let keys = attempts.withLock { $0 }
        #expect(keys.count == 2 && Set(keys).count == 2)
        #expect(fake.writes.first?.verdict == .accepted)
        let status = await store.status()
        #expect(status.stuck.isEmpty)
        #expect(status.waiting == 0)
        #expect(status.connection != .needsSignIn)
    }

    @Test(.timeLimit(.minutes(1)))
    func aSecondSpentWriteDoesNotReleaseAnAlreadyRetriedWriteAgain() async throws {
        let (store, fake, cache) = try await MarfaFixture.store()
        defer { try? FileManager.default.removeItem(at: cache) }
        let keys = Mutex<[String: [String]]>([:])
        fake.verdict = { write in
            keys.withLock { $0[write.id, default: []].append(write.idempotencyKey) }
            return .blocked(reason: .keySpent)
        }
        for body in ["First", "Second"] {
            _ = try await store.create(markdown: body)
            await store.drained()
        }
        let attempts = keys.withLock { $0 }
        #expect(attempts.count == 2)
        #expect(attempts.values.allSatisfy { $0.count == 2 && Set($0).count == 2 })
    }

    @Test func aWriteReclassifiedAfterTheSpentKeyReadKeepsItsHoldAndItsRetry() async throws {
        let fake = WorkingCopy.fake(items: [], itemTypes: [try await MarfaFixture.noteType()])
        fake.verdict = { _ in .blocked(reason: .keySpent) }
        _ = try await fake.copy.items.create(Draft(type: MarfaPlace.noteType, properties: ["body": .string("Draft")],
                                                   tier: .library, id: ItemID.make()))
        _ = try await fake.copy.queue.drain()
        let id = try #require(fake.writes.first?.id)
        var calls = MarfaMemoStore.CopyCalls.copy
        let changed = Mutex(false)
        calls.spentKeyCandidates = { copy in
            let snapshot = try await copy.queue.all()
            let first = changed.withLock { seen in
                defer { seen = true }
                return !seen
            }
            if first {
                _ = try await copy.queue.release(id)
                fake.verdict = { _ in .blocked(reason: .instanceChanged) }
                _ = try await copy.queue.drain()
            }
            return snapshot
        }
        let cache = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: cache) }
        let store = try MarfaMemoStore(copy: fake.copy, place: MarfaFixture.place(), cache: cache, hasServer: true, calls: calls)
        await store.holdDrains(true)
        await store.start()
        #expect(fake.writes.first?.verdict == .blocked(reason: .instanceChanged))
        // The owner deliberately releases this hold. When that attempt spends its key, the automatic retry is still due.
        _ = try await fake.copy.queue.release(id)
        fake.verdict = { _ in .blocked(reason: .keySpent) }
        _ = try await fake.copy.queue.drain()
        fake.verdict = { _ in .accepted }
        await store.holdDrains(false)
        await store.requestDrain()
        await store.drained()
        #expect(fake.writes.first?.verdict == .accepted)
        await store.close()
    }

    /// A write left on a spent key by an earlier run is released when the store starts, before any sign-in.
    @Test(.timeLimit(.minutes(1)))
    func aWriteLeftOnASpentKeyIsReleasedWhenTheStoreStarts() async throws {
        let fake = WorkingCopy.fake(items: [], itemTypes: [try await MarfaFixture.noteType()])
        fake.verdict = { _ in .blocked(reason: .keySpent) }
        _ = try await fake.copy.items.create(Draft(type: MarfaPlace.noteType, properties: ["body": .string("Written before\n")],
                                                   tier: .library, id: ItemID.make()))
        _ = try await fake.copy.queue.drain()
        let firstKey = try #require(fake.writes.first?.idempotencyKey)
        fake.verdict = { _ in .accepted }
        let cache = FileManager.default.temporaryDirectory.appending(path: "marfa-cache-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: cache) }
        let store = try MarfaMemoStore(copy: fake.copy, place: MarfaFixture.place(), cache: cache, hasServer: true)
        await store.start()
        await store.drained()
        #expect(fake.writes.first?.verdict == .accepted)
        #expect(fake.writes.first?.idempotencyKey != firstKey)
        #expect(await store.status().stuck.isEmpty)
    }

    /// An update returns the memo with the text it queued, so the app moves its baseline and the editor keeps what
    /// was typed, even when the drain it starts refuses the edit, or the memo's create, before it returns.
    @Test(.timeLimit(.minutes(1)))
    func anUpdateReturnsTheTextItQueued() async throws {
        for round in 0..<40 {
            let seeded = MarfaFixture.item("Seeded\n")
            let (store, fake, cache) = try await MarfaFixture.store(items: [seeded])
            defer { try? FileManager.default.removeItem(at: cache) }
            let id = try #require(UUID(uuidString: seeded.id))
            fake.verdict = { write in write.kind == .updateItem ? .refused(MarfaFixture.gone) : .accepted }
            let edited = "Edited \(round)\n"
            #expect(try await store.update(id, markdown: edited, expecting: "Seeded\n").markdown == edited, "round \(round)")
            await store.drained()

            // The create is refused the moment the edit is queued, so the refusal lands while the update returns.
            let editQueued = Flag()
            fake.verdict = { write in
                guard write.kind == .createItem else { return nil }
                while !editQueued.isRaised, !fake.writes.contains(where: { $0.kind == .updateItem && $0.itemId == write.itemId }) {
                    Thread.sleep(forTimeInterval: 0.0001)
                }
                editQueued.raise()
                return .refused(Self.refusals[1])
            }
            let created = try await store.create(markdown: "Created \(round)\n")
            let typed = "Typed \(round)\n"
            do {
                #expect(try await store.update(created.id, markdown: typed, expecting: created.markdown).markdown == typed, "round \(round)")
            } catch StorageError.conflict {
                Issue.record("round \(round): the memo's own text counted as changed elsewhere")
            }
            await store.drained()
            await store.close()
        }
    }

    @Test func aReconnectWhileFrozenSendsNothingUntilThawed() async throws {
        let (store, fake, cache) = try await MarfaFixture.store()
        defer { try? FileManager.default.removeItem(at: cache) }
        fake.verdict = { _ in nil }
        fake.sendUpdate(CopyUpdate(reread: .everything, connection: .offline(MarfaFixture.offline)))
        try await waitUntil { await store.status().connection == .offline }
        _ = try await store.create(markdown: "Written offline\n")
        await store.drained()
        await store.freeze()

        fake.verdict = { _ in .accepted }
        fake.sendUpdate(CopyUpdate(reread: .everything, connection: .following))
        await store.requestDrain()
        try await Task.sleep(for: .milliseconds(300))
        await store.drained()
        #expect(fake.writes.allSatisfy { $0.verdict == nil })

        await store.thaw()
        try await waitUntil { await store.status().unsent == 0 }
        #expect(fake.writes.allSatisfy { $0.verdict == .accepted })
    }

    @Test func lostTextAnsweredWhileFrozenIsFound() async throws {
        let seeded = MarfaFixture.item("Kept for later\n")
        let (store, fake, cache) = try await MarfaFixture.store(items: [seeded])
        defer { try? FileManager.default.removeItem(at: cache) }
        let id = try #require(UUID(uuidString: seeded.id))
        _ = try #require(try await store.get(id))
        fake.verdict = { _ in nil }
        _ = try await store.update(id, markdown: "Edited, then frozen\n")
        await store.drained()
        await store.freeze()
        #expect(try await store.textLeftBehind() == nil)

        // Another drain of the copy, such as one the store didn't start, answers while it is frozen.
        fake.verdict = { write in write.kind == .updateItem ? .refused(MarfaFixture.gone) : .accepted }
        _ = try await fake.copy.queue.drain()
        #expect(try await store.textLeftBehind() != nil)

        await store.thaw()
        try await waitUntil { try await store.textLeftBehind() == nil }
        #expect(try await store.list(matching: nil).contains { $0.id != id && $0.markdown == "Edited, then frozen\n" })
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
        let brought = try await store.bring(Memo(id: memo.id, markdown: "Brought again\n\n![](\(image.path))\n", favorite: false,
                                                 createdAt: memo.createdAt, updatedAt: .now),
                                            base: "Image added back\n\n![](\(image.path))\n")
        let files = try await store.copy.items.list(ListFilters(types: [MarfaPlace.imageType])).rows
        let edges = try await store.copy.edges.to(memo.id.marfaID).filter { $0.edgeType == "attached-to" }
        let references = try await store.copy.edges.from(memo.id.marfaID).filter { $0.edgeType == "references" }
        await store.close()
        #expect(brought == .updated)
        #expect(files.count == 1)
        #expect(edges.count == 1)
        // The embed makes the copy write a references edge of its own, so the grant needs edge.references:write.
        #expect(references.map(\.toId) == files.map(\.id))
        #expect(place.scopes.contains("edge.references:write"))
    }

    /// The first refresh reads the queue, then waits. The second create finishes and counts both writes. The first
    /// refresh then resumes and must leave that count alone.
    @Test func anOlderRefreshDoesNotReplaceANewerCount() async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: "marfa-unsent-\(UUID().uuidString)")
        var place = MarfaFixture.place()
        place.store = root.appending(path: "copy/memos.marfa").path
        let store = try await MarfaMemoStore.open(place: place, server: nil, cache: root.appending(path: "cache"))
        let hold = RefreshHold()
        defer { hold.resume() }
        await store.setRefreshPause { await hold.pause() }
        async let first = store.create(markdown: "First\n")
        await hold.untilPaused()
        let second = try await store.create(markdown: "Second\n")
        #expect(await store.status().unsent == 2)
        #expect(await store.status().waiting == 2)
        #expect(second.markdown == "Second\n")
        hold.resume()
        let saved = try await first
        #expect(saved.markdown == "First\n")
        let status = await store.status()
        #expect(status.unsent == 2)
        #expect(status.waiting == 2)
        let queued = try await store.copy.queue.all()
        #expect(queued.contains { Self.body(of: $0) == "First\n" })
        #expect(queued.contains { Self.body(of: $0) == "Second\n" })
        await store.setRefreshPause(nil)
        await store.close()
        try? FileManager.default.removeItem(at: root)
    }

    /// The newer refresh has read both writes and is held before it publishes. The older create must not
    /// return in that window. Once the newer refresh publishes, both counts are 2 and both texts stay queued.
    @Test func anOlderCreateWaitsForTheNewerRefreshToPublish() async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: "marfa-unsent-\(UUID().uuidString)")
        var place = MarfaFixture.place()
        place.store = root.appending(path: "copy/memos.marfa").path
        let store = try await MarfaMemoStore.open(place: place, server: nil, cache: root.appending(path: "cache"))
        let pause = QueuedPause()
        let notice = WaitNotice()
        defer { pause.releaseAll() }
        await store.setRefreshPause { await pause.pause() }
        // Hop off the store: this runs before the wait suspends.
        await store.setRefreshWaiting { Task { notice.waiting() } }

        let older = Task { () -> MarfaStatus in
            defer { notice.returned() }
            _ = try await store.create(markdown: "First\n")
            return await store.status()
        }
        await pause.untilParked(0)
        let newer = Task { () -> MarfaStatus in
            _ = try await store.create(markdown: "Second\n")
            return await store.status()
        }
        await pause.untilParked(1)

        async let decided = notice.untilDecided()
        pause.release(0)
        let waiting = await decided
        let during = await store.status()
        #expect(waiting)
        #expect(during.unsent == 0)
        #expect(during.waiting == 0)

        pause.release(1)
        let olderStatus = try await older.value
        let newerStatus = try await newer.value
        #expect(olderStatus.unsent == 2)
        #expect(olderStatus.waiting == 2)
        #expect(newerStatus.unsent == 2)
        #expect(newerStatus.waiting == 2)
        let status = await store.status()
        #expect(status.unsent == 2)
        #expect(status.waiting == 2)
        let queued = try await store.copy.queue.all()
        #expect(queued.contains { Self.body(of: $0) == "First\n" })
        #expect(queued.contains { Self.body(of: $0) == "Second\n" })
        await store.setRefreshPause(nil)
        await store.setRefreshWaiting(nil)
        await store.close()
        try? FileManager.default.removeItem(at: root)
    }

    /// The newer refresh's first count read fails and publishes nothing. Its next read is held before
    /// it publishes. The older create waits. Both then count 2, and both texts stay queued.
    @Test func anOlderCreateWaitsWhenTheNewerReadFails() async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: "marfa-unsent-\(UUID().uuidString)")
        var place = MarfaFixture.place()
        place.store = root.appending(path: "copy/memos.marfa").path
        let store = try await MarfaMemoStore.open(place: place, server: nil, cache: root.appending(path: "cache"))
        let pause = QueuedPause()
        let notice = WaitNotice()
        let failNext = Mutex(true)
        defer { pause.releaseAll() }
        await store.setRefreshPause { await pause.pause() }
        // Hop off the store: this runs before the wait suspends.
        await store.setRefreshWaiting { Task { notice.waiting() } }

        let older = Task { () -> MarfaStatus in
            defer { notice.returned() }
            _ = try await store.create(markdown: "First\n")
            return await store.status()
        }
        await pause.untilParked(0)
        // The next count read is the newer refresh's first try.
        await store.setRefreshCountFailure {
            let fail = failNext.withLock { flag -> Bool in
                defer { flag = false }
                return flag
            }
            if fail { throw FailedCountRead() }
        }
        let newer = Task { () -> MarfaStatus in
            _ = try await store.create(markdown: "Second\n")
            return await store.status()
        }
        await pause.untilParked(1)

        async let decided = notice.untilDecided()
        pause.release(0)
        let waiting = await decided
        let during = await store.status()
        #expect(waiting)
        #expect(during.unsent == 0)
        #expect(during.waiting == 0)

        pause.release(1)
        let olderStatus = try await older.value
        let newerStatus = try await newer.value
        #expect(olderStatus.unsent == 2)
        #expect(olderStatus.waiting == 2)
        #expect(newerStatus.unsent == 2)
        #expect(newerStatus.waiting == 2)
        let status = await store.status()
        #expect(status.unsent == 2)
        #expect(status.waiting == 2)
        let queued = try await store.copy.queue.all()
        #expect(queued.contains { Self.body(of: $0) == "First\n" })
        #expect(queued.contains { Self.body(of: $0) == "Second\n" })
        await store.setRefreshPause(nil)
        await store.setRefreshWaiting(nil)
        await store.setRefreshCountFailure(nil)
        await store.close()
        try? FileManager.default.removeItem(at: root)
    }

    /// The follow is not started. The fake copy refuses the image, the create throws, and the queued text still counts.
    @Test func aCreateWhoseImageCantBeAttachedStillCounts() async throws {
        let png = MarfaFixture.png(4)
        let path = "\(ImageReference.folder)/\(MarfaMemoStore.digest(png)).png"
        let fake = WorkingCopy.fake(items: [], itemTypes: [try await MarfaFixture.noteType()])
        let cache = FileManager.default.temporaryDirectory.appending(path: "marfa-cache-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: cache) }
        let store = try MarfaMemoStore(copy: fake.copy, place: MarfaFixture.place(), cache: cache, hasServer: false)
        #expect(try await store.save(png).path == path)
        let typed = "Typed\n\n![](\(path))\n"
        await #expect(throws: (any Error).self) { _ = try await store.create(markdown: typed) }
        let status = await store.status()
        #expect(status.unsent == 1)
        #expect(status.waiting == 1)
        #expect(try await fake.copy.queue.all().contains { Self.body(of: $0) == typed })
        await store.close()
    }

    /// The same failure on an edit: the text is queued, the image is refused, and the count includes the edit.
    @Test func anEditWhoseImageCantBeAttachedStillCounts() async throws {
        let seeded = MarfaFixture.item("Seeded\n")
        let png = MarfaFixture.png(5)
        let path = "\(ImageReference.folder)/\(MarfaMemoStore.digest(png)).png"
        let fake = WorkingCopy.fake(items: [seeded], itemTypes: [try await MarfaFixture.noteType()])
        let cache = FileManager.default.temporaryDirectory.appending(path: "marfa-cache-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: cache) }
        let store = try MarfaMemoStore(copy: fake.copy, place: MarfaFixture.place(), cache: cache, hasServer: false)
        #expect(try await store.save(png).path == path)
        let id = try #require(UUID(uuidString: seeded.id))
        let typed = "Typed\n\n![](\(path))\n"
        await #expect(throws: (any Error).self) {
            _ = try await store.update(id, markdown: typed, expecting: "Seeded\n")
        }
        let status = await store.status()
        #expect(status.unsent == 1)
        #expect(status.waiting == 1)
        #expect(try await fake.copy.queue.all().contains { Self.body(of: $0) == typed })
        await store.close()
    }

    static let refusals = [Refusal(reason: "validation", code: "too_large", message: "The memo is too long."),
                           Refusal(reason: "invalid_properties", code: "invalid_properties", message: nil)]

    /// Queues a memo with an edit and a favorite while offline, then has Marfa refuse its create.
    private func refusedMemo(_ refusal: Refusal) async throws -> (MarfaMemoStore, FakeCopy, URL, Memo.ID) {
        let (store, fake, cache) = try await MarfaFixture.store()
        fake.verdict = { _ in nil }
        let memo = try await store.create(markdown: "Refused\n")
        try await Task.sleep(for: .milliseconds(5))
        _ = try await store.update(memo.id, markdown: "Refused, edited\n")
        _ = try await store.setFavorite(memo.id, true)
        await store.drained()
        fake.verdict = { write in write.kind == .createItem ? .refused(refusal) : .accepted }
        await store.requestDrain()
        await store.drained()
        return (store, fake, cache, memo.id)
    }

    @Test(arguments: MarfaMemoStoreTests.refusals)
    func aRefusedCreateStaysListedWithItsReason(refusal: Refusal) async throws {
        let (store, _, cache, id) = try await refusedMemo(refusal)
        defer { try? FileManager.default.removeItem(at: cache) }
        let listed = try await store.list(matching: nil)
        #expect(listed.map(\.id) == [id])
        #expect(listed.first?.markdown == "Refused, edited\n")
        #expect(listed.first?.favorite == true)
        #expect(try await store.get(id)?.markdown == "Refused, edited\n")
        let words = refusal.message.map { String($0.dropLast()) } ?? "invalid properties"
        #expect(await store.notSent(id)?.contains(words) == true)
        let problem = try #require(await store.status().problem)
        #expect(problem.contains(words) && problem.contains("stays in Memos on this Mac"))
        #expect(!problem.contains("saved"))

        await store.freeze()
        #expect(try await store.textLeftBehind() == nil)
        #expect(try await store.allMemos().map(\.markdown) == ["Refused, edited\n"])
        await store.thaw()
    }

    @Test func anEditSendsARefusedMemoAgainUnderItsID() async throws {
        let (store, fake, cache, id) = try await refusedMemo(Self.refusals[0])
        defer { try? FileManager.default.removeItem(at: cache) }
        fake.verdict = { _ in .accepted }
        let saved = try await store.update(id, markdown: "Short enough\n", expecting: "Refused, edited\n")
        #expect(saved.id == id && saved.markdown == "Short enough\n" && saved.favorite)
        await store.drained()
        #expect(await store.notSent(id) == nil)
        #expect(try await store.list(matching: nil).map(\.markdown) == ["Short enough\n"])
        #expect(try await fake.copy.items.get(id.marfaID)?.properties["body"]?.string == "Short enough\n")
        #expect(try await fake.copy.queue.all().allSatisfy { $0.verdict == nil || $0.verdict == .accepted })

        let (other, otherFake, otherCache, otherID) = try await refusedMemo(Self.refusals[1])
        defer { try? FileManager.default.removeItem(at: otherCache) }
        await #expect(throws: StorageError.self) {
            _ = try await other.update(otherID, markdown: "Over a text never seen\n", expecting: "Refused\n")
        }
        otherFake.verdict = { _ in .accepted }
        _ = try await other.setFavorite(otherID, false)
        await other.drained()
        #expect(try await other.list(matching: nil).map { [$0.markdown, "\($0.favorite)"] } == [["Refused, edited\n", "false"]])
        #expect(await other.notSent(otherID) == nil)
    }

    private static func page(_ items: [Item]) -> MarfaMemoStore.CopyCalls {
        var calls = MarfaMemoStore.CopyCalls.copy
        calls.bin = { _, cursor in
            // Two pages, so the second is asked for.
            cursor == nil ? BinPage(items: Array(items.prefix(1)), nextCursor: "next")
                          : BinPage(items: Array(items.dropFirst()), nextCursor: nil)
        }
        return calls
    }

    @Test func theTrashListsDeletedMemosOfThePlaceAndRestoresThroughTheQueue() async throws {
        let old = MarfaFixture.item("Binned before\n", state: .trashed)
        let elsewhere = MarfaFixture.item("In the feed\n", tier: .feed, state: .trashed)
        let note = MarfaFixture.item("Deleted here\n")
        let (store, fake, cache) = try await MarfaFixture.store(items: [note], calls: Self.page([old, elsewhere]))
        defer { try? FileManager.default.removeItem(at: cache) }
        let id = try #require(UUID(uuidString: note.id))
        let oldID = try #require(UUID(uuidString: old.id))
        // Still on its way to Marfa, so only the copy shows it in the Trash.
        await store.holdDrains(true)
        try await store.delete(id)

        #expect(try await store.trashed().map(\.memo.markdown) == ["Deleted here\n", "Binned before\n"])

        try await store.restore(id)
        #expect(try await store.list(matching: nil).map(\.id) == [id])
        // Marfa still lists it until it takes the restore.
        try await store.restore(oldID)
        #expect(try await store.trashed().isEmpty)
        #expect(try await fake.copy.queue.all().filter { $0.kind == .restoreItem }.map(\.itemId) == [id.marfaID, oldID.marfaID])
        await store.holdDrains(false)
        await store.drained()
        await #expect(throws: StorageError.self) { try await store.deletePermanently(id) }
        await store.close()
    }

    @Test func theTrashSaysWhenItCannotBeRead() async throws {
        var calls = MarfaMemoStore.CopyCalls.copy
        calls.bin = { _, _ in throw MarfaFixture.offline }
        let (store, _, cache) = try await MarfaFixture.store(calls: calls)
        defer { try? FileManager.default.removeItem(at: cache) }
        await #expect { _ = try await store.trashed() } throws: {
            ($0 as? StorageError)?.errorDescription?.contains("Try again when you're online") == true
        }
        await store.close()
    }

    @Test func aRestoreMarfaRefusesIsToldAndLetGo() async throws {
        let old = MarfaFixture.item("Purged meanwhile\n", state: .trashed)
        let (store, fake, cache) = try await MarfaFixture.store(calls: Self.page([old]))
        defer { try? FileManager.default.removeItem(at: cache) }
        fake.verdict = { $0.kind == .restoreItem ? .refused(Refusal(reason: "not_found", code: "item_not_found", message: "Gone.")) : .accepted }
        try await store.restore(try #require(UUID(uuidString: old.id)))
        await store.drained()
        #expect(await store.status().problem != nil)
        #expect(try await !fake.copy.queue.all().contains { $0.kind == .restoreItem })
        await store.close()
    }

    @Test func deletingARefusedMemoLetsGoOfItsWrites() async throws {
        let (store, fake, cache, id) = try await refusedMemo(Self.refusals[0])
        defer { try? FileManager.default.removeItem(at: cache) }
        // Nothing of it is in Marfa, so there is no Trash to promise.
        #expect(try await store.isOnlyHere(id))
        try await store.delete(id)
        #expect(try await !store.isOnlyHere(id))
        #expect(try await store.list(matching: nil).isEmpty)
        #expect(await store.notSent(id) == nil)
        #expect(try await !fake.copy.queue.all().contains { $0.itemId == id.marfaID })
    }

    /// Marfa deleted a memo with an edit on the way, and then refused the new memo that edit became. The text stays
    /// listed, and nothing claims it was saved.
    @Test func aLostEditWhoseNewMemoIsRefusedStaysListed() async throws {
        let seeded = MarfaFixture.item("Open in the editor\n")
        let (store, fake, cache) = try await MarfaFixture.store(items: [seeded])
        defer { try? FileManager.default.removeItem(at: cache) }
        let id = try #require(UUID(uuidString: seeded.id))
        _ = try #require(try await store.get(id))
        fake.verdict = { write in
            switch write.kind {
            case .updateItem: .refused(MarfaFixture.gone)
            case .createItem: .refused(Self.refusals[0])
            default: .accepted
            }
        }
        _ = try await store.update(id, markdown: "Edited before the delete\n")
        await store.drained()
        await store.drained()
        let recovered = try #require(try await store.list(matching: nil).first { $0.markdown == "Edited before the delete\n" })
        #expect(recovered.id != id)
        #expect(await store.notSent(recovered.id)?.contains("The memo is too long") == true)
        #expect(await store.status().problem?.contains("saved") == false)
        await store.freeze()
        #expect(try await store.textLeftBehind() == nil)
        #expect(try await store.allMemos().contains { $0.markdown == "Edited before the delete\n" })
        await store.thaw()
    }

    /// A store whose read of the instance now there answers from the given statuses and rows.
    private static func storeReading(
        _ seeded: Item, frozen: Status, read: Status
    ) async throws -> (MarfaMemoStore, FakeCopy, URL) {
        let fake = WorkingCopy.fake(items: [seeded], itemTypes: [try await MarfaFixture.noteType()])
        var calls = MarfaMemoStore.CopyCalls.copy
        calls.readReplacement = { _, _, _, _ in
            MarfaMemoStore.ReplacementRead(frozen: frozen, read: read, rows: Rows([seeded]))
        }
        let cache = FileManager.default.temporaryDirectory.appending(path: "marfa-cache-\(UUID().uuidString)")
        let server = try Server(url: URL(string: "https://marfa.invalid")!, key: "mk_test")
        let store = try MarfaMemoStore(copy: fake.copy, place: MarfaFixture.place(), cache: cache, hasServer: true,
                                       calls: calls, server: server)
        await store.start()
        return (store, fake, cache)
    }

    @Test(.timeLimit(.minutes(1)))
    func anEventAfterTheFreezeDoesNotStopTheExportOfHeldDrafts() async throws {
        let seeded = MarfaFixture.item("Confirmed\n")
        let id = try #require(UUID(uuidString: seeded.id))
        let (store, fake, cache) = try await Self.storeReading(
            seeded, frozen: Status(eventCursor: "5", instanceId: "instance"), read: Status(eventCursor: "9", instanceId: "instance"))
        defer { try? FileManager.default.removeItem(at: cache) }
        fake.verdict = { _ in .blocked(reason: .instanceChanged) }
        _ = try await store.update(id, markdown: "Old instance only\n", expecting: "Confirmed\n")
        await store.drained()
        await store.freeze()
        let export = try await store.localExport()
        #expect(Set(export.memos.map(\.markdown)) == ["Confirmed\n", "Old instance only\n"])
        #expect(export.instanceWrites.count == 1)
        await store.thaw()
    }

    @Test(.timeLimit(.minutes(1)))
    func aReplacedInstanceStillStopsTheExportOfHeldDrafts() async throws {
        let seeded = MarfaFixture.item("Confirmed\n")
        let id = try #require(UUID(uuidString: seeded.id))
        let (store, fake, cache) = try await Self.storeReading(
            seeded, frozen: Status(eventCursor: "5", instanceId: "instance"), read: Status(eventCursor: "5", instanceId: "another"))
        defer { try? FileManager.default.removeItem(at: cache) }
        fake.verdict = { _ in .blocked(reason: .instanceChanged) }
        _ = try await store.update(id, markdown: "Old instance only\n", expecting: "Confirmed\n")
        await store.drained()
        await store.freeze()
        await #expect(throws: StorageError.self) { _ = try await store.localExport() }
        await store.thaw()
    }

    // MARK: Put-backs, held writes and the bin

    @Test(.timeLimit(.minutes(1)))
    func aTakenEditKeptBehindAPutBackIsDescribedTruthfully() async throws {
        let seeded = MarfaFixture.item("Confirmed\n")
        let (store, fake, cache) = try await MarfaFixture.store(items: [seeded])
        defer { try? FileManager.default.removeItem(at: cache) }
        let id = try #require(UUID(uuidString: seeded.id))
        _ = try #require(try await store.get(id))
        fake.verdict = { write in
            write.body["properties_mode"]?.string == "replace" ? .blocked(reason: .serverRestored) : .accepted
        }
        // The put-back is queued before any drain answers the edit, as after a real restore.
        await store.holdDrains(true)
        _ = try await store.update(id, markdown: "Typed here\n")
        let row = try #require(try await fake.copy.items.get(seeded.id))
        _ = try await fake.copy.items.updateAsRead(seeded.id, Edit(properties: ["body": .string("Confirmed\n")],
                                                                    replaceProperties: true, baseVersion: row.version))
        await store.holdDrains(false)
        await store.requestDrain()
        // A later drain's own report may replace the problem, so it is read after each one.
        let expected = "Marfa went back to an earlier point and put back an older text of “Typed here”, so your changes are in a new memo."
        var seen: [String] = []
        for _ in 0..<20 where !seen.contains(expected) {
            await store.requestDrain()
            await store.drained()
            if let problem = await store.status().problem { seen.append(problem) }
        }
        #expect(seen.contains(expected), "\(seen)")
        #expect(try await store.list(matching: nil).contains { $0.id != id && $0.markdown == "Typed here\n" })
    }

    @Test(.timeLimit(.minutes(1)))
    func aHeldTagWriteDoesNotHideALaterRefusedEdit() async throws {
        let seeded = MarfaFixture.item("Confirmed\n")
        let (store, fake, cache) = try await MarfaFixture.store(items: [seeded])
        defer { try? FileManager.default.removeItem(at: cache) }
        let id = try #require(UUID(uuidString: seeded.id))
        _ = try #require(try await store.get(id))
        fake.verdict = { write in write.kind == .addTag ? .blocked(reason: .instanceChanged) : .accepted }
        _ = try await store.setFavorite(id, true)
        await store.drained()
        fake.verdict = { write in
            write.kind == .updateItem ? .refused(MarfaFixture.gone) : (write.kind == .addTag ? .blocked(reason: .instanceChanged) : .accepted)
        }
        _ = try await store.update(id, markdown: "Typed after the hold\n", expecting: "Confirmed\n")
        await store.drained()
        await store.drained()
        #expect(try await store.list(matching: nil).contains { $0.id != id && $0.markdown == "Typed after the hold\n" })
        #expect(await store.status().problem?.hasSuffix("so your changes are in a new memo.") == true)
        // The held tag write is no text for another instance.
        await store.freeze()
        #expect(try await store.textLeftBehind() == nil)
        await store.thaw()
    }

    @Test(.timeLimit(.minutes(1)))
    func aHeldTextWriteDoesNotHideALaterRefusedEdit() async throws {
        let seeded = MarfaFixture.item("Confirmed\n")
        let (store, fake, cache) = try await Self.storeReading(
            seeded, frozen: Status(eventCursor: "5", instanceId: "instance"), read: Status(eventCursor: "5", instanceId: "instance"))
        defer { try? FileManager.default.removeItem(at: cache) }
        let id = try #require(UUID(uuidString: seeded.id))
        _ = try #require(try await store.get(id))
        fake.verdict = { _ in .blocked(reason: .instanceChanged) }
        _ = try await store.update(id, markdown: "Old instance only\n", expecting: "Confirmed\n")
        await store.drained()
        let held = try #require(try await fake.copy.queue.all().first)
        fake.verdict = { write in write.id == held.id ? .blocked(reason: .instanceChanged) : .refused(MarfaFixture.gone) }
        _ = try await store.update(id, markdown: "Typed after the hold\n", expecting: "Old instance only\n")
        await store.drained()
        await store.drained()
        #expect(try await store.list(matching: nil).contains { $0.id != id && $0.markdown == "Typed after the hold\n" })
        // Only the held write is for the other instance, and it stays queued.
        #expect(try await fake.copy.queue.all().contains { $0.id == held.id })
        await store.freeze()
        let export = try await store.localExport()
        #expect(export.instanceWrites.map(\.id) == [held.id])
        await store.thaw()
    }

    @Test(.timeLimit(.minutes(1)))
    func aRecoveredMemoTheUserBinnedCountsAsHandled() async throws {
        let seeded = MarfaFixture.item("Confirmed\n")
        let (store, fake, cache) = try await MarfaFixture.store(items: [seeded])
        defer { try? FileManager.default.removeItem(at: cache) }
        let id = try #require(UUID(uuidString: seeded.id))
        _ = try #require(try await store.get(id))
        // The put-back of a restored server waits, and the edit before it is refused.
        fake.verdict = { write in
            if write.body["properties_mode"]?.string == "replace" { return .blocked(reason: .serverRestored) }
            return write.kind == .updateItem ? .refused(MarfaFixture.gone) : .accepted
        }
        // The put-back is queued before any drain answers the edit, as after a real restore.
        await store.holdDrains(true)
        _ = try await store.update(id, markdown: "Typed here\n")
        let row = try #require(try await fake.copy.items.get(seeded.id))
        _ = try await fake.copy.items.updateAsRead(seeded.id, Edit(properties: ["body": .string("Confirmed\n")],
                                                                    replaceProperties: true, baseVersion: row.version))
        await store.holdDrains(false)
        await store.requestDrain()
        await store.drained()
        await store.drained()
        let kept = try #require(try await store.list(matching: nil).first { $0.id != id && $0.markdown == "Typed here\n" })
        await store.freeze()
        #expect(try await store.textLeftBehind() == nil)
        await store.thaw()
        try await store.delete(kept.id)
        await store.drained()
        await store.freeze()
        #expect(try await store.textLeftBehind() == nil)
        await store.thaw()
    }

    // MARK: Tags and images Marfa won't take

    @Test func aRefusedFavoriteIsCountedApartShownAsNotSavedAndLetGoOnceShown() async throws {
        let accepted = MarfaFixture.item("Accepted\n")
        let (store, fake, cache) = try await MarfaFixture.store(items: [accepted])
        defer { try? FileManager.default.removeItem(at: cache) }
        let id = try #require(UUID(uuidString: accepted.id))
        fake.verdict = { $0.kind == .addTag ? .refused(Refusal(reason: "validation", code: "invalid_tag", message: "Tags can't change.")) : .accepted }
        _ = try await store.setFavorite(id, true)
        await store.drained()
        let status = await store.status()
        #expect(status.stuck == [.tagsOrImages: 1])
        #expect(status.stuckLines == ["Marfa doesn't have 1 change to a memo's tags or images."])
        #expect(try await store.get(id)?.favorite == false)
        #expect(await store.notSent(id) == "Marfa didn't accept the change to this memo's favorite.")

        await store.letGoOfShown(status.letGoOnceShown)
        #expect(await store.status().stuck.isEmpty)
        #expect(await store.status().letGoOnceShown.isEmpty)
        #expect(try await fake.copy.queue.all().isEmpty)
        #expect(await store.notSent(id) == nil)
    }

    @Test func aHeldFavoriteShowsWhatMarfaHolds() async throws {
        let accepted = MarfaFixture.item("Accepted\n")
        let (store, fake, cache) = try await MarfaFixture.store(items: [accepted])
        defer { try? FileManager.default.removeItem(at: cache) }
        let id = try #require(UUID(uuidString: accepted.id))
        fake.verdict = { $0.kind == .addTag ? .blocked(reason: .failingAlone) : .accepted }
        _ = try await store.setFavorite(id, true)
        await store.drained()
        #expect(await store.status().stuck == [.tagsOrImages: 1])
        #expect(try await store.get(id)?.favorite == false)
        #expect(try await store.list(matching: nil).first?.favorite == false)

        await store.letGoOfShown(await store.status().letGoOnceShown)
        #expect(await store.status().stuck.isEmpty)
        #expect(try await store.get(id)?.favorite == false)
    }

    @Test func aFavoriteHeldForAnotherInstanceIsCountedAsATagChangeAndStaysCounted() async throws {
        let accepted = MarfaFixture.item("Accepted\n")
        let (store, fake, cache) = try await MarfaFixture.store(items: [accepted])
        defer { try? FileManager.default.removeItem(at: cache) }
        let id = try #require(UUID(uuidString: accepted.id))
        fake.verdict = { $0.kind == .addTag ? .blocked(reason: .instanceChanged) : .accepted }
        _ = try await store.setFavorite(id, true)
        await store.drained()
        let status = await store.status()
        #expect(status.stuck == [.tagsOrImages: 1])
        #expect(status.stuckLines == ["Marfa doesn't have 1 change to a memo's tags or images."])
        // Memos never lets go of a write held for another instance, so Settings has nothing to let go of.
        #expect(status.letGoOnceShown.isEmpty)
        #expect(try await store.get(id)?.favorite == false)
        await store.letGoOfShown(status.letGoOnceShown)
        #expect(await store.status().stuck == [.tagsOrImages: 1])
        #expect(try await fake.copy.queue.all().count == 1)
    }

    /// Memos keeps notes, and only notes: the place names no type, and the grant asks for no other.
    @Test func thePlaceKeepsOnlyNotes() throws {
        let place = MarfaFixture.place()
        let encoded = try #require(try JSONSerialization.jsonObject(with: JSONEncoder().encode(place)) as? [String: Any])
        #expect(Set(encoded.keys) == ["server", "tier", "tags", "store"])
        #expect(place.sliceTypes == ["core.note"])
        #expect(place.scopes.filter { !$0.hasPrefix("edge.") } == ["core.note:write", "core.file.image:write"])
    }

    @Test func tagsForNewMemosMayBeNoneButNeverFavorite() async throws {
        #expect(MarfaPlace.defaultTags.isEmpty)
        #expect(MarfaPlace.tags(from: "") == [])
        #expect(MarfaPlace.tags(from: " , favorite ,") == [])
        #expect(MarfaPlace.tags(from: "work, memo, work") == ["work", "memo"])
        let fake = WorkingCopy.fake(items: [], itemTypes: [try await MarfaFixture.noteType()])
        let cache = FileManager.default.temporaryDirectory.appending(path: "marfa-cache-\(UUID().uuidString)")
        _ = try MarfaMemoStore(copy: fake.copy, place: MarfaFixture.place(tags: []), cache: cache, hasServer: true)
        for tags in [[MarfaPlace.favoriteTag], ["memo", MarfaPlace.favoriteTag], [" "], ["work "]] {
            #expect(throws: StorageError.self) { _ = try MarfaMemoStore(copy: fake.copy, place: MarfaFixture.place(tags: tags), cache: cache, hasServer: true) }
            await #expect(throws: StorageError.self) { _ = try await MarfaMemoStore.open(place: MarfaFixture.place(tags: tags), server: nil, cache: cache) }
        }
    }

    @Test func aSignInCountsOnlyWhenItApprovedEveryScope() throws {
        let server = try #require(URL(string: "https://marfa.invalid"))
        let needed = MarfaFixture.place().scopes
        let narrow = MemoryKeychain()
        let narrowed = try narrow.signIn(to: server, service: MarfaAccount.service, scopes: Array(needed.dropLast()))
        #expect(!MarfaAccount.isGranted(narrowed))
        #expect(try MarfaAccount.credential(server: server, keychain: narrow.keychain) == nil)

        let full = MemoryKeychain()
        let granted = try full.signIn(to: server, service: MarfaAccount.service, scopes: needed + ["offline_access"])
        #expect(MarfaAccount.isGranted(granted))
        #expect(try MarfaAccount.credential(server: server, keychain: full.keychain) != nil)
    }

    @Test func aKeychainThatCantBeReadIsNotTheSameAsNoSignIn() throws {
        let server = try #require(URL(string: "https://marfa.invalid"))
        let keychain = MemoryKeychain()
        _ = try keychain.signIn(to: server, service: MarfaAccount.service, scopes: MarfaFixture.place().scopes)
        keychain.failReads(with: errSecInteractionNotAllowed)
        #expect(throws: MarfaAccount.KeychainUnreadable.self) {
            _ = try MarfaAccount.credential(server: server, keychain: keychain.keychain)
        }
        #expect(MarfaAccount.KeychainUnreadable(underlying: MarfaFixture.offline).errorDescription?.contains("Unlock the keychain") == true)
    }
}

private struct FailedCountRead: Error {}

/// The first caller waits until `resume()`. Later callers return at once.
private final class RefreshHold: Sendable {
    private struct State {
        var holding: CheckedContinuation<Void, Never>?
        var entered: CheckedContinuation<Void, Never>?
        var paused = false
        var resumed = false
    }

    private let state = Mutex(State())

    func pause() async {
        await withCheckedContinuation { (cont: CheckedContinuation<Void, Never>) in
            let (pass, entered) = state.withLock { state -> (Bool, CheckedContinuation<Void, Never>?) in
                if state.paused { return (true, nil) }
                state.paused = true
                let entered = state.entered
                state.entered = nil
                if state.resumed { return (true, entered) }
                state.holding = cont
                return (false, entered)
            }
            // Off this call, so the store suspends before the test starts the next create.
            if let entered { Task { entered.resume() } }
            if pass { cont.resume() }
        }
    }

    func untilPaused() async {
        await withCheckedContinuation { (cont: CheckedContinuation<Void, Never>) in
            let already = state.withLock { state -> Bool in
                if state.paused { return true }
                state.entered = cont
                return false
            }
            if already { cont.resume() }
        }
    }

    func resume() {
        let holding = state.withLock { state -> CheckedContinuation<Void, Never>? in
            state.resumed = true
            let holding = state.holding
            state.holding = nil
            return holding
        }
        holding?.resume()
    }
}

/// Parks each refresh until that arrival is released. `releaseAll` lets a late arrival through.
private final class QueuedPause: Sendable {
    private struct State {
        var next = 0
        var parked: [Int: CheckedContinuation<Void, Never>] = [:]
        var arrived: [Int: CheckedContinuation<Void, Never>] = [:]
        var released: Set<Int> = []
        var open = false
    }

    private let state = Mutex(State())

    func pause() async {
        let ticket = state.withLock { state -> Int in
            let ticket = state.next
            state.next += 1
            return ticket
        }
        await withCheckedContinuation { (cont: CheckedContinuation<Void, Never>) in
            let (pass, arrived) = state.withLock { state -> (Bool, CheckedContinuation<Void, Never>?) in
                let arrived = state.arrived.removeValue(forKey: ticket)
                if state.open || state.released.contains(ticket) { return (true, arrived) }
                state.parked[ticket] = cont
                return (false, arrived)
            }
            if let arrived { Task { arrived.resume() } }
            if pass { cont.resume() }
        }
    }

    func untilParked(_ ticket: Int) async {
        await withCheckedContinuation { (cont: CheckedContinuation<Void, Never>) in
            let resumeNow = state.withLock { state -> Bool in
                if state.parked[ticket] != nil || state.released.contains(ticket) || state.open { return true }
                state.arrived[ticket] = cont
                return false
            }
            if resumeNow { cont.resume() }
        }
    }

    func release(_ ticket: Int) {
        let parked = state.withLock { state -> CheckedContinuation<Void, Never>? in
            state.released.insert(ticket)
            return state.parked.removeValue(forKey: ticket)
        }
        parked?.resume()
    }

    func releaseAll() {
        let pending = state.withLock { state -> [CheckedContinuation<Void, Never>] in
            state.open = true
            let pending = Array(state.parked.values) + Array(state.arrived.values)
            state.parked.removeAll()
            state.arrived.removeAll()
            return pending
        }
        for continuation in pending { continuation.resume() }
    }
}

/// The first of "the refresh is waiting" and "the older create returned".
private final class WaitNotice: Sendable {
    private struct State {
        var continuation: CheckedContinuation<Bool, Never>?
        var result: Bool?
    }

    private let state = Mutex(State())

    func untilDecided() async -> Bool {
        await withCheckedContinuation { (cont: CheckedContinuation<Bool, Never>) in
            let immediate = state.withLock { state -> Bool? in
                if let result = state.result { return result }
                state.continuation = cont
                return nil
            }
            if let immediate { cont.resume(returning: immediate) }
        }
    }

    func waiting() { finish(true) }

    func returned() { finish(false) }

    private func finish(_ waiting: Bool) {
        let continuation = state.withLock { state -> CheckedContinuation<Bool, Never>? in
            if state.result != nil { return nil }
            state.result = waiting
            let continuation = state.continuation
            state.continuation = nil
            return continuation
        }
        continuation?.resume(returning: waiting)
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
