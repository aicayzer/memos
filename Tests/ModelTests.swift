import Foundation
import Marfa
import MarfaTesting
import Synchronization
import Testing
@testable import Memos

@MainActor
@Suite struct ModelTests {
    private func model(_ markdown: String...) async -> (AppModel, ChangeableStore, FakeEditor) {
        let memos = markdown.map { Memo(id: UUID(), markdown: $0, favorite: false, createdAt: .now, updatedAt: .now) }
        let store = ChangeableStore(memos)
        let defaults = UserDefaults(suiteName: "model-tests")!
        defaults.removePersistentDomain(forName: "model-tests")
        let editor = FakeEditor()
        let model = AppModel(store: store, images: FakeImageStore(), defaults: defaults, editor: editor)
        await model.start()
        return (model, store, editor)
    }

    /// A store that refuses to answer until it is back.
    private actor AwayStore: MemoStore {
        private var away: Bool
        private let memos: ChangeableStore

        init(_ memos: ChangeableStore, away: Bool) {
            self.memos = memos
            self.away = away
        }

        func set(away: Bool) { self.away = away }

        private func here() throws -> ChangeableStore {
            if away { throw MemoStoreError.unavailable("Sign in.") }
            return memos
        }

        func list(matching query: String?) async throws -> [Memo] { try await here().list(matching: query) }
        func get(_ id: Memo.ID) async throws -> Memo? { try await here().get(id) }
        func create(markdown: String) async throws -> Memo { try await here().create(markdown: markdown) }
        func update(_ id: Memo.ID, markdown: String) async throws -> Memo { try await here().update(id, markdown: markdown) }
        func setFavorite(_ id: Memo.ID, _ favorite: Bool) async throws -> Memo { try await here().setFavorite(id, favorite) }
        func delete(_ id: Memo.ID) async throws { try await here().delete(id) }
        func trashed() async throws -> [TrashedMemo] { try await here().trashed() }
        func restore(_ id: Memo.ID) async throws { try await here().restore(id) }
        func deletePermanently(_ id: Memo.ID) async throws { try await here().deletePermanently(id) }
    }

    @Test func aStoreThatCantAnswerIsToldInTheWindowAndTypedTextIsSavedOnceItCan() async throws {
        let memos = ChangeableStore([Memo(id: UUID(), markdown: "Kept", favorite: false, createdAt: .now, updatedAt: .now)])
        let store = AwayStore(memos, away: true)
        let defaults = UserDefaults(suiteName: "model-away-tests")!
        defaults.removePersistentDomain(forName: "model-away-tests")
        let editor = FakeEditor()
        var alerts = 0
        let model = AppModel(store: store, images: FakeImageStore(), defaults: defaults, editor: editor,
                             presentError: { _ in alerts += 1 })
        await model.start()
        #expect(model.current == nil)
        #expect(model.unavailable == "Sign in.")

        await store.set(away: false)
        model.storeChanged()
        await model.settle()
        #expect(model.current?.markdown == "Kept")
        #expect(model.unavailable == nil)

        await store.set(away: true)
        editor.type("Kept and typed")
        await model.settle()
        #expect(model.unavailable == "Sign in.")
        #expect(editor.text == "Kept and typed")
        #expect(alerts == 0)
        // Closing or quitting says why it can't, rather than losing the text.
        #expect(await model.flush() == false)
        #expect(alerts == 1)

        await store.set(away: false)
        model.storeChanged()
        await model.settle()
        #expect(await memos.list(matching: nil).map(\.markdown) == ["Kept and typed"])
        #expect(model.unavailable == nil)
    }

    private func awayModel(typing text: String) async throws -> (AppModel, AwayStore, ChangeableStore, FakeEditor, URL) {
        let memos = ChangeableStore([Memo(id: UUID(), markdown: "Kept", favorite: false, createdAt: .now, updatedAt: .now)])
        let store = AwayStore(memos, away: false)
        let defaults = UserDefaults(suiteName: "model-leaving-tests")!
        defaults.removePersistentDomain(forName: "model-leaving-tests")
        let editor = FakeEditor()
        let model = AppModel(store: store, images: FakeImageStore(), defaults: defaults, editor: editor, presentError: { _ in })
        await model.start()
        await store.set(away: true)
        editor.type(text)
        await model.settle()
        #expect(model.unavailable == "Sign in.")
        let folder = try temporaryFolder()
        model.recoveryFolder = folder.appending(path: "Unsaved Text")
        return (model, store, memos, editor, folder)
    }

