import CryptoKit
import Foundation
import Marfa
import OSLog

private let marfaLog = Logger(subsystem: Bundle.main.bundleIdentifier ?? "Memos", category: "marfa")

/// Where in a person's Marfa the memos are: one item of `type` at `tier` per memo, carrying every one of `tags`.
struct MarfaPlace: Codable, Equatable, Sendable {
    enum Tier: String, Codable, CaseIterable, Sendable {
        case library, feed
    }

    var server: String
    var type: String
    var tier: Tier
    var tags: [String]
    /// The working copy's store file, inside the app's container.
    var store: String

    static let defaultType = "core.note"
    static let defaultTier = Tier.library
    static let defaultTags = ["memo"]
    static let favoriteTag = "favorite"
    static let imageType = "core.file.image"

    var marfaTier: Marfa.Tier { tier == .library ? .library : .feed }

    /// Tags as a person types them in Settings: separated by commas. Favorite is the app's own tag, so it
    /// cannot also scope the list.
    static func tags(from text: String) -> [String] {
        var tags: [String] = []
        for tag in text.split(separator: ",").map({ $0.trimmingCharacters(in: .whitespaces) })
        where !tag.isEmpty && tag != favoriteTag && !tags.contains(tag) {
            tags.append(tag)
        }
        return tags
    }

    /// The narrowest grant that lets Memos keep memos and their images.
    var scopes: [String] { ["\(type):write", "\(Self.imageType):write", "edge.attached-to:write", "edge.references:write"] }
}

struct MarfaStatus: Equatable, Sendable {
    enum Connection: Equatable, Sendable {
        case following, connecting, offline, stopped, needsSignIn
    }

    var connection: Connection
    var unsent: Int
    var problem: String?
}

