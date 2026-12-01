import CryptoKit
import Foundation
import Marfa
import OSLog

private let storageLog = Logger(subsystem: Bundle.main.bundleIdentifier ?? "Memos", category: "storage")

enum StorageError: LocalizedError {
    case invalid(String)
    /// The edit was kept apart, in the recovery file named when there is one.
    case conflict(URL?)
    case changedDuringConversion

    var errorDescription: String? {
        switch self {
        case .invalid(let message): message
        case .conflict(let url?): "This memo changed elsewhere. Your edit was saved separately in \(url.path). Reload the memo before editing again."
        case .conflict(nil): "This memo changed elsewhere. Your edit was saved separately. Reload the memo before editing again."
        case .changedDuringConversion: "Your memos changed during the conversion. Your storage setting has not changed. Try again once nothing else is saving them."
        }
    }
}

struct StorageStatus: Sendable {
    enum Mode: Sendable {
        case inside, markdown, marfa
    }

    var mode: Mode
    var location: URL
    var recovery: URL?
    var marfa: MarfaPlace?
    /// A Marfa library the memos were moved back from, whose working copy is still on this Mac.
    var retiredMarfa: MarfaPlace?

    var markdown: Bool { mode == .markdown }
}

/// What a move into Marfa did: the storage now, each memo that took a new ID, old to new, and how many memos
/// Marfa had changed after this Mac had, where this Mac's text became a separate memo.
struct MarfaMove: Sendable {
    var status: StorageStatus
    var remapped: [Memo.ID: Memo.ID]
    var keptApart: Int
}

