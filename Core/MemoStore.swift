import Foundation

protocol MemoStore: Sendable {
    func list(matching query: String?) async throws -> [Memo]
    func get(_ id: Memo.ID) async throws -> Memo?
    func create(markdown: String) async throws -> Memo
    func update(_ id: Memo.ID, markdown: String) async throws -> Memo
    func update(_ id: Memo.ID, markdown: String, expecting baseline: String?) async throws -> Memo
    func setFavorite(_ id: Memo.ID, _ favorite: Bool) async throws -> Memo
    func delete(_ id: Memo.ID) async throws
    func trashed() async throws -> [TrashedMemo]
    func restore(_ id: Memo.ID) async throws
    func deletePermanently(_ id: Memo.ID) async throws
}

struct TrashedMemo: Identifiable, Codable, Equatable, Sendable {
    var memo: Memo
    var trashedAt: Date

    var id: Memo.ID { memo.id }
}

enum Removal: Sendable {
    case trash
    case permanent

    var confirmation: String { self == .trash ? "Move to Trash" : "Delete" }
    var explanation: String { self == .trash ? "You can restore it from the Trash." : "This memo will be deleted permanently." }

    func question(_ memoTitle: String) -> String {
        self == .trash ? "Move \u{201C}\(memoTitle)\u{201D} to Trash?" : "Delete \u{201C}\(memoTitle)\u{201D}?"
    }
}

enum MemoStoreError: LocalizedError {
    case missing(Memo.ID)
    case locked(URL, Int32)
    case unavailable(String)

    var errorDescription: String? {
        switch self {
        case .missing(let id): "There is no memo \(id.uuidString.lowercased())."
        case .locked(let url, let code): "The store could not be locked at \(url.path): \(String(cString: strerror(code)))."
        case .unavailable(let message): message
        }
    }
}

// Default for stores with no external documents (in-memory and isolated JSON).
extension MemoStore {
    func update(_ id: Memo.ID, markdown: String, expecting baseline: String?) async throws -> Memo {
        try await update(id, markdown: markdown)
    }
}
