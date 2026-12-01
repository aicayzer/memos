import SwiftUI

/// The deleted memos, each to be restored, or destroyed where the storage can.
struct TrashSheet: View {
    @Environment(AppModel.self) private var model
    @Environment(\.dismiss) private var dismiss
    let deletes: Bool
    /// Nil until the Trash has been read.
    @State private var memos: [TrashedMemo]?
    @State private var problem: String?
    @State private var doomed: TrashedMemo?
    @State private var working = false

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Trash").font(.headline)
            // A container that stays: with nothing inside, a group takes no room and the sheet folds around its title.
            ZStack {
                if let memos, !memos.isEmpty {
                    List(memos) { row($0) }
                } else if memos != nil {
                    Text("The Trash is empty.").foregroundStyle(.secondary)
                } else if let problem {
                    ContentUnavailableView("Can’t Show the Trash", systemImage: "trash", description: Text(problem))
                } else {
                    ProgressView().controlSize(.small)
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            // Under a list that was read, such as a restore that failed.
            if let problem, memos != nil {
                Text(problem).font(.callout).foregroundStyle(.red).textSelection(.enabled)
            }
            HStack {
                if deletes {
                    Text("Memos in the Trash are deleted after \(LibraryStore.trashDays) days.")
                        .font(.callout)
                        .foregroundStyle(.secondary)
                }
                Spacer()
                Button("Done") { dismiss() }.keyboardShortcut(.defaultAction)
            }
        }
        .padding(16)
        .frame(width: 420, height: 360)
        .tint(.primary)
        // A memo deleted while the sheet is open joins the list.
        .task(id: model.storeGeneration) { await read() }
        .alert(Removal.permanent.question(doomed.map { Memo.abbreviated($0.memo.title, to: 40) } ?? ""),
               isPresented: Binding(get: { doomed != nil }, set: { if !$0 { doomed = nil } }), presenting: doomed) { entry in
            Button(Removal.permanent.confirmation, role: .destructive) {
                act(on: entry.id) { try await model.deleteFromTrash(entry.id) }
            }
            Button("Cancel", role: .cancel) {}
        } message: { _ in
            Text(Removal.permanent.explanation)
        }
    }

    private func row(_ entry: TrashedMemo) -> some View {
        HStack(spacing: 8) {
            VStack(alignment: .leading, spacing: 1) {
                Text(entry.memo.title).lineLimit(1)
                Text("Deleted \(entry.trashedAt.formatted(date: .abbreviated, time: .shortened))")
                    .font(.callout)
                    .foregroundStyle(.secondary)
            }
            Spacer()
            Button("Restore") { act(on: entry.id) { try await model.restoreFromTrash(entry.id) } }
            if deletes {
                Button("Delete Now") { doomed = entry }
            }
        }
        .disabled(working)
    }

    /// Does one thing to a memo, which then leaves the list.
    private func act(on id: Memo.ID, _ change: @escaping () async throws -> Void) {
        working = true
        problem = nil
        Task {
            defer { working = false }
            do {
                try await change()
                memos?.removeAll { $0.id == id }
            } catch {
                problem = error.localizedDescription
            }
        }
    }

    private func read() async {
        do {
            let read = try await model.trashedMemos()
            if memos == nil { problem = nil }
            memos = read
        } catch {
            if !Task.isCancelled { problem = error.localizedDescription }
        }
    }
}