/// Every operation rereads the committed location under one process-shared lock. Conversion builds an
/// independent generation, then commits one pointer; a crash cannot expose a partially converted store.
actor LibraryStore: MemoStore, ImageStore {
    /// The server a Marfa library is reached through, or nil to keep it on this Mac until a sign-in.
    typealias Connector = @Sendable (MarfaPlace) async throws -> Server?
    /// Fills a new working copy from the server before memos are moved in. Tests stand in for the server here.
    typealias Filler = @Sendable (MarfaMemoStore) async throws -> Void
    /// Fills the working copy again for another tier. Tests stand in for the server here.
    typealias Refiller = @Sendable (MarfaMemoStore, MarfaPlace.Tier) async throws -> Void
    /// Removes a working copy, losing exactly the unsent writes confirmed. Tests run other work during it here.
    typealias Remover = @Sendable (URL, UnsentWrites) async throws -> Void
    /// Opens the Marfa store over its working copy. Tests stand in for the copy here.
    typealias Opener = @Sendable (MarfaPlace, Server?, URL) async throws -> MarfaMemoStore
    /// Moves a deleted Markdown file to the Trash and says where it went. Tests stand in so they don't fill it.
    typealias Trasher = @Sendable (URL) throws -> URL?

    let originalFile: URL
    private let useSecurityScope: Bool
    private let connect: Connector
    private let fill: Filler
    private let refill: Refiller
    private let removeCopy: Remover
    private let openStore: Opener
    private let trash: Trasher
    private let now: @Sendable () -> Date
    private var purgedAtOpen = false
    /// How long the library kept inside Memos keeps a deleted memo.
    static let trashDays = 30
    // Beside the library the app started with rather than a generation, so a change of storage leaves the Trash
    // where it was, with its own copies of the images its memos show.
    private var trashFile: URL { originalFile.appendingPathExtension("trash.json") }
    private var trashImages: URL { originalFile.appendingPathExtension("trash-images") }
    private var root: URL { originalFile.deletingLastPathComponent() }
    private var manifestURL: URL { originalFile.appendingPathExtension("storage.json") }
    private var marfaCache: URL { root.appending(path: "marfa-cache") }
    private var observed: [Memo.ID: String] = [:]
    private var scope: URL?
    private var scopeData: Data?
    private var marfa: MarfaMemoStore?
    private var opening: Task<MarfaMemoStore, Error>?
    /// Set while signing out of Marfa without copying, until the manifest no longer names the copy being removed.
    private var leaving = false
    /// Set while another place for the memos is being filled, so a second change waits for the first.
    private var placing = false
    /// Memos a move out of Marfa recreated from lost text, old ID to new, until the app takes them.
    private var recreated: [Memo.ID: Memo.ID] = [:]
    /// Some volumes keep coarse timestamps, so two writes in one tick can leave a file looking unchanged. A
    /// snapshot is trusted only when every file in it last changed at least this long before it was taken.
    private let settleTime: Duration
    private var settled: (snapshot: Snapshot, revision: String)?
    /// Full reads of the library for a revision, so a test can show that an unchanged library is not reread.
    private(set) var contentReads = 0

    private struct Location: Codable, Equatable {
        var markdown: Bool
        var path: String
        var bookmark: Data?
        var generation: UUID
        var recovery: String?
        var marfa: MarfaPlace?
        var retiredMarfa: MarfaPlace?
    }

    private struct IndexedFile: Codable, Equatable {
        var id: UUID
        var resource: UInt64
        var createdAt: Date
    }

    private struct Entry {
        var memo: Memo
        var url: URL
        var bytes: Data
    }

    /// A file a revision covers, as the file system describes it without reading the file. A write changes
    /// the status-change time, which no ordinary editor can set back; a replacement changes the file number.
    private struct FileStamp: Equatable {
        var name: String
        var device: Int32
        var file: UInt64
        var size: Int64
        var modified: Int64
        var changed: Int64
    }

    private struct Snapshot: Equatable {
        var path: String
        var files: [FileStamp]
        var taken: Int64

        static func == (lhs: Snapshot, rhs: Snapshot) -> Bool { lhs.path == rhs.path && lhs.files == rhs.files }
    }

    init(fileURL: URL, useSecurityScope: Bool = true, settleTime: Duration = .seconds(3), connect: @escaping Connector = { _ in nil },
         fill: @escaping Filler = { try await $0.fill() },
         refill: @escaping Refiller = { try await $0.refill(tier: $1) },
         remove: @escaping Remover = { try await WorkingCopy.remove(store: $0, confirming: $1) },
         open: @escaping Opener = { try await MarfaMemoStore.open(place: $0, server: $1, cache: $2) },
         trash: @escaping Trasher = { try LibraryStore.moveToTrash($0) },
         now: @escaping @Sendable () -> Date = { .now }) {
        originalFile = fileURL
        self.useSecurityScope = useSecurityScope
        self.settleTime = settleTime
        self.connect = connect
        self.fill = fill
        self.refill = refill
        removeCopy = remove
        openStore = open
        self.trash = trash
        self.now = now
    }

    static func moveToTrash(_ url: URL) throws -> URL? {
        var trashed: NSURL?
        try FileManager.default.trashItem(at: url, resultingItemURL: &trashed)
        return trashed as URL?
    }

    deinit { scope?.stopAccessingSecurityScopedResource() }

    static func inApplicationSupport(connect: @escaping Connector = { _ in nil }) throws -> LibraryStore {
        if let path = ProcessInfo.processInfo.environment["MEMOS_STORE"], !path.isEmpty {
            return LibraryStore(fileURL: URL(fileURLWithPath: path), connect: connect)
        }
        let directory = try FileManager.default.url(for: .applicationSupportDirectory, in: .userDomainMask, appropriateFor: nil, create: true)
        return LibraryStore(fileURL: directory.appending(path: "store.json"), connect: connect)
    }

    func status() throws -> StorageStatus {
        try locked {
            let location = try committed()
            return statusOf(location.marfa == nil ? try active() : location)
        }
    }

    func storedStatus() throws -> StorageStatus {
        try locked { statusOf(try JSONDecoder().decode(Location.self, from: Data(contentsOf: manifestURL))) }
    }

    // MARK: Marfa

    /// The Marfa store while the memos are in Marfa, opened on first use with the connector's server. A sign-in
    /// the connector can't read opens the copy offline and shows why, so the library keeps working.
    func marfaStore() async throws -> MarfaMemoStore? {
        guard !leaving else { throw StorageError.invalid("Memos is signing out of Marfa. Try again when it finishes.") }
        guard let place = try locked({ try committed() }).marfa else {
            if let marfa {
                // Another process moved the memos out of Marfa.
                self.marfa = nil
                await marfa.close()
            }
            return nil
        }
        if let marfa, marfa.place == place { return marfa }
        if let opening { return try await opening.value }
        let (connect, open, cache, stale) = (connect, openStore, marfaCache, marfa)
        let task = Task<MarfaMemoStore, Error> {
            await stale?.close()
            let server: Server?
            let problem: String?
            do { (server, problem) = (try await connect(place), nil) }
            catch { (server, problem) = (nil, error.localizedDescription) }
            let store = try await open(place, server, cache)
            if let problem { await store.report(problem) }
            await store.start()
            return store
        }
        opening = task
        defer { opening = nil }
        let store = try await task.value
        guard !leaving else {
            await store.close()
            throw StorageError.invalid("Memos is signing out of Marfa. Try again when it finishes.")
        }
        marfa = store
        return store
    }

    func notSent(_ id: Memo.ID) async -> String? {
        guard let store = try? await marfaStore() else { return nil }
        return await store.notSent(id)
    }

    func marfaStatus() async -> MarfaStatus? {
        guard let store = try? await marfaStore() else { return nil }
        return await store.status()
    }

    /// Closes the copy so the next use opens it again with whatever sign-in the connector now finds.
    func reconnectMarfa() async {
        if let opening { _ = try? await opening.value }
        guard let store = marfa else { return }
        marfa = nil
        recreated.merge(await store.takeRecreated()) { $1 }
        await store.close()
    }

    /// Opens the copy with the new sign-in, which sends the writes that waited for it.
    func signedIn() async {
        await reconnectMarfa()
        _ = try? await marfaStore()
    }

    /// Lets go of the refused or held changes to tags and images that Settings has shown.
    func letGoOfShownMarfaChanges(_ ids: Set<String>) async {
        guard let store = try? await marfaStore() else { return }
        await store.letGoOfShown(ids)
    }

    /// Sets the tags new memos get. Memos already there keep theirs. The tags are validated as when moving in.
    func setNewMemoTags(_ tags: [String]) throws -> StorageStatus {
        try MarfaPlace.check(tags: tags)
        return try locked {
            var location = try committed()
            guard let old = location.marfa else { throw Self.notInMarfa }
            var place = old
            place.tags = tags
            location.marfa = place
            try JSONEncoder().encode(location).write(to: manifestURL, options: .atomic)
            if let marfa, marfa.place == old { marfa.adopt(place) }
            return statusOf(location)
        }
    }

    /// Chooses whether the memos shown, and new ones, are the Library's or the Feed's. Nothing moves in Marfa: the
    /// copy is filled again for the other tier with the hydration it was made with, which keeps every queued write,
    /// so a memo with text still on its way stays in the queue and reaches Marfa where it is. Only then do the
    /// manifest and the store take the new place, together. Where the copy can't be filled, nothing changes, and a
    /// fill that fails partway is filled for the place again. Choosing the place the memos are already in fills a copy
    /// left holding another.
    func setPlace(_ tier: MarfaPlace.Tier) async throws -> StorageStatus {
        guard !placing else { throw StorageError.invalid("Memos is already changing where memos are kept. Try again when it finishes.") }
        placing = true
        defer { placing = false }
        guard let store = try await marfaStore() else { throw Self.notInMarfa }
        let old = store.place
        guard try locked({ try committed() }).marfa == old else { throw StorageError.changedDuringConversion }
        guard old.tier != tier else {
            try await store.repair()
            return try status()
        }
        do {
            try await refill(store, tier)
        } catch {
            await store.restore()
            throw error
        }
        let status: StorageStatus
        do {
            status = try locked {
                var location = try committed()
                // Tags may have changed meanwhile, and stay as they now are.
                guard var place = location.marfa, place.store == old.store, place.tier == old.tier else {
                    throw StorageError.changedDuringConversion
                }
                place.tier = tier
                location.marfa = place
                try JSONEncoder().encode(location).write(to: manifestURL, options: .atomic)
                store.adopt(place)
                return statusOf(location)
            }
        } catch {
            // The copy was filled for the new tier but the place didn't change, so put it back.
            do { try await refill(store, old.tier) } catch { await store.restore() }
            throw error
        }
        await store.placeChanged()
        return status
    }

    private static let notInMarfa = StorageError.invalid("Your memos aren't in Marfa.")

    /// Memos recreated from text Marfa didn't keep, because they were deleted there, old ID to new, so the app
    /// can follow them. Each is told once.
    func takeRecreated() async -> [Memo.ID: Memo.ID] {
        var moved = recreated
        recreated.removeAll()
        if let marfa { moved.merge(await marfa.takeRecreated()) { $1 } }
        return moved
    }

    /// The writes of the current Marfa library that its server has not taken. They are read under the copy's
    /// writer lock, so the open copy is closed first; the next use opens it again.
    func marfaUnsent() async throws -> UnsentWrites? {
        guard let place = try locked({ try committed() }).marfa else { return nil }
        await reconnectMarfa()
        return try await WorkingCopy.unsentWrites(in: URL(fileURLWithPath: place.store))
    }

    /// Stops keeping memos in Marfa without copying them to this Mac: removes the working copy, losing exactly the
    /// unsent writes the person agreed to, and starts an empty library inside Memos. The memos in Marfa stay, and
    /// the storage from before the move stays the recovery copy. To keep a copy instead, convert out of Marfa first,
    /// then forget the retired copy.
    func leaveMarfa(confirming unsent: UnsentWrites) async throws -> StorageStatus {
        let location = try locked { try committed() }
        guard let place = location.marfa else { return try status() }
        // The retired library's unsent writes would have no library left to be seen from.
        guard location.retiredMarfa == nil else { throw Self.earlierLibraryFirst }
        leaving = true
        defer { leaving = false }
        await reconnectMarfa()
        let url = URL(fileURLWithPath: place.store)
        guard try await WorkingCopy.unsentWrites(in: url) == unsent else {
            throw StorageError.invalid("Memos has changes for Marfa you haven't seen yet, so it didn't sign out. Sign out again to see them.")
        }
        let status = try locked {
            let current = try committed()
            guard current.marfa == place else { throw StorageError.changedDuringConversion }
            guard current.retiredMarfa == nil else { throw Self.earlierLibraryFirst }
            return try writeGeneration([], images: [], read: { _ in Data() }, toMarkdown: false, parent: nil, bookmark: nil,
                                       recovery: current.recovery, retiredMarfa: nil) {}
        }
        // Nothing opens the copy now, so writes from here on go to the new library.
        leaving = false
        do {
            try await removeCopy(url, unsent)
        } catch {
            // Another process wrote the copy since the check. It stays as the retired library, so what it holds can
            // be seen before it is given up.
            return try locked {
                var location = try committed()
                guard location.retiredMarfa == nil else {
                    throw StorageError.invalid("Memos signed out of Marfa but couldn't remove its copy, which stays on this Mac: \(error.localizedDescription)")
                }
                location.retiredMarfa = place
                try JSONEncoder().encode(location).write(to: manifestURL, options: .atomic)
                return statusOf(location)
            }
        }
        try? FileManager.default.removeItem(at: url.deletingLastPathComponent())
        if let location = try? locked({ try committed() }), location.marfa == nil, location.retiredMarfa == nil {
            try? FileManager.default.removeItem(at: marfaCache)
        }
        return status
    }

    private static let earlierLibraryFirst = StorageError.invalid(
        "Sign out of your earlier Marfa library in Settings first, so its changes that weren't sent can be seen. Nothing has changed.")

    /// Moves every memo into a new working copy of a person's Marfa, filled from the server first, then reads
    /// them back and compares them, images included, before switching. A memo Marfa holds is reconciled by
    /// `TextRule`; every other memo gets a new ID; items already there stay and show as memos. The current files
    /// stay as the recovery copy. `progress` is told how many memos are in so far, out of how many.
    func convertToMarfa(server: String, tier: MarfaPlace.Tier = MarfaPlace.defaultTier,
                        tags: [String] = MarfaPlace.defaultTags,
                        progress: (@Sendable (_ done: Int, _ total: Int) -> Void)? = nil) async throws -> MarfaMove {
        try MarfaPlace.check(tags: tags)
        let (source, sourceEntries, fingerprint, images) = try locked {
            guard try committed().marfa == nil else { throw StorageError.invalid("Your memos are already in Marfa.") }
            let source = try active()
            let sourceEntries = try entries(at: source)
            var images: [String: Data] = [:]
            for memo in sourceEntries.map(\.memo) {
                for path in ImageReference.references(in: memo.markdown) where images[path] == nil {
                    guard let data = try? Data(contentsOf: directory(source).appending(path: path)) else {
                        throw StorageError.invalid("An image in “\(memo.title)” is missing, so the memos can't be moved. Nothing has changed.")
                    }
                    images[path] = data
                }
            }
            return (source, sourceEntries, try fingerprints(source, from: sourceEntries), images)
        }
        if let retired = source.retiredMarfa {
            let unsent: UnsentWrites
            do { unsent = try await WorkingCopy.unsentWrites(in: URL(fileURLWithPath: retired.store)) } catch {
                throw StorageError.invalid("Memos couldn't read your earlier Marfa library, so it can't tell whether it holds changes that weren't sent. Nothing has changed. \(error.localizedDescription)")
            }
            guard unsent.writes.isEmpty else {
                throw StorageError.invalid("Memos still has changes from your earlier Marfa library that weren't sent. Sign out of Marfa in Settings first.")
            }
        }
        let bases = await Self.bodies(in: source.retiredMarfa, server: server, of: sourceEntries.map(\.memo.id))
        let generation = UUID()
        let folder = root.appending(path: "marfa").appending(path: String(generation.uuidString.lowercased().prefix(8)))
        let place = MarfaPlace(server: server, tier: tier, tags: tags, store: folder.appending(path: "memos.marfa").path)
        let store: MarfaMemoStore
        do { store = try await openStore(place, try await connect(place), marfaCache) }
        catch {
            try? FileManager.default.removeItem(at: folder)
            throw error
        }
        do {
            try await fill(store)
            for (path, data) in images { try await store.keep(data, at: path) }
            // Oldest first, so the order by last change survives every memo being written now.
            let ordered = sourceEntries.map(\.memo).sorted { ($0.updatedAt, $0.createdAt, $0.id.uuidString) < ($1.updatedAt, $1.createdAt, $1.id.uuidString) }
            var brought: [(memo: Memo, as: MarfaMemoStore.Brought)] = []
            progress?(0, ordered.count)
            for memo in ordered {
                brought.append((memo, try await store.bring(memo, base: bases[memo.id])))
                progress?(brought.count, ordered.count)
            }
            // Memos only in Marfa stay and show alongside, so only this Mac's memos are compared.
            for (memo, outcome) in brought {
                let matches: Bool
                switch outcome {
                case .created(let id):
                    matches = try await store.get(id).map { Self.isCopy($0, of: memo) } ?? false
                case .updated:
                    matches = try await store.get(memo.id).map { $0.markdown == memo.markdown && $0.favorite == memo.favorite } ?? false
                case .keptMarfa:
                    matches = try await store.get(memo.id) != nil
                case .keptBoth(let id):
                    let separate = try await store.get(id).map { Self.isCopy($0, of: memo) } ?? false
                    matches = try await store.get(memo.id) != nil && separate
                }
                guard matches else { throw StorageError.invalid("“\(memo.title)” didn't match in Marfa. Storage has not changed.") }
            }
            for (path, data) in images {
                guard await store.holdsImage(path), try await store.imageBytes(path, title: path) == data else {
                    throw StorageError.invalid("An image didn't match in Marfa. Storage has not changed.")
                }
            }
            let status = try locked {
                let current = try committed()
                guard current.generation == source.generation, current.marfa == nil, try fingerprints(source) == fingerprint else {
                    throw StorageError.changedDuringConversion
                }
                let location = Location(markdown: false, path: place.store, generation: generation, recovery: source.path,
                                        marfa: place, retiredMarfa: source.retiredMarfa)
                try JSONEncoder().encode(location).write(to: manifestURL, options: .atomic)
                observed.removeAll()
                settled = nil
                return statusOf(location)
            }
            await marfa?.close()
            marfa = store
            await store.start()
            await store.requestDrain()
            if let retired = source.retiredMarfa { try? await forget(retired) }
            var remapped: [Memo.ID: Memo.ID] = [:]
            var keptApart = 0
            for (memo, outcome) in brought {
                if case .created(let id) = outcome { remapped[memo.id] = id }
                if case .keptBoth = outcome { keptApart += 1 }
            }
            return MarfaMove(status: status, remapped: remapped, keptApart: keptApart)
        } catch {
            await store.close()
            let url = URL(fileURLWithPath: place.store)
            if let unsent = try? await WorkingCopy.unsentWrites(in: url) { try? await WorkingCopy.remove(store: url, confirming: unsent) }
            try? FileManager.default.removeItem(at: folder)
            // The images were copied into the cache for this move; only a Marfa library would still use them.
            if let location = try? locked({ try committed() }), location.marfa == nil, location.retiredMarfa == nil {
                try? FileManager.default.removeItem(at: marfaCache)
            }
            throw error
        }
    }

    private static func isCopy(_ copy: Memo, of memo: Memo) -> Bool {
        copy.markdown == memo.markdown && copy.favorite == memo.favorite && copy.createdAt == milliseconds(memo.createdAt)
    }

    /// The bodies the retired working copy holds for these memos: what Marfa had when the memos last left it,
    /// before any change made on this Mac since. Empty when that copy is gone or was another server's.
    private static func bodies(in retired: MarfaPlace?, server: String, of ids: [Memo.ID]) async -> [Memo.ID: String] {
        guard let retired, retired.server == server, let copy = try? await WorkingCopy.openReader(store: URL(fileURLWithPath: retired.store))
        else { return [:] }
        var bodies: [Memo.ID: String] = [:]
        for id in ids where id.isVersion7 {
            if let item = try? await copy.items.get(id.marfaID), let body = item.properties["body"]?.string { bodies[id] = body }
        }
        await copy.close()
        return bodies
    }

    /// The writes of the Marfa library the memos were moved back from that its server has not taken.
    func retiredMarfaUnsent() async throws -> UnsentWrites? {
        guard let retired = try locked({ try committed() }).retiredMarfa else { return nil }
        return try await WorkingCopy.unsentWrites(in: URL(fileURLWithPath: retired.store))
    }

    /// Removes the retired working copy, losing exactly the unsent writes the person agreed to. The memos those
    /// edits changed still hold the text on this Mac.
    func forgetRetiredMarfa(confirming unsent: UnsentWrites) async throws {
        guard let retired = try locked({ try committed() }).retiredMarfa else { return }
        let url = URL(fileURLWithPath: retired.store)
        try await removeCopy(url, unsent)
        try? FileManager.default.removeItem(at: url.deletingLastPathComponent())
        try locked {
            var location = try committed()
            guard location.retiredMarfa == retired else { return }
            location.retiredMarfa = nil
            if location.recovery == retired.store { location.recovery = nil }
            try JSONEncoder().encode(location).write(to: manifestURL, options: .atomic)
            // The images came from Marfa, and every library now has its own copy of those it uses.
            if location.marfa == nil { try? FileManager.default.removeItem(at: marfaCache) }
        }
    }

    private func forget(_ retired: MarfaPlace) async throws {
        let url = URL(fileURLWithPath: retired.store)
        try await WorkingCopy.remove(store: url, confirming: try await WorkingCopy.unsentWrites(in: url))
        try? FileManager.default.removeItem(at: url.deletingLastPathComponent())
        try locked {
            var location = try committed()
            location.retiredMarfa = nil
            try JSONEncoder().encode(location).write(to: manifestURL, options: .atomic)
        }
    }

    // MARK: Folders

    /// How many memos a folder Memos made holds, refusing one that is not a Memos library. Only reads: the
    /// folder may share its library's index with the current one, as a copy of it does.
    func folderMemoCount(_ folder: URL) throws -> Int {
        try locked { try library(in: folder, recordingIndex: false).count }
    }

    /// Uses a Markdown folder Memos made as the library, converting nothing. The current library stays as
    /// the recovery copy, unless the folder is the current library, chosen again to restore access or moved
    /// elsewhere, so no longer where it was.
    func useFolder(_ folder: URL) throws -> StorageStatus {
        try locked {
            let current = try committed()
            guard current.marfa == nil else { throw StorageError.invalid("Move your memos back to this Mac before choosing a folder.") }
            let same = folder.standardizedFileURL.path == URL(fileURLWithPath: current.path).standardizedFileURL.path
            let (generation, _) = try library(in: folder)
            var location: Location
            if current.markdown, current.generation == generation, same || !FileManager.default.fileExists(atPath: current.path) {
                location = current
                location.path = folder.path
            } else {
                let previous = FileManager.default.fileExists(atPath: current.path) ? current.path : current.recovery
                location = Location(markdown: true, path: folder.path, generation: generation, recovery: previous,
                                    retiredMarfa: current.retiredMarfa)
            }
            location.bookmark = useSecurityScope ? try folder.bookmarkData(options: .withSecurityScope, includingResourceValuesForKeys: nil, relativeTo: nil) : nil
            try JSONEncoder().encode(location).write(to: manifestURL, options: .atomic)
            scopeData = nil
            settled = nil
            observed.removeAll()
            return statusOf(location)
        }
    }

    private func library(in folder: URL, recordingIndex: Bool = true) throws -> (generation: UUID, count: Int) {
        guard let marker = try? String(contentsOf: folder.appending(path: ".memos-library"), encoding: .utf8),
              let generation = UUID(uuidString: marker.trimmingCharacters(in: .whitespacesAndNewlines)) else {
            throw StorageError.invalid("This folder wasn't made by Memos. Choose a folder Memos made for your Markdown files.")
        }
        let location = Location(markdown: true, path: folder.path, generation: generation)
        return (generation, try entries(at: location, recordingIndex: recordingIndex).count)
    }

    // MARK: Memos

    /// Changes whenever a memo or an image changes, in this process or any other. The watcher asks every
    /// second, so the files are read and hashed only when their stamps have moved since the last answer.
    func revision() throws -> String {
        try locked {
            if let place = try committed().marfa { return "marfa:" + place.store }
            let location = try active()
            let snapshot = snapshot(location)
            if let snapshot, let settled, settled.snapshot == snapshot { return settled.revision }
            settled = nil
            contentReads += 1
            let revision = location.path + (try fingerprints(location)).sorted { $0.key < $1.key }.map { $0.key + $0.value }.joined()
            if let snapshot, isSettled(snapshot) { settled = (snapshot, revision) }
            return revision
        }
    }

    func list(matching query: String?) async throws -> [Memo] {
        purgeAtOpen()
        if let marfa = try await marfaStore() { return try await marfa.list(matching: query) }
        return try locked {
            let needle = query?.trimmingCharacters(in: .whitespaces) ?? ""
            return try entries(at: active()).map(\.memo)
                .filter { needle.isEmpty || $0.markdown.localizedCaseInsensitiveContains(needle) }
                .sorted(by: Memo.listOrder)
        }
    }

    func get(_ id: Memo.ID) async throws -> Memo? {
        if let marfa = try await marfaStore() { return try await marfa.get(id) }
        return try locked {
            let entry = try entries(at: active()).first { $0.memo.id == id }
            if let entry { observed[id] = entry.memo.markdown }
            return entry?.memo
        }
    }

    func create(markdown: String) async throws -> Memo {
        if let marfa = try await marfaStore() { return try await marfa.create(markdown: markdown) }
        return try locked {
            let location = try active()
            let now = Self.milliseconds(.now)
            let memo = Memo(id: .memoID(at: now), markdown: markdown, favorite: false, createdAt: now, updatedAt: now)
            try insert(memo, at: location)
            observed[memo.id] = markdown
            return memo
        }
    }

    func update(_ id: Memo.ID, markdown: String) async throws -> Memo {
        if let marfa = try await marfaStore() { return try await marfa.update(id, markdown: markdown) }
        return try await update(id, markdown: markdown, expecting: observed[id])
    }

    func update(_ id: Memo.ID, markdown: String, expecting baseline: String?) async throws -> Memo {
        if let marfa = try await marfaStore() { return try await marfa.update(id, markdown: markdown, expecting: baseline) }
        return try locked {
            let location = try active()
            let all = try entries(at: location)
            // The caller keeps the text as a memo of its own on either error, as the rule's keepApart says.
            guard let entry = all.first(where: { $0.memo.id == id }) else { throw MemoStoreError.missing(id) }
            switch TextRule.decide(here: markdown, there: entry.memo.markdown, base: baseline) {
            case .keepApart: throw StorageError.conflict(try recover(markdown))
            case .nothing:
                if entry.memo.markdown == markdown { observed[id] = markdown }
                return entry.memo
            case .write: break
            }
            var memo = entry.memo
            memo.markdown = markdown
            memo.updatedAt = Self.milliseconds(.now)
            try replace(entry, with: memo, in: all, at: location)
            observed[id] = markdown
            return memo
        }
    }

    func setFavorite(_ id: Memo.ID, _ favorite: Bool) async throws -> Memo {
        if let marfa = try await marfaStore() { return try await marfa.setFavorite(id, favorite) }
        return try locked {
            let location = try active()
            let all = try entries(at: location)
            guard let entry = all.first(where: { $0.memo.id == id }) else { throw MemoStoreError.missing(id) }
            var memo = entry.memo
            memo.favorite = favorite
            try replace(entry, with: memo, in: all, at: location)
            return memo
        }
    }

    /// Where deleting `id` would put it. A memo Marfa refused to create is only in the queue, so it has no Trash.
    func removal(of id: Memo.ID) async throws -> Removal {
        if let marfa = try await marfaStore() { return try await marfa.isOnlyHere(id) ? .permanent : .trash }
        return .trash
    }

    func delete(_ id: Memo.ID) async throws {
        if let marfa = try await marfaStore() { return try await marfa.delete(id) }
        try locked {
            let location = try active()
            let all = try entries(at: location)
            guard let entry = all.first(where: { $0.memo.id == id }) else { return }
            if location.markdown {
                try coordinated(entry.url) {
                    guard try Data(contentsOf: entry.url) == entry.bytes else { throw StorageError.changedDuringConversion }
                    _ = try recover(entry.memo.markdown)
                    _ = try trash(entry.url)
                }
            } else {
                // Into the Trash first, so a stop between the two writes leaves the memo in both, never in neither.
                var kept = try trashEntries().filter { $0.id != id }
                try copyImages(of: entry.memo.markdown, from: directory(location), to: trashImages)
                kept.append(TrashedMemo(memo: entry.memo, trashedAt: Self.milliseconds(now())))
                try writeTrash(kept)
                try MemoFile.encode(all.filter { $0.memo.id != id }.map(\.memo)).write(to: URL(fileURLWithPath: location.path), options: .atomic)
            }
            observed[id] = nil
        }
    }

    // MARK: Trash

    func trashed() async throws -> [TrashedMemo] {
        if let marfa = try await marfaStore() { return try await marfa.trashed() }
        return try locked {
            let location = try active()
            guard !location.markdown else { return [] }
            let memos = try entries(at: location).map(\.memo)
            return try trashEntries().filter { !memos.contains($0.memo) }.sorted { $0.trashedAt > $1.trashedAt }
        }
    }

    func restore(_ id: Memo.ID) async throws {
        if let marfa = try await marfaStore() { return try await marfa.restore(id) }
        try locked {
            let location = try active()
            var kept = try trashEntries()
            guard !location.markdown, let entry = kept.first(where: { $0.id == id }) else { throw MemoStoreError.missing(id) }
            try copyImages(of: entry.memo.markdown, from: trashImages, to: directory(location))
            let memos = try entries(at: location).map(\.memo)
            if !memos.contains(entry.memo) {
                var memo = entry.memo
                // A different memo under the same ID is never written over.
                if memos.contains(where: { $0.id == id }) {
                    memo = Memo(id: .memoID(), markdown: memo.markdown, favorite: memo.favorite,
                                createdAt: memo.createdAt, updatedAt: memo.updatedAt)
                }
                try insert(memo, at: location)
            }
            kept.removeAll { $0.id == id }
            try writeTrash(kept)
        }
    }

    func deletePermanently(_ id: Memo.ID) async throws {
        if let marfa = try await marfaStore() { return try await marfa.deletePermanently(id) }
        try locked { try writeTrash(try trashEntries().filter { $0.id != id }) }
    }

    /// Drops what has been in the Trash too long, once each time the store is opened. A Trash that can't be read
    /// never stops the library.
    private func purgeAtOpen() {
        guard !purgedAtOpen else { return }
        purgedAtOpen = true
        do { _ = try locked { try trashEntries() } }
        catch { storageLog.error("trash: \(error.localizedDescription, privacy: .public)") }
    }

    /// What the Trash keeps, dropping what has been there too long. Runs under the lock.
    private func trashEntries() throws -> [TrashedMemo] {
        guard FileManager.default.fileExists(atPath: trashFile.path) else { return [] }
        let all = try MemoFile.decodeTrash(Data(contentsOf: trashFile))
        let cutoff = now().addingTimeInterval(-Double(Self.trashDays) * 24 * 60 * 60)
        let kept = all.filter { $0.trashedAt > cutoff }
        if kept.count != all.count { try writeTrash(kept) }
        return kept
    }

    private func writeTrash(_ kept: [TrashedMemo]) throws {
        try MemoFile.encodeTrash(kept).write(to: trashFile, options: .atomic)
        let folder = trashImages.appending(path: ImageReference.folder)
        guard FileManager.default.fileExists(atPath: folder.path) else { return }
        let used = kept.reduce(into: Set<String>()) { $0.formUnion(ImageReference.references(in: $1.memo.markdown)) }
        for name in try FileManager.default.contentsOfDirectory(atPath: folder.path)
        where !used.contains("\(ImageReference.folder)/\(name)") {
            try FileManager.default.removeItem(at: folder.appending(path: name))
        }
    }

    /// Copies the images a memo shows that `destination` doesn't have. One already missing stays missing.
    private func copyImages(of markdown: String, from source: URL, to destination: URL) throws {
        for path in ImageReference.references(in: markdown) {
            let from = source.appending(path: path), to = destination.appending(path: path)
            guard FileManager.default.fileExists(atPath: from.path), !FileManager.default.fileExists(atPath: to.path) else { continue }
            try FileManager.default.createDirectory(at: to.deletingLastPathComponent(), withIntermediateDirectories: true)
            try FileManager.default.copyItem(at: from, to: to)
        }
    }

    // MARK: Conversion between files

    /// A fresh directory is used every time. Retired files are recovery snapshots, never input to a later
    /// toggle, so notes deleted in either mode cannot come back on the next conversion. A `parent` given while
    /// the memos are already files copies them into another folder there. From Marfa, the
    /// memos come from the copy alone, so this works offline unless an image's bytes are not held or a text is on
    /// its way for a memo the copy no longer shows.
    func convert(toMarkdown enabled: Bool, parent: URL? = nil, bookmark: Data? = nil) async throws -> StorageStatus {
        if let store = try await marfaStore() {
            return try await convert(from: store, toMarkdown: enabled, parent: parent, bookmark: bookmark)
        }
        return try locked {
            let source = try active()
            if source.markdown == enabled, !enabled || parent == nil { return statusOf(source) }
            // A library inside the one it replaces would be lost with it when the previous folder is thrown away.
            if source.markdown, let parent, Self.isWithin(parent, directory(source)) {
                throw StorageError.invalid("Choose a folder outside your current Markdown folder. Nothing has changed.")
            }
            let sourceEntries = try entries(at: source)
            let fingerprint = try fingerprints(source, from: sourceEntries)
            let folder = directory(source)
            return try writeGeneration(sourceEntries.map(\.memo), images: try imagePaths(in: folder, memos: sourceEntries.map(\.memo)),
                                       read: { try Data(contentsOf: folder.appending(path: $0)) }, toMarkdown: enabled, parent: parent,
                                       bookmark: bookmark, recovery: source.path, retiredMarfa: source.retiredMarfa) {
                guard try fingerprints(source) == fingerprint else { throw StorageError.changedDuringConversion }
            }
        }
    }

    private func convert(from store: MarfaMemoStore, toMarkdown enabled: Bool, parent: URL?, bookmark: Data?) async throws -> StorageStatus {
        let place = store.place
        await store.freeze()
        recreated.merge(await store.takeRecreated()) { $1 }
        do {
            let exported = try await store.localExport()
            let memos = exported.memos
            var images: [String: Data] = [:]
            for memo in memos {
                for path in ImageReference.references(in: memo.markdown) where images[path] == nil {
                    images[path] = try await store.imageBytes(path, title: memo.title)
                }
            }
            // Text Marfa answered without keeping since the freeze would be left in the retired copy.
            if let left = try await store.textLeftBehind(exportedInstanceWrites: exported.instanceWrites) { throw left }
            let status = try locked {
                guard try committed().marfa == place else { throw StorageError.changedDuringConversion }
                return try writeGeneration(memos, images: Set(images.keys), read: { images[$0]! }, toMarkdown: enabled, parent: parent,
                                           bookmark: bookmark, recovery: place.store, retiredMarfa: place) {}
            }
            marfa = nil
            await store.close()
            return status
        } catch {
            await store.thaw()
            throw error
        }
    }

    /// Writes the memos and images as a new generation, reads it back, and commits the manifest only when
    /// everything matches and `check` passes. Runs under the lock.
    private func writeGeneration(_ memos: [Memo], images: Set<String>, read: (String) throws -> Data, toMarkdown enabled: Bool,
                                 parent: URL?, bookmark: Data?, recovery: String?, retiredMarfa: MarfaPlace?,
                                 check: () throws -> Void) throws -> StorageStatus {
        let generation = UUID()
        let base: URL
        if enabled {
            guard let parent else { throw StorageError.invalid("Choose a folder for your Markdown files.") }
            base = parent
        } else {
            base = root.appending(path: "libraries")
            try FileManager.default.createDirectory(at: base, withIntermediateDirectories: true)
        }
        let staging = base.appending(path: ".memos-preparing-\(generation.uuidString.lowercased())")
        // A folder the person chose shows its name, so it is a plain one. Libraries inside the app are never named to them.
        let destination = enabled ? Self.unusedFolder(in: base) : base.appending(path: "memos-\(generation.uuidString.lowercased().prefix(8))")
        guard !FileManager.default.fileExists(atPath: destination.path) else { throw StorageError.invalid("The destination already exists. Choose another folder.") }
        try FileManager.default.createDirectory(at: staging, withIntermediateDirectories: false)
        // Only this attempt's uncommitted staging is removed. The source and any completed generation
        // remain available even if committing the pointer fails.
        defer { if FileManager.default.fileExists(atPath: staging.path) { try? FileManager.default.removeItem(at: staging) } }
        let staged = Location(markdown: enabled, path: enabled ? staging.path : staging.appending(path: "store.json").path, bookmark: nil, generation: generation)
        if enabled {
            for memo in memos { try insert(memo, at: staged) }
        } else {
            try MemoFile.encode(memos).write(to: URL(fileURLWithPath: staged.path), options: .atomic)
        }
        if !images.isEmpty { try FileManager.default.createDirectory(at: staging.appending(path: ImageReference.folder), withIntermediateDirectories: true) }
        for path in images {
            let data = try read(path)
            let target = staging.appending(path: path)
            try data.write(to: target, options: .atomic)
            guard try Data(contentsOf: target) == data else { throw StorageError.invalid("An image could not be verified.") }
        }
        let roundTrip = try entries(at: staged).map(\.memo).sorted { $0.id.uuidString < $1.id.uuidString }
        guard roundTrip == memos.sorted(by: { $0.id.uuidString < $1.id.uuidString }) else {
            throw StorageError.invalid("The converted memos did not match the originals. Storage has not changed.")
        }
        try check()
        try Data(generation.uuidString.utf8).write(to: staging.appending(path: ".memos-library"), options: .atomic)
        try FileManager.default.moveItem(at: staging, to: destination)
        let committed = Location(markdown: enabled, path: enabled ? destination.path : destination.appending(path: "store.json").path,
                                 bookmark: enabled && bookmark != nil ? try destination.bookmarkData(options: .withSecurityScope, includingResourceValuesForKeys: nil, relativeTo: nil) : nil,
                                 generation: generation, recovery: recovery, retiredMarfa: retiredMarfa)
        try JSONEncoder().encode(committed).write(to: manifestURL, options: .atomic)
        observed.removeAll()
        settled = nil
        return statusOf(committed)
    }

    /// "Memos" in `parent`, or the first of "Memos 2", "Memos 3" and so on that nothing there has taken.
    private static func unusedFolder(in parent: URL) -> URL {
        var folder = parent.appending(path: "Memos")
        var number = 1
        // Reads the entry itself, so a link that leads nowhere also takes its name.
        while (try? FileManager.default.attributesOfItem(atPath: folder.path)) != nil {
            number += 1
            folder = parent.appending(path: "Memos \(number)")
        }
        return folder
    }

    private static func isWithin(_ url: URL, _ folder: URL) -> Bool {
        url.resolvingSymlinksInPath().standardizedFileURL.pathComponents
            .starts(with: folder.resolvingSymlinksInPath().standardizedFileURL.pathComponents)
    }

    // MARK: Images

    func save(_ data: Data) async throws -> ImageReference {
        if let marfa = try await marfaStore() { return try await marfa.save(data) }
        return try locked {
            guard let type = ImageType(sniffing: data) else { throw ImageStoreError.unsupported }
            let name = "\(Self.digest(data)).\(type.fileExtension)"
            let folder = try directory(active()).appending(path: ImageReference.folder)
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            let url = folder.appending(path: name)
            if !FileManager.default.fileExists(atPath: url.path) { try data.write(to: url, options: .atomic) }
            return ImageReference(path: "\(ImageReference.folder)/\(name)")
        }
    }

    func url(for path: String) async -> URL? {
        guard ImageReference.isOurs(path) else { return nil }
        do {
            if let marfa = try await marfaStore() { return await marfa.url(for: path) }
            return try locked { try directory(active()).appending(path: path) }
        } catch {
            storageLog.error("image location: \(error.localizedDescription, privacy: .public)")
            return nil
        }
    }

    func removeOrphans(keeping used: Set<String>) {
        // Retaining images protects unsaved edits in other processes and retired conversion snapshots.
        // Deletion needs an explicit retention policy, not a sweep based on one process's view.
    }

    // MARK: Files

    private func committed() throws -> Location {
        guard FileManager.default.fileExists(atPath: manifestURL.path) else {
            return Location(markdown: false, path: originalFile.path, generation: UUID(uuidString: "00000000-0000-0000-0000-000000000000")!)
        }
        return try JSONDecoder().decode(Location.self, from: Data(contentsOf: manifestURL))
    }

    /// The committed files library, with access to a chosen folder resolved.
    private func active() throws -> Location {
        guard FileManager.default.fileExists(atPath: manifestURL.path) else { return try committed() }
        var location = try committed()
        guard location.marfa == nil else { throw StorageError.invalid("Your memos moved to Marfa in another window. Try again.") }
        if useSecurityScope, let bookmark = location.bookmark, bookmark != scopeData {
            var stale = false
            let parent = try URL(resolvingBookmarkData: bookmark, options: [.withSecurityScope, .withoutUI], relativeTo: nil, bookmarkDataIsStale: &stale)
            let accessed = parent.startAccessingSecurityScopedResource()
            guard accessed || FileManager.default.isReadableFile(atPath: parent.path) else { throw StorageError.invalid("Access to the Markdown folder was lost. Choose it again in Storage settings.") }
            scope?.stopAccessingSecurityScopedResource()
            scope = parent
            scopeData = bookmark
            location.path = parent.path
            if stale { location.bookmark = try parent.bookmarkData(options: .withSecurityScope, includingResourceValuesForKeys: nil, relativeTo: nil) }
            try JSONEncoder().encode(location).write(to: manifestURL, options: .atomic)
        }
        // A missing committed store is an error, not an empty library that can overwrite recovery data.
        guard FileManager.default.fileExists(atPath: location.path) else { throw StorageError.invalid("The selected storage location is unavailable: \(location.path)") }
        return location
    }

    private func statusOf(_ location: Location) -> StorageStatus {
        StorageStatus(mode: location.marfa != nil ? .marfa : location.markdown ? .markdown : .inside, location: URL(fileURLWithPath: location.path),
                      recovery: location.recovery.map { URL(fileURLWithPath: $0) }, marfa: location.marfa, retiredMarfa: location.retiredMarfa)
    }

    private func directory(_ location: Location) -> URL {
        let url = URL(fileURLWithPath: location.path)
        return location.markdown ? url : url.deletingLastPathComponent()
    }

    private func entries(at location: Location, recordingIndex: Bool = true) throws -> [Entry] {
        if !location.markdown {
            let url = URL(fileURLWithPath: location.path)
            guard FileManager.default.fileExists(atPath: url.path) else { return [] }
            let data = try Data(contentsOf: url)
            let memos = try MemoFile.decode(data)
            guard Set(memos.map(\.id)).count == memos.count else { throw StorageError.invalid("The store contains duplicate memo IDs.") }
            return memos.map { Entry(memo: $0, url: url, bytes: data) }
        }
        let folder = directory(location)
        let indexURL = root.appending(path: "index-\(location.generation.uuidString).json")
        let previous: [String: IndexedFile]
        if FileManager.default.fileExists(atPath: indexURL.path) { previous = try JSONDecoder().decode([String: IndexedFile].self, from: Data(contentsOf: indexURL)) }
        else { previous = [:] }
        var index: [String: IndexedFile] = [:]
        var result: [Entry] = []
        let urls = try FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: [.isSymbolicLinkKey, .isRegularFileKey], options: [.skipsHiddenFiles])
        for url in urls.filter({ $0.pathExtension.lowercased() == "md" }).sorted(by: { $0.path < $1.path }) {
            let values = try url.resourceValues(forKeys: [.isSymbolicLinkKey, .isRegularFileKey])
            guard values.isSymbolicLink != true, values.isRegularFile == true else { throw StorageError.invalid("A Markdown entry is not a regular file: \(url.lastPathComponent)") }
            let attributes = try FileManager.default.attributesOfItem(atPath: url.path)
            let resource = (attributes[.systemFileNumber] as? NSNumber)?.uint64Value ?? 0
            let match = previous[url.lastPathComponent] ?? previous.values.first { $0.resource == resource && resource != 0 }
            let created = match?.createdAt ?? (attributes[.creationDate] as? Date ?? .now)
            let fallback = Memo(id: match?.id ?? .memoID(at: created), markdown: "", favorite: false, createdAt: Self.milliseconds(created), updatedAt: Self.milliseconds(attributes[.modificationDate] as? Date ?? created))
            let bytes = try Data(contentsOf: url)
            var memo = try MarkdownDocument.decode(bytes, fallback: fallback)
            memo.updatedAt = max(memo.updatedAt, fallback.updatedAt)
            guard !result.contains(where: { $0.memo.id == memo.id }) else { throw StorageError.invalid("Duplicate memo ID in \(url.lastPathComponent). Neither file has been overwritten.") }
            index[url.lastPathComponent] = IndexedFile(id: memo.id, resource: resource, createdAt: memo.createdAt)
            result.append(Entry(memo: memo, url: url, bytes: bytes))
        }
        if recordingIndex, index != previous { try JSONEncoder().encode(index).write(to: indexURL, options: .atomic) }
        return result
    }

    private func insert(_ memo: Memo, at location: Location) throws {
        if location.markdown {
            let stem = Memo.fileName(for: memo.title).dropLast(3).lowercased().replacing(/[^\p{L}\p{N}]+/, with: "-").trimmingCharacters(in: CharacterSet(charactersIn: "-"))
            let filename = "\(stem.isEmpty ? "memo" : String(stem))-\(memo.id.uuidString.lowercased()).md"
            let url = directory(location).appending(path: filename)
            guard !FileManager.default.fileExists(atPath: url.path) else { throw StorageError.invalid("A memo file already exists at the destination.") }
            try MarkdownDocument.encode(memo).write(to: url, options: .withoutOverwriting)
            try FileManager.default.setAttributes([.modificationDate: memo.updatedAt], ofItemAtPath: url.path)
        } else {
            var memos = try entries(at: location).map(\.memo)
            memos.append(memo)
            try MemoFile.encode(memos).write(to: URL(fileURLWithPath: location.path), options: .atomic)
        }
    }

    private func replace(_ entry: Entry, with memo: Memo, in all: [Entry], at location: Location) throws {
        try coordinated(entry.url) {
            guard try Data(contentsOf: entry.url) == entry.bytes else { throw StorageError.conflict(try recover(memo.markdown)) }
            if location.markdown {
                _ = try recover(entry.memo.markdown)
                try MarkdownDocument.encode(memo).write(to: entry.url, options: .atomic)
                try FileManager.default.setAttributes([.modificationDate: memo.updatedAt], ofItemAtPath: entry.url.path)
            } else {
                let memos = all.map { $0.memo.id == memo.id ? memo : $0.memo }
                try MemoFile.encode(memos).write(to: entry.url, options: .atomic)
            }
        }
    }

    private func recover(_ markdown: String) throws -> URL {
        let folder = root.appending(path: "recovery")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let url = folder.appending(path: "memo-\(Self.digest(Data(markdown.utf8))).md")
        if !FileManager.default.fileExists(atPath: url.path) { try Data(markdown.utf8).write(to: url, options: .atomic) }
        return url
    }

    private func imagePaths(in directory: URL, memos: [Memo]) throws -> Set<String> {
        var paths = memos.reduce(into: Set<String>()) { $0.formUnion(ImageReference.references(in: $1.markdown)) }
        let folder = directory.appending(path: ImageReference.folder)
        if FileManager.default.fileExists(atPath: folder.path) {
            for url in try FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: [.isSymbolicLinkKey, .isRegularFileKey]) {
                let values = try url.resourceValues(forKeys: [.isSymbolicLinkKey, .isRegularFileKey])
                guard values.isSymbolicLink != true, values.isRegularFile == true else { throw StorageError.invalid("An image is not a regular file: \(url.lastPathComponent)") }
                paths.insert("\(ImageReference.folder)/\(url.lastPathComponent)")
            }
        }
        return paths
    }

    /// The files `fingerprints` reads, without reading them; nil when one cannot be described, so the
    /// revision is read in full and reports the problem itself.
    private func snapshot(_ location: Location) -> Snapshot? {
        let taken = Self.now()
        let folder = directory(location)
        var named: [(String, URL)]
        if location.markdown {
            guard let urls = try? FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil, options: [.skipsHiddenFiles]) else { return nil }
            named = urls.filter { $0.pathExtension.lowercased() == "md" }.map { ($0.lastPathComponent, $0) }
        } else {
            let url = URL(fileURLWithPath: location.path)
            named = [(url.lastPathComponent, url)]
        }
        let images = folder.appending(path: ImageReference.folder)
        if FileManager.default.fileExists(atPath: images.path) {
            guard let urls = try? FileManager.default.contentsOfDirectory(at: images, includingPropertiesForKeys: nil) else { return nil }
            named += urls.map { ("\(ImageReference.folder)/\($0.lastPathComponent)", $0) }
        }
        var files: [FileStamp] = []
        for (name, url) in named.sorted(by: { $0.0 < $1.0 }) {
            var info = stat()
            guard lstat(url.path, &info) == 0 else { return nil }
            files.append(FileStamp(name: name, device: info.st_dev, file: info.st_ino, size: info.st_size,
                                   modified: Self.nanoseconds(info.st_mtimespec), changed: Self.nanoseconds(info.st_ctimespec)))
        }
        return Snapshot(path: location.path, files: files, taken: taken)
    }

    private func isSettled(_ snapshot: Snapshot) -> Bool {
        let settle = settleTime.components.seconds * 1_000_000_000 + settleTime.components.attoseconds / 1_000_000_000
        let newest = snapshot.files.map { max($0.modified, $0.changed) }.max() ?? .min
        return newest <= snapshot.taken - settle
    }

    private func fingerprints(_ location: Location, from snapshot: [Entry]? = nil) throws -> [String: String] {
        let all = try snapshot ?? entries(at: location)
        var result: [String: String] = [:]
        // Every memo in the internal store shares one file, which needs hashing once.
        for entry in all where result[entry.url.lastPathComponent] == nil { result[entry.url.lastPathComponent] = Self.digest(entry.bytes) }
        for path in try imagePaths(in: directory(location), memos: all.map(\.memo)) {
            result[path] = Self.digest(try Data(contentsOf: directory(location).appending(path: path)))
        }
        return result
    }

    private func coordinated<T>(_ url: URL, body: () throws -> T) throws -> T {
        var coordinationError: NSError?
        var result: Result<T, Error>?
        NSFileCoordinator().coordinate(writingItemAt: url, options: .forReplacing, error: &coordinationError) { _ in
            result = Result { try body() }
        }
        if let coordinationError { throw coordinationError }
        guard let result else { throw StorageError.invalid("File coordination did not complete.") }
        return try result.get()
    }

    /// Never held across a suspension: the lock belongs to the thread that took it.
    private func locked<T>(_ body: () throws -> T) throws -> T {
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let url = originalFile.appendingPathExtension("lock")
        let descriptor = open(url.path, O_RDWR | O_CREAT, 0o600)
        guard descriptor >= 0 else { throw MemoStoreError.locked(url, errno) }
        defer { close(descriptor) }
        guard flock(descriptor, LOCK_EX) == 0 else { throw MemoStoreError.locked(url, errno) }
        defer { flock(descriptor, LOCK_UN) }
        return try body()
    }

    private static func nanoseconds(_ time: timespec) -> Int64 { Int64(time.tv_sec) * 1_000_000_000 + Int64(time.tv_nsec) }
    private static func now() -> Int64 {
        var time = timespec()
        clock_gettime(CLOCK_REALTIME, &time)
        return nanoseconds(time)
    }
    private static func digest(_ data: Data) -> String { SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined() }
    private static func milliseconds(_ date: Date) -> Date { MemoFile.canonicalDate(date) }
}
