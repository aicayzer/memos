import Foundation

// Folder notifications miss in-place writes by ordinary editors, so a tick reads file stamps; in Marfa the
// working copy reports changes instead.
@MainActor
final class LibraryWatcher {
    private var task: Task<Void, Never>?

    init(store: LibraryStore, onChange: @escaping @MainActor () -> Void, onError: @escaping @MainActor (String) -> Void) {
        task = Task {
            var previous: String?
            var lastError: String?
            @MainActor func report(_ error: any Error) {
                if error.localizedDescription != lastError { onError(error.localizedDescription) }
                lastError = error.localizedDescription
            }
            while !Task.isCancelled {
                do {
                    if let marfa = try await store.marfaStore() {
                        onChange()
                        lastError = nil
                        for await _ in await marfa.events() { onChange() }
                        previous = nil
                        onChange()
                    } else {
                        let revision = try await store.revision()
                        if let previous, previous != revision { onChange() }
                        previous = revision
                        lastError = nil
                    }
                } catch {
                    report(error)
                }
                do { try await Task.sleep(for: .seconds(1), tolerance: .milliseconds(250)) } catch { return }
            }
        }
    }

    deinit { task?.cancel() }
}