    @Test func quittingWhileTheStoreCantTakeTextSavesItAsAFileThatIsShown() async throws {
        let (model, store, memos, _, folder) = try await awayModel(typing: "Kept and typed")
        defer { discard(folder) }
        var offers: [AppModel.Leaving] = []
        var revealed: [URL] = []
        model.offerRecovery = { leaving, _ in offers.append(leaving); return true }
        model.revealRecovered = { revealed.append($0) }
        #expect(await model.flushForLeaving(.quit))
        #expect(offers == [.quit])
        let file = try #require(revealed.first)
        #expect(file.deletingLastPathComponent().resolvingSymlinksInPath() == model.recoveryFolder.resolvingSymlinksInPath() && file.pathExtension == "md")
        #expect(try String(contentsOf: file, encoding: .utf8) == "Kept and typed")
        // The text is also still in the window, so a store that comes back takes it.
        await store.set(away: false)
        model.storeChanged()
        await model.settle()
        #expect(await memos.list(matching: nil).map(\.markdown) == ["Kept and typed"])
    }

    @Test func decliningTheFileKeepsTheAppOpenAndWritesNothing() async throws {
        let (model, _, _, editor, folder) = try await awayModel(typing: "Kept and typed")
        defer { discard(folder) }
        model.offerRecovery = { _, _ in false }
        #expect(await model.flushForLeaving(.close) == false)
        #expect(editor.text == "Kept and typed")
        #expect(!FileManager.default.fileExists(atPath: model.recoveryFolder.path))
    }

    @Test func aSaveThatFailedForAnotherReasonOffersNoFile() async throws {
        let (model, _, _, editor, folder) = try await awayModel(typing: "Kept and typed")
        defer { discard(folder) }
        // The window's text can't be read, so a file would hold only the last text the app was told of.
        editor.snapshotError = MemoEditorError.snapshotRejected(code: "composition", message: "x")
        model.offerRecovery = { _, _ in Issue.record("offered a file for text that wasn't read"); return true }
        #expect(await model.flushForLeaving(.quit) == false)
        #expect(!FileManager.default.fileExists(atPath: model.recoveryFolder.path))
    }

    /// 12:00 UTC on 1 December 2026 is already 2 December on Kiritimati (UTC+14), a zone no machine running these
    /// tests is likely to be in, so a stamp in UTC or in the machine's zone fails here.
    @Test func theSavedFileIsNamedWithTheTimeInTheZoneItIsGivenNotUTC() throws {
        let noon = try #require(ISO8601DateFormatter().date(from: "2026-12-01T12:00:00Z"))
        let kiritimati = try #require(TimeZone(identifier: "Pacific/Kiritimati"))
        #expect(AppModel.recoveryStamp(for: noon, in: kiritimati) == "2026-12-02 020000")
        #expect(AppModel.recoveryStamp(for: noon, in: try #require(TimeZone(identifier: "UTC"))) == "2026-12-01 120000")
        #expect(AppModel.recoveryStamp(for: noon, in: try #require(TimeZone(identifier: "Pacific/Pago_Pago"))) == "2026-12-01 010000")
    }

    @Test func theSavedFileUsesTheStampOfNowInTheMachinesZone() async throws {
        let (model, _, _, _, folder) = try await awayModel(typing: "Kept and typed")
        defer { discard(folder) }
        let before = AppModel.recoveryStamp(for: .now, in: .current)
        let file = try model.keepUnsavedAside()
        let after = AppModel.recoveryStamp(for: .now, in: .current)
        let stamp = String(file.lastPathComponent.prefix(17))
        #expect(stamp >= before && stamp <= after)
    }

