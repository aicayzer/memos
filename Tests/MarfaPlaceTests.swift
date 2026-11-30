import Foundation
import Marfa
import MarfaTesting
import Synchronization
import Testing
@testable import Memos

/// Changing the place and the tags for new memos while the memos are in Marfa.
@Suite struct MarfaPlaceTests {
    private static let server = "https://marfa.invalid"

    /// A library already in Marfa through a working copy opened offline. `refill` stands in for the server, which
    /// a fake copy can't fill from.
    private func library(refill: @escaping LibraryStore.Refiller = { _, _ in }) async throws -> (LibraryStore, URL) {
        let root = FileManager.default.temporaryDirectory.appending(path: "marfa-place-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let store = LibraryStore(fileURL: root.appending(path: "store.json"), fill: { _ in }, refill: refill)
        _ = try await store.convertToMarfa(server: Self.server)
        return (store, root)
    }

    // MARK: Tags

    @Test func tagsApplyToTheNextNewMemoOnly() async throws {
        let (store, root) = try await library()
        defer { try? FileManager.default.removeItem(at: root) }
        let before = try await store.create(markdown: "Before\n")
        let status = try await store.setNewMemoTags(["inbox", "from memos"])
        #expect(status.marfa?.tags == ["inbox", "from memos"])
        let after = try await store.create(markdown: "After\n")
        let copy = try #require(try await store.marfaStore()).copy
        #expect(try await copy.items.get(before.id.marfaID)?.tags == [])
        #expect(Set(try #require(try await copy.items.get(after.id.marfaID)).tags) == ["inbox", "from memos"])
        let cleared = try await store.setNewMemoTags([])
        #expect(cleared.marfa?.tags == [])
        let last = try await store.create(markdown: "Last\n")
        #expect(try await copy.items.get(last.id.marfaID)?.tags == [])
        // The memos that were made before keep their tags.
        #expect(Set(try #require(try await copy.items.get(after.id.marfaID)).tags) == ["inbox", "from memos"])
    }

    @Test func tagsAreKeptInTheManifestAndFoundAgain() async throws {
        let (store, root) = try await library()
        defer { try? FileManager.default.removeItem(at: root) }
        _ = try await store.setNewMemoTags(["ideas"])
        #expect(try await store.storedStatus().marfa?.tags == ["ideas"])
        // A relaunch: the first launch lets go of the copy before the next one opens it.
        await store.reconnectMarfa()
        let again = LibraryStore(fileURL: root.appending(path: "store.json"), fill: { _ in })
        #expect(try await again.storedStatus().marfa?.tags == ["ideas"])
        let memo = try await again.create(markdown: "From another launch\n")
        let copy = try #require(try await again.marfaStore()).copy
        #expect(try await copy.items.get(memo.id.marfaID)?.tags == ["ideas"])
        await again.reconnectMarfa()
    }

    @Test func tagsThatCantBeKeptAreRefusedAndChangeNothing() async throws {
        let (store, root) = try await library()
        defer { try? FileManager.default.removeItem(at: root) }
        _ = try await store.setNewMemoTags(["kept"])
        for bad in [[MarfaPlace.favoriteTag], ["ok", ""], [" padded"], ["padded "]] {
            await #expect(throws: StorageError.self) { try await store.setNewMemoTags(bad) }
        }
        #expect(try await store.storedStatus().marfa?.tags == ["kept"])
    }

    @Test func tagsOutsideMarfaAreRefused() async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: "marfa-place-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let store = LibraryStore(fileURL: root.appending(path: "store.json"))
        await #expect(throws: StorageError.self) { try await store.setNewMemoTags(["inbox"]) }
        await #expect(throws: StorageError.self) { try await store.setPlace(.feed) }
    }

    // MARK: Place

    @Test func aPlaceChangeKeepsTheQueuedWriteAndStartsFromTheNewPlace() async throws {
        let (store, root) = try await library()
        defer { try? FileManager.default.removeItem(at: root) }
        let memo = try await store.create(markdown: "Still on its way\n")
        let unsent = try #require(await store.marfaStatus()).unsent
        #expect(unsent > 0)
        let status = try await store.setPlace(.feed)
        #expect(status.marfa?.tier == .feed)
        #expect(try await store.storedStatus().marfa?.tier == .feed)
        #expect(try #require(await store.marfaStatus()).unsent == unsent)
        // The memo is in the library, which Memos no longer shows; its text is still queued for Marfa.
        #expect(try await store.list(matching: nil).isEmpty)
        #expect(try await store.get(memo.id) == nil)
        let queued = try #require(try await store.marfaStore()).copy
        let writes = try await queued.queue.all().filter { $0.itemId == memo.id.marfaID }
        #expect(writes.contains { $0.body["tier"]?.string == "library" })
        // New memos go to the new place.
        let fresh = try await store.create(markdown: "In the feed\n")
        #expect(try await queued.items.get(fresh.id.marfaID)?.tier == .feed)
        #expect(try await store.list(matching: nil).map(\.id) == [fresh.id])
        // Choosing the library again shows the first memo.
        _ = try await store.setPlace(.library)
        #expect(try await store.list(matching: nil).map(\.id) == [memo.id])
        #expect(try await store.get(memo.id)?.markdown == "Still on its way\n")
    }

