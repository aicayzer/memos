import Foundation
import Synchronization
import Testing
@testable import Memos

@Suite struct LibraryStoreTests {
    private func fixture() throws -> (LibraryStore, URL) {
        let root = FileManager.default.temporaryDirectory.appending(path: "library-tests-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        // A test's deleted files stay out of the real Trash.
        return (LibraryStore(fileURL: root.appending(path: "store.json"), trash: { try FileManager.default.removeItem(at: $0); return nil }), root)
    }

    @Test func deletingAMarkdownMemoMovesItsFileToTheTrash() async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: "library-tests-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let trashed = Mutex<[URL]>([])
        defer { for url in trashed.withLock({ $0 }) { try? FileManager.default.removeItem(at: url) } }
        // The real move, noting where the file went.
        let store = LibraryStore(fileURL: root.appending(path: "store.json"), trash: { url in
            let destination = try LibraryStore.moveToTrash(url)
            if let destination { trashed.withLock { $0.append(destination) } }
            return destination
        })
        let memo = try await store.create(markdown: "Into the Trash \(UUID().uuidString)\n")
        let folder = try await store.convert(toMarkdown: true, parent: root).location
        #expect(try await store.removal(of: memo.id) == .trash)
        let file = try #require(try FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil).first { $0.pathExtension == "md" })
        let bytes = try Data(contentsOf: file)

        try await store.delete(memo.id)

        #expect(try await store.list(matching: nil).isEmpty)
        // The Mac's Trash holds it, so the app has none to show.
        #expect(try await store.trashed().isEmpty)
        #expect(!FileManager.default.fileExists(atPath: file.path))
        let destination = try #require(trashed.withLock { $0.first })
        #expect(destination.pathComponents.contains(".Trash"))
        #expect(try Data(contentsOf: destination) == bytes)
        // Putting the file back brings the memo back.
        try FileManager.default.moveItem(at: destination, to: file)
        #expect(try await store.get(memo.id)?.markdown == memo.markdown)
    }