    /// A library in Marfa whose copy stops answering after the window opened on a memo, as a copy does while it fills
    /// again or after Marfa refuses its key. Text is then typed over the memo, and the store can't take it.
    private func marfaModel(typing text: String) async throws -> (AppModel, LibraryStore, FakeEditor, URL) {
        let root = try temporaryFolder()
        let noteType = try await MarfaFixture.noteType()
        let failing = Mutex(false)
        let library = LibraryStore(fileURL: root.appending(path: "store.json"), fill: { _ in }, remove: { _, _ in }, open: { place, _, cache in
            let store = try MarfaMemoStore(copy: WorkingCopy.fake(items: [], itemTypes: [noteType]).copy, place: place, cache: cache,
                                           hasServer: true)
            // Every later opening of the copy is as unreadable as this one, so reconnecting does not heal it.
            if failing.withLock({ $0 }) { await store.setReadFailure { throw MarfaError.hydrationIncomplete(message: "still filling") } }
            await store.start()
            return store
        })
        let defaults = UserDefaults(suiteName: "model-sign-out-tests")!
        defaults.removePersistentDomain(forName: "model-sign-out-tests")
        let editor = FakeEditor()
        let model = AppModel(store: library, images: FakeImageStore(), defaults: defaults, editor: editor, presentError: { _ in })
        await model.start()
        _ = try await library.convertToMarfa(server: "https://marfa.invalid")
        model.storeChanged()
        await model.settle()
        await model.refreshStorage()
        try #require(model.current != nil)
        failing.withLock { $0 = true }
        await library.reconnectMarfa()
        _ = try await library.marfaStore()
        editor.type(text)
        await model.settle()
        _ = await model.flushOutcome(answeringUnavailable: true)
        try #require(model.hasUnsavedText)
        model.recoveryFolder = root.appending(path: "Unsaved Text")
        return (model, library, editor, root)
    }

    @Test func signingOutWithoutCopyingWhileTheStoreCantTakeTextSavesTheTextAndSignsOut() async throws {
        let (model, library, _, root) = try await marfaModel(typing: "Kept and typed")
        defer { discard(root) }
        var revealed: [URL] = []
        var ended = 0
        model.revealRecovered = { revealed.append($0) }
        model.endMarfaSignIn = { _ in ended += 1; return nil }
        let pending = try #require(await model.prepareSignOut())
        await model.signOutOfMarfa(pending, copying: false)
        let file = try #require(revealed.first)
        #expect(try String(contentsOf: file, encoding: .utf8) == "Kept and typed")
        #expect(file.deletingLastPathComponent().resolvingSymlinksInPath() == model.recoveryFolder.resolvingSymlinksInPath())
        #expect(model.settingsToast?.message.contains("in a file in Unsaved Text") == true)
        #expect(ended == 1)
        #expect(try await library.status().mode != .marfa)
    }

    @Test func aSignOutThatStopsAfterTheTextWentToAFileShowsAndNamesTheFile() async throws {
        let (model, library, _, root) = try await marfaModel(typing: "Kept and typed")
        defer { discard(root) }
        var revealed: [URL] = []
        model.revealRecovered = { revealed.append($0) }
        model.endMarfaSignIn = { _ in Issue.record("signed out although the writes were never read"); return nil }
        let read = try #require(await model.prepareSignOut())
        await model.signOutOfMarfa(PendingSignOut(prompt: read.prompt, writes: nil), copying: false)
        let file = try #require(revealed.first)
        #expect(try String(contentsOf: file, encoding: .utf8) == "Kept and typed")
        #expect(model.settingsToast?.message.contains("in a file in Unsaved Text") == true)
        #expect(try await library.status().mode == .marfa)
    }

    @Test func leavingWithAWorkingStoreOffersNothing() async throws {
        let (model, store, _, _, folder) = try await awayModel(typing: "Kept and typed")
        defer { discard(folder) }
        await store.set(away: false)
        model.offerRecovery = { _, _ in Issue.record("offered a file although the text can be saved"); return false }
        #expect(await model.flushForLeaving(.quit))
    }

