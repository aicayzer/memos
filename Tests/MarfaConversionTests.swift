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
        let moved = try await store.list(matching: nil)
        #expect(moved.count == before.count)
        let remapped = try #require(moved.first { $0.markdown.hasPrefix("Older memo") })
        #expect(remapped.id != old.id && remapped.id.isVersion7)
        #expect(move.remapped == [old.id: remapped.id])
        #expect(remapped.favorite && remapped.createdAt == old.createdAt)
        for memo in before where memo.id != old.id {
            let kept = try #require(moved.first { $0.id == memo.id })
            #expect(kept.markdown == memo.markdown && kept.favorite == memo.favorite && kept.createdAt == memo.createdAt)
        }
        #expect(try Data(contentsOf: #require(await store.url(for: first.path))) == Self.png(1))
        #expect(try Data(contentsOf: #require(await store.url(for: second.path))) == Self.png(2))
        let status = try #require(await store.marfaStatus())
        #expect(status.connection == .needsSignIn)
        #expect(status.unsent > 0)

        let edited = try await store.update(plain.id, markdown: "Edited in Marfa\n", expecting: plain.markdown)
        let back = try await store.convert(toMarkdown: true, parent: root)
        #expect(back.mode == .markdown)
        #expect(back.retiredMarfa?.server == Self.server)
        let returned = try await store.list(matching: nil)
        #expect(Set(returned.map(\.id)) == Set(moved.map(\.id)))
        #expect(returned.first { $0.id == plain.id }?.markdown == edited.markdown)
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

    @Test func tagsThatWouldListEveryNoteStopTheMove() async throws {
        let (store, root) = try fixture()
        defer { try? FileManager.default.removeItem(at: root) }
        _ = try await store.create(markdown: "Kept here\n")
        for tags in [[], [MarfaPlace.favoriteTag]] {
            await #expect(throws: StorageError.self) { _ = try await store.convertToMarfa(server: Self.server, tags: tags) }
        }
        #expect(try await store.status().mode == .inside)
    }

    /// The memos went to Marfa and came back, so Marfa still holds them; this Mac changed some since, and
    /// Marfa has one of its own.
    @Test func memosMarfaAlreadyHoldsTakeThisMacsChangesAndItsOwnStay() async throws {
        let (maker, root) = try fixture()
        defer { try? FileManager.default.removeItem(at: root) }
        let edited = try await maker.create(markdown: "Edited on this Mac\n")
        let unfavorited = try await maker.create(markdown: "No longer a favorite\n")
        let unchanged = try await maker.create(markdown: "Unchanged\n")
        _ = try await maker.update(edited.id, markdown: "Edited on this Mac, later\n", expecting: nil)
        let added = try await maker.create(markdown: "Written after the move back\n")
        let onlyInMarfa = UUID.v7()
        let (seedEdited, seedFavorite, seedUnchanged) = (Self.held(edited), Self.held(unfavorited, favorite: true), Self.held(unchanged))
        let store = LibraryStore(fileURL: root.appending(path: "store.json"), fill: { store in
            for draft in [seedEdited, seedFavorite, seedUnchanged] { _ = try await store.copy.items.create(draft) }
            _ = try await store.copy.items.create(Draft(type: MarfaPlace.defaultType, properties: ["body": .string("Only in Marfa\n")],
                                                        tags: MarfaPlace.defaultTags, tier: .library, id: onlyInMarfa.marfaID))
        })
        let before = try await store.list(matching: nil)

        let move = try await store.convertToMarfa(server: Self.server)
        #expect(move.status.mode == .marfa && move.remapped.isEmpty)
        let moved = try await store.list(matching: nil)
        #expect(moved.count == before.count + 1)
        #expect(Set(moved.map(\.id)).count == moved.count)
        for memo in before {
            let kept = try #require(moved.first { $0.id == memo.id })
            #expect(kept.markdown == memo.markdown && kept.favorite == memo.favorite)
        }
        #expect(try await store.get(added.id) != nil)
        #expect(try await store.get(onlyInMarfa)?.markdown == "Only in Marfa\n")
        let queue = try #require(try await store.marfaStore()).copy.queue
        let writes = try await queue.all()
        #expect(!writes.contains { $0.kind == .updateItem && $0.itemId == unchanged.id.marfaID })
        #expect(writes.filter { $0.kind == .updateItem && $0.itemId == edited.id.marfaID }.count == 1)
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
        #expect(moved.id != older.id)
        #expect(model.current?.id == moved.id)
        #expect(editor.documentID == String(describing: moved.id))
        #expect(defaults.string(forKey: "lastMemoID") == moved.id.uuidString)

        model.storeChanged()
        await model.settle()
        #expect(model.current?.id == moved.id)
        #expect(model.current?.markdown == older.markdown)
        await model.goBack()
        #expect(model.current?.id == newer.id)
    }
}
