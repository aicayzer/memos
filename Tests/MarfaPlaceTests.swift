import Foundation
import Marfa
import MarfaTesting
import Synchronization
import Testing
@testable import Memos

/// Stands in for the copy's slice, which a fake copy doesn't keep. As in the core, a fill writes its tier in the step
/// that clears the slice, so a fill that fails after it started leaves the new tier.
final class SliceStandIn: Sendable {
    enum Failure: Sendable { case none, beforeStart, afterStart }

    private struct State {
        var tier: SliceTier?
        var fills: [MarfaPlace.Tier] = []
        var failure = Failure.none
        var always = false
    }

    private let state: Mutex<State>

    init(tier: SliceTier?) { state = Mutex(State(tier: tier)) }

    var tier: SliceTier? { state.withLock { $0.tier } }
    var fills: [MarfaPlace.Tier] { state.withLock { $0.fills } }

    /// Makes the next fill fail, or every fill while `always`.
    func fail(_ failure: Failure, always: Bool = false) { state.withLock { $0.failure = failure; $0.always = always } }

    var calls: MarfaMemoStore.CopyCalls {
        MarfaMemoStore.CopyCalls(sliceTier: { _ in self.tier }, fill: { _, _, tier in try self.fill(tier) })
    }

    private func fill(_ tier: MarfaPlace.Tier) throws {
        let failure = state.withLock { state in
            state.fills.append(tier)
            let failure = state.failure
            if !state.always { state.failure = .none }
            if failure != .beforeStart { state.tier = SliceTier(tier.marfa) }
            return failure
        }
        if failure != .none { throw MarfaFixture.offline }
    }
}

/// A copy that fails to fill, or can't answer.
@Suite struct MarfaFillTests {
    /// Stands in for the server's answer to a fill and for the clock between fills.
    private final class Fills: Sendable {
        private struct State {
            var failure: MarfaError?
            var count = 0
            var delays: [Duration] = []
            var held: [CheckedContinuation<Void, Never>] = []
            var tier: SliceTier?
        }

        private let state: Mutex<State>

        init(failure: MarfaError, tier: SliceTier? = nil) { state = Mutex(State(failure: failure, tier: tier)) }

        var count: Int { state.withLock { $0.count } }
        var delays: [Duration] { state.withLock { $0.delays } }
        func succeed() { state.withLock { $0.failure = nil } }

        /// Ends the wait under way.
        func tick() {
            let held = state.withLock { state in
                defer { state.held = [] }
                return state.held
            }
            for wait in held { wait.resume() }
        }

        var calls: MarfaMemoStore.CopyCalls {
            var calls = MarfaMemoStore.CopyCalls(sliceTier: { _ in self.state.withLock { $0.tier } }, fill: { _, _, tier in
                try self.state.withLock { state in
                    state.count += 1
                    if let failure = state.failure { throw failure }
                    state.tier = SliceTier(tier.marfa)
                }
            })
            calls.wait = { delay in
                await withCheckedContinuation { wait in
                    self.state.withLock {
                        $0.delays.append(delay)
                        $0.held.append(wait)
                    }
                }
                try Task.checkCancellation()
            }
            return calls
        }
    }

    private static let refusedKey = MarfaError.copyExpired(reason: "credential_ended", message: "ended", server: nil)

    /// The core can ask for a hydration again after it refused the key, as often as the store answers.
    private func askForFills(_ fake: FakeCopy, times: Int = 20) async throws {
        for turn in 0..<times {
            fake.sendUpdate(CopyUpdate(reread: .everything, connection: turn.isMultiple(of: 2) ? .needsHydration(nil) : .connecting))
            try await Task.sleep(for: .milliseconds(5))
        }
    }

    @Test(.timeLimit(.minutes(1)))
    func aFillRefusedForItsKeyIsNotTriedAgainUntilMarfaTakesTheKey() async throws {
        let fills = Fills(failure: Self.refusedKey)
        let (store, fake, cache) = try await MarfaFixture.store(calls: fills.calls)
        defer { try? FileManager.default.removeItem(at: cache) }
        try await askForFills(fake)
        #expect(fills.count == 1)
        #expect(fills.delays.isEmpty)
        #expect(await store.status().connection == .needsSignIn)

        fills.succeed()
        fake.sendUpdate(CopyUpdate(reread: .everything, connection: .following))
        try await waitUntil { await store.status().connection == .following }
        try await askForFills(fake, times: 1)
        try await waitUntil { fills.count == 2 }
        await store.close()
    }