    @Test func theTagsSetMeanwhileSurviveAPlaceChange() async throws {
        let (store, root) = try await library(refill: { _, _ in
            try await Task.sleep(for: .milliseconds(200))
        })
        defer { try? FileManager.default.removeItem(at: root) }
        async let change = store.setPlace(.feed)
        try await Task.sleep(for: .milliseconds(50))
        _ = try await store.setNewMemoTags(["later"])
        let status = try await change
        #expect(status.marfa?.tier == .feed)
        #expect(status.marfa?.tags == ["later"])
        #expect(try await store.storedStatus().marfa?.tags == ["later"])
        #expect(try #require(try await store.marfaStore()).place.tags == ["later"])
    }

    @Test func aPlaceChangeNeverOpensTheStoreAgain() async throws {
        let (store, root) = try await library()
        defer { try? FileManager.default.removeItem(at: root) }
        let opened = try #require(try await store.marfaStore())
        _ = try await store.setPlace(.feed)
        let after = try #require(try await store.marfaStore())
        #expect(opened === after)
        #expect(after.place.tier == .feed)
    }

    @Test func aPlaceChangeThatCantFillTheCopyChangesNothing() async throws {
        struct Unreachable: LocalizedError { var errorDescription: String? { "Marfa can't be reached." } }
        let (store, root) = try await library(refill: { _, _ in throw Unreachable() })
        defer { try? FileManager.default.removeItem(at: root) }
        let memo = try await store.create(markdown: "Waiting\n")
        let unsent = try #require(await store.marfaStatus()).unsent
        await #expect(throws: Unreachable.self) { try await store.setPlace(.feed) }
        #expect(try await store.storedStatus().marfa?.tier == .library)
        #expect(try #require(try await store.marfaStore()).place.tier == .library)
        #expect(try #require(await store.marfaStatus()).unsent == unsent)
        #expect(try await store.list(matching: nil).map(\.id) == [memo.id])
    }

    @Test func offlineARealPlaceChangeRefusesWithAMessageAndChangesNothing() async throws {
        // The copy has no server, as with no sign-in, so the real refill can't run.
        let root = FileManager.default.temporaryDirectory.appending(path: "marfa-place-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let store = LibraryStore(fileURL: root.appending(path: "store.json"), fill: { _ in })
        _ = try await store.convertToMarfa(server: Self.server)
        let memo = try await store.create(markdown: "Waiting\n")
        let unsent = try #require(await store.marfaStatus()).unsent
        let error = await #expect(throws: StorageError.self) { try await store.setPlace(.feed) }
        #expect(error?.localizedDescription.hasSuffix("Nothing has changed.") == true)
        #expect(try await store.storedStatus().marfa?.tier == .library)
        #expect(try #require(await store.marfaStatus()).unsent == unsent)
        #expect(try await store.list(matching: nil).map(\.id) == [memo.id])
    }

    @Test func offlineTheStoreRefusesToRefill() async throws {
        let (store, fake, cache) = try await MarfaFixture.store()
        defer { try? FileManager.default.removeItem(at: cache) }
        fake.sendUpdate(CopyUpdate(reread: .everything, connection: .offline(MarfaFixture.offline)))
        try await waitUntil { await store.status().connection == .offline }
        let error = await #expect(throws: StorageError.self) { try await store.refill(tier: .feed) }
        #expect(error?.localizedDescription == "Memos can't reach Marfa right now, and needs it to change where memos are kept. Nothing has changed.")
        #expect(store.place.tier == .library)
    }

    @Test func aRefusedMemoStaysAMemoAfterThePlaceChanges() async throws {
        let (store, fake, cache) = try await MarfaFixture.store()
        defer { try? FileManager.default.removeItem(at: cache) }
        fake.verdict = { _ in .refused(Refusal(reason: "validation", code: "too_large", message: "The memo is too long.")) }
        let memo = try await store.create(markdown: "Too long\n")
        await store.drained()
        #expect(try await store.get(memo.id)?.markdown == "Too long\n")
        var feed = store.place
        feed.tier = .feed
        store.adopt(feed)
        #expect(try await store.list(matching: nil).map(\.id) == [memo.id])
        #expect(try await store.get(memo.id)?.markdown == "Too long\n")
    }
}
