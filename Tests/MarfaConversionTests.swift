import Foundation
import Marfa
import MarfaTesting
import Synchronization
import Testing
@testable import Memos

/// Lets a test's hook reach the store it was given to.
final class StoreHolder: Sendable {
    private let held = Mutex<LibraryStore?>(nil)
    var store: LibraryStore? {
        get { held.withLock { $0 } }
        set { held.withLock { $0 = newValue } }
    }
}

/// What a write made from a test's hook came to.
final class OutcomeBox: Sendable {
    private let held = Mutex<Result<Memo.ID, any Error>?>(nil)
    func set(_ outcome: Result<Memo.ID, any Error>) { held.withLock { $0 = outcome } }
    var value: Result<Memo.ID, any Error>? { held.withLock { $0 } }
}

/// Conversions into and out of Marfa through a real working copy, opened offline, as a person with no
/// connection would have it.
@Suite struct MarfaConversionTests {
    private static let server = "https://marfa.invalid"

    /// With no server, the filler stands in for the one fill a move needs; `fill` seeds what Marfa already holds.
    private func fixture(_ memos: [Memo] = [], fill: @escaping LibraryStore.Filler = { _ in }) throws -> (LibraryStore, URL) {
        let root = FileManager.default.temporaryDirectory.appending(path: "marfa-conversion-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        if !memos.isEmpty { try MemoFile.encode(memos).write(to: root.appending(path: "store.json")) }
        return (LibraryStore(fileURL: root.appending(path: "store.json"), fill: fill), root)
    }

    private static func held(_ memo: Memo, body: String? = nil, favorite: Bool? = nil) -> Draft {
        let tags = MarfaPlace.defaultTags + ((favorite ?? memo.favorite) ? [MarfaPlace.favoriteTag] : [])
        return Draft(type: MarfaPlace.noteType, properties: ["body": .string(body ?? memo.markdown)], tags: tags,
                     tier: .library, id: memo.id.marfaID)
    }

    private static func png(_ tail: UInt8) -> Data { Data([0x89, 0x50, 0x4e, 0x47, 0x0d, 0x0a, 0x1a, 0x0a, tail, 2, 3]) }

    private static func date(_ seconds: TimeInterval) -> Date {
        MemoFile.canonicalDate(Date(timeIntervalSince1970: 1_790_000_000 + seconds))
    }

    @Test func memosAndImagesRoundTripThroughMarfa() async throws {
        let old = Memo(id: UUID(), markdown: "Older memo\n", favorite: true, createdAt: Self.date(0.123), updatedAt: Self.date(10))
        let (store, root) = try fixture([old])
        defer { try? FileManager.default.removeItem(at: root) }
        let first = try await store.save(Self.png(1))
        let second = try await store.save(Self.png(2))
        _ = try await store.update(old.id, markdown: "Older memo\n\n![](\(first.path))\n", expecting: old.markdown)
        let shared = try await store.create(markdown: "# Both images\n\n![](\(first.path))\n![](\(second.path))\n")
        let plain = try await store.create(markdown: "Plain | table\n--- | ---\na | b\n")
        let before = try await store.list(matching: nil)
        #expect(!old.id.isVersion7 && shared.id.isVersion7)

        let move = try await store.convertToMarfa(server: Self.server)
        let inMarfa = move.status
        #expect(inMarfa.mode == .marfa)
        #expect(inMarfa.recovery != nil)
        #expect(move.keptApart == 0)
        let moved = try await store.list(matching: nil)
        #expect(moved.count == before.count)
        // Marfa holds none of them, so each takes a new ID; no create names an ID Marfa might hold unseen.
        #expect(Set(move.remapped.keys) == Set(before.map(\.id)))
        for memo in before {
            let id = try #require(move.remapped[memo.id])
            #expect(id != memo.id && id.isVersion7)
            let kept = try #require(moved.first { $0.id == id })
            #expect(kept.markdown == memo.markdown && kept.favorite == memo.favorite && kept.createdAt == memo.createdAt)
        }
        let remapped = try #require(moved.first { $0.id == move.remapped[old.id] })
        let plainID = try #require(move.remapped[plain.id])
        #expect(try Data(contentsOf: #require(await store.url(for: first.path))) == Self.png(1))
        #expect(try Data(contentsOf: #require(await store.url(for: second.path))) == Self.png(2))
        let status = try #require(await store.marfaStatus())
        #expect(status.connection == .needsSignIn)
        #expect(status.unsent > 0)

        let edited = try await store.update(plainID, markdown: "Edited in Marfa\n", expecting: plain.markdown)
        let back = try await store.convert(toMarkdown: true, parent: root)
        #expect(back.mode == .markdown)
        #expect(back.retiredMarfa?.server == Self.server)
        let returned = try await store.list(matching: nil)
        #expect(Set(returned.map(\.id)) == Set(moved.map(\.id)))
        #expect(returned.first { $0.id == plainID }?.markdown == edited.markdown)
        #expect(returned.first { $0.id == remapped.id }?.favorite == true)
        #expect(try Data(contentsOf: #require(await store.url(for: second.path))) == Self.png(2))
        #expect(try await store.marfaStore() == nil)

        let unsent = try #require(try await store.retiredMarfaUnsent())
        #expect(!unsent.writes.isEmpty)
        let retired = try #require(back.retiredMarfa)
        try await store.forgetRetiredMarfa(confirming: unsent)
        #expect(!FileManager.default.fileExists(atPath: retired.store))
        #expect(try await store.status().retiredMarfa == nil)
        #expect(try await store.list(matching: nil) == returned)
        #expect(!FileManager.default.fileExists(atPath: root.appending(path: "marfa-cache").path))
        #expect(try Data(contentsOf: #require(await store.url(for: second.path))) == Self.png(2))
    }

    @Test func movingToMarfaNeedsTheServerOnce() async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: "marfa-unreached-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let unreachable = try #require(URL(string: Self.server))
        let stores = [
            LibraryStore(fileURL: root.appending(path: "store.json")),
            LibraryStore(fileURL: root.appending(path: "store.json"), connect: { _ in try Server(url: unreachable, key: "mk_unreachable") }),
        ]
        let memo = try await stores[0].create(markdown: "Stays on this Mac\n")
        for (store, words) in zip(stores, ["needs to sign in", "needs to reach Marfa once"]) {
            await #expect {
                _ = try await store.convertToMarfa(server: Self.server)
            } throws: { ($0 as? StorageError)?.errorDescription?.contains(words) == true }
            #expect(try await store.status().mode == .inside)
            #expect(try await store.list(matching: nil).map(\.id) == [memo.id])
            let leftovers = (try? FileManager.default.contentsOfDirectory(atPath: root.appending(path: "marfa").path)) ?? []
            #expect(leftovers.isEmpty)
        }
    }

    @Test func tagsNewMemosCantCarryStopTheMove() async throws {
        let (store, root) = try fixture()
        defer { try? FileManager.default.removeItem(at: root) }
        _ = try await store.create(markdown: "Kept here\n")
        for tags in [[MarfaPlace.favoriteTag], [" padded "]] {
            await #expect(throws: StorageError.self) { _ = try await store.convertToMarfa(server: Self.server, tags: tags) }
        }
        #expect(try await store.status().mode == .inside)
        let move = try await store.convertToMarfa(server: Self.server, tags: [])
        #expect(move.status.marfa?.tags == [])
    }

    /// The memos went to Marfa and came back, so Marfa still holds them, and Marfa has notes of its own. No copy of
    /// Marfa is left to say what it had, so a memo whose text differs is kept twice, whichever side changed later,
    /// and nothing is sent over Marfa's text. A memo with the same text keeps Marfa's favorite.
    @Test func withNoRecordOfMarfaEveryDifferentMemoIsKeptTwiceAndItsOwnNotesStay() async throws {
        let past = Self.date(0)
        let future = Date.now.addingTimeInterval(86_400)
        func mac(_ body: String, favorite: Bool = false, id: UUID = .v7(), at updated: Date) -> Memo {
            Memo(id: id, markdown: body, favorite: favorite, createdAt: past, updatedAt: MemoFile.canonicalDate(updated))
        }
        let edited = mac("Edited on this Mac, later\n", at: future)
        let unfavorited = mac("No longer a favorite\n", at: future)
        let unchanged = mac("Unchanged\n", at: future)
        let bothEdited = mac("Changed on this Mac too\n", favorite: true, at: past)
        let favoritedInMarfa = mac("Favorited in Marfa\n", at: past)
        let added = mac("Written after the move back\n", at: future)
        let legacy = mac("Made before version 7 IDs\n", id: UUID(), at: future)
        let seeds = [Self.held(edited, body: "Edited on this Mac\n"), Self.held(unfavorited, favorite: true), Self.held(unchanged),
                     Self.held(bothEdited, body: "Changed in Marfa\n", favorite: false), Self.held(favoritedInMarfa, favorite: true)]
        let (store, root) = try fixture([edited, unfavorited, unchanged, bothEdited, favoritedInMarfa, added, legacy], fill: { store in
            for draft in seeds { _ = try await store.copy.items.create(draft) }
            for (body, tags) in [("Only in Marfa\n", [String]()), ("Made by another app\n", ["reading"])] {
                _ = try await store.copy.items.create(Draft(type: MarfaPlace.noteType, properties: ["body": .string(body)], tags: tags,
                                                            tier: .library, id: UUID.v7().marfaID))
            }
        })
        defer { try? FileManager.default.removeItem(at: root) }

        let move = try await store.convertToMarfa(server: Self.server)
        #expect(move.status.mode == .marfa)
        #expect(Set(move.remapped.keys) == [added.id, legacy.id])
        #expect(move.keptApart == 2)
        let moved = try await store.list(matching: nil)
        #expect(moved.count == 7 + 2 + 2)
        #expect(Set(moved.map(\.id)).count == moved.count)
        func memo(_ id: Memo.ID?) -> Memo? { moved.first { $0.id == id } }
        #expect(memo(edited.id)?.markdown == "Edited on this Mac\n")
        #expect(moved.contains { $0.id != edited.id && $0.markdown == edited.markdown })
        #expect(memo(unfavorited.id)?.favorite == true)
        #expect(memo(unchanged.id)?.markdown == unchanged.markdown)
        #expect(memo(bothEdited.id).map { [$0.markdown, "\($0.favorite)"] } == ["Changed in Marfa\n", "false"])
        #expect(moved.contains { $0.id != bothEdited.id && $0.markdown == bothEdited.markdown && $0.favorite })
        #expect(memo(favoritedInMarfa.id)?.favorite == true)
        #expect(memo(move.remapped[added.id])?.markdown == added.markdown)
        #expect(memo(move.remapped[legacy.id])?.markdown == legacy.markdown)
        #expect(moved.contains { $0.markdown == "Only in Marfa\n" })
        #expect(moved.contains { $0.markdown == "Made by another app\n" })
        let writes = try await #require(try await store.marfaStore()).copy.queue.all()
        #expect(!writes.contains { $0.kind == .updateItem })
    }

    /// An edit made offline never reached Marfa, and the person gave it up when signing out after copying the
    /// memos out. The edit is still this Mac's text, so moving in again after Marfa changed the memo keeps both.
    @Test func anEditGivenUpAtSignOutIsKeptWhenMovingInAgain() async throws {
        let (maker, root) = try fixture()
        defer { try? FileManager.default.removeItem(at: root) }
        _ = try await maker.create(markdown: "Untouched here\n")
        _ = try await maker.create(markdown: "As Marfa has it\n")
        let move = try await maker.convertToMarfa(server: Self.server)
        let inMarfa = try await maker.list(matching: nil)
        let untouched = try #require(inMarfa.first { $0.markdown == "Untouched here\n" })
        let offline = try #require(inMarfa.first { $0.markdown == "As Marfa has it\n" })
        #expect(move.remapped.values.contains(offline.id))
        _ = try await maker.update(offline.id, markdown: "Edited offline\n", expecting: offline.markdown)
        _ = try await maker.convert(toMarkdown: false)
        let unsent = try #require(try await maker.retiredMarfaUnsent())
        #expect(unsent.writes.contains { $0.itemId == offline.id.marfaID })
        try await maker.forgetRetiredMarfa(confirming: unsent)
        #expect(try await maker.get(offline.id)?.markdown == "Edited offline\n")
        try await Task.sleep(for: .milliseconds(20))

        let seeds = [Self.held(offline, body: "Edited in Marfa\n"), Self.held(untouched, body: "Also edited in Marfa\n")]
        let store = LibraryStore(fileURL: root.appending(path: "store.json"), fill: { store in
            for draft in seeds { _ = try await store.copy.items.create(draft) }
        })
        let again = try await store.convertToMarfa(server: Self.server)
        #expect(again.keptApart == 2)
        let moved = try await store.list(matching: nil)
        #expect(moved.first { $0.id == offline.id }?.markdown == "Edited in Marfa\n")
        #expect(moved.contains { $0.id != offline.id && $0.markdown == "Edited offline\n" })
        // Nothing says which side changed a memo whose writes all reached Marfa, so it is kept twice too.
        #expect(moved.first { $0.id == untouched.id }?.markdown == "Also edited in Marfa\n")
        #expect(moved.contains { $0.id != untouched.id && $0.markdown == "Untouched here\n" })
        #expect(moved.count == 4)
    }

    /// A locked keychain is not a reason to stop the library: the copy opens offline and says why.
    @Test func anUnreadableKeychainKeepsTheLibraryWorkingOffline() async throws {
        let (maker, root) = try fixture()
        defer { try? FileManager.default.removeItem(at: root) }
        let existing = try await maker.create(markdown: "Already in Marfa\n")
        let moved = try #require(try await maker.convertToMarfa(server: Self.server).remapped[existing.id])
        await maker.reconnectMarfa()

        let keychain = MemoryKeychain()
        _ = try keychain.signIn(to: try #require(URL(string: Self.server)), service: MarfaAccount.service, scopes: MarfaFixture.place().scopes)
        keychain.failReads(with: errSecInteractionNotAllowed)
        let store = LibraryStore(fileURL: root.appending(path: "store.json"),
                                 connect: MarfaAccount.connector(keychain: keychain.keychain, environment: [:]))
        #expect(try await store.list(matching: nil).map(\.id) == [moved])
        let created = try await store.create(markdown: "Written while the keychain is locked\n")
        _ = try await store.update(moved, markdown: "Edited while the keychain is locked\n", expecting: "Already in Marfa\n")
        #expect(Set(try await store.list(matching: nil).map(\.markdown))
            == ["Written while the keychain is locked\n", "Edited while the keychain is locked\n"])
        #expect(try await store.get(created.id) != nil)
        let status = try #require(await store.marfaStatus())
        #expect(status.problem?.contains("Unlock the keychain") == true)
        #expect(status.connection == .needsSignIn)
        #expect(status.unsent > 0)
    }

    /// A memo written while signing out without copying goes to the new library, or is refused back to the app.
    /// It never lands in the copy being removed.
    @Test func aWriteDuringSignOutIsNeverLost() async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: "marfa-leaving-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let holder = StoreHolder()
        let outcome = OutcomeBox()
        let store = LibraryStore(fileURL: root.appending(path: "store.json"), fill: { _ in }, remove: { url, unsent in
            try await WorkingCopy.remove(store: url, confirming: unsent)
            guard let store = holder.store else { return }
            do { outcome.set(.success(try await store.create(markdown: "Written during the sign-out\n").id)) }
            catch { outcome.set(.failure(error)) }
        })
        holder.store = store
        _ = try await store.convertToMarfa(server: Self.server)
        _ = try await store.create(markdown: "In Marfa, never sent\n")
        let status = try await store.leaveMarfa(confirming: try #require(try await store.marfaUnsent()))
        #expect(status.mode == .inside)
        let after = try await store.list(matching: nil)
        switch outcome.value {
        case .success(let id)?:
            #expect(after.map(\.id) == [id], "a memo written during the sign-out was lost")
        case .failure?:
            #expect(after.isEmpty)
        case nil:
            Issue.record("nothing was written during the removal")
        }
        #expect(try await store.marfaStore() == nil)
    }

    /// When the copy can't be removed after the switch, it stays on this Mac as the retired Marfa library, so
    /// whatever it still holds can be seen before it is given up.
    @Test func aCopyThatCantBeRemovedAfterSignOutIsKept() async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: "marfa-kept-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let store = LibraryStore(fileURL: root.appending(path: "store.json"), fill: { _ in }, remove: { _, _ in
            throw StorageError.invalid("Another process wrote the copy.")
        })
        let place = try #require(try await store.convertToMarfa(server: Self.server).status.marfa)
        _ = try await store.create(markdown: "In Marfa, never sent\n")
        let status = try await store.leaveMarfa(confirming: try #require(try await store.marfaUnsent()))
        #expect(status.mode == .inside)
        #expect(status.retiredMarfa == place)
        #expect(FileManager.default.fileExists(atPath: place.store))
        #expect(try await store.list(matching: nil).isEmpty)
        #expect(try await !#require(try await store.retiredMarfaUnsent()).writes.isEmpty)
    }

    @Test func movingToMarfaWhenTheCopyHoldsAnotherItemAtAnIDGivesTheMemoANewOne() async throws {
        let (maker, root) = try fixture()
        defer { try? FileManager.default.removeItem(at: root) }
        let memo = try await maker.create(markdown: "Collides with a feed note\n")
        let store = LibraryStore(fileURL: root.appending(path: "store.json"), fill: { store in
            _ = try await store.copy.items.create(Draft(type: MarfaPlace.noteType, properties: ["body": .string("In the feed\n")],
                                                        tags: MarfaPlace.defaultTags, tier: .feed, id: memo.id.marfaID))
        })
        let move = try await store.convertToMarfa(server: Self.server)
        let new = try #require(move.remapped[memo.id])
        #expect(new != memo.id)
        #expect(try await store.get(new)?.markdown == memo.markdown)
        #expect(try await store.get(memo.id) == nil)
    }

    @Test func aMoveThatFailsAfterCopyingImagesLeavesNoMarfaFiles() async throws {
        let (maker, root) = try fixture()
        defer { try? FileManager.default.removeItem(at: root) }
        let image = try await maker.save(Self.png(9))
        _ = try await maker.create(markdown: "With an image\n\n![](\(image.path))\n")
        let file = root.appending(path: "store.json")
        // Another process writes the library while the move runs, so the move refuses to switch.
        let store = LibraryStore(fileURL: file, fill: { _ in
            try MemoFile.encode([Memo(id: .v7(), markdown: "Written elsewhere\n", favorite: false, createdAt: .now, updatedAt: .now)])
                .write(to: file, options: .atomic)
        })
        await #expect {
            _ = try await store.convertToMarfa(server: Self.server)
        } throws: { error in
            if case .changedDuringConversion? = error as? StorageError { return true }
            return false
        }
        #expect(try await store.status().mode == .inside)
        #expect(!FileManager.default.fileExists(atPath: root.appending(path: "marfa-cache").path))
        let leftovers = (try? FileManager.default.contentsOfDirectory(atPath: root.appending(path: "marfa").path)) ?? []
        #expect(leftovers.isEmpty)
    }

    @Test func signingOutWithoutCopyingLosesOnlyTheWritesShownAndStartsAnEmptyLibrary() async throws {
        let (store, root) = try fixture()
        defer { try? FileManager.default.removeItem(at: root) }
        _ = try await store.create(markdown: "Before the move\n")
        let before = try await store.status()
        let place = try #require(try await store.convertToMarfa(server: Self.server).status.marfa)
        _ = try await store.create(markdown: "Written in Marfa, never sent\n")
        let shown = try #require(try await store.marfaUnsent())
        #expect(!shown.writes.isEmpty)
        _ = try await store.create(markdown: "Written after the warning\n")
        await #expect(throws: (any Error).self) { _ = try await store.leaveMarfa(confirming: shown) }
        #expect(try await store.status().mode == .marfa)
        #expect(FileManager.default.fileExists(atPath: place.store))

        let status = try await store.leaveMarfa(confirming: try #require(try await store.marfaUnsent()))
        #expect(status.mode == .inside)
        #expect(status.recovery == before.location)
        #expect(try await store.list(matching: nil).isEmpty)
        #expect(try await store.marfaStore() == nil)
        #expect(!FileManager.default.fileExists(atPath: place.store))
        #expect(!FileManager.default.fileExists(atPath: root.appending(path: "marfa-cache").path))
        #expect(try await store.create(markdown: "A fresh start\n").id.isVersion7)
    }

    /// The review's proof: after Copy and Sign Out no copy of Marfa is left, so nothing knows the text both last
    /// held. A file time set ahead must not let this Mac's text write over what was typed in Marfa since.
    @Test func afterCopyAndSignOutAFileTimeSetAheadNeverWritesOverMarfa() async throws {
        let (maker, root) = try fixture()
        defer { try? FileManager.default.removeItem(at: root) }
        _ = try await maker.create(markdown: "Original\n")
        _ = try await maker.convertToMarfa(server: Self.server)
        let folder = try await maker.convert(toMarkdown: true, parent: root).location
        try await maker.forgetRetiredMarfa(confirming: try #require(try await maker.retiredMarfaUnsent()))
        let memo = try #require(try await maker.list(matching: nil).first)
        for file in try FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil) where file.pathExtension == "md" {
            try FileManager.default.setAttributes([.modificationDate: Date.now.addingTimeInterval(60)], ofItemAtPath: file.path)
        }

        let seed = Self.held(memo, body: "Typed in Marfa on the phone\n")
        let store = LibraryStore(fileURL: root.appending(path: "store.json"), fill: { store in _ = try await store.copy.items.create(seed) })
        let move = try await store.convertToMarfa(server: Self.server)
        #expect(move.keptApart == 1)
        #expect(Set(try await store.list(matching: nil).map(\.markdown)) == ["Original\n", "Typed in Marfa on the phone\n"])
        #expect(try await store.get(memo.id)?.markdown == "Typed in Marfa on the phone\n")
        let writes = try await #require(try await store.marfaStore()).copy.queue.all()
        #expect(!writes.contains { $0.kind == .updateItem })
    }

    /// Another app changed a memo's file and set its time back, to before the memos left Marfa. The text is still
    /// this Mac's own, so moving in keeps it beside Marfa's.
    @Test func aFileEditedWithItsTimeSetBackIsStillKept() async throws {
        let (maker, root) = try fixture()
        defer { try? FileManager.default.removeItem(at: root) }
        _ = try await maker.create(markdown: "Original\n")
        _ = try await maker.convertToMarfa(server: Self.server)
        let folder = try await maker.convert(toMarkdown: true, parent: root).location
        try await maker.forgetRetiredMarfa(confirming: try #require(try await maker.retiredMarfaUnsent()))
        let memo = try #require(try await maker.list(matching: nil).first)
        let file = try #require(try FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil).first { $0.pathExtension == "md" })
        let text = try String(contentsOf: file, encoding: .utf8)
        try text.replacingOccurrences(of: "Original", with: "Edited by another app").write(to: file, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.modificationDate: Date.now.addingTimeInterval(-3_600)], ofItemAtPath: file.path)
        #expect(try await maker.get(memo.id)?.markdown == "Edited by another app\n")

        let seed = Self.held(memo)
        let store = LibraryStore(fileURL: root.appending(path: "store.json"), fill: { store in _ = try await store.copy.items.create(seed) })
        let move = try await store.convertToMarfa(server: Self.server)
        #expect(move.keptApart == 1)
        #expect(Set(try await store.list(matching: nil).map(\.markdown)) == ["Original\n", "Edited by another app\n"])
    }

    /// A memo Marfa refused to create is never lost: it stays listed with the reason while signed in, and Copy and
    /// Sign Out keeps it as a memo.
    @Test(arguments: [Refusal(reason: "validation", code: "too_large", message: "The memo is too long."),
                      Refusal(reason: "invalid_properties", code: "invalid_properties", message: nil)])
    func aMemoMarfaRefusedSurvivesCopyAndSignOut(refusal: Refusal) async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: "marfa-refused-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let fake = WorkingCopy.fake(items: [], itemTypes: [try await MarfaFixture.noteType()])
        fake.verdict = { write in write.kind == .createItem ? .refused(refusal) : .accepted }
        let store = LibraryStore(fileURL: root.appending(path: "store.json"), fill: { _ in }, remove: { _, _ in }, open: { place, _, cache in
            try MarfaMemoStore(copy: fake.copy, place: place, cache: cache, hasServer: true)
        })
        _ = try await store.convertToMarfa(server: Self.server)
        let memo = try await store.create(markdown: "Refused by Marfa\n")
        let marfa = try #require(try await store.marfaStore())
        await marfa.requestDrain()
        await marfa.drained()
        #expect(try await store.list(matching: nil).map(\.markdown) == ["Refused by Marfa\n"])
        let reason = try #require(await store.notSent(memo.id))
        #expect(reason.contains(refusal.message.map { String($0.dropLast()) } ?? "invalid properties"))

        let back = try await store.convert(toMarkdown: false)
        #expect(back.mode == .inside)
        #expect(try await store.list(matching: nil).map(\.markdown) == ["Refused by Marfa\n"])
        try await store.forgetRetiredMarfa(confirming: try #require(try await store.retiredMarfaUnsent()))
        #expect(try await store.list(matching: nil).map(\.markdown) == ["Refused by Marfa\n"])
        #expect(await store.notSent(memo.id) == nil)
    }

    /// Text saved while a drain is refusing its memo's create, with the move out freezing the copy before the drain
    /// that would answer the edit, is in the library the move out writes, and Copy and Sign Out keeps it.
    @Test(.timeLimit(.minutes(1)))
    func textSavedWhileADrainRefusesItsMemoSurvivesCopyAndSignOut() async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: "marfa-refusing-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let fake = WorkingCopy.fake(items: [], itemTypes: [try await MarfaFixture.noteType()])
        let refusing = Flag()
        let release = Flag()
        fake.verdict = { write in
            guard write.kind == .createItem else { return nil }
            refusing.raise()
            while !release.isRaised { Thread.sleep(forTimeInterval: 0.005) }
            return .refused(Refusal(reason: "invalid_properties", code: "invalid_properties", message: "The memo is not allowed.", trashed: false))
        }
        let store = LibraryStore(fileURL: root.appending(path: "store.json"), fill: { _ in }, remove: { _, _ in }, open: { place, _, cache in
            try MarfaMemoStore(copy: fake.copy, place: place, cache: cache, hasServer: true)
        })
        _ = try await store.convertToMarfa(server: Self.server)
        let first = try await store.create(markdown: "First\n")
        try await waitUntil { refusing.isRaised }
        let typed = "Typed during the drain\n"
        #expect(try await store.update(first.id, markdown: typed, expecting: "First\n").markdown == typed)

        let marfa = try #require(try await store.marfaStore())
        let moving = Task { try await store.convert(toMarkdown: false) }
        // Saving the same text again is refused only once the move out has frozen the copy.
        try await waitUntil {
            do {
                _ = try await marfa.update(first.id, markdown: typed, expecting: typed)
                return false
            } catch {
                return true
            }
        }
        release.raise()
        #expect(try await moving.value.mode == .inside)
        #expect(try await store.list(matching: nil).map(\.markdown) == [typed])

        try await store.forgetRetiredMarfa(confirming: try #require(try await store.retiredMarfaUnsent()))
        #expect(try await store.list(matching: nil).map(\.markdown) == [typed])
    }

    /// A library in Marfa over `fake`, with one memo Marfa took, `Seeded`, and an edit to it, `Typed here`, that
    /// Marfa answered `held`.
    private func libraryWithAHeldEdit(_ held: Verdict, root: URL, calls: MarfaMemoStore.CopyCalls = .copy) async throws
        -> (LibraryStore, MarfaMemoStore, FakeCopy, Memo.ID) {
        let fake = WorkingCopy.fake(items: [], itemTypes: [try await MarfaFixture.noteType()])
        fake.verdict = { write in write.kind == .updateItem ? held : .accepted }
        let store = LibraryStore(fileURL: root.appending(path: "store.json"), fill: { _ in }, remove: { _, _ in }, open: { place, _, cache in
            try MarfaMemoStore(copy: fake.copy, place: place, cache: cache, hasServer: true, calls: calls)
        })
        _ = try await store.convertToMarfa(server: Self.server)
        let marfa = try #require(try await store.marfaStore())
        let memo = try await store.create(markdown: "Seeded\n")
        await marfa.drained()
        _ = try await store.update(memo.id, markdown: "Typed here\n", expecting: "Seeded\n")
        await marfa.drained()
        return (store, marfa, fake, memo.id)
    }

    /// An edit Marfa won't take until it is sent again, to a memo another app then archived, is kept as a memo of its
    /// own, so the move out goes ahead with the text in it, offline as well as online.
    @Test(.timeLimit(.minutes(1)), arguments: [Verdict.dead, .blocked(reason: .serverRestored), .blocked(reason: .ancestorUnavailable)])
    func anEditMarfaHoldsBackForAMemoArchivedElsewhereIsKeptByTheMoveOut(held: Verdict) async throws {
        for online in [true, false] {
            let root = FileManager.default.temporaryDirectory.appending(path: "marfa-held-\(UUID().uuidString)")
            try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
            defer { try? FileManager.default.removeItem(at: root) }
            let (store, marfa, fake, id) = try await libraryWithAHeldEdit(held, root: root)
            _ = try await fake.copy.items.transition(id.marfaID, to: .archived)
            await marfa.requestDrain()
            await marfa.drained()
            if !online { fake.sendUpdate(CopyUpdate(reread: .everything, connection: .offline(MarfaFixture.offline))) }

            let back = try await store.convert(toMarkdown: false)
            #expect(back.mode == .inside, "online: \(online)")
            #expect(try await store.list(matching: nil).map(\.markdown) == ["Typed here\n"], "online: \(online)")
        }
    }

    /// A text waiting for the person to sign in again still stops the move out, and says so.
    @Test(.timeLimit(.minutes(1)))
    func anEditWaitingForSignInForAMemoArchivedElsewhereStopsTheMoveOut() async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: "marfa-signin-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let (store, marfa, fake, id) = try await libraryWithAHeldEdit(.blocked(reason: .credentialRefused), root: root)
        _ = try await fake.copy.items.transition(id.marfaID, to: .archived)
        await marfa.requestDrain()
        await marfa.drained()

        await #expect {
            _ = try await store.convert(toMarkdown: false)
        } throws: { error in
            error.localizedDescription == "A change to “Typed here” can't be sent until you sign in to Marfa again. Sign in again, then move your memos. Storage has not changed."
        }
        #expect(try await store.status().mode == .marfa)
    }

    /// A text on a spent key is released without a sign-in, so the move out that finds it unsent stops as for any text
    /// Marfa may still take, and asks for no sign-in.
    @Test(.timeLimit(.minutes(1)))
    func anEditOnASpentKeyForAMemoArchivedElsewhereStopsTheMoveOutWithoutAskingForASignIn() async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: "marfa-spent-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let released = Releases()
        let (store, marfa, fake, id) = try await libraryWithAHeldEdit(.blocked(reason: .keySpent), root: root,
                                                                       calls: MarfaFixture.releasing(into: released))
        #expect(released.reasons == [.keySpent])
        _ = try await fake.copy.items.transition(id.marfaID, to: .archived)
        await marfa.requestDrain()
        await marfa.drained()

        await #expect {
            _ = try await store.convert(toMarkdown: false)
        } throws: { error in
            if case .changedDuringConversion? = error as? StorageError { true } else { false }
        }
        #expect(try await store.status().mode == .marfa)
    }

    /// Whether the earlier Marfa library still holds unsent changes can't be told when it can't be read, so the
    /// move in stops rather than give them up unseen.
    @Test func aRetiredLibraryThatCantBeReadStopsTheMoveIn() async throws {
        let (store, root) = try fixture()
        defer { try? FileManager.default.removeItem(at: root) }
        _ = try await store.create(markdown: "Kept here\n")
        _ = try await store.convertToMarfa(server: Self.server)
        let retired = try #require(try await store.convert(toMarkdown: false).retiredMarfa)
        try FileManager.default.setAttributes([.posixPermissions: 0], ofItemAtPath: retired.store)
        defer { try? FileManager.default.setAttributes([.posixPermissions: 0o644], ofItemAtPath: retired.store) }
        await #expect(throws: (any Error).self) { _ = try await WorkingCopy.unsentWrites(in: URL(fileURLWithPath: retired.store)) }

        await #expect {
            _ = try await store.convertToMarfa(server: Self.server)
        } throws: { ($0 as? StorageError)?.errorDescription?.contains("couldn't read your earlier Marfa library") == true }
        #expect(try await store.status().mode == .inside)
        #expect(try await store.status().retiredMarfa == retired)
        #expect(try await store.list(matching: nil).map(\.markdown) == ["Kept here\n"])
    }

    /// Signing out without copying while an earlier Marfa library is still on this Mac would leave the current copy
    /// nowhere to go if it couldn't be removed, so it refuses before switching.
    @Test func signingOutWithoutCopyingWaitsForTheEarlierLibrary() async throws {
        let (store, root) = try fixture()
        defer { try? FileManager.default.removeItem(at: root) }
        let place = try #require(try await store.convertToMarfa(server: Self.server).status.marfa)
        _ = try await store.create(markdown: "In Marfa, never sent\n")
        let manifest = root.appending(path: "store.json.storage.json")
        var location = try #require(try JSONSerialization.jsonObject(with: Data(contentsOf: manifest)) as? [String: Any])
        var earlier = try #require(location["marfa"] as? [String: Any])
        earlier["store"] = root.appending(path: "marfa/earlier/memos.marfa").path
        location["retiredMarfa"] = earlier
        try JSONSerialization.data(withJSONObject: location).write(to: manifest, options: .atomic)

        let unsent = try #require(try await store.marfaUnsent())
        await #expect {
            _ = try await store.leaveMarfa(confirming: unsent)
        } throws: { ($0 as? StorageError)?.errorDescription?.contains("earlier Marfa library") == true }
        #expect(try await store.status().mode == .marfa)
        #expect(FileManager.default.fileExists(atPath: place.store))
        #expect(try await store.list(matching: nil).map(\.markdown) == ["In Marfa, never sent\n"])
    }

    @Test func aMissingImageStopsAConversionEitherWay() async throws {
        let absent = "images/\(String(repeating: "ab", count: 32)).png"
        let (store, root) = try fixture()
        defer { try? FileManager.default.removeItem(at: root) }
        let memo = try await store.create(markdown: "Lost image\n\n![](\(absent))\n")
        await #expect {
            _ = try await store.convertToMarfa(server: Self.server)
        } throws: { ($0 as? StorageError)?.errorDescription?.contains("“Lost image” is missing") == true }
        #expect(try await store.status().mode == .inside)
        #expect(try await store.list(matching: nil).map(\.id) == [memo.id])
        let leftovers = (try? FileManager.default.contentsOfDirectory(atPath: root.appending(path: "marfa").path)) ?? []
        #expect(leftovers.isEmpty)

        try await store.delete(memo.id)
        _ = try await store.convertToMarfa(server: Self.server)
        _ = try await store.create(markdown: "Image only named\n\n![](\(absent))\n")
        await #expect {
            _ = try await store.convert(toMarkdown: false)
        } throws: { ($0 as? StorageError)?.errorDescription?.contains("isn't on this Mac") == true }
        #expect(try await store.status().mode == .marfa)
        #expect(try await store.create(markdown: "Still writable\n").id.isVersion7)
    }
}