    @Test(.timeLimit(.minutes(1)))
    func aFillThatFailsWaitsLongerEachTimeBeforeTheNext() async throws {
        let fills = Fills(failure: MarfaFixture.offline)
        let (store, fake, cache) = try await MarfaFixture.store(calls: fills.calls)
        defer { try? FileManager.default.removeItem(at: cache) }
        for attempt in 1...3 {
            try await askForFills(fake)
            try await waitUntil { fills.delays.count == attempt }
            #expect(fills.count == attempt)
            // The last update asked for no hydration, so the wait's end finds the one still owed.
            fake.sendUpdate(CopyUpdate(reread: .everything, connection: .needsHydration(nil)))
            try await Task.sleep(for: .milliseconds(20))
            if attempt == 3 { fills.succeed() }
            fills.tick()
        }
        try await waitUntil { fills.count == 4 }
        #expect(fills.delays == [.seconds(1), .seconds(2), .seconds(4)])
        await store.close()
        fills.tick()
    }

    @Test func theWaitBetweenFillsStopsGrowing() {
        #expect(MarfaMemoStore.fillDelay(after: 1) == .seconds(1))
        #expect(MarfaMemoStore.fillDelay(after: 9) == .seconds(256))
        #expect(MarfaMemoStore.fillDelay(after: 10) == .seconds(300))
        #expect(MarfaMemoStore.fillDelay(after: 10_000) == .seconds(300))
    }

    @Test(.timeLimit(.minutes(1)))
    func signingInOpensTheStoreAgainAndFillsTheCopy() async throws {
        let fills = Fills(failure: Self.refusedKey, tier: .feed)
        let noteType = try await MarfaFixture.noteType()
        let root = try temporaryFolder()
        defer { discard(root) }
        let library = LibraryStore(fileURL: root.appending(path: "store.json"), fill: { _ in }, open: { place, _, cache in
            let store = try MarfaMemoStore(copy: WorkingCopy.fake(items: [], itemTypes: [noteType]).copy, place: place,
                                           cache: cache, hasServer: true, calls: fills.calls)
            await store.start()
            return store
        })
        _ = try await library.convertToMarfa(server: "https://marfa.invalid")
        // The copy holds another tier than the place's, so the store fills it, and the key is refused.
        await library.signedIn()
        try await waitUntil { await library.marfaStatus()?.connection == .needsSignIn }
        let refused = fills.count

        fills.succeed()
        await library.signedIn()
        try await waitUntil { await library.marfaStatus()?.restoring == nil && fills.count == refused + 1 }
        #expect(await library.marfaStatus()?.connection != .needsSignIn)
    }