    @Test func browseSelectionsAndNavigationDoNotRestoreTheOutgoingEditor() async {
        let (model, _, _) = await model("Existing memo")
        let rows = await model.browseItems("")
        #expect(!rows.isEmpty)
        #expect(rows.allSatisfy { !$0.restoresEditor })
        let destinations = model.paletteItems.filter { ["new", "duplicate", "delete", "back", "forward"].contains($0.id) }
        #expect(destinations.count == 5)
        #expect(destinations.allSatisfy { !$0.restoresEditor })
    }

    @Test func favoritingAnotherMemoDoesNotChangeTheOpenMemo() async throws {
        let (model, store, _) = await model("Open", "Other")
        let opened = try #require(model.current)
        let other = try #require(try await store.list(matching: nil).first { $0.id != opened.id })
        await model.toggleFavorite(other)
        #expect(model.current?.id == opened.id)
        #expect(model.current?.favorite == opened.favorite)
        let saved = try #require(try await store.list(matching: nil).first { $0.id == other.id })
        #expect(saved.favorite)
    }

    @Test func selectionReadsAndNewMemoComposes() async throws {
        let (model, _, editor) = await model("Existing memo")
        let existing = try #require(model.current?.id)
        let before = editor.focusCount
        await model.open(existing)
        #expect(editor.focusCount == before)
        await model.newMemo()
        #expect(model.current?.id != existing)
        #expect(editor.focusCount == before + 1)
    }

    @Test func newMemoDismissesFindAndRestoresEditing() async throws {
        let (model, _, editor) = await model("Existing memo")
        model.overlay = .find
        model.findText = "memo"
        model.showingReplacement = true
        editor.setFindInset(82)
        let previous = try #require(model.current?.id)
        let focusCount = editor.focusCount
        await model.newMemo()
        #expect(model.current?.id != previous)
        #expect(model.overlay == nil)
        #expect(model.findText.isEmpty)
        #expect(!model.showingReplacement)
        #expect(editor.findInset == 0)
        #expect(editor.focusCount == focusCount + 1)
        #expect(editor.searches.last == "")
    }

    @Test func switchingMemosDismissesFindWithoutFocusingOutgoingDocument() async throws {
        let (model, store, editor) = await model("Existing memo")
        let other = try await store.create(markdown: "Other memo")
        model.overlay = .find
        model.findText = "memo"
        let before = editor.focusCount
        await model.open(other.id)
        #expect(model.overlay == nil)
        #expect(model.current?.id == other.id)
        #expect(editor.focusCount == before)
    }

    @Test func findNavigationKeepsQueryUpdatesSeparateFromMoving() async {
        let (model, _, editor) = await model("Memo memo")
        model.overlay = .find
        model.findText = "memo"
        model.find()
        model.moveFind(-1)
        model.moveFind(1)
        #expect(editor.searchDirections == [0, -1, 1])
    }

    @Test func overlaysOwnFocusUntilDismissed() async {
        let (model, _, editor) = await model("Keep this memo")
        for overlay in [Overlay.palette, .browse, .find] {
            model.overlay = overlay
            #expect(!editor.allowsFocus)
            let before = editor.focusCount
            editor.focus()
            #expect(editor.focusCount == before)
            model.dismissOverlay()
            #expect(editor.allowsFocus)
            #expect(editor.focusCount == before + 1)
        }
    }

    @Test func paletteActionsDoNotFocusEditorBeforeTheirDestination() async {
        let (model, _, editor) = await model("Keep this memo")
        model.overlay = .palette
        let before = editor.focusCount
        model.dismissOverlay(restoringEditor: false)
        model.toggle(.browse)
        #expect(editor.focusCount == before)
        #expect(model.overlay == .browse)
        #expect(!editor.allowsFocus)
        model.overlay = nil
        #expect(editor.focusCount == before)
    }

    @Test func dismissingFindClearsTheSearch() async {
        let (model, _, editor) = await model("A memo")
        model.overlay = .find
        model.findText = "memo"
        model.find()
        model.dismissOverlay()
        #expect(editor.searches == ["memo", ""])
        #expect(model.findText.isEmpty)
    }

    @Test func replacingFindWithAnotherOverlayClearsTheSearch() async {
        let (model, _, editor) = await model("A memo")
        model.overlay = .find
        model.findText = "memo"
        model.find()
        model.overlay = .browse
        #expect(editor.searches.last == "")
        #expect(model.findText.isEmpty)
    }

