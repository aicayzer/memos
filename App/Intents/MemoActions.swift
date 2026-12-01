import AppIntents
import AppKit
import Foundation

struct NewMemoIntent: AppIntent {
    static let title: LocalizedStringResource = "New Memo"
    static let description = IntentDescription("Makes a memo from the text given.")

    @Parameter(title: "Text", inputOptions: String.IntentInputOptions(multiline: true))
    var text: String

    static var parameterSummary: some ParameterSummary {
        Summary("New memo saying \(\.$text)")
    }

    func perform() async throws -> some IntentResult & ReturnsValue<MemoEntity> {
        let store = LibraryStore.shared
        let memo = try await store.create(markdown: text.hasSuffix("\n") ? text : text + "\n")
        return .result(value: MemoEntity(memo))
    }
}

struct AppendToMemoIntent: AppIntent {
    static let title: LocalizedStringResource = "Append to Memo"
    static let description = IntentDescription("Adds text to the end of a memo, as a paragraph of its own.")

    @Parameter(title: "Memo") var memo: MemoEntity
    @Parameter(title: "Text", inputOptions: String.IntentInputOptions(multiline: true)) var text: String

    static var parameterSummary: some ParameterSummary {
        Summary("Add \(\.$text) to \(\.$memo)")
    }

    func perform() async throws -> some IntentResult & ReturnsValue<MemoEntity> & ProvidesDialog {
        let (saved, message) = try await MemoIntents.append(text, to: memo.id, in: LibraryStore.shared)
        return .result(value: MemoEntity(saved), dialog: IntentDialog(stringLiteral: message ?? "Added to “\(saved.title)”."))
    }
}

extension MemoIntents {
    /// Adds `text` to a memo. Text that can't go into it, because the memo changed elsewhere or is gone, becomes a
    /// new memo with what the memo held, as an edit in the app does, and the message says so.
    static func append(_ text: String, to id: Memo.ID, in store: any MemoStore) async throws -> (memo: Memo, message: String?) {
        guard let found = try await store.get(id) else {
            let created = try await store.create(markdown: Memo.appending(text, to: ""))
            return (created, "Memos couldn’t find that memo, so the text is in a new memo.")
        }
        let markdown = Memo.appending(text, to: found.markdown)
        do {
            return (try await store.update(id, markdown: markdown, expecting: found.markdown), nil)
        } catch StorageError.conflict {
            let created = try await store.create(markdown: markdown)
            return (created, "“\(found.title)” changed elsewhere, so the memo with your text added is a new memo. The original is unchanged.")
        } catch MemoStoreError.missing {
            let created = try await store.create(markdown: markdown)
            return (created, "“\(found.title)” was deleted elsewhere, so the memo with your text added is a new memo.")
        }
    }
}

struct OpenMemoIntent: AppIntent {
    static let title: LocalizedStringResource = "Open Memo"
    static let description = IntentDescription("Shows a memo in the window.")
    static let openAppWhenRun = true

    @Parameter(title: "Memo") var memo: MemoEntity

    static var parameterSummary: some ParameterSummary {
        Summary("Open \(\.$memo)")
    }

    @MainActor
    func perform() async throws -> some IntentResult {
        let id = memo.id
        if let delegate = NSApp.delegate as? AppDelegate {
            await delegate.model.open(id)
        }
        return .result()
    }
}

struct SearchMemosIntent: AppIntent {
    static let title: LocalizedStringResource = "Search Memos"
    static let description = IntentDescription("Finds the memos whose title or text match.")

    @Parameter(title: "Query") var query: String

    static var parameterSummary: some ParameterSummary {
        Summary("Find memos matching \(\.$query)")
    }

    func perform() async throws -> some IntentResult & ReturnsValue<[MemoEntity]> {
        let memos = try await LibraryStore.shared.list(matching: query)
        return .result(value: memos.map(MemoEntity.init))
    }
}

struct FavoriteMemoIntent: AppIntent {
    static let title: LocalizedStringResource = "Favorite Memo"
    static let description = IntentDescription("Marks a memo as a favorite, so it sorts first.")

    @Parameter(title: "Memo") var memo: MemoEntity

    static var parameterSummary: some ParameterSummary {
        Summary("Favorite \(\.$memo)")
    }

    func perform() async throws -> some IntentResult & ReturnsValue<MemoEntity> {
        let store = LibraryStore.shared
        return .result(value: MemoEntity(try await store.setFavorite(memo.id, true)))
    }
}

struct UnfavoriteMemoIntent: AppIntent {
    static let title: LocalizedStringResource = "Unfavorite Memo"
    static let description = IntentDescription("Takes a memo off the favorites.")

    @Parameter(title: "Memo") var memo: MemoEntity

    static var parameterSummary: some ParameterSummary {
        Summary("Unfavorite \(\.$memo)")
    }

    func perform() async throws -> some IntentResult & ReturnsValue<MemoEntity> {
        let store = LibraryStore.shared
        return .result(value: MemoEntity(try await store.setFavorite(memo.id, false)))
    }
}

struct DeleteMemoIntent: AppIntent {
    static let title: LocalizedStringResource = "Delete Memo"
    static let description = IntentDescription("Moves a memo to the Trash, or deletes it permanently if memos are kept inside Memos.")

    @Parameter(title: "Memo") var memo: MemoEntity

    static var parameterSummary: some ParameterSummary {
        Summary("Delete \(\.$memo)")
    }

    func perform() async throws -> some IntentResult {
        let store = LibraryStore.shared
        let found = try await MemoIntents.memo(memo, in: store)
        // The framework has no name for deleting, so the question carries it.
        let removal = try await store.removal(of: found.id)
        try await requestConfirmation(
            dialog: IntentDialog("\(removal.question(found.title)) \(removal.explanation)")
        )
        try await store.delete(found.id)
        await ImageSweep.run(store: store, images: store)
        return .result()
    }
}

struct MemosShortcuts: AppShortcutsProvider {
    static var appShortcuts: [AppShortcut] {
        AppShortcut(
            intent: NewMemoIntent(),
            phrases: ["New memo in \(.applicationName)", "Make a \(.applicationName)"],
            shortTitle: "New Memo",
            systemImageName: "plus"
        )
        AppShortcut(
            intent: SearchMemosIntent(),
            phrases: ["Search \(.applicationName)", "Find a memo in \(.applicationName)"],
            shortTitle: "Search Memos",
            systemImageName: "magnifyingglass"
        )
        AppShortcut(
            intent: OpenMemoIntent(),
            phrases: ["Open a memo in \(.applicationName)"],
            shortTitle: "Open Memo",
            systemImageName: "doc.text"
        )
    }
}
