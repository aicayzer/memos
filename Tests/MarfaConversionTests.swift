import Foundation
import Marfa
import Testing
@testable import Memos

/// Conversions into and out of Marfa through a real working copy, opened offline, as a person with no
/// connection would have it.
@Suite struct MarfaConversionTests {
    private static let server = "https://marfa.invalid"

    private func fixture(_ memos: [Memo] = []) throws -> (LibraryStore, URL) {
        let root = FileManager.default.temporaryDirectory.appending(path: "marfa-conversion-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        if !memos.isEmpty { try JSONMemoStore.encodeMemos(memos).write(to: root.appending(path: "store.json")) }
        return (LibraryStore(fileURL: root.appending(path: "store.json")), root)
    }

    private static func png(_ tail: UInt8) -> Data { Data([0x89, 0x50, 0x4e, 0x47, 0x0d, 0x0a, 0x1a, 0x0a, tail, 2, 3]) }

    private static func date(_ seconds: TimeInterval) -> Date {
        JSONMemoStore.canonicalDate(Date(timeIntervalSince1970: 1_790_000_000 + seconds))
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

        let inMarfa = try await store.convertToMarfa(server: Self.server)
        #expect(inMarfa.mode == .marfa)
        #expect(inMarfa.recovery != nil)
        let moved = try await store.list(matching: nil)
        #expect(moved.count == before.count)
        let remapped = try #require(moved.first { $0.markdown.hasPrefix("Older memo") })
        #expect(remapped.id != old.id && remapped.id.isVersion7)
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