    @Test func erasingTheQueryClearsTheSearch() async {
        let (model, _, editor) = await model("A memo")
        model.overlay = .find
        model.findText = "memo"
        model.find()
        model.findText = ""
        model.find()
        #expect(editor.searches == ["memo", ""])
    }

    @Test func switchingMemosWritesTheOneBeingLeft() async throws {
        let (model, store, editor) = await model("First\n", "Second\n")
        let first = try #require(model.current)
        let second = try #require(await store.list(matching: nil).first { $0.id != first.id })
        editor.type("First, edited\n")
        await model.open(second.id)
        #expect(await store.get(first.id)?.markdown == "First, edited\n")
        #expect(editor.text == "Second\n")
    }

    @Test func flushAndCopyReadEditsBeforeTheChangeMessageArrives() async throws {
        let store = ChangeableStore([])
        let memo = try await store.create(markdown: "Original\n")
        let editor = FakeEditor()
        let suite = "snapshot-tests-\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        var copied: [String] = []
        let model = AppModel(store: store, images: FakeImageStore(), defaults: defaults, editor: editor, presentError: { _ in }, copyText: { copied.append($0) })
        await model.start()
        editor.typeWithoutReporting("Fresh but unreported\n")
        await model.copyAsMarkdown()
        #expect(copied == ["Fresh but unreported\n"])
        #expect(await model.flush())
        #expect(await store.get(memo.id)?.markdown == "Fresh but unreported\n")
    }

    @Test func failedSnapshotStopsSaveSwitchAndClipboardReplacement() async throws {
        let store = ChangeableStore([])
        let first = try await store.create(markdown: "First\n")
        let second = try await store.create(markdown: "Second\n")
        let editor = FakeEditor()
        let suite = "snapshot-tests-\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        var copied: [String] = []
        var errors = 0
        let model = AppModel(store: store, images: FakeImageStore(), defaults: defaults, editor: editor, presentError: { _ in errors += 1 }, copyText: { copied.append($0) })
        await model.start()
        await model.open(first.id)
        editor.typeWithoutReporting("Unsaved\n")
        editor.snapshotError = MemoEditorError.notReady
        #expect(!(await model.flush()))
        await model.copyAsMarkdown()
        await model.open(second.id)
        #expect(model.current?.id == first.id)
        #expect(editor.text == "Unsaved\n")
        #expect(await store.get(first.id)?.markdown == "First\n")
        #expect(copied.isEmpty)
        #expect(errors == 3)
        model.overlay = .find
        model.findText = "Unsaved"
        model.showingReplacement = true
        await model.newMemo()
        #expect(model.current?.id == first.id)
        #expect(model.overlay == .find)
        #expect(model.findText == "Unsaved")
        #expect(model.showingReplacement)
        #expect(editor.text == "Unsaved\n")
    }

    @Test func quittingWritesWhatIsOnScreen() async throws {
        let (model, store, editor) = await model("A memo\n")
        let memo = try #require(model.current)
        editor.type("A memo, edited\n")
        #expect(await model.flush())
        #expect(await store.get(memo.id)?.markdown == "A memo, edited\n")
    }

    @Test func goingBackAndForwardReturnsToTheSameMemos() async throws {
        let (model, store, _) = await model("First\n")
        let first = try #require(model.current)
        let second = try await store.create(markdown: "Second\n")
        await model.open(second.id)
        #expect(model.history.canGoBack)
        await model.goBack()
        #expect(model.current?.id == first.id)
        #expect(model.history.canGoForward)
        await model.goForward()
        #expect(model.current?.id == second.id)
    }

    @Test func duplicatingOpensACopy() async throws {
        let (model, store, _) = await model("A memo\n")
        let original = try #require(model.current)
        await model.duplicate()
        #expect(model.current?.id != original.id)
        #expect(model.current?.markdown == "A memo\n")
        #expect(await store.list(matching: nil).count == 2)
    }

    @Test func favoritingKeepsTheTextBeingEdited() async throws {
        let (model, _, editor) = await model("A memo\n")
        editor.type("A memo, edited\n")
        await model.toggleFavorite()
        #expect(model.current?.favorite == true)
        #expect(model.current?.markdown == "A memo, edited\n")
    }