@Suite struct LibraryFolderTests {
    private func store(_ name: String) throws -> (LibraryStore, URL) {
        let root = FileManager.default.temporaryDirectory.appending(path: "library-folder-\(name)-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        return (LibraryStore(fileURL: root.appending(path: "store.json")), root)
    }

    @Test func aFolderMemosMadeBecomesTheLibraryWithIDsAndFavorites() async throws {
        let (maker, makerRoot) = try store("maker")
        let (other, otherRoot) = try store("other")
        defer {
            try? FileManager.default.removeItem(at: makerRoot)
            try? FileManager.default.removeItem(at: otherRoot)
        }
        let favorite = try await maker.create(markdown: "Favorite\n")
        _ = try await maker.setFavorite(favorite.id, true)
        _ = try await maker.create(markdown: "Plain\n")
        let folder = try await maker.convert(toMarkdown: true, parent: makerRoot).location
        let made = try await maker.list(matching: nil)
        let own = try await other.create(markdown: "This Mac's memo\n")

        #expect(try await other.folderMemoCount(folder) == 2)
        let status = try await other.useFolder(folder)
        #expect(status.markdown && status.location == folder)
        #expect(status.recovery?.path == otherRoot.appending(path: "store.json").path)
        #expect(try await other.list(matching: nil) == made)
        #expect(try await other.get(favorite.id)?.favorite == true)
        #expect(try await other.get(own.id) == nil)
        #expect(FileManager.default.fileExists(atPath: otherRoot.appending(path: "store.json").path))
    }

    @Test func aCopyOfTheCurrentFolderIsAnotherLibraryAndTheCurrentOneStays() async throws {
        let (_, root) = try store("copy")
        defer { try? FileManager.default.removeItem(at: root) }
        let unscoped = LibraryStore(fileURL: root.appending(path: "store.json"), useSecurityScope: false)
        _ = try await unscoped.create(markdown: "In both folders\n")
        let current = try await unscoped.convert(toMarkdown: true, parent: root).location
        _ = try await unscoped.list(matching: nil)
        let copy = root.appending(path: "Copy of Memos")
        try FileManager.default.copyItem(at: current, to: copy)
        let indexes = try FileManager.default.contentsOfDirectory(at: root, includingPropertiesForKeys: nil)
            .filter { $0.lastPathComponent.hasPrefix("index-") }
        let index = try #require(indexes.first)
        let before = try Data(contentsOf: index)

        #expect(try await unscoped.folderMemoCount(copy) == 1)
        #expect(try Data(contentsOf: index) == before)
        #expect(try await unscoped.useFolder(current).location.path == current.path)
        let status = try await unscoped.useFolder(copy)
        #expect(status.location.path == copy.path)
        #expect(status.recovery?.path == current.path)
        #expect(FileManager.default.fileExists(atPath: current.path))
    }

    @Test func choosingTheCurrentFolderAgainRestoresLostAccess() async throws {
        let (store, root) = try store("access")
        defer { try? FileManager.default.removeItem(at: root) }
        let memo = try await store.create(markdown: "Behind a broken bookmark\n")
        let folder = try await store.convert(toMarkdown: true, parent: root).location
        let manifest = root.appending(path: "store.json.storage.json")
        var location = try #require(try JSONSerialization.jsonObject(with: Data(contentsOf: manifest)) as? [String: Any])
        location["bookmark"] = Data("not a bookmark".utf8).base64EncodedString()
        try JSONSerialization.data(withJSONObject: location).write(to: manifest, options: .atomic)
        await #expect(throws: (any Error).self) { _ = try await store.list(matching: nil) }

        let status = try await store.useFolder(folder)
        #expect(status.location.path == folder.path)
        let saved = try #require(try JSONSerialization.jsonObject(with: Data(contentsOf: manifest)) as? [String: Any])
        let bookmark = try #require((saved["bookmark"] as? String).flatMap { Data(base64Encoded: $0) })
        var stale = false
        let resolved = try URL(resolvingBookmarkData: bookmark, options: [.withSecurityScope, .withoutUI], relativeTo: nil, bookmarkDataIsStale: &stale)
        #expect(resolved.standardizedFileURL.path == folder.standardizedFileURL.path)
        #expect(try await store.get(memo.id)?.markdown == memo.markdown)
    }

    @Test func theCurrentFolderMovedElsewhereIsFollowed() async throws {
        let (_, root) = try store("moved")
        defer { try? FileManager.default.removeItem(at: root) }
        let unscoped = LibraryStore(fileURL: root.appending(path: "store.json"), useSecurityScope: false)
        let memo = try await unscoped.create(markdown: "Moved with its folder\n")
        let converted = try await unscoped.convert(toMarkdown: true, parent: root)
        let moved = root.appending(path: "Moved Memos")
        try FileManager.default.moveItem(at: converted.location, to: moved)

        let status = try await unscoped.useFolder(moved)
        #expect(status.location.path == moved.path)
        #expect(status.recovery == converted.recovery)
        #expect(try await unscoped.get(memo.id)?.markdown == "Moved with its folder\n")
    }

    @Test func aFolderWithoutTheMarkerIsRefused() async throws {
        let (store, root) = try store("plain")
        defer { try? FileManager.default.removeItem(at: root) }
        let folder = root.appending(path: "Notes")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        try "# A note\n".write(to: folder.appending(path: "A note.md"), atomically: true, encoding: .utf8)
        await #expect(throws: StorageError.self) { _ = try await store.folderMemoCount(folder) }
        await #expect(throws: StorageError.self) { _ = try await store.useFolder(folder) }
        #expect(try await store.status().mode == .inside)
    }

    @Test func aFolderWithDuplicateIDsIsRefused() async throws {
        let (maker, root) = try store("duplicates")
        defer { try? FileManager.default.removeItem(at: root) }
        _ = try await maker.create(markdown: "Twice\n")
        let folder = try await maker.convert(toMarkdown: true, parent: root).location
        _ = try await maker.convert(toMarkdown: false)
        let file = try #require(FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil)
            .first { $0.pathExtension == "md" })
        try FileManager.default.copyItem(at: file, to: folder.appending(path: "Twice copy.md"))
        await #expect(throws: StorageError.self) { _ = try await maker.folderMemoCount(folder) }
        await #expect(throws: StorageError.self) { _ = try await maker.useFolder(folder) }
        #expect(try await maker.status().mode == .inside)
    }
}

