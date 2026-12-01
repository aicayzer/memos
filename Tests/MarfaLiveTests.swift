import Foundation
import Marfa
import MarfaTesting
import Testing
@testable import Memos

enum LiveServer {
    static let url: String? = {
        let values = ProcessInfo.processInfo.environment
        guard let url = values["MARFA_API_URL"], let key = values["MARFA_API_KEY"], !url.isEmpty, !key.isEmpty else { return nil }
        return url
    }()
}

/// Twenty memos and two images to a real Marfa and back, through the app's own conversion and store. Runs only
/// when the test runner passes `MARFA_API_URL` and `MARFA_API_KEY` for a throwaway test instance.
@Suite(.enabled(if: LiveServer.url != nil, "needs MARFA_API_URL and MARFA_API_KEY"), .serialized)
struct MarfaLiveTests {

    private static func randomPNG() -> Data {
        Data([0x89, 0x50, 0x4e, 0x47, 0x0d, 0x0a, 0x1a, 0x0a]) + Data((0..<64).map { _ in UInt8.random(in: 0...255) })
    }

    @Test(.timeLimit(.minutes(2))) func twentyMemosAndTwoImagesGoToMarfaAndBack() async throws {
        guard let url = LiveServer.url, let server = try Server.fromEnvironment() else {
            Issue.record("the environment names no server")
            return
        }
        let root = FileManager.default.temporaryDirectory.appending(path: "marfa-live-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let tag = "memos-live-\(UUID().uuidString.lowercased().prefix(8))"
        let tags = MarfaPlace.defaultTags + [tag]
        let store = LibraryStore(fileURL: root.appending(path: "store.json"), connect: { _ in try Server.fromEnvironment() })

        let images = [try await store.save(Self.randomPNG()), try await store.save(Self.randomPNG())]
        for index in 0..<20 {
            var markdown = "# Live memo \(index)\n\nWritten by the Memos live test.\n"
            if index < 2 { markdown += "\n![](\(images[index].path))\n" }
            if index == 2 { markdown += "\n![](\(images[0].path))\n![](\(images[1].path))\n" }
            let memo = try await store.create(markdown: markdown)
            if index % 5 == 0 { _ = try await store.setFavorite(memo.id, true) }
        }
        let original = try await store.list(matching: nil)
        #expect(original.count == 20)

        try FileManager.default.createDirectory(at: root.appending(path: "reader"), withIntermediateDirectories: true)
        let reader = try await WorkingCopy.open(store: root.appending(path: "reader/reader.marfa"), server: server)
        var moved: [Memo.ID] = []
        var failure: (any Error)?
        do {
            let move = try await store.convertToMarfa(server: url, tags: tags)
            #expect(move.status.mode == .marfa)
            #expect(Set(move.remapped.keys) == Set(original.map(\.id)))
            moved = Array(move.remapped.values)
            try await waitUntil(timeout: .seconds(60)) {
                guard let marfa = await store.marfaStatus() else { return false }
                return marfa.connection == .following && marfa.unsent == 0
            }
            let sent = try #require(await store.marfaStatus())
            #expect(sent.problem == nil)
            #expect(sent.connection == .following && sent.unsent == 0)

            _ = try await reader.hydrate(types: [MarfaPlace.noteType, MarfaPlace.imageType], tier: SliceTier(.library))
            let held = try await reader.items.list(ListFilters(types: [MarfaPlace.noteType], tags: [tag])).rows
            #expect(held.count == 20)
            let alreadyThere = try await reader.items.list(ListFilters(types: [MarfaPlace.noteType], tier: .library)).rows
                .filter { $0.type == MarfaPlace.noteType && !$0.tags.contains(tag) }
            for memo in original {
                let item = try #require(held.first { $0.id == move.remapped[memo.id]?.marfaID })
                #expect(item.properties["body"]?.string == memo.markdown)
                #expect(item.tags.contains(MarfaPlace.favoriteTag) == memo.favorite)
                #expect(item.properties["title"]?.string == memo.title)
                #expect(item.occurredDate.map(MemoFile.canonicalDate) == memo.createdAt)
            }
            for image in images {
                let name = String(image.path.dropFirst(ImageReference.folder.count + 1))
                let hash = String(name.prefix(64))
                let bytes = try await reader.blobs.withFile("sha256:\(hash)") { try Data(contentsOf: $0) }
                #expect(MarfaMemoStore.digest(bytes) == hash)
                let files = try await reader.items.list(ListFilters(types: [MarfaPlace.imageType])).rows
                #expect(files.contains { ($0.title ?? $0.properties["title"]?.string) == name })
            }

            let back = try await store.convert(toMarkdown: false)
            #expect(back.mode == .inside)
            let returned = try await store.list(matching: nil)
            // The notes Marfa already held come out with the memos. Marfa sets each memo's last change when it
            // takes the write, so only the contents compare.
            #expect(Set(returned.map(\.id.marfaID)).isSuperset(of: alreadyThere.map(\.id)))
            let ours = returned.filter { moved.contains($0.id) }
            #expect(ours.count == moved.count)
            let contents: ([Memo]) -> [String] = { $0.map { "\($0.markdown)|\($0.favorite)|\($0.createdAt)" }.sorted() }
            #expect(contents(ours) == contents(original))
            for image in images {
                #expect(try await store.url(for: image.path) != nil)
            }
            let unsent = try #require(try await store.retiredMarfaUnsent())
            #expect(unsent.writes.isEmpty)
            try await store.forgetRetiredMarfa(confirming: unsent)
        } catch {
            failure = error
        }
        try await removeEverything(tagged: tag, images: images, from: reader)
        await reader.close()
        if let failure { throw failure }
    }

    /// The memos went to Marfa and came back, and this Mac kept no copy of Marfa. Since then this Mac edited one,
    /// Marfa edited one, got a note of its own and lost one. With nothing to say which side changed, moving in again
    /// writes over neither: each memo whose text differs is kept twice, the unchanged one once, and the deleted
    /// one's text comes back under a new ID. The image the separate memo shows is the one Marfa holds, not a new one.
    @Test(.timeLimit(.minutes(2))) func movingInAgainWithNoCopyOfMarfaWritesOverNeitherSide() async throws {
        guard let url = LiveServer.url, let server = try Server.fromEnvironment() else {
            Issue.record("the environment names no server")
            return
        }
        let root = FileManager.default.temporaryDirectory.appending(path: "marfa-live-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root.appending(path: "reader"), withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let tag = "memos-live-\(UUID().uuidString.lowercased().prefix(8))"
        let tags = MarfaPlace.defaultTags + [tag]
        let store = LibraryStore(fileURL: root.appending(path: "store.json"), connect: { _ in try Server.fromEnvironment() })
        let image = try await store.save(Self.randomPNG())
        let first = [
            try await store.create(markdown: "# Edited on this Mac\n\nBefore the move back.\n\n![](\(image.path))\n"),
            try await store.create(markdown: "# Unchanged\n"),
            try await store.create(markdown: "# Edited in Marfa\n"),
            try await store.create(markdown: "# Deleted in Marfa, then moved again\n"),
        ]
        let reader = try await WorkingCopy.open(store: root.appending(path: "reader/reader.marfa"), server: server)
        var failure: (any Error)?
        do {
            let move = try await store.convertToMarfa(server: url, tags: tags)
            let ids = try first.map { try #require(move.remapped[$0.id]) }
            let (edited, kept, editedInMarfa, deleted) = (ids[0], ids[1], ids[2], ids[3])
            try await Self.waitUntilSent(store)
            _ = try await store.convert(toMarkdown: false)
            try await store.forgetRetiredMarfa(confirming: try #require(try await store.retiredMarfaUnsent()))

            _ = try await reader.hydrate(types: [MarfaPlace.noteType], tier: SliceTier(.library))
            _ = try await reader.items.create(Draft(type: MarfaPlace.noteType, properties: ["body": .string("# Only in Marfa\n")],
                                                    tags: tags, tier: .library))
            let held = try #require(try await reader.items.get(editedInMarfa.marfaID))
            _ = try await reader.items.update(editedInMarfa.marfaID, Edit(properties: ["body": .string("# Edited in Marfa\n\nLater.\n")],
                                                                          baseVersion: held.version))
            _ = try await reader.items.delete(deleted.marfaID)
            let report = try await reader.queue.drain()
            #expect(report.verdicts.allSatisfy { $0.verdict == .accepted })
            let later = "# Edited on this Mac\n\nAfter the move back.\n\n![](\(image.path))\n"
            _ = try await store.update(edited, markdown: later, expecting: first[0].markdown)
            let before = try await store.list(matching: nil)

            let again = try await store.convertToMarfa(server: url, tags: tags)
            #expect(again.status.mode == .marfa)
            #expect(Set(again.remapped.keys) == [deleted])
            #expect(again.keptApart == 2)
            try await Self.waitUntilSent(store)
            let moved = try await store.list(matching: nil)
            #expect(moved.first { $0.id == again.remapped[deleted] }?.markdown == first[3].markdown)
            #expect(moved.first { $0.id == edited }?.markdown == first[0].markdown)
            #expect(moved.contains { $0.id != edited && $0.markdown == later })
            #expect(moved.first { $0.id == kept }?.markdown == first[1].markdown)
            #expect(moved.first { $0.id == editedInMarfa }?.markdown == "# Edited in Marfa\n\nLater.\n")
            #expect(moved.contains { $0.id != editedInMarfa && $0.markdown == first[2].markdown })
            #expect(moved.contains { $0.markdown == "# Only in Marfa\n" })
            #expect(!moved.contains { $0.id == deleted })
            #expect(moved.count == before.count + 3)
            let status = try #require(await store.marfaStatus())
            #expect(status.problem == nil)
            let writes = try await #require(try await store.marfaStore()).copy.queue.all()
            #expect(!writes.contains { $0.kind == .uploadBlob })

            _ = try await reader.hydrate(types: [MarfaPlace.noteType], tier: SliceTier(.library), edgeTypes: [MarfaPlace.attachedTo])
            let edges = try await reader.edges.to(edited.marfaID).filter { $0.edgeType == MarfaPlace.attachedTo }
            #expect(edges.count == 1)
            #expect(try await reader.items.get(edited.marfaID)?.properties["title"]?.string == "Edited on this Mac")
        } catch {
            failure = error
        }
        try await removeEverything(tagged: tag, images: [image], from: reader)
        await reader.close()
        if let failure { throw failure }
    }

    /// The memos went to Marfa and back to Markdown files, and the old copy still holds the text both last had.
    /// Marfa edited two, this Mac edited one of those and a third, then another app touched every file, so this
    /// Mac's times are all later. Moving in again decides by text, not by time: Marfa's edit stays, the memo both
    /// changed is kept twice, and only this Mac's own edit is sent, finding its image already attached.
    @Test(.timeLimit(.minutes(2))) func movingInAgainWithTheOldCopyDecidesByTextNotFileTimes() async throws {
        guard let url = LiveServer.url, let server = try Server.fromEnvironment() else {
            Issue.record("the environment names no server")
            return
        }
        let root = FileManager.default.temporaryDirectory.appending(path: "marfa-live-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root.appending(path: "reader"), withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let tag = "memos-live-\(UUID().uuidString.lowercased().prefix(8))"
        let tags = MarfaPlace.defaultTags + [tag]
        let store = LibraryStore(fileURL: root.appending(path: "store.json"), connect: { _ in try Server.fromEnvironment() })
        let image = try await store.save(Self.randomPNG())
        let first = [
            try await store.create(markdown: "# Edited in Marfa\n"),
            try await store.create(markdown: "# Edited in both\n"),
            try await store.create(markdown: "# Edited on this Mac\n\n![](\(image.path))\n"),
        ]
        let reader = try await WorkingCopy.open(store: root.appending(path: "reader/reader.marfa"), server: server)
        var failure: (any Error)?
        do {
            let move = try await store.convertToMarfa(server: url, tags: tags)
            let ids = try first.map { try #require(move.remapped[$0.id]) }
            let (marfaOnly, both, macOnly) = (ids[0], ids[1], ids[2])
            try await Self.waitUntilSent(store)
            let folder = try await store.convert(toMarkdown: true, parent: root).location
            #expect(try await store.retiredMarfaUnsent()?.writes.isEmpty == true)

            _ = try await reader.hydrate(types: [MarfaPlace.noteType], tier: SliceTier(.library))
            for (id, body) in [(marfaOnly, "# Edited in Marfa\n\nLater, in Marfa.\n"), (both, "# Edited in both\n\nIn Marfa.\n")] {
                let held = try #require(try await reader.items.get(id.marfaID))
                _ = try await reader.items.update(id.marfaID, Edit(properties: ["body": .string(body)], baseVersion: held.version))
            }
            #expect(try await reader.queue.drain().verdicts.allSatisfy { $0.verdict == .accepted })
            let macEdit = "# Edited on this Mac\n\nOn this Mac.\n\n![](\(image.path))\n"
            _ = try await store.update(both, markdown: "# Edited in both\n\nOn this Mac.\n", expecting: first[1].markdown)
            _ = try await store.update(macOnly, markdown: macEdit, expecting: first[2].markdown)
            for file in try FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil) where file.pathExtension == "md" {
                try FileManager.default.setAttributes([.modificationDate: Date.now.addingTimeInterval(60)], ofItemAtPath: file.path)
            }

            let again = try await store.convertToMarfa(server: url, tags: tags)
            #expect(again.remapped.isEmpty)
            #expect(again.keptApart == 1)
            try await Self.waitUntilSent(store)
            let moved = try await store.list(matching: nil)
            #expect(moved.first { $0.id == marfaOnly }?.markdown == "# Edited in Marfa\n\nLater, in Marfa.\n")
            #expect(moved.first { $0.id == both }?.markdown == "# Edited in both\n\nIn Marfa.\n")
            #expect(moved.contains { $0.id != both && $0.markdown == "# Edited in both\n\nOn this Mac.\n" })
            #expect(moved.first { $0.id == macOnly }?.markdown == macEdit)
            #expect(await store.marfaStatus()?.problem == nil)
            #expect(try await store.retiredMarfaUnsent() == nil)
            let writes = try await #require(try await store.marfaStore()).copy.queue.all()
            #expect(!writes.contains { $0.kind == .updateItem && $0.itemId != macOnly.marfaID })

            _ = try await reader.hydrate(types: [MarfaPlace.noteType], tier: SliceTier(.library))
            let onServer = try await reader.items.list(ListFilters(types: [MarfaPlace.noteType], tags: [tag])).rows
            let bodies = Dictionary(uniqueKeysWithValues: onServer.map { ($0.id, $0.properties["body"]?.string) })
            #expect(bodies[marfaOnly.marfaID] == "# Edited in Marfa\n\nLater, in Marfa.\n")
            #expect(bodies[both.marfaID] == "# Edited in both\n\nIn Marfa.\n")
            #expect(bodies[macOnly.marfaID] == macEdit)
            #expect(bodies.values.contains("# Edited in both\n\nOn this Mac.\n"))
            #expect(onServer.count == 4)
            _ = try await reader.hydrate(types: [MarfaPlace.noteType], tier: SliceTier(.library), edgeTypes: [MarfaPlace.attachedTo])
            #expect(try await reader.edges.to(macOnly.marfaID).filter { $0.edgeType == MarfaPlace.attachedTo }.count == 1)
        } catch {
            failure = error
        }
        try await removeEverything(tagged: tag, images: [image], from: reader)
        await reader.close()
        if let failure { throw failure }
    }

    /// The memos went to the feed and came back, with the feed's own notes, then move to the library. The feed
    /// still holds them, and the library's copy holds none of it, so every memo takes a new ID there and nothing
    /// collides with the feed's.
    @Test(.timeLimit(.minutes(2))) func movingInAgainAsAnotherTierGivesEveryMemoANewID() async throws {
        guard let url = LiveServer.url, let server = try Server.fromEnvironment() else {
            Issue.record("the environment names no server")
            return
        }
        let root = FileManager.default.temporaryDirectory.appending(path: "marfa-live-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root.appending(path: "reader"), withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let tag = "memos-live-\(UUID().uuidString.lowercased().prefix(8))"
        let tags = MarfaPlace.defaultTags + [tag]
        let store = LibraryStore(fileURL: root.appending(path: "store.json"), connect: { _ in try Server.fromEnvironment() })
        let originals = [try await store.create(markdown: "# First\n"), try await store.create(markdown: "# Second\n")]
        let reader = try await WorkingCopy.open(store: root.appending(path: "reader/reader.marfa"), server: server)
        var failure: (any Error)?
        do {
            let feed = try await store.convertToMarfa(server: url, tier: .feed, tags: tags)
            try await Self.waitUntilSent(store)
            _ = try await store.convert(toMarkdown: false)
            try await store.forgetRetiredMarfa(confirming: try #require(try await store.retiredMarfaUnsent()))
            let back = try await store.list(matching: nil)
            let ours = Set(feed.remapped.values)
            #expect(ours.isSubset(of: back.map(\.id)))

            let library = try await store.convertToMarfa(server: url, tier: .library, tags: tags)
            #expect(library.status.marfa?.tier == .library)
            #expect(Set(library.remapped.keys) == Set(back.map(\.id)))
            #expect(Set(library.remapped.values).isDisjoint(with: back.map(\.id)))
            try await Self.waitUntilSent(store)
            #expect(await store.marfaStatus()?.problem == nil)
            let writes = try await #require(try await store.marfaStore()).copy.queue.all()
            #expect(writes.allSatisfy { $0.verdict == nil || $0.verdict == .accepted }, "\(writes.map { "\($0.kind) \(String(describing: $0.verdict))" })")

            _ = try await reader.hydrate(types: [MarfaPlace.noteType], tier: .all)
            let items = try await reader.items.list(ListFilters(types: [MarfaPlace.noteType], tags: [tag])).rows
            let inLibrary = items.filter { $0.tier == .library }
            let inFeed = items.filter { $0.tier == .feed }
            #expect(Set(inFeed.map(\.id)) == Set(ours.map(\.marfaID)))
            #expect(Set(inLibrary.map(\.id)) == Set(library.remapped.values.map(\.marfaID)))
            let copies = inLibrary.filter { item in library.remapped.contains { ours.contains($0.key) && $0.value.marfaID == item.id } }
            #expect(Set(copies.compactMap { $0.properties["body"]?.string }) == Set(originals.map(\.markdown)))
            #expect(Set(copies.compactMap { $0.properties["title"]?.string }) == ["First", "Second"])
        } catch {
            failure = error
        }
        try await removeEverything(tagged: tag, images: [], from: reader)
        await reader.close()
        if let failure { throw failure }
    }

    /// The refill a place change makes is the copy's own hydration, which keeps the queue: a write made before it
    /// is still queued after it and reaches Marfa where it was written.
    @Test(.timeLimit(.minutes(2))) func aQueuedWriteSurvivesFillingTheCopyForAnotherTier() async throws {
        guard let server = try Server.fromEnvironment() else {
            Issue.record("the environment names no server")
            return
        }
        let root = FileManager.default.temporaryDirectory.appending(path: "marfa-live-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root.appending(path: "reader"), withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let tag = "memos-live-\(UUID().uuidString.lowercased().prefix(8))"
        let place = MarfaPlace(server: LiveServer.url ?? "", tier: .library, tags: [tag], store: "")
        let copy = try await WorkingCopy.open(store: root.appending(path: "copy.marfa"), server: server)
        let reader = try await WorkingCopy.open(store: root.appending(path: "reader/reader.marfa"), server: server)
        var failure: (any Error)?
        do {
            _ = try await copy.hydrate(types: place.sliceTypes, tier: SliceTier(.library), edgeTypes: place.sliceEdgeTypes)
            // Nothing holds the copy's updates, so nothing sends the write until the drain below.
            let id = UUID.memoID()
            let text = "# Written before the place changed\n"
            _ = try await copy.items.create(Draft(type: MarfaPlace.noteType, properties: ["body": .string(text)], tags: [tag],
                                                  tier: .library, id: id.marfaID))
            let queued = try await copy.queue.all().map(\.id)
            #expect(!queued.isEmpty)
            _ = try await copy.hydrate(types: place.sliceTypes, tier: SliceTier(.feed), edgeTypes: place.sliceEdgeTypes)
            #expect(try await copy.queue.all().map(\.id) == queued)
            let report = try await copy.queue.drain()
            #expect(report.verdicts.allSatisfy { $0.verdict == .accepted }, "\(report.verdicts.map { String(describing: $0.verdict) })")

            _ = try await reader.hydrate(types: [MarfaPlace.noteType], tier: .all)
            let item = try #require(try await reader.items.get(id.marfaID))
            #expect(item.tier == .library && item.properties["body"]?.string == text)
        } catch {
            failure = error
        }
        await copy.close()
        try await removeEverything(tagged: tag, images: [], from: reader)
        await reader.close()
        if let failure { throw failure }
    }

    /// The same through the library: a memo with text still on its way when the place changes stays in Marfa, where
    /// it was written, and Memos no longer shows it until the place is chosen again.
    @Test(.timeLimit(.minutes(2))) func aMemoWrittenJustBeforeAPlaceChangeReachesMarfaWhereItWasWritten() async throws {
        guard let url = LiveServer.url, let server = try Server.fromEnvironment() else {
            Issue.record("the environment names no server")
            return
        }
        let root = FileManager.default.temporaryDirectory.appending(path: "marfa-live-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root.appending(path: "reader"), withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let tag = "memos-live-\(UUID().uuidString.lowercased().prefix(8))"
        let store = LibraryStore(fileURL: root.appending(path: "store.json"), connect: { _ in try Server.fromEnvironment() })
        let reader = try await WorkingCopy.open(store: root.appending(path: "reader/reader.marfa"), server: server)
        var failure: (any Error)?
        do {
            _ = try await store.convertToMarfa(server: url, tier: .library, tags: [tag])
            try await Self.waitUntilSent(store)
            let marfa = try #require(try await store.marfaStore())
            await marfa.holdDrains(true)
            let memo = try await store.create(markdown: "# Written just before\n")
            // Counted before create returns, and still queued while drains are held.
            try await waitUntil(timeout: .seconds(10)) { (await store.marfaStatus()?.unsent ?? 0) > 0 }
            let status = try await store.setPlace(.feed)
            #expect(status.marfa?.tier == .feed)
            #expect(try #require(await store.marfaStatus()).unsent > 0)
            await marfa.holdDrains(false)
            try await Self.waitUntilSent(store)
            #expect(await store.marfaStatus()?.problem == nil)
            #expect(try await store.get(memo.id) == nil)

            let fresh = try await store.create(markdown: "# In the feed\n")
            try await Self.waitUntilSent(store)
            _ = try await reader.hydrate(types: [MarfaPlace.noteType], tier: .all)
            let first = try #require(try await reader.items.get(memo.id.marfaID))
            let second = try #require(try await reader.items.get(fresh.id.marfaID))
            #expect(first.tier == .library && first.properties["body"]?.string == "# Written just before\n")
            #expect(second.tier == .feed && second.tags == [tag])

            _ = try await store.setPlace(.library)
            #expect(try await store.get(memo.id)?.markdown == "# Written just before\n")
        } catch {
            failure = error
        }
        try await removeEverything(tagged: tag, images: [], from: reader)
        await reader.close()
        if let failure { throw failure }
    }

    /// The Trash is read from the server, which a fake copy can't stand in for.
    @Test(.timeLimit(.minutes(2))) func aDeletedMemoIsListedInTheTrashAndRestored() async throws {
        let url = try #require(LiveServer.url.flatMap(URL.init(string:)))
        let server = try #require(try Server.fromEnvironment())
        let root = FileManager.default.temporaryDirectory.appending(path: "marfa-live-trash-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        let tag = "memos-live-\(UUID().uuidString.lowercased().prefix(8))"
        let place = MarfaPlace(server: url.absoluteString, tier: .library, tags: [tag],
                               store: root.appending(path: "copy/memos.marfa").path)
        let store = try await MarfaMemoStore.open(place: place, server: server, cache: root.appending(path: "cache"))
        var failure: (any Error)?
        var made: Memo.ID?
        do {
            try await store.fill()
            await store.start()
            let memo = try await store.create(markdown: "# Into the Trash \(tag)\n")
            made = memo.id
            let sent: @Sendable () async -> Bool = { await store.status().unsent == 0 }
            try await waitUntil(timeout: .seconds(60), sent)
            try await store.delete(memo.id)
            try await waitUntil(timeout: .seconds(60), sent)
            #expect(try await !store.list(matching: nil).contains { $0.id == memo.id })

            let trashed = try #require(try await store.trashed().first { $0.id == memo.id })
            #expect(trashed.memo.markdown == memo.markdown)
            #expect(abs(trashed.trashedAt.timeIntervalSinceNow) < 600)

            try await store.restore(memo.id)
            #expect(try await !store.trashed().contains { $0.id == memo.id })
            try await waitUntil(timeout: .seconds(60)) {
                guard await sent() else { return false }
                return try await store.get(memo.id)?.markdown == memo.markdown
            }
            #expect(await store.status().problem == nil)
        } catch {
            failure = error
        }
        if let made {
            try? await store.delete(made)
            await store.requestDrain()
            await store.drained()
        }
        await store.close()
        if let failure { throw failure }
    }

    private static func waitUntilSent(_ store: LibraryStore) async throws {
        try await waitUntil(timeout: .seconds(60)) {
            guard let marfa = await store.marfaStatus() else { return false }
            return marfa.connection == .following && marfa.unsent == 0
        }
    }

    /// Leaves the test instance as it was: every memo this run tagged, in either tier, and the image items it attached.
    private func removeEverything(tagged tag: String, images: [ImageReference], from reader: WorkingCopy) async throws {
        _ = try await reader.hydrate(types: [MarfaPlace.noteType, MarfaPlace.imageType], tier: .all)
        let names = Set(images.map { String($0.path.dropFirst(ImageReference.folder.count + 1)) })
        let memos = try await reader.items.list(ListFilters(types: [MarfaPlace.noteType], tags: [tag])).rows
        let files = try await reader.items.list(ListFilters(types: [MarfaPlace.imageType])).rows
            .filter { names.contains($0.title ?? $0.properties["title"]?.string ?? "") }
        for item in memos + files { _ = try await reader.items.delete(item.id) }
        let report = try await reader.queue.drain()
        // Marfa trashes the image items attached to a memo with it, so their own deletes find them in the trash.
        let refused = report.verdicts.filter {
            if case .refused(let refusal)? = $0.verdict, refusal.trashed { return false }
            return $0.verdict != .accepted
        }
        #expect(refused.isEmpty, "\(refused.map { "\($0.kind) \(String(describing: $0.verdict))" })")
        #expect(report.stopped == nil)
    }
}

enum LiveSignIn {
    static let wanted = ProcessInfo.processInfo.environment["MEMOS_LIVE_SIGN_IN"] == "1"
}

/// A device sign-in that asks for exactly the scopes Memos asks for, then every kind of write Memos makes under
/// it. The owner approves the code the test prints, so it runs only when the runner also passes
/// `MEMOS_LIVE_SIGN_IN=1`. The sign-in is kept in memory, never in a keychain, and ended at the close.
@Suite(.enabled(if: LiveServer.url != nil && LiveSignIn.wanted, "needs MARFA_API_URL, MARFA_API_KEY and MEMOS_LIVE_SIGN_IN=1"))
struct MarfaLiveSignInTests {
    @Test(.timeLimit(.minutes(2))) func everyWriteMemosMakesIsAllowedByItsOwnScopes() async throws {
        let url = try #require(LiveServer.url.flatMap(URL.init(string:)))
        let keychain = MemoryKeychain()
        let authorization = try MarfaAccount.authorization(server: url, keychain: keychain.keychain)
        let device = try await authorization.startDeviceSignIn()
        print("MEMOS LIVE SIGN-IN: approve code \(device.userCode) at \((device.verificationURLComplete ?? device.verificationURL).absoluteString)")
        let credential = try await device.credential()
        let root = FileManager.default.temporaryDirectory.appending(path: "marfa-live-sign-in-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        let tag = "memos-live-\(UUID().uuidString.lowercased().prefix(8))"
        let place = MarfaPlace(server: url.absoluteString, tier: .library,
                               tags: MarfaPlace.defaultTags + [tag], store: root.appending(path: "copy/memos.marfa").path)
        #expect(place.isGranted(by: credential.scopes), "approved \(credential.scopes)")
        #expect(MarfaAccount.isGranted(credential))
        #expect(try MarfaAccount.credential(server: url, keychain: keychain.keychain) != nil)

        var failure: (any Error)?
        var verdicts: [String] = []
        let store = try await MarfaMemoStore.open(place: place, server: try Server(url: url, credential: credential),
                                                  cache: root.appending(path: "cache"))
        do {
            try await store.fill()
            await store.start()
            let image = try await store.save(Data([0x89, 0x50, 0x4e, 0x47, 0x0d, 0x0a, 0x1a, 0x0a])
                + Data((0..<64).map { _ in UInt8.random(in: 0...255) }))
            let memo = try await store.create(markdown: "# Scoped sign-in\n")
            _ = try await store.update(memo.id, markdown: "# Scoped sign-in\n\nEdited.\n")
            _ = try await store.setFavorite(memo.id, true)
            _ = try await store.update(memo.id, markdown: "# Scoped sign-in\n\nEdited.\n\n![](\(image.path))\n")
            await store.drained()
            try await waitUntil(timeout: .seconds(60)) { await store.status().unsent == 0 }
            let files = try await store.copy.items.list(ListFilters(types: [MarfaPlace.imageType])).rows
                .filter { ($0.title ?? $0.properties["title"]?.string)?.hasPrefix(String(image.path.dropFirst(ImageReference.folder.count + 1).prefix(64))) == true }
            try await store.delete(memo.id)
            for file in files { _ = try await store.copy.items.delete(file.id) }
            await store.requestDrain()
            await store.drained()
            let writes = try await store.copy.queue.all()
            verdicts = writes.compactMap { write in
                switch write.verdict {
                case .accepted?, .merged?, nil: nil
                case .refused(let refusal)? where refusal.trashed: nil
                case let other?: "\(write.kind) \(String(describing: other))"
                }
            }
            #expect(await store.status().problem == nil)
            #expect(await store.status().unsent == 0)
            #expect(files.count == 1)
        } catch {
            failure = error
        }
        await store.close()
        _ = try? await authorization.signOut()
        #expect(verdicts.isEmpty, "\(verdicts)")
        if let failure { throw failure }
    }
}
