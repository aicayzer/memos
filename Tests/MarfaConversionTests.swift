import Foundation
import Marfa
import Testing
@testable import Memos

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
        return Draft(type: MarfaPlace.defaultType, properties: ["body": .string(body ?? memo.markdown)], tags: tags,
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
        _ = try await store.update(old.id, markdown: "Older memo\n\n![](\(first.path))\n", expecting: nil)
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

    /// The memos went to Marfa and came back, so Marfa still holds them. Since then this Mac changed some,
    /// Marfa changed some, and Marfa has notes of its own. Marfa takes every seeded item at the fill, so a memo
    /// this Mac last changed before then counts as older, and one changed "tomorrow" as newer.
    @Test func memosMarfaAlreadyHoldsKeepTheLaterChangeAndItsOwnNotesStay() async throws {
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
                _ = try await store.copy.items.create(Draft(type: MarfaPlace.defaultType, properties: ["body": .string(body)], tags: tags,
                                                            tier: .library, id: UUID.v7().marfaID))
            }
        })
        defer { try? FileManager.default.removeItem(at: root) }

        let move = try await store.convertToMarfa(server: Self.server)
        #expect(move.status.mode == .marfa)
        #expect(Set(move.remapped.keys) == [added.id, legacy.id])
        #expect(move.keptApart == 1)
        let moved = try await store.list(matching: nil)
        #expect(moved.count == 7 + 1 + 2)
        #expect(Set(moved.map(\.id)).count == moved.count)
        func memo(_ id: Memo.ID?) -> Memo? { moved.first { $0.id == id } }
        #expect(memo(edited.id)?.markdown == edited.markdown)
        #expect(memo(unfavorited.id)?.favorite == false)
        #expect(memo(unchanged.id)?.markdown == unchanged.markdown)
        #expect(memo(bothEdited.id).map { [$0.markdown, "\($0.favorite)"] } == ["Changed in Marfa\n", "false"])
        #expect(moved.contains { $0.id != bothEdited.id && $0.markdown == bothEdited.markdown && $0.favorite })
        #expect(memo(favoritedInMarfa.id)?.favorite == true)
        #expect(memo(move.remapped[added.id])?.markdown == added.markdown)
        #expect(memo(move.remapped[legacy.id])?.markdown == legacy.markdown)
        #expect(moved.contains { $0.markdown == "Only in Marfa\n" })
        #expect(moved.contains { $0.markdown == "Made by another app\n" })
        let writes = try await #require(try await store.marfaStore()).copy.queue.all()
        #expect(writes.filter { $0.kind == .updateItem }.compactMap(\.itemId) == [edited.id.marfaID])
    }

    /// Copying the memos out and signing out keeps no copy of Marfa, so moving in again tells a memo unchanged
    /// here by when the memos left.
    @Test func afterCopyAndSignOutAMemoChangedOnlyInMarfaIsNotKeptTwice() async throws {
        let (maker, root) = try fixture()
        defer { try? FileManager.default.removeItem(at: root) }
        _ = try await maker.create(markdown: "Untouched here\n")
        _ = try await maker.create(markdown: "Edited here\n")
        _ = try await maker.convertToMarfa(server: Self.server)
        _ = try await maker.convert(toMarkdown: false)
        try await maker.forgetRetiredMarfa(confirming: try #require(try await maker.retiredMarfaUnsent()))
        let back = try await maker.list(matching: nil)
        let untouched = try #require(back.first { $0.markdown == "Untouched here\n" })
        let edited = try #require(back.first { $0.markdown == "Edited here\n" })
        try await Task.sleep(for: .milliseconds(20))
        _ = try await maker.update(edited.id, markdown: "Edited here, after leaving\n", expecting: nil)
        try await Task.sleep(for: .milliseconds(20))

        let (seedUntouched, seedEdited) = (Self.held(untouched, body: "Changed in Marfa\n"), Self.held(edited, body: "Also changed in Marfa\n"))
        let store = LibraryStore(fileURL: root.appending(path: "store.json"), fill: { store in
            for draft in [seedUntouched, seedEdited] { _ = try await store.copy.items.create(draft) }
        })
        let move = try await store.convertToMarfa(server: Self.server)
        #expect(move.remapped.isEmpty)
        #expect(move.keptApart == 1)
        let moved = try await store.list(matching: nil)
        #expect(moved.first { $0.id == untouched.id }?.markdown == "Changed in Marfa\n")
        #expect(moved.first { $0.id == edited.id }?.markdown == "Also changed in Marfa\n")
        #expect(moved.contains { $0.id != edited.id && $0.markdown == "Edited here, after leaving\n" })
        #expect(!moved.contains { $0.markdown == "Untouched here\n" })
        #expect(moved.count == 3)
    }

    @Test func movingToMarfaWhenTheCopyHoldsAnotherItemAtAnIDGivesTheMemoANewOne() async throws {
        let (maker, root) = try fixture()
        defer { try? FileManager.default.removeItem(at: root) }
        let memo = try await maker.create(markdown: "Collides with a feed note\n")
        let store = LibraryStore(fileURL: root.appending(path: "store.json"), fill: { store in
            _ = try await store.copy.items.create(Draft(type: MarfaPlace.defaultType, properties: ["body": .string("In the feed\n")],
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

        await model.moveToMarfa(server: try #require(URL(string: "https://marfa.invalid")), type: MarfaPlace.defaultType,
                                tier: .library, tags: MarfaPlace.defaultTags)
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