    @Test func deletingShowsTheMemoThatFollowed() async throws {
        let (model, store, editor) = await model("Oldest\n")
        let second = try await store.create(markdown: "Middle\n")
        _ = try await store.create(markdown: "Newest\n")
        await model.open(second.id)
        let focus = editor.focusCount
        await model.delete(second)
        #expect(editor.focusCount == focus)
        let remaining = try await store.list(matching: nil)
        #expect(remaining.count == 2)
        #expect(model.current?.markdown == "Oldest\n")
        #expect(!model.history.canGoBack)
    }

    @Test func deletingAnotherMemoLeavesTheOpenOneAndItsUnsavedText() async throws {
        let (model, store, editor) = await model("Open\n")
        let other = await store.create(markdown: "Other\n")
        let opened = try #require(model.current)
        editor.type("Open, edited\n")
        let focus = editor.focusCount
        let loads = editor.loaded.count
        await model.delete(other)
        #expect(model.current?.id == opened.id)
        #expect(model.current?.markdown == "Open, edited\n")
        #expect(editor.focusCount == focus)
        #expect(editor.loaded.count == loads)
        await model.settle()
        #expect(await store.list(matching: nil).map(\.markdown) == ["Open, edited\n"])
    }

    @Test func theTrashKeepsTheTextOnScreenAndGivesItBack() async throws {
        let (model, store, editor) = await model("Open\n")
        let opened = try #require(model.current)
        // Typed, and not yet saved.
        editor.type("Open, edited\n")
        await model.delete(opened)
        let kept = try await model.trashedMemos()
        #expect(kept.map(\.memo.markdown) == ["Open, edited\n"])
        try await model.restoreFromTrash(opened.id)
        await model.settle()
        #expect(await store.list(matching: nil).contains { $0.id == opened.id })
        #expect(try await model.trashedMemos().isEmpty)
    }

    @Test func deletingTheLastMemoLeavesAnEmptyOne() async throws {
        let (model, store, editor) = await model("Only one\n")
        let only = try #require(model.current)
        let focus = editor.focusCount
        await model.delete(only)
        #expect(editor.focusCount == focus + 1)
        #expect(model.current?.id != only.id)
        #expect(model.current?.markdown == "")
        #expect(await store.list(matching: nil).count == 1)
    }

    @Test func deletingTakesTheImagesNoOneElseRefersTo() async throws {
        let store = ChangeableStore([])
        let images = FakeImageStore()
        let png = Data([0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A, 0x01])
        let kept = try await images.save(png)
        let defaults = UserDefaults(suiteName: "model-tests")!
        defaults.removePersistentDomain(forName: "model-tests")
        let memo = try await store.create(markdown: "![](\(kept.path))\n")
        let model = AppModel(store: store, images: images, defaults: defaults, editor: FakeEditor())
        await model.start()
        #expect(await images.held.count == 1)
        await model.delete(memo)
        #expect(await images.held.isEmpty)
    }

    @Test func theFormattingBarStartsHiddenUnlessTheReaderOpenedIt() {
        let suite = "format-bar-\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        func opened() -> AppModel {
            AppModel(store: ChangeableStore([]), images: FakeImageStore(), defaults: defaults, editor: FakeEditor())
        }
        #expect(opened().formatBarHidden)
        defaults.set(false, forKey: "formatBarHidden")
        #expect(!opened().formatBarHidden)
        defaults.set(true, forKey: "formatBarHidden")
        #expect(opened().formatBarHidden)
    }

    @Test func anEditReportedForAnEarlierMemoIsDropped() async {
        let editor = EditorController(images: FakeImageStore())
        var reported: [String] = []
        editor.onChanged = { reported.append($0) }
        editor.receive(.ready)
        editor.load("First\n")
        editor.load("Second\n")
        editor.receive(.changed("late edit to the first", generation: 1))
        #expect(reported.isEmpty)
        editor.receive(.changed("an edit to the second", generation: 2))
        #expect(reported == ["an edit to the second"])
    }
}