    @Test func aCopyThatCantAnswerSaysToSignInAndNeverSpeaksOfItself() async throws {
        let root = try temporaryFolder()
        defer { discard(root) }
        var place = MarfaFixture.place()
        place.store = root.appending(path: "memos.marfa").path
        // A real copy with no sign-in.
        let store = try await MarfaMemoStore.open(place: place, server: nil, cache: root.appending(path: "cache"))
        await store.start()
        await #expect { _ = try await store.trashed() } throws: {
            let words = $0.localizedDescription
            return words.contains("Sign in to Marfa again") && !words.contains("working copy")
                && !words.contains("hydrat") && !words.contains("online")
        }
        await store.close()
    }
}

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

    /// The refill is a stand-in here, so this checks only what the library does around it: the queue is left alone,
    /// and the memos shown and new memos follow the new place. `MarfaLiveTests` checks that a real refill keeps the write.
    @Test func aPlaceChangeLeavesTheQueueAloneAndShowsAndWritesTheNewPlace() async throws {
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

    // MARK: A copy left holding another place

    @Test func aCopyLeftHoldingAnotherPlaceIsFilledAgainWhenItOpens() async throws {
        // A crash between the fill and the manifest write leaves the copy filled for the feed under a library place.
        let slice = SliceStandIn(tier: .feed)
        let (store, _, cache) = try await MarfaFixture.store(calls: slice.calls)
        defer { try? FileManager.default.removeItem(at: cache) }
        try await waitUntil { slice.tier == .library }
        #expect(slice.fills == [.library])
        try await waitUntil { await store.status().restoring == nil }
        #expect(store.place.tier == .library)
    }

    @Test func offlineTheCopyIsFilledAgainWhenMarfaAnswers() async throws {
        let slice = SliceStandIn(tier: .feed)
        slice.fail(.beforeStart, always: true)
        let (store, fake, cache) = try await MarfaFixture.store(items: [MarfaFixture.item("In the library\n")], calls: slice.calls)
        defer { try? FileManager.default.removeItem(at: cache) }
        fake.sendUpdate(CopyUpdate(reread: .everything, connection: .offline(MarfaFixture.offline)))
        try await waitUntil { !slice.fills.isEmpty }
        try await waitUntil { await store.status().connection == .offline }
        #expect(await store.status().restoring == .library)
        // Memos that aren't all there can't be copied out.
        await #expect(throws: StorageError.self) { try await store.allMemos() }

        slice.fail(.none)
        fake.sendUpdate(CopyUpdate(reread: .everything, connection: .following))
        try await waitUntil { await store.status().restoring == nil }
        #expect(slice.tier == .library)
        #expect(try await store.allMemos().count == 1)
    }

    @Test func aPlaceChangeWhoseFillFailsAfterItStartedPutsThePlaceBack() async throws {
        let slice = SliceStandIn(tier: .library)
        let (store, fake, cache) = try await MarfaFixture.store(calls: slice.calls)
        defer { try? FileManager.default.removeItem(at: cache) }
        fake.sendUpdate(CopyUpdate(reread: .everything, connection: .following))
        try await waitUntil { await store.status().connection == .following }
        slice.fail(.afterStart)
        let error = await #expect(throws: StorageError.self) { try await store.refill(tier: .feed) }
        let words = try #require(error?.localizedDescription)
        #expect(!words.contains("Nothing has changed."))
        #expect(words.hasSuffix("Memos is getting your library again, and shows its memos when that finishes."))
        try await waitUntil { await store.status().restoring == nil }
        #expect(slice.fills == [.feed, .library])
        #expect(slice.tier == .library)
        #expect(store.place.tier == .library)
    }

    @Test func aPlaceChangeWhoseFillFailsBeforeItStartsChangesNothing() async throws {
        let slice = SliceStandIn(tier: .library)
        let (store, fake, cache) = try await MarfaFixture.store(calls: slice.calls)
        defer { try? FileManager.default.removeItem(at: cache) }
        fake.sendUpdate(CopyUpdate(reread: .everything, connection: .following))
        try await waitUntil { await store.status().connection == .following }
        slice.fail(.beforeStart)
        let error = await #expect(throws: StorageError.self) { try await store.refill(tier: .feed) }
        #expect(error?.localizedDescription.hasSuffix("Nothing has changed.") == true)
        #expect(slice.fills == [.feed])
        #expect(await store.status().restoring == nil)
    }

    @Test func choosingTheSamePlaceFillsACopyThatHoldsAnother() async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: "marfa-place-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let noteType = try await MarfaFixture.noteType()
        // The fill that runs when the copy opens can't reach Marfa, so the copy still holds the feed.
        let slice = SliceStandIn(tier: .feed)
        slice.fail(.beforeStart, always: true)
        let store = LibraryStore(fileURL: root.appending(path: "store.json"), fill: { _ in }, remove: { _, _ in }, open: { place, _, cache in
            try MarfaMemoStore(copy: WorkingCopy.fake(items: [], itemTypes: [noteType]).copy, place: place, cache: cache, hasServer: true,
                               calls: slice.calls)
        })
        _ = try await store.convertToMarfa(server: Self.server)
        try await waitUntil { !slice.fills.isEmpty }
        let marfa = try #require(try await store.marfaStore())
        try await waitUntil { await marfa.status().restoring == .library }

        slice.fail(.none)
        let status = try await store.setPlace(.library)
        #expect(status.marfa?.tier == .library)
        #expect(slice.tier == .library)
        #expect(await marfa.status().restoring == nil)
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

    // MARK: The open memo

    @MainActor
    private func model(_ store: LibraryStore) throws -> (AppModel, FakeEditor, UserDefaults, String) {
        let suite = "marfa-place-\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        let editor = FakeEditor()
        let model = AppModel(store: store, images: FakeImageStore(), defaults: defaults, editor: editor,
                             presentError: { Issue.record($0) })
        return (model, editor, defaults, suite)
    }

    private func body(_ id: Memo.ID, in store: LibraryStore) async throws -> String? {
        try await store.marfaStore()?.copy.items.get(id.marfaID)?.properties["body"]?.string
    }

    /// The memo open when the place changes stays in the old place, so the window moves to one the new place shows
    /// instead of saving the next edit as a new memo and saying the original was deleted.
    @MainActor @Test func theWindowLeavesTheOpenMemoWhenThePlaceChanges() async throws {
        let (store, root) = try await library()
        defer { try? FileManager.default.removeItem(at: root) }
        let (model, editor, defaults, suite) = try model(store)
        defer { defaults.removePersistentDomain(forName: suite) }
        let memo = try await store.create(markdown: "In the library\n")
        await model.start()
        #expect(model.current?.id == memo.id)

        await model.setMarfaPlace(.feed)
        #expect(model.storageError == nil)
        let shown = try #require(model.current)
        #expect(shown.id != memo.id)
        #expect(editor.text == "")
        editor.type("Typed in the feed\n")
        #expect(await model.flush())
        #expect(model.storageNotice == nil)
        #expect(try await store.list(matching: nil).map(\.markdown) == ["Typed in the feed\n"])
        #expect(try await body(memo.id, in: store) == "In the library\n")

        // Back in the library, the window moves to the library's memo, which kept its text.
        await model.setMarfaPlace(.library)
        #expect(model.current?.id == memo.id)
        #expect(editor.text == "In the library\n")
        #expect(model.storageNotice == nil)
    }

    /// The save before the change can keep an edit apart; its notice outlasts the change.
    @MainActor @Test func aNoticeFromTheSaveBeforeAPlaceChangeStays() async throws {
        let (store, root) = try await library()
        defer { try? FileManager.default.removeItem(at: root) }
        let (model, editor, defaults, suite) = try model(store)
        defer { defaults.removePersistentDomain(forName: suite) }
        let memo = try await store.create(markdown: "In the library\n")
        await model.start()
        let copy = try #require(try await store.marfaStore()).copy
        let held = try #require(try await copy.items.get(memo.id.marfaID))
        _ = try await copy.items.update(memo.id.marfaID, Edit(properties: ["body": .string("Changed in another app\n")], baseVersion: held.version))
        editor.typeWithoutReporting("Changed here\n")

        await model.setMarfaPlace(.feed)
        #expect(model.storageError == nil)
        #expect(model.storageNotice == "This memo changed elsewhere. Your edits are in a separate memo; the external version is unchanged.")
        #expect(try await body(memo.id, in: store) == "Changed in another app\n")
        let kept = try #require(try await copy.items.list(ListFilters(types: [MarfaPlace.noteType], tier: .library)).rows
            .first { $0.properties["body"]?.string == "Changed here\n" })
        #expect(kept.id != memo.id.marfaID)
        #expect(model.current.map { $0.id.marfaID } != kept.id)
    }

    /// Text typed while the place changes never reached the store, so it becomes a memo of the new place, and the
    /// notice says where each text is.
    @MainActor @Test func textTypedWhileThePlaceChangesBecomesAMemoOfTheNewPlace() async throws {
        let typing = Mutex<(@MainActor () -> Void)?>(nil)
        let (store, root) = try await library(refill: { _, _ in
            let type = typing.withLock { $0 }
            await MainActor.run { type?() }
        })
        defer { try? FileManager.default.removeItem(at: root) }
        let (model, editor, defaults, suite) = try model(store)
        defer { defaults.removePersistentDomain(forName: suite) }
        let memo = try await store.create(markdown: "In the library\n")
        await model.start()
        typing.withLock { $0 = { editor.type("In the library\nTyped meanwhile\n") } }

        await model.setMarfaPlace(.feed)
        #expect(model.storageError == nil)
        let shown = try #require(model.current)
        #expect(shown.id != memo.id)
        #expect(shown.markdown == "In the library\nTyped meanwhile\n")
        #expect(editor.text == "In the library\nTyped meanwhile\n")
        #expect(model.storageNotice == "You typed in a memo from your library while the place changed. Your text is in a new memo in your feed, and the memo in your library is unchanged.")
        #expect(try await store.list(matching: nil).map(\.markdown) == ["In the library\nTyped meanwhile\n"])
        #expect(try await body(memo.id, in: store) == "In the library\n")
    }
}