    @Test func aMemoThatCannotBeMovedToTheTrashStays() async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: "library-tests-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        // As on a volume that has no Trash.
        let store = LibraryStore(fileURL: root.appending(path: "store.json"), trash: { _ in throw CocoaError(.featureUnsupported) })
        let memo = try await store.create(markdown: "Stays\n")
        _ = try await store.convert(toMarkdown: true, parent: root)
        await #expect(throws: CocoaError.self) { try await store.delete(memo.id) }
        #expect(try await store.get(memo.id)?.markdown == "Stays\n")
    }

    @Test func theWordsForDeletingSayWhetherItCanComeBack() {
        #expect(Removal.trash.confirmation == "Move to Trash")
        #expect(Removal.trash.question("Groceries") == "Move \u{201C}Groceries\u{201D} to Trash?")
        #expect(Removal.trash.explanation == "You can restore it from the Trash.")
        #expect(Removal.permanent.confirmation == "Delete")
        #expect(Removal.permanent.question("Groceries") == "Delete \u{201C}Groceries\u{201D}?")
        #expect(Removal.permanent.explanation == "This memo will be deleted permanently.")
        #expect(Shortcut.delete.title == "Move to Trash")
    }

    private static let png = Data([0x89, 0x50, 0x4e, 0x47, 0x0d, 0x0a, 0x1a, 0x0a, 1, 2, 3])

    @Test func aDeletedMemoIsKeptAndRestored() async throws {
        let (store, root) = try fixture()
        defer { try? FileManager.default.removeItem(at: root) }
        let reference = try await store.save(Self.png)
        let made = try await store.create(markdown: "# Kept\n\n![](\(reference.path))\n")
        let memo = try await store.setFavorite(made.id, true)
        let other = try await store.create(markdown: "Other\n")
        #expect(try await store.removal(of: memo.id) == .trash)

        try await store.delete(memo.id)

        #expect(try await store.list(matching: nil).map(\.id) == [other.id])
        #expect(try await store.list(matching: "Kept").isEmpty)
        #expect(try await store.get(memo.id) == nil)
        #expect(try await store.trashed().map(\.memo) == [memo])
        // A move away and back leaves the Trash, and the image comes back with its memo even if the library lost it.
        _ = try await store.convert(toMarkdown: true, parent: root)
        #expect(try await store.trashed().isEmpty)
        _ = try await store.convert(toMarkdown: false)
        try FileManager.default.removeItem(at: #require(await store.url(for: reference.path)))
        #expect(try await store.trashed().map(\.memo) == [memo])

        try await store.restore(memo.id)

        #expect(try await store.trashed().isEmpty)
        #expect(try await store.get(memo.id) == memo)
        #expect(try Data(contentsOf: #require(await store.url(for: reference.path))) == Self.png)
        await #expect(throws: MemoStoreError.self) { try await store.restore(memo.id) }
    }

    @Test func theTrashDropsWhatHasBeenThereThirtyDaysWhenTheStoreOpens() async throws {
        let (_, root) = try fixture()
        defer { try? FileManager.default.removeItem(at: root) }
        let file = root.appending(path: "store.json")
        let day: TimeInterval = 24 * 60 * 60
        let start = Date(timeIntervalSince1970: 1_800_000_000)
        func opened(after days: Double) -> LibraryStore {
            let date = start.addingTimeInterval(days * day)
            return LibraryStore(fileURL: file, now: { date })
        }
        let first = opened(after: 0)
        let reference = try await first.save(Self.png)
        let old = try await first.create(markdown: "Old\n\n![](\(reference.path))\n")
        let recent = try await first.create(markdown: "Recent\n")
        try await first.delete(old.id)
        try await opened(after: 10).delete(recent.id)
        let images = file.appendingPathExtension("trash-images").appending(path: reference.path)
        #expect(try await opened(after: 29).trashed().map(\.id) == [recent.id, old.id])
        #expect(FileManager.default.fileExists(atPath: images.path))

        // Opening the store is enough; nothing has to look at the Trash.
        _ = try await opened(after: 31).list(matching: nil)

        let kept = try MemoFile.decodeTrash(Data(contentsOf: file.appendingPathExtension("trash.json")))
        #expect(kept.map(\.id) == [recent.id])
        #expect(!FileManager.default.fileExists(atPath: images.path))
    }

    @Test func aMemoDeletedFromTheTrashIsGone() async throws {
        let (store, root) = try fixture()
        defer { try? FileManager.default.removeItem(at: root) }
        let first = try await store.create(markdown: "First\n")
        let second = try await store.create(markdown: "Second\n")
        try await store.delete(first.id)
        try await store.delete(second.id)
        try await store.deletePermanently(first.id)
        #expect(try await store.trashed().map(\.id) == [second.id])
        #expect(try await store.list(matching: nil).isEmpty)
    }

    @Test func aTrashThatCannotBeReadStopsADeleteAndNotTheLibrary() async throws {
        let (store, root) = try fixture()
        defer { try? FileManager.default.removeItem(at: root) }
        let memo = try await store.create(markdown: "Stays\n")
        try Data("not json".utf8).write(to: root.appending(path: "store.json.trash.json"))
        #expect(try await store.list(matching: nil).map(\.id) == [memo.id])
        await #expect(throws: (any Error).self) { try await store.delete(memo.id) }
        #expect(try await store.get(memo.id) != nil)
    }

    @Test func unscopedStoreUsesPathWithoutResolvingAppBookmark() async throws {
        let (store, root) = try fixture()
        defer { try? FileManager.default.removeItem(at: root) }
        let memo = try await store.create(markdown: "Shared\n")
        _ = try await store.convert(toMarkdown: true, parent: root)
        let manifest = root.appending(path: "store.json.storage.json")
        var object = try #require(JSONSerialization.jsonObject(with: Data(contentsOf: manifest)) as? [String: Any])
        object["bookmark"] = Data("app-specific bookmark".utf8).base64EncodedString()
        try JSONSerialization.data(withJSONObject: object).write(to: manifest)
        let unscoped = LibraryStore(fileURL: root.appending(path: "store.json"), useSecurityScope: false)
        #expect(try await unscoped.get(memo.id)?.markdown == memo.markdown)
        _ = try await unscoped.update(memo.id, markdown: "Unscoped edit\n", expecting: memo.markdown)
        #expect(try await unscoped.get(memo.id)?.markdown == "Unscoped edit\n")
    }

    @Test func timestampsDoNotDriftAcrossRepeatedEncoding() throws {
        for milliseconds in 740..<790 {
            var memo = Memo(id: UUID(), markdown: "Date\n", favorite: false,
                            createdAt: Date(timeIntervalSince1970: 1790113017 + Double(milliseconds) / 1000),
                            updatedAt: Date(timeIntervalSince1970: 1790113017 + Double(milliseconds) / 1000))
            memo = try #require(MemoFile.decode(MemoFile.encode([memo])).first)
            let original = memo
            for _ in 0..<10 {
                memo = try #require(MemoFile.decode(MemoFile.encode([memo])).first)
                #expect(memo == original)
            }
        }
    }

    @Test func conversionsPreserveMemosMetadataImagesAndDeletions() async throws {
        let (store, root) = try fixture()
        defer { try? FileManager.default.removeItem(at: root) }
        let image = Data([0x89, 0x50, 0x4e, 0x47, 0x0d, 0x0a, 0x1a, 0x0a, 1, 2, 3])
        let reference = try await store.save(image)
        let first = try await store.create(markdown: "# Test\n\n![Image](\(reference.path))\n")
        _ = try await store.setFavorite(first.id, true)
        let deleted = try await store.create(markdown: "Delete me\n")
        let original = try await store.list(matching: nil)
        let external = try await store.convert(toMarkdown: true, parent: root)
        #expect(external.markdown)
        #expect(try await store.list(matching: nil) == original)
        #expect(try Data(contentsOf: #require(await store.url(for: reference.path))) == image)
        let path = try #require(FileManager.default.contentsOfDirectory(at: external.location, includingPropertiesForKeys: nil).first { $0.lastPathComponent.contains(first.id.uuidString.lowercased()) })
        var bytes = try String(contentsOf: path, encoding: .utf8)
        bytes = bytes.replacingOccurrences(of: "# Test", with: "# Edited outside")
        try bytes.write(to: path, atomically: true, encoding: .utf8)
        #expect(try await store.get(first.id)?.markdown.hasPrefix("# Edited outside") == true)
        try await store.delete(deleted.id)
        let new = try await store.create(markdown: "Added in files\n")
        let inFiles = try await store.list(matching: nil)
        let internalStatus = try await store.convert(toMarkdown: false)
        #expect(!internalStatus.markdown)
        #expect(try await store.list(matching: nil) == inFiles)
        #expect(try await store.get(deleted.id) == nil)
        #expect(try await store.get(new.id) != nil)
        #expect(FileManager.default.fileExists(atPath: external.location.path))
        let again = try await store.convert(toMarkdown: true, parent: root)
        #expect(again.location != external.location)
        #expect(try await store.list(matching: nil) == inFiles)
        #expect(try Data(contentsOf: #require(await store.url(for: reference.path))) == image)
    }

    @Test func eachMarkdownCopyIsAFolderNamedMemosThatNothingHadTaken() async throws {
        let (store, root) = try fixture()
        defer { try? FileManager.default.removeItem(at: root) }
        let parent = root.appending(path: "Documents")
        try FileManager.default.createDirectory(at: parent, withIntermediateDirectories: true)
        _ = try await store.create(markdown: "Named\n")
        let first = try await store.convert(toMarkdown: true, parent: parent).location
        #expect(first.lastPathComponent == "Memos")
        _ = try await store.convert(toMarkdown: false)
        // A file takes a name as a folder does, and so does a link that leads nowhere.
        try Data("mine".utf8).write(to: parent.appending(path: "Memos 2"))
        try FileManager.default.createSymbolicLink(at: parent.appending(path: "Memos 3"), withDestinationURL: root.appending(path: "nowhere"))
        let next = try await store.convert(toMarkdown: true, parent: parent).location
        #expect(next.lastPathComponent == "Memos 4")
        #expect(try String(contentsOf: parent.appending(path: "Memos 2"), encoding: .utf8) == "mine")
        #expect(FileManager.default.fileExists(atPath: first.path))
    }

    @Test func changingTheFolderCopiesTheMemosAndKeepsTheOldFolderAsThePreviousStorage() async throws {
        let (store, root) = try fixture()
        defer { try? FileManager.default.removeItem(at: root) }
        let image = Data([0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A, 1])
        let reference = try await store.save(image)
        _ = try await store.create(markdown: "---\ncustom: kept\n---\n# With image\n\n![Image](\(reference.path))\n")
        let old = try await store.convert(toMarkdown: true, parent: root).location
        try Data("# Written by another app\n".utf8).write(to: old.appending(path: "plain.md"))
        let before = try await store.list(matching: nil)
        let files = try FileManager.default.contentsOfDirectory(atPath: old.path).sorted()
        // Without a folder to go to, files stay where they are.
        #expect(try await store.convert(toMarkdown: true).location.path == old.path)

        let changed = try await store.convert(toMarkdown: true, parent: root)

        #expect(changed.markdown)
        #expect(changed.location.lastPathComponent == "Memos 2")
        #expect(changed.recovery?.path == old.path)
        #expect(try await store.list(matching: nil) == before)
        #expect(try Data(contentsOf: #require(await store.url(for: reference.path))) == image)
        #expect(try FileManager.default.contentsOfDirectory(atPath: old.path).sorted() == files)
    }

    @Test func aFolderInsideTheCurrentOneIsRefused() async throws {
        let (store, root) = try fixture()
        defer { try? FileManager.default.removeItem(at: root) }
        _ = try await store.create(markdown: "Stays\n")
        let current = try await store.convert(toMarkdown: true, parent: root).location
        let inside = current.appending(path: "Nested")
        try FileManager.default.createDirectory(at: inside, withIntermediateDirectories: true)
        for parent in [current, inside] {
            await #expect(throws: StorageError.self) { try await store.convert(toMarkdown: true, parent: parent) }
        }
        #expect(try await store.status().location.path == current.path)
        #expect(try FileManager.default.contentsOfDirectory(atPath: inside.path).isEmpty)
    }

    /// The name is only a path, so a library in a folder named otherwise needs nothing done to it.
    @Test func aLibraryInAFolderUnderAnyOtherNameKeepsWorking() async throws {
        let (store, root) = try fixture()
        defer { try? FileManager.default.removeItem(at: root) }
        let memo = try await store.create(markdown: "Older\n")
        let made = try await store.convert(toMarkdown: true, parent: root).location
        let older = root.appending(path: "memos-1a2b3c4d")
        try FileManager.default.moveItem(at: made, to: older)
        let status = try await store.useFolder(older)
        #expect(status.location.lastPathComponent == "memos-1a2b3c4d")
        _ = try await store.update(memo.id, markdown: "Still writes\n", expecting: memo.markdown)
        #expect(try await store.get(memo.id)?.markdown == "Still writes\n")
    }

    @MainActor @Test func aSettingsResultIsAToastAndNothingForTheMemoWindow() async throws {
        let (store, root) = try fixture()
        defer { try? FileManager.default.removeItem(at: root) }
        _ = try await store.create(markdown: "Original\n")
        let folder = try await store.convert(toMarkdown: true, parent: root).location
        let suite = "toast-\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let model = AppModel(store: store, images: store, defaults: defaults, editor: FakeEditor())
        await model.start()

        await model.setMarkdownStorage(false)
        #expect(model.settingsToast?.kind == .success)
        #expect(model.settingsToast?.message == "Storage updated and verified.")
        #expect(model.textWarning == nil)

        await model.useMarkdownFolder(root.appending(path: "not-a-library"))
        #expect(model.settingsToast?.kind == .failure)
        #expect(model.storageError == nil)

        await model.useMarkdownFolder(folder)
        #expect(model.settingsToast?.kind == .success)
        #expect(model.settingsToast?.message == "Memos now uses the folder you chose.")
        #expect(model.textWarning == nil)
    }

    @Test func independentClientsFollowConversionAndRejectStaleEdits() async throws {
        let (app, root) = try fixture()
        defer { try? FileManager.default.removeItem(at: root) }
        let other = LibraryStore(fileURL: root.appending(path: "store.json"))
        let first = try await app.create(markdown: "Original\n")
        _ = try await other.get(first.id)
        _ = try await app.convert(toMarkdown: true, parent: root)
        _ = try await app.update(first.id, markdown: "App edit\n", expecting: first.markdown)
        await #expect(throws: StorageError.self) { try await other.update(first.id, markdown: "Stale edit\n") }
        #expect(try await app.get(first.id)?.markdown == "App edit\n")
        let recovery = try FileManager.default.contentsOfDirectory(at: root.appending(path: "recovery"), includingPropertiesForKeys: nil)
        #expect(try recovery.contains { try String(contentsOf: $0, encoding: .utf8) == "Stale edit\n" })
        let second = try await other.create(markdown: "Other edit\n")
        #expect(try await app.get(second.id) != nil)
        _ = try await app.convert(toMarkdown: false)
        _ = try await other.update(second.id, markdown: "After conversion\n", expecting: second.markdown)
        #expect(try await app.get(second.id)?.markdown == "After conversion\n")
    }

    @Test func failureLeavesTheCommittedSourceActive() async throws {
        let (store, root) = try fixture()
        defer { try? FileManager.default.removeItem(at: root) }
        let memo = try await store.create(markdown: "![Missing](images/\(String(repeating: "a", count: 64)).png)\n")
        await #expect(throws: (any Error).self) { try await store.convert(toMarkdown: true, parent: root) }
        #expect(try await store.status().markdown == false)
        #expect(try await store.get(memo.id)?.markdown == memo.markdown)
        #expect(!FileManager.default.fileExists(atPath: root.appending(path: "store.json.storage.json").path))
    }

    @Test func plainFilesKeepIdentityWhenRenamedAndAreNotRewrittenOnRead() async throws {
        let (store, root) = try fixture()
        defer { try? FileManager.default.removeItem(at: root) }
        let folder = try await store.convert(toMarkdown: true, parent: root).location
        let path = folder.appending(path: "plain.md")
        let original = Data("---\ntitle: External\ncustom: [a, b]\n---\n# Plain\r\nno trailing newline".utf8)
        try original.write(to: path)
        let memo = try #require(await store.list(matching: nil).first)
        #expect(try Data(contentsOf: path) == original)
        let renamed = folder.appending(path: "renamed.md")
        try FileManager.default.moveItem(at: path, to: renamed)
        #expect(try await store.list(matching: nil).first?.id == memo.id)
        _ = try await store.setFavorite(memo.id, true)
        #expect(try await store.get(memo.id)?.markdown == memo.markdown)
        _ = try await store.convert(toMarkdown: false)
        #expect(try await store.get(memo.id)?.markdown == memo.markdown)
        _ = try await store.convert(toMarkdown: true, parent: root)
        #expect(try await store.get(memo.id)?.markdown == memo.markdown)
    }

    @Test func windowsLineEndingsPreserveMetadataAndForeignFrontmatter() async throws {
        let (store, root) = try fixture()
        defer { try? FileManager.default.removeItem(at: root) }
        let original = "---\r\ncustom: kept\r\n---\r\n# Windows\r\n"
        let memo = try await store.create(markdown: original)
        _ = try await store.setFavorite(memo.id, true)
        let folder = try await store.convert(toMarkdown: true, parent: root).location
        let file = try #require(FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil).first { $0.pathExtension == "md" })
        let bytes = try Data(contentsOf: file)
        #expect(try await store.get(memo.id)?.markdown == original)
        #expect(try await store.get(memo.id)?.favorite == true)
        #expect(try Data(contentsOf: file) == bytes)
        _ = try await store.convert(toMarkdown: false)
        #expect(try await store.get(memo.id)?.markdown == original)
    }

    @Test func malformedAndDuplicateDocumentsCannotReplaceTheLibrary() async throws {
        let (store, root) = try fixture()
        defer { try? FileManager.default.removeItem(at: root) }
        let memo = try await store.create(markdown: "Keep\n")
        let folder = try await store.convert(toMarkdown: true, parent: root).location
        let duplicate = folder.appending(path: "duplicate.md")
        try MarkdownDocument.encode(memo).write(to: duplicate)
        await #expect(throws: StorageError.self) { try await store.convert(toMarkdown: false) }
        #expect(try await store.status().markdown)
        try FileManager.default.removeItem(at: duplicate)
        let malformed = folder.appending(path: "broken.md")
        try Data("---\nmemos: {broken}\n---\nKeep\n".utf8).write(to: malformed)
        await #expect(throws: (any Error).self) { try await store.convert(toMarkdown: false) }
        #expect(try await store.status().markdown)
    }

    @Test func committedMissingFolderDoesNotFallBackToOldJSON() async throws {
        let (store, root) = try fixture()
        defer { try? FileManager.default.removeItem(at: root) }
        _ = try await store.create(markdown: "Original\n")
        let folder = try await store.convert(toMarkdown: true, parent: root).location
        try FileManager.default.moveItem(at: folder, to: root.appending(path: "moved"))
        let reopened = LibraryStore(fileURL: root.appending(path: "store.json"))
        await #expect(throws: StorageError.self) { try await reopened.list(matching: nil) }
    }

    @Test func uncommittedGenerationIsIgnoredAfterRelaunch() async throws {
        let (store, root) = try fixture()
        defer { try? FileManager.default.removeItem(at: root) }
        let memo = try await store.create(markdown: "Committed\n")
        let orphan = root.appending(path: ".memos-preparing-interrupted")
        try FileManager.default.createDirectory(at: orphan, withIntermediateDirectories: true)
        try Data("Partial".utf8).write(to: orphan.appending(path: "partial.md"))
        let reopened = LibraryStore(fileURL: root.appending(path: "store.json"))
        #expect(try await reopened.list(matching: nil).map(\.id) == [memo.id])
        #expect(try await reopened.status().markdown == false)
    }

    @Test func multipleWritersPreserveAllMemos() async throws {
        let (store, root) = try fixture()
        defer { try? FileManager.default.removeItem(at: root) }
        _ = try await store.convert(toMarkdown: true, parent: root)
        try await withThrowingTaskGroup(of: Void.self) { group in
            for index in 0..<20 {
                group.addTask {
                    let writer = LibraryStore(fileURL: root.appending(path: "store.json"))
                    _ = try await writer.create(markdown: "Memo \(index)\n")
                }
            }
            try await group.waitForAll()
        }
        #expect(try await store.list(matching: nil).count == 20)
    }
}


