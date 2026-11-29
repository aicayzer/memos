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
        var failure: (any Error)?
        do {
            let status = try await store.convertToMarfa(server: url, tags: tags).status
            #expect(status.mode == .marfa)
            try await waitUntil(timeout: .seconds(60)) {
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

    /// The memos went to Marfa and came back. Since then this Mac edited one, Marfa got one of its own, and one
    /// was deleted in Marfa. Moving in again keeps all of it: the deleted one's text comes back as a new memo.
    @Test(.timeLimit(.minutes(2))) func movingInAgainKeepsMacEditsMarfaMemosAndTextDeletedInMarfa() async throws {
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
        let edited = try await store.create(markdown: "# Edited on this Mac\n\nBefore the move back.\n")
        let kept = try await store.create(markdown: "# Unchanged\n")
        let deleted = try await store.create(markdown: "# Deleted in Marfa, then moved again\n")
        let onlyInMarfa = UUID.v7()
        let reader = try await WorkingCopy.open(store: root.appending(path: "reader/reader.marfa"), server: server)
        var failure: (any Error)?
        do {
            _ = try await store.convertToMarfa(server: url, tags: tags)
            try await Self.waitUntilSent(store)
            _ = try await store.convert(toMarkdown: false)
            try await store.forgetRetiredMarfa(confirming: try #require(try await store.retiredMarfaUnsent()))

            // While the memos are on this Mac, Marfa gets a memo of its own and loses one, and this Mac edits one.
            _ = try await reader.hydrate(types: [MarfaPlace.defaultType], tier: SliceTier(.library))
            _ = try await reader.items.create(Draft(type: MarfaPlace.defaultType, properties: ["body": .string("# Only in Marfa\n")],
                                                    tags: tags, tier: .library, id: onlyInMarfa.marfaID))
            _ = try await reader.items.delete(deleted.id.marfaID)
            let report = try await reader.queue.drain()
            #expect(report.verdicts.allSatisfy { $0.verdict == .accepted })
            _ = try await store.update(edited.id, markdown: "# Edited on this Mac\n\nAfter the move back.\n", expecting: nil)
            let before = try await store.list(matching: nil)

            let move = try await store.convertToMarfa(server: url, tags: tags)
            #expect(move.status.mode == .marfa && move.remapped.isEmpty)
            try await Self.waitUntilSent(store)
            let moved = try await store.list(matching: nil)
            #expect(moved.contains { $0.id != deleted.id && $0.markdown == deleted.markdown })
            #expect(moved.first { $0.id == edited.id }?.markdown == "# Edited on this Mac\n\nAfter the move back.\n")
            #expect(moved.first { $0.id == kept.id }?.markdown == kept.markdown)
            #expect(moved.first { $0.id == onlyInMarfa }?.markdown == "# Only in Marfa\n")
            #expect(!moved.contains { $0.id == deleted.id })
            #expect(moved.count == before.count + 1)
            #expect(await store.marfaStatus()?.problem
                == "“Deleted in Marfa, then moved again” was deleted in Marfa, so your changes were saved as a new memo.")
        } catch {
            failure = error
        }
        try await removeEverything(tagged: tag, images: [], from: reader)
        await reader.close()
        if let failure { throw failure }
    }

    private static func waitUntilSent(_ store: LibraryStore) async throws {
        try await waitUntil(timeout: .seconds(60)) {
            guard let marfa = await store.marfaStatus() else { return false }
            return marfa.connection == .following && marfa.unsent == 0
        }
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
        let authorization = try MarfaAccount.authorization(server: url, type: MarfaPlace.defaultType, keychain: keychain.keychain)
        let device = try await authorization.startDeviceSignIn()
        print("MEMOS LIVE SIGN-IN: approve code \(device.userCode) at \((device.verificationURLComplete ?? device.verificationURL).absoluteString)")
        let credential = try await device.credential()
        let root = FileManager.default.temporaryDirectory.appending(path: "marfa-live-sign-in-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        let tag = "memos-live-\(UUID().uuidString.lowercased().prefix(8))"
        let place = MarfaPlace(server: url.absoluteString, type: MarfaPlace.defaultType, tier: .library,
                               tags: MarfaPlace.defaultTags + [tag], store: root.appending(path: "copy/memos.marfa").path)
        #expect(place.isGranted(by: credential.scopes), "approved \(credential.scopes)")
        #expect(MarfaAccount.credential(server: url, type: place.type, keychain: keychain.keychain) != nil)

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
