import Foundation
import Marfa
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

    @Test(.timeLimit(.minutes(5))) func twentyMemosAndTwoImagesGoToMarfaAndBack() async throws {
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
        var failure: (any Error)?
        do {
            let status = try await store.convertToMarfa(server: url, tags: tags).status
            #expect(status.mode == .marfa)
            try await waitUntil(timeout: .seconds(180)) {
                guard let marfa = await store.marfaStatus() else { return false }
                return marfa.connection == .following && marfa.unsent == 0
            }
            let sent = try #require(await store.marfaStatus())
            #expect(sent.problem == nil)
            #expect(sent.connection == .following && sent.unsent == 0)

            _ = try await reader.hydrate(types: [MarfaPlace.defaultType, MarfaPlace.imageType], tier: SliceTier(.library))
            let held = try await reader.items.list(ListFilters(types: [MarfaPlace.defaultType], tags: [tag])).rows
            #expect(held.count == 20)
            for memo in original {
                let item = try #require(held.first { $0.id == memo.id.marfaID })
                #expect(item.properties["body"]?.string == memo.markdown)
                #expect(item.tags.contains(MarfaPlace.favoriteTag) == memo.favorite)
                #expect(item.properties["title"] == nil)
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
            // Marfa sets each memo's last change when it takes the write, so only the IDs and contents compare.
            #expect(returned.sorted { $0.id.uuidString < $1.id.uuidString }.map { [$0.markdown, "\($0.favorite)", "\($0.createdAt)"] }
                == original.sorted { $0.id.uuidString < $1.id.uuidString }.map { [$0.markdown, "\($0.favorite)", "\($0.createdAt)"] })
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

    /// Leaves the test instance as it was: every memo this run tagged and the image items it attached.
    private func removeEverything(tagged tag: String, images: [ImageReference], from reader: WorkingCopy) async throws {
        _ = try await reader.hydrate(types: [MarfaPlace.defaultType, MarfaPlace.imageType], tier: SliceTier(.library))
        let names = Set(images.map { String($0.path.dropFirst(ImageReference.folder.count + 1)) })
        let memos = try await reader.items.list(ListFilters(types: [MarfaPlace.defaultType], tags: [tag])).rows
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