@MainActor
@Suite struct MarfaMoveModelTests {
    @Test func theOpenMemoFollowsTheNewIDItTakesInMarfa() async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: "marfa-move-model-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let older = Memo(id: UUID(), markdown: "Open when the memos move\n", favorite: false,
                         createdAt: .now.addingTimeInterval(-600), updatedAt: .now)
        let newer = Memo(id: .v7(), markdown: "Already a version 7 ID\n", favorite: false,
                         createdAt: .now.addingTimeInterval(-60), updatedAt: .now.addingTimeInterval(-30))
        #expect(!older.id.isVersion7)
        try MemoFile.encode([older, newer]).write(to: root.appending(path: "store.json"))
        let store = LibraryStore(fileURL: root.appending(path: "store.json"), useSecurityScope: false, fill: { _ in })
        let suite = "marfa-move-model-tests"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defaults.removePersistentDomain(forName: suite)
        defer { defaults.removePersistentDomain(forName: suite) }
        let editor = FakeEditor()
        let model = AppModel(store: store, images: FakeImageStore(), defaults: defaults, editor: editor, presentError: { _ in })
        await model.start()
        await model.open(newer.id)
        await model.open(older.id)
        #expect(model.current?.id == older.id)

        await model.moveToMarfa(server: try #require(URL(string: "https://marfa.invalid")))
        #expect(model.storageError == nil)
        let moved = try #require(try await store.list(matching: nil).first { $0.markdown == older.markdown })
        let movedNewer = try #require(try await store.list(matching: nil).first { $0.markdown == newer.markdown })
        #expect(moved.id != older.id && movedNewer.id != newer.id)
        #expect(model.current?.id == moved.id)
        #expect(editor.documentID == String(describing: moved.id))
        #expect(defaults.string(forKey: "lastMemoID") == moved.id.uuidString)

        model.storeChanged()
        await model.settle()
        #expect(model.current?.id == moved.id)
        #expect(model.current?.markdown == older.markdown)
        await model.goBack()
        #expect(model.current?.id == movedNewer.id)
    }
}