/// Memos kept as items in a working copy of a person's Marfa. Reads come only from the copy; writes are
/// queued there and sent by a drain, so everything works offline and nothing waits on the server.
actor MarfaMemoStore: MemoStore, ImageStore {
    let place: MarfaPlace
    let copy: WorkingCopy
    private let cache: URL
    private let hasServer: Bool
    private var observed: [Memo.ID: String] = [:]
    private var connection: CopyConnection = .local
    private var filling = false
    private var keyRefused = false
    private var following: Task<Void, Never>?
    private var hydrating: Task<Void, Never>?
    private var draining: Task<Void, Never>?
    private var drainAgain = false
    private var unsent = 0
    private var problem: String?
    private var frozen = false
    private var closed = false
    private var listeners: [UUID: AsyncStream<Void>.Continuation] = [:]

    init(copy: WorkingCopy, place: MarfaPlace, cache: URL, hasServer: Bool) {
        self.copy = copy
        self.place = place
        self.cache = cache
        self.hasServer = hasServer
    }

    /// Opens the copy without following it, so a conversion can fill it first; `start()` begins the follow.
    static func open(place: MarfaPlace, server: Server?, cache: URL) async throws -> MarfaMemoStore {
        let url = URL(fileURLWithPath: place.store)
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        let copy = try await WorkingCopy.open(store: url, server: server)
        guard copy.handle == .writer else {
            await copy.close()
            throw StorageError.invalid("Another copy of Memos is using your Marfa memos. Quit it and try again.")
        }
        return MarfaMemoStore(copy: copy, place: place, cache: cache, hasServer: server != nil)
    }

    func start() async {
        guard following == nil, !closed else { return }
        await refreshUnsent()
        let updates = copy.updates()
        following = Task {
            for await update in updates { await self.receive(update) }
        }
    }

    func close() async {
        guard !closed else { return }
        closed = true
        hydrating?.cancel()
        await draining?.value
        await copy.close()
        await following?.value
        for listener in listeners.values { listener.finish() }
        listeners.removeAll()
    }

    // MARK: Status and change events

    func status() -> MarfaStatus {
        MarfaStatus(connection: connectionStatus, unsent: unsent, problem: problem)
    }

    private var connectionStatus: MarfaStatus.Connection {
        if !hasServer || keyRefused { return .needsSignIn }
        switch connection {
        case .following: return filling ? .connecting : .following
        case .local, .connecting, .needsHydration, .closed: return .connecting
        case .offline: return .offline
        case .keyRefused: return .needsSignIn
        case .stopped(let error): return error.isKeyRefusal ? .needsSignIn : .stopped
        }
    }

    /// Yields when the memos, the queue or the connection change. Updates while a hydration fills the copy
    /// are held back and told once it ends.
    func events() -> AsyncStream<Void> {
        let (stream, continuation) = AsyncStream<Void>.makeStream(bufferingPolicy: .bufferingNewest(1))
        guard !closed else {
            continuation.finish()
            return stream
        }
        let key = UUID()
        listeners[key] = continuation
        continuation.onTermination = { _ in Task { await self.removeListener(key) } }
        return stream
    }

    private func removeListener(_ key: UUID) { listeners[key] = nil }

    private func notify() {
        for listener in listeners.values { listener.yield() }
    }

    private func receive(_ update: CopyUpdate) async {
        let before = (connectionStatus, filling)
        connection = update.connection
        filling = update.fill != nil
        if case .following = update.connection { keyRefused = false }
        if case .keyRefused = update.connection { keyRefused = true }
        if case .needsHydration = update.connection { hydrate() }
        if update.connection == .following, before.0 != .following { requestDrain() }
        if case .parts(let parts) = update.reread, parts.queue { await refreshUnsent() }
        if (connectionStatus, filling) != before || (!filling && !update.reread.isEmpty) { notify() }
    }

    private func hydrate() {
        guard hasServer, hydrating == nil, !closed else { return }
        hydrating = Task {
            do {
                _ = try await copy.hydrate(types: [place.type], tier: SliceTier(place.marfaTier))
            } catch {
                marfaLog.error("hydration: \(error.localizedDescription, privacy: .public)")
            }
            hydrating = nil
        }
    }

    // MARK: Reads

    func list(matching query: String?) async throws -> [Memo] {
        let needle = query?.trimmingCharacters(in: .whitespaces) ?? ""
        return try await memos().rows
            .filter { needle.isEmpty || $0.markdown.localizedCaseInsensitiveContains(needle) }
            .sorted(by: Memo.listOrder)
    }

    func get(_ id: Memo.ID) async throws -> Memo? {
        guard let item = try await held(id), let memo = memo(of: item) else { return nil }
        observed[id] = memo.markdown
        return memo
    }

    /// Every memo, refused while a hydration is still filling the copy, since some would be missing.
    func allMemos() async throws -> [Memo] {
        let (rows, completeness) = try await memos()
        guard completeness != .partial else {
            throw StorageError.invalid("Memos is still getting your memos from Marfa. Try again when it finishes.")
        }
        return rows
    }

    private func memos() async throws -> (rows: [Memo], completeness: Completeness) {
        let rows = try await copy.items.list(ListFilters(types: [place.type], tier: place.marfaTier, tags: place.tags))
        let memos = rows.rows.filter(isMemo).compactMap(memo(of:))
        return (memos, rows.completeness)
    }

    private func isMemo(_ item: Item) -> Bool {
        item.type == place.type && item.tier == place.marfaTier && place.tags.allSatisfy(item.tags.contains)
    }

    private func held(_ id: Memo.ID) async throws -> Item? {
        do {
            guard let item = try await copy.items.get(id.marfaID), isMemo(item) else { return nil }
            return item
        } catch MarfaError.hydrationIncomplete {
            throw StorageError.invalid("Memos is still getting your memos from Marfa. Try again in a moment.")
        }
    }

    private func memo(of item: Item) -> Memo? {
        guard let id = UUID(uuidString: item.id) else { return nil }
        let created = item.occurredDate ?? item.createdDate ?? .distantPast
        return Memo(id: id, markdown: item.properties["body"]?.string ?? "", favorite: item.tags.contains(MarfaPlace.favoriteTag),
                    createdAt: JSONMemoStore.canonicalDate(created),
                    updatedAt: JSONMemoStore.canonicalDate(item.updatedDate ?? created))
    }

    private func reread(_ id: Memo.ID) async throws -> Memo {
        guard let item = try await held(id), let memo = memo(of: item) else { throw MemoStoreError.missing(id) }
        return memo
    }

    // MARK: Writes

    func create(markdown: String) async throws -> Memo {
        try writable()
        return try await insert(markdown)
    }

    private func insert(_ markdown: String) async throws -> Memo {
        let id = UUID.v7()
        _ = try await copy.items.create(Draft(type: place.type, properties: ["body": .string(markdown)], tags: place.tags,
                                              tier: place.marfaTier, id: id.marfaID))
        try await attach(ImageReference.references(in: markdown), to: id)
        observed[id] = markdown
        requestDrain()
        return try await reread(id)
    }

    func update(_ id: Memo.ID, markdown: String) async throws -> Memo {
        try await update(id, markdown: markdown, expecting: observed[id])
    }

    func update(_ id: Memo.ID, markdown: String, expecting baseline: String?) async throws -> Memo {
        try writable()
        var attempts = 0
        while true {
            guard let item = try await held(id), let current = memo(of: item) else { throw MemoStoreError.missing(id) }
            // A change from elsewhere arrived since the editor read the memo: Marfa keeps that one, and the
            // caller keeps this edit as a memo of its own.
            if let baseline, current.markdown != baseline, current.markdown != markdown { throw StorageError.conflict(nil) }
            if current.markdown == markdown {
                observed[id] = markdown
                return current
            }
            do {
                _ = try await copy.items.update(id.marfaID, Edit(properties: ["body": .string(markdown)], baseVersion: item.version))
            } catch MarfaError.versionConflict where attempts < 2 {
                // The follow moved the row between the read and the write; read it again.
                attempts += 1
                continue
            }
            let added = ImageReference.references(in: markdown).subtracting(ImageReference.references(in: current.markdown))
            try await attach(added, to: id)
            observed[id] = markdown
            requestDrain()
            return try await reread(id)
        }
    }

    func setFavorite(_ id: Memo.ID, _ favorite: Bool) async throws -> Memo {
        try writable()
        guard let item = try await held(id) else { throw MemoStoreError.missing(id) }
        let tagged = item.tags.contains(MarfaPlace.favoriteTag)
        if favorite, !tagged { _ = try await copy.tags.add(MarfaPlace.favoriteTag, to: id.marfaID) }
        if !favorite, tagged { _ = try await copy.tags.remove(MarfaPlace.favoriteTag, from: id.marfaID) }
        requestDrain()
        return try await reread(id)
    }

    func delete(_ id: Memo.ID) async throws {
        try writable()
        guard try await held(id) != nil else { return }
        _ = try await copy.items.delete(id.marfaID)
        observed[id] = nil
        requestDrain()
    }

    private func writable() throws {
        guard !frozen, !closed else { throw StorageError.invalid("Memos is moving your memos. Try again when it finishes.") }
    }

    /// Writes are refused while a conversion reads the memos, so what it copies is what the copy holds.
    func freeze() { frozen = true }
    func thaw() { frozen = false }

    // MARK: Sending

    /// Drains run one at a time; a request during one runs another after it.
    func requestDrain() {
        guard hasServer, !closed else { return }
        if draining != nil {
            drainAgain = true
            return
        }
        draining = Task { await drainLoop() }
    }

    /// Returns once no drain is running.
    func drained() async {
        while let draining { await draining.value }
    }

    private func drainLoop() async {
        repeat {
            drainAgain = false
            do {
                await settle(try await copy.queue.drain())
            } catch let error as MarfaError where error.isKeyRefusal {
                keyRefused = true
            } catch {
                marfaLog.error("drain: \(error.localizedDescription, privacy: .public)")
            }
        } while drainAgain && !closed
        await refreshUnsent()
        draining = nil
        notify()
    }

    private func settle(_ report: DrainReport) async {
        if report.stopped != nil { keyRefused = true }
        let answered = report.verdicts.filter { $0.verdict != nil }
        guard !answered.isEmpty else { return }
        let writes = (try? await copy.queue.all()) ?? []
        var problems: [String] = []
        for verdict in answered {
            let write = writes.first { $0.id == verdict.id }
            switch verdict.verdict {
            case .conflicted?:
                problems.append("This memo changed in Marfa while you were editing it. Marfa kept both versions, and your edit is in a separate memo.")
            case .refused(let refusal)?:
                if verdict.kind == .updateItem, refusal.trashed || refusal.code == "not_found" || refusal.reason == "not_found",
                   let markdown = write?.body["properties"]?.object?["body"]?.string {
                    problems.append(await recover(markdown, refused: verdict.id))
                } else {
                    problems.append(Self.words(for: refusal))
                }
            case .blocked(_, let refusal)?:
                problems.append(refusal.map(Self.words) ?? "Marfa is holding back a change until it can take it.")
            case .dead?:
                problems.append("A change couldn't be sent to Marfa and was given up.")
            case .accepted?, .merged?, nil:
                break
            }
        }
        // Writes that waited on a refused one are refused after it, so the first problem is the cause. It stays
        // until a newer one replaces it, since a later clean drain doesn't undo it.
        if let first = problems.first { problem = first }
        _ = try? await copy.queue.forgetAnswered()
    }

    /// An edit of a memo deleted elsewhere is kept as a new memo rather than lost.
    private func recover(_ markdown: String, refused write: String) async -> String {
        do {
            let memo = try await insert(markdown)
            _ = try? await copy.queue.discard(write)
            return "“\(memo.title)” was deleted in Marfa, so your changes were saved as a new memo."
        } catch {
            return "“\(Memo.title(for: markdown))” was deleted in Marfa, and your changes couldn't be saved: \(error.localizedDescription)"
        }
    }

    private static func words(for refusal: Refusal) -> String {
        if let message = refusal.message, !message.isEmpty { return "Marfa didn't accept a change: \(message)" }
        return "Marfa didn't accept a change (\(refusal.reason.replacingOccurrences(of: "_", with: " ")))."
    }

    private func refreshUnsent() async {
        guard let writes = try? await copy.queue.all() else { return }
        unsent = writes.filter {
            switch $0.verdict {
            case nil, .blocked?: true
            default: false
            }
        }.count
    }

    // MARK: Conversion

    /// A memo brought in by a conversion: its own ID, creation date and favorite. Nothing is sent until the
    /// conversion is committed.
    func importMemo(_ memo: Memo, as id: UUID) async throws {
        let tags = place.tags + (memo.favorite ? [MarfaPlace.favoriteTag] : [])
        _ = try await copy.items.create(Draft(type: place.type, properties: ["body": .string(memo.markdown)], tags: tags,
                                              tier: place.marfaTier, id: id.marfaID, occurredAt: ItemDate.instant(memo.createdAt)))
        try await attach(ImageReference.references(in: memo.markdown), to: id)
    }

    /// The bytes of an image a memo refers to, from the copy or the image cache, checked against the hash
    /// the reference names.
    func imageBytes(_ path: String, title: String) async throws -> Data {
        let hash = Self.hash(of: path)
        if let data = try? await copy.blobs.withFile("sha256:\(hash)", { try Data(contentsOf: $0) }), Self.digest(data) == hash {
            return data
        }
        if let data = try? Data(contentsOf: cachedURL(path)), Self.digest(data) == hash { return data }
        throw StorageError.invalid("An image in “\(title)” isn't on this Mac, and Marfa can't be reached to get it. Nothing has changed.")
    }

    /// Whether the copy itself holds the bytes, not only the image cache.
    func holdsImage(_ path: String) async -> Bool {
        (try? await copy.blobs.isHeld("sha256:\(Self.hash(of: path))")) ?? false
    }

    // MARK: Images

    /// An image goes into the app's cache under its hash; the copy takes it when a memo that refers to it is
    /// written, as a file item attached to that memo.
    func save(_ data: Data) throws -> ImageReference {
        guard let type = ImageType(sniffing: data) else { throw ImageStoreError.unsupported }
        let path = "\(ImageReference.folder)/\(Self.digest(data)).\(type.fileExtension)"
        try keep(data, at: path)
        return ImageReference(path: path)
    }

    func keep(_ data: Data, at path: String) throws {
        guard ImageReference.isOurs(path), Self.digest(data) == Self.hash(of: path) else {
            throw StorageError.invalid("An image doesn't match its name, so it can't be moved.")
        }
        let url = cachedURL(path)
        guard !FileManager.default.fileExists(atPath: url.path) else { return }
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try data.write(to: url, options: .atomic)
    }

    func url(for path: String) async -> URL? {
        guard ImageReference.isOurs(path) else { return nil }
        let url = cachedURL(path)
        if FileManager.default.fileExists(atPath: url.path) { return url }
        do {
            let data = try await copy.blobs.withFile("sha256:\(Self.hash(of: path))") { try Data(contentsOf: $0) }
            try keep(data, at: path)
            return url
        } catch {
            marfaLog.error("image: \(error.localizedDescription, privacy: .public)")
            return nil
        }
    }

    func removeOrphans(keeping used: Set<String>) {
        // An image is an item in Marfa that other devices may still show, so the app never deletes one.
    }

    private func attach(_ paths: Set<String>, to id: UUID) async throws {
        for path in paths.sorted() {
            let file = cachedURL(path)
            // Bytes only in Marfa are already attached to the memo that brought them.
            guard FileManager.default.fileExists(atPath: file.path),
                  let type = ImageType.named(file.pathExtension) else { continue }
            _ = try await copy.items.attach(to: id.marfaID, file: file, Attachment(
                mimeType: type.mimeType, title: file.lastPathComponent, type: MarfaPlace.imageType, tier: place.marfaTier))
        }
    }

    private func cachedURL(_ path: String) -> URL { cache.appending(path: path) }

    private static func hash(of path: String) -> String {
        String(path.dropFirst(ImageReference.folder.count + 1).prefix(64))
    }

    static func digest(_ data: Data) -> String { SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined() }
}