@MainActor
@Suite struct LibraryModelTests {
    @Test func concurrentExternalEditKeepsBothVersionsInTheApp() async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: "model-library-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        let store = LibraryStore(fileURL: root.appending(path: "store.json"))
        let original = try await store.create(markdown: "Original\n")
        _ = try await store.convert(toMarkdown: true, parent: root)
        let editor = FakeEditor()
        let defaults = UserDefaults(suiteName: UUID().uuidString)!
        let model = AppModel(store: store, images: store, defaults: defaults, editor: editor)
        await model.start()
        editor.type("Typed here\n")
        let external = LibraryStore(fileURL: root.appending(path: "store.json"))
        _ = try await external.update(original.id, markdown: "Changed outside\n", expecting: original.markdown)
        model.storeChanged()
        await model.settle()
        let all = try await store.list(matching: nil)
        #expect(Set(all.map(\.markdown)) == Set(["Typed here\n", "Changed outside\n"]))
        #expect(model.current?.markdown == "Typed here\n")
        #expect(model.current?.id != original.id)
        #expect(model.textWarning != nil)
    }

    @Test func frontmatterDoesNotBecomeTheMemoTitle() {
        #expect(Memo.title(for: "---\ncustom: kept\n---\n# Actual title\n") == "Actual title")
    }
}
