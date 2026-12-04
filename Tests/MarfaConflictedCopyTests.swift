import Foundation
import Marfa
import MarfaTesting
import Testing
@testable import Memos

// A conflicted copy is a memo Marfa made of an edit it didn't keep on the original: tagged `conflicted-copy`, with a
// `derived-from` edge to the memo it came from.
@Suite struct MarfaConflictedCopyTests {
    private struct Pair {
        var original: Item
        var made: Item
        var originalID: Memo.ID
        var madeID: Memo.ID
    }

    private static func pair(original: String = "Shared plan\n", made: String = "Shared plan, my version\n") throws -> Pair {
        let original = MarfaFixture.item(original)
        let made = MarfaFixture.item(made, tags: [MarfaPlace.conflictedCopyTag])
        return Pair(original: original, made: made, originalID: try #require(UUID(uuidString: original.id)),
                    madeID: try #require(UUID(uuidString: made.id)))
    }

    private static func derivedFrom(_ made: Item, _ original: Item) -> Edge {
        Edge(id: ItemID.make(), fromId: made.id, toId: original.id, edgeType: MarfaPlace.derivedFrom, properties: [:], version: 1,
             createdAt: MarfaFixture.changed, updatedAt: MarfaFixture.changed)
    }

    private static func store(items: [Item], edges: [Edge]) async throws -> (MarfaMemoStore, FakeCopy, URL) {
        let fake = WorkingCopy.fake(items: items, edges: edges, itemTypes: [try await MarfaFixture.noteType()])
        let cache = FileManager.default.temporaryDirectory.appending(path: "marfa-cache-\(UUID().uuidString)")
        let store = try MarfaMemoStore(copy: fake.copy, place: MarfaFixture.place(), cache: cache, hasServer: true)
        await store.start()
        return (store, fake, cache)
    }

    @Test(.timeLimit(.minutes(1)))
    func aTaggedMemoIsMarkedAndNamesTheMemoItCameFrom() async throws {
        let pair = try Self.pair()
        let plain = MarfaFixture.item("Unrelated\n")
        let (store, _, cache) = try await Self.store(items: [pair.original, pair.made, plain],
                                                     edges: [Self.derivedFrom(pair.made, pair.original)])
        defer { try? FileManager.default.removeItem(at: cache) }

        let marked = await store.conflictedCopies()
        #expect(marked == [pair.madeID: ConflictedCopy(original: pair.originalID, originalTitle: "Shared plan")])
        #expect(marked[pair.madeID]?.label == "Conflicted copy of \u{201C}Shared plan\u{201D}")
        #expect(await store.conflictedCopy(pair.madeID) == marked[pair.madeID])
        #expect(await store.conflictedCopy(pair.originalID) == nil)
        #expect(await store.conflictedCopy(UUID()) == nil)
    }

    @Test(.timeLimit(.minutes(1)))
    func aCopyWhoseOriginalIsNotHereIsStillMarked() async throws {
        let pair = try Self.pair()
        // No edge: the copy is held without the memo it came from.
        let (store, _, cache) = try await Self.store(items: [pair.made], edges: [])
        defer { try? FileManager.default.removeItem(at: cache) }
        let copy = try #require(await store.conflictedCopy(pair.madeID))
        #expect(copy == ConflictedCopy())
        #expect(copy.label == "Conflicted copy")

        let binned = MarfaFixture.item("In the Trash\n", state: .trashed)
        let (other, _, otherCache) = try await Self.store(items: [binned, pair.made], edges: [Self.derivedFrom(pair.made, binned)])
        defer { try? FileManager.default.removeItem(at: otherCache) }
        #expect(await other.conflictedCopy(pair.madeID) == ConflictedCopy())
    }

    @Test(.timeLimit(.minutes(1)))
    func aSaveThatMakesAConflictedCopyIsToldOnce() async throws {
        let pair = try Self.pair()
        let (store, fake, cache) = try await Self.store(items: [pair.original, pair.made],
                                                        edges: [Self.derivedFrom(pair.made, pair.original)])
        defer { try? FileManager.default.removeItem(at: cache) }
        _ = try #require(try await store.get(pair.originalID))
        fake.verdict = { write in
            write.kind == .updateItem ? .conflicted(siblingId: pair.made.id, fields: ["body"]) : .accepted
        }
        _ = try await store.update(pair.originalID, markdown: "Shared plan, my version\n", expecting: "Shared plan\n")
        await store.drained()

        #expect(await store.takeConflictedCopies() == [pair.originalID: pair.madeID])
        #expect(await store.takeConflictedCopies().isEmpty)
        // Marfa answering is no problem to report: the window tells it.
        #expect(await store.status().problem == nil)
        await store.requestDrain()
        await store.drained()
        #expect(await store.takeConflictedCopies().isEmpty)
    }

    @Test(.timeLimit(.minutes(1)))
    func aCopyThatHasNotArrivedIsToldWhenItDoes() async throws {
        let pair = try Self.pair()
        let (store, fake, cache) = try await Self.store(items: [pair.original], edges: [])
        defer { try? FileManager.default.removeItem(at: cache) }
        _ = try #require(try await store.get(pair.originalID))
        fake.verdict = { write in
            write.kind == .updateItem ? .conflicted(siblingId: pair.made.id, fields: ["body"]) : .accepted
        }
        _ = try await store.update(pair.originalID, markdown: "Mine\n", expecting: "Shared plan\n")
        await store.drained()
        // The copy Marfa made reaches this Mac with the follow, so there is nothing to open yet.
        #expect(await store.takeConflictedCopies().isEmpty)
        _ = try await fake.copy.items.create(Draft(type: MarfaPlace.noteType, properties: ["body": .string("Mine\n")],
                                                   tags: [MarfaPlace.conflictedCopyTag], tier: .library, id: pair.made.id))
        #expect(await store.takeConflictedCopies() == [pair.originalID: pair.madeID])
        #expect(await store.takeConflictedCopies().isEmpty)
    }

    @Test func theTagIsNeverAnOrdinaryTagForNewMemos() throws {
        #expect(MarfaPlace.tags(from: "ideas, conflicted-copy, notes") == ["ideas", "notes"])
        #expect(throws: StorageError.self) { try MarfaPlace.check(tags: ["ideas", MarfaPlace.conflictedCopyTag]) }
        try MarfaPlace.check(tags: ["ideas"])
    }

    @Test(.timeLimit(.minutes(1))) @MainActor
    func theWindowMarksACopyAndOffersTheOneItMadeOnce() async throws {
        let pair = try Self.pair()
        let noteType = try await MarfaFixture.noteType()
        let fake = WorkingCopy.fake(items: [pair.original, pair.made], edges: [Self.derivedFrom(pair.made, pair.original)],
                                    itemTypes: [noteType])
        fake.verdict = { write in
            write.kind == .updateItem ? .conflicted(siblingId: pair.made.id, fields: ["body"]) : .accepted
        }
        let root = FileManager.default.temporaryDirectory.appending(path: "marfa-conflict-window-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let library = LibraryStore(fileURL: root.appending(path: "store.json"), useSecurityScope: false, settleTime: .zero, fill: { _ in },
                                   open: { place, _, cache in
            try MarfaMemoStore(copy: fake.copy, place: place, cache: cache, hasServer: true)
        })
        _ = try await library.convertToMarfa(server: "https://marfa.invalid")
        let suite = "marfa-conflict-window-tests"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defaults.removePersistentDomain(forName: suite)
        defer { defaults.removePersistentDomain(forName: suite) }
        let model = AppModel(store: library, images: FakeImageStore(), defaults: defaults, editor: FakeEditor(), presentError: { _ in })

        await model.open(pair.originalID)
        #expect(model.current?.id == pair.originalID)
        #expect(model.conflictedCopy == nil && model.conflictNotice == nil)

        _ = try await library.update(pair.originalID, markdown: "Shared plan, my version\n", expecting: "Shared plan\n")
        let marfa = try #require(try await library.marfaStore())
        await marfa.drained()
        model.storeChanged()
        await model.settle()
        #expect(model.conflictNotice == pair.madeID)

        await model.openConflictedCopy()
        #expect(model.current?.id == pair.madeID)
        #expect(model.conflictNotice == nil)
        try await waitUntil { await MainActor.run { model.conflictedCopy?.original == pair.originalID } }
        #expect(model.conflictedCopy?.originalTitle == "Shared plan")
        #expect(await model.conflictedCopies().keys.sorted { $0.uuidString < $1.uuidString } == [pair.madeID])

        await model.openOriginal()
        #expect(model.current?.id == pair.originalID)
        try await waitUntil { await MainActor.run { model.conflictedCopy == nil } }
        // Told once: coming back to the memo, or the store changing again, says nothing more.
        model.storeChanged()
        await model.settle()
        #expect(model.conflictNotice == nil)
    }
}
