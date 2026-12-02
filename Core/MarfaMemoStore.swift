import CryptoKit
import Foundation
import Marfa
import OSLog
import Synchronization

private let marfaLog = Logger(subsystem: Bundle.main.bundleIdentifier ?? "Memos", category: "marfa")

/// Where in a person's Marfa the memos are: every active note at `tier` is a memo, whichever app made it. New memos
/// also carry `tags`.
struct MarfaPlace: Codable, Equatable, Sendable {
    enum Tier: String, Codable, CaseIterable, Sendable {
        case library, feed

        var marfa: Marfa.Tier { self == .library ? .library : .feed }
    }

    var server: String
    var tier: Tier
    /// Tags new memos get. They never narrow which items are memos.
    var tags: [String]
    /// The working copy's store file, inside the app's container.
    var store: String

    static let noteType = "core.note"
    static let defaultTier = Tier.library
    static let defaultTags: [String] = []
    static let favoriteTag = "favorite"
    static let imageType = "core.file.image"
    static let attachedTo = "attached-to"

    var marfaTier: Marfa.Tier { tier.marfa }

    /// Tags as a person types them in Settings, separated by commas. Favorite is the app's own tag, so a new
    /// memo never starts with it.
    static func tags(from text: String) -> [String] {
        var tags: [String] = []
        for tag in text.split(separator: ",").map({ $0.trimmingCharacters(in: .whitespaces) })
        where !tag.isEmpty && tag != favoriteTag && !tags.contains(tag) {
            tags.append(tag)
        }
        return tags
    }

    /// Refuses tags that would make every new memo a favorite, or that Marfa can't hold.
    static func check(tags: [String]) throws {
        guard !tags.contains(favoriteTag) else {
            throw StorageError.invalid("“\(favoriteTag)” marks favorites, so new memos can't all carry it. Storage has not changed.")
        }
        guard !tags.contains(where: { $0.isEmpty || $0 != $0.trimmingCharacters(in: .whitespaces) }) else {
            throw StorageError.invalid("A tag for new memos can't be empty or start or end with a space. Storage has not changed.")
        }
    }

    /// What the copy holds: the memos, and every `attached-to` edge to them, so a memo's images can be found.
    var sliceTypes: [String] { [Self.noteType] }
    var sliceEdgeTypes: [String] { [Self.attachedTo] }

    /// Whether a sign-in approved every scope Memos asks for.
    func isGranted(by approved: [String]) -> Bool { Set(scopes).isSubset(of: approved) }

    /// The narrowest grant that lets Memos keep memos and their images. Memos writes the `attached-to` edge;
    /// the copy writes a `references` edge for each image a body embeds.
    var scopes: [String] { ["\(Self.noteType):write", "\(Self.imageType):write", "edge.attached-to:write", "edge.references:write"] }
}

struct MarfaStatus: Equatable, Sendable {
    enum Connection: Equatable, Sendable {
        case following, connecting, offline, stopped, needsSignIn
    }

    /// Why a queued change can't go to Marfa, in the order Settings lists them.
    enum Stuck: CaseIterable, Sendable {
        case refused, tagsOrImages, heldBack, heldForOtherInstance, signIn
    }

    var connection: Connection
    /// Every queued change Marfa hasn't taken, whether or not it can be sent.
    var unsent: Int
    /// The queued changes that go to Marfa when it answers. Those that can't go are counted in `stuck`.
    var waiting = 0
    var problem: String?
    /// How many queued changes can't go to Marfa, by why.
    var stuck: [Stuck: Int] = [:]
    /// The place the copy is being filled for again, after it was left holding another place's memos.
    var restoring: MarfaPlace.Tier?
    /// The refused or held tag and image writes counted in `stuck`, which are let go of once Settings has shown
    /// them. A write held for another instance is never let go of, so it isn't listed.
    var letGoOnceShown: Set<String> = []

    /// A sentence for each reason changes can't be sent, saying where the text is or what to do.
    var stuckLines: [String] {
        Stuck.allCases.compactMap { reason in
            guard let count = stuck[reason], count > 0 else { return nil }
            let one = count == 1
            let changes = one ? "1 change" : "\(count) changes"
            return switch reason {
            // A refused edit is kept as a new memo and let go of at once, so what stays counted is a memo Marfa
            // refused to create.
            case .refused: one
                ? "Marfa didn't accept 1 change. Its memo stays on this Mac, marked as not sent, and is sent again when you change it."
                : "Marfa didn't accept \(changes). Their memos stay on this Mac, marked as not sent, and are sent again when you change them."
            // A refused or held change is let go of once Settings has shown it, so the memo shows what Marfa holds; one
            // held for another instance stays counted. None of them is in Marfa.
            case .tagsOrImages: one
                ? "Marfa doesn't have 1 change to a memo's tags or images."
                : "Marfa doesn't have \(changes) to memos' tags or images."
            // Memos never releases a held write. A held edit becomes a memo of its own; a held new memo stays as it is.
            case .heldBack: "\(changes) couldn't be sent to Marfa. Memos keeps \(one ? "its" : "their") text on this Mac."
            // A delete or restore made for another instance holds no text, and never reaches the one now there.
            case .heldForOtherInstance: one
                ? "1 change was made for another Marfa instance and won't be sent to the one now there."
                : "\(changes) were made for another Marfa instance and won't be sent to the one now there."
            case .signIn: one ? "1 change is waiting. Sign in again to send it." : "\(changes) are waiting. Sign in again to send them."
            }
        }
    }
}

/// One generation settles when it publishes. An older refresh waits here, so the store suspends
/// and the newer refresh can run.
private final class RefreshGate: Sendable {
    private struct Waiter {
        var generation: Int
        var continuation: CheckedContinuation<Void, Never>
    }

    private struct State {
        var settled = 0
        var waiters: [Waiter] = []
    }

    private let state = Mutex(State())

    func settle(_ generation: Int) {
        let ready = state.withLock { state -> [CheckedContinuation<Void, Never>] in
            guard generation > state.settled else { return [] }
            state.settled = generation
            let ready = state.waiters.filter { $0.generation < generation }.map(\.continuation)
            state.waiters.removeAll { $0.generation < generation }
            return ready
        }
        // Off this call, so a waiter that needs the store does not run inside settle.
        for continuation in ready { Task.detached { continuation.resume() } }
    }

    /// Returns at once when a newer generation has already settled. Otherwise waits, and tells `onWait` first.
    func wait(after generation: Int, onWait: (@Sendable () -> Void)?) async {
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            let waiting = state.withLock { state -> Bool in
                if state.settled > generation { return false }
                state.waiters.append(Waiter(generation: generation, continuation: continuation))
                return true
            }
            if waiting { onWait?() } else { continuation.resume() }
        }
    }
}

/// Memos kept as items in a working copy of a person's Marfa. Reads come only from the copy; writes are
/// queued there and sent by a drain, so everything works offline and nothing waits on the server.
actor MarfaMemoStore: MemoStore, ImageStore {
    /// The copy's calls that need a server, or that a fake copy can't make: which tier its slice holds, filling it for
    /// a tier. Tests stand in for them here.
    struct CopyCalls: Sendable {
        /// Nil until the copy is first filled.
        var sliceTier: @Sendable (WorkingCopy) async throws -> SliceTier?
        var fill: @Sendable (WorkingCopy, MarfaPlace, MarfaPlace.Tier) async throws -> Void
        var spentKeyCandidates: @Sendable (WorkingCopy) async throws -> [QueuedWrite] = { try await $0.queue.all() }
        /// The wait after a failed fill. A test stands in so it needs no real time.
        var wait: @Sendable (Duration) async throws -> Void = { try await Task.sleep(for: $0) }

        /// One page of the memos Marfa holds in its Trash, which only the server can answer.
        var bin: @Sendable (WorkingCopy, String?) async throws -> BinPage = {
            try await $0.items.bin(type: MarfaPlace.noteType, after: $1, limit: 100)
        }

        /// What a read-only copy of the instance now there answers while a move out exports held drafts: the frozen
        /// copy's status, the read copy's status and the memos it holds.
        var readReplacement: @Sendable (WorkingCopy, Server, URL, MarfaPlace) async throws -> ReplacementRead = { copy, server, folder, place in
            let frozen = try await copy.status()
            let reader = try await WorkingCopy.open(store: folder.appending(path: "copy.marfa"), server: server)
            do {
                _ = try await reader.hydrate(types: [MarfaPlace.noteType], tier: SliceTier(place.marfaTier))
                let read = try await reader.status()
                let rows = try await reader.items.list(ListFilters(types: [MarfaPlace.noteType], tier: place.marfaTier))
                await reader.close()
                return ReplacementRead(frozen: frozen, read: read, rows: rows)
            } catch {
                await reader.close()
                throw error
            }
        }

        static let copy = CopyCalls(
            sliceTier: { try await $0.status().sliceTier },
            fill: { copy, place, tier in
                _ = try await copy.hydrate(types: place.sliceTypes, tier: SliceTier(tier.marfa), edgeTypes: place.sliceEdgeTypes)
            })
    }

    struct ReplacementRead: Sendable {
        var frozen: Status
        var read: Status
        var rows: Rows<Item>
    }

    /// Where the memos are, which Settings can change while the store is open. Read from any context, so the
    /// library can swap it in the same step as the manifest, with nothing between them.
    nonisolated var place: MarfaPlace { current.withLock { $0 } }
    private nonisolated let current: Mutex<MarfaPlace>
    nonisolated let copy: WorkingCopy
    private let cache: URL
    private let hasServer: Bool
    private let server: Server?
    private let calls: CopyCalls
    private var observed: [Memo.ID: String] = [:]
    private var connection: CopyConnection = .local
    private var filling = false
    private var keyRefused = false
    /// Writes released from a spent key while the store is open. A conformant server can't spend the fresh key, so
    /// one blocked so again is left for the next open rather than released in a loop.
    private var releasedFromSpentKeys: Set<String> = []
    private var following: Task<Void, Never>?
    private var hydrating: Task<Void, Never>?
    /// Holds the next fill back after one failed, so a fill that keeps failing never loops.
    private var fillWait: Task<Void, Never>?
    private var fillFailures = 0
    private var draining: Task<Void, Never>?
    private var drainAgain = false
    private var drainsHeld = false
    private var drainAsked = false
    private var unsent = 0
    private var waiting = 0
    private var stuck: [MarfaStatus.Stuck: Int] = [:]
    private var tagOrImageWrites: Set<String> = []
    /// The favorite Marfa holds for each memo whose last favorite change it refused or holds back, by item.
    private var favoriteNotSaved: [String: Bool] = [:]
    /// Nil in the app. A test holds a refresh here once that refresh has read the queue.
    private var refreshPause: (@Sendable () async -> Void)?
    /// Nil in the app. A test throws from here to fail a count read.
    private var refreshCountFailure: (@Sendable () throws -> Void)?
    /// Nil in the app. A test throws `hydrationIncomplete` from here, as a copy that is still filling does.
    private var readFailure: (@Sendable () throws -> Void)?
    /// Nil in the app. A test throws from here to fail keeping a lost edit as a memo.
    private var keepFailure: (@Sendable () throws -> Void)?
    /// Nil in the app. Called once a superseded refresh is waiting. A caller hops before touching the store.
    private var refreshWaiting: (@Sendable () -> Void)?
    /// The newest refresh. An older one publishes nothing once this has moved on.
    private var refreshGeneration = 0
    /// Settles a refresh once it has published.
    private let refreshGate = RefreshGate()
    /// Set while the copy holds another tier than the place's, until a fill for the place ends.
    private var restoring = false
    private var problem: String?
    private var frozen = false
    private var closed = false
    private var mutatingText = false
    private var textWaiters: [CheckedContinuation<Void, Never>] = []
    private var listeners: [UUID: AsyncStream<Void>.Continuation] = [:]
    /// Memos whose lost text became a new memo, old ID to new, until the app takes them.
    private var recreated: [Memo.ID: Memo.ID] = [:]
    /// Refused or held writes whose text is already elsewhere, or that the person deleted, but which the queue
    /// couldn't let go of yet: a write still waits behind them, or withdrawing needs the server. They count for
    /// nothing and are let go of later, while the app runs.
    private var lettingGo: [String: [String]] = [:]

    init(copy: WorkingCopy, place: MarfaPlace, cache: URL, hasServer: Bool, calls: CopyCalls = .copy, server: Server? = nil) throws {
        try MarfaPlace.check(tags: place.tags)
        self.copy = copy
        current = Mutex(place)
        self.cache = cache
        self.hasServer = hasServer
        self.server = server
        self.calls = calls
    }

    /// Opens the copy without following it, so a conversion can fill it first; `start()` begins the follow.
    static func open(place: MarfaPlace, server: Server?, cache: URL) async throws -> MarfaMemoStore {
        try MarfaPlace.check(tags: place.tags)
        let url = URL(fileURLWithPath: place.store)
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        let copy = try await WorkingCopy.open(store: url, server: server)
        guard copy.handle == .writer else {
            await copy.close()
            throw StorageError.invalid("Another copy of Memos is using your Marfa memos. Quit it and try again.")
        }
        return try MarfaMemoStore(copy: copy, place: place, cache: cache, hasServer: server != nil, server: server)
    }

    func start() async {
        guard following == nil, !closed else { return }
        if await releaseSpentKeys() { requestDrain() }
        await refreshUnsent()
        follow()
        await restore()
    }

    /// Holding the copy's updates makes it follow the server and drain by itself.
    private func follow() {
        let updates = copy.updates()
        following = Task {
            for await update in updates { await self.receive(update) }
        }
    }

    func close() async {
        guard !closed else { return }
        closed = true
        hydrating?.cancel()
        endFillWait()
        await draining?.value
        await beginTextMutation()
        endTextMutation()
        await copy.close()
        await following?.value
        for listener in listeners.values { listener.finish() }
        listeners.removeAll()
    }

    // MARK: Status and change events

    func status() -> MarfaStatus {
        MarfaStatus(connection: connectionStatus, unsent: unsent, waiting: waiting, problem: problem, stuck: stuck,
                    restoring: restoring ? place.tier : nil, letGoOnceShown: tagOrImageWrites)
    }

    /// Releases the writes on a spent key, so the next drain sends each under a fresh one, and says whether it
    /// released any. The server answers a spent key only for another request (`idempotency_key_reused`) or with a
    /// refusal kept under another contract version (`idempotency_contract_changed`), so the key holds an answer that
    /// applied none of the write and a fresh key can't apply it twice (`queue-and-verdicts/release-fresh-key`).
    private func releaseSpentKeys() async -> Bool {
        guard hasServer, !closed, let writes = try? await calls.spentKeyCandidates(copy) else { return false }
        var released = false
        for write in writes where Self.onSpentKey(write) && releasedFromSpentKeys.insert(write.id).inserted {
            do {
                if try await copy.queue.release(write.id, ifBlockedFor: .keySpent) {
                    released = true
                } else {
                    releasedFromSpentKeys.remove(write.id)
                }
            } catch {
                releasedFromSpentKeys.remove(write.id)
                problem = "Memos couldn't send changes to Marfa again: \(error.localizedDescription)"
            }
        }
        return released
    }

    private static func onSpentKey(_ write: QueuedWrite) -> Bool {
        if case .blocked(.keySpent, _)? = write.verdict { true } else { false }
    }

    /// Lets go of the tag and image writes Settings has shown, so each memo shows what Marfa holds.
    func letGoOfShown(_ ids: Set<String>) async {
        guard !ids.isEmpty else { return }
        await beginTextMutation()
        defer { endTextMutation() }
        guard !closed, !frozen, let writes = try? await queued() else { return }
        await letGo(writes.filter { ids.contains($0.id) })
        await refreshUnsent()
        notify()
    }

    /// Shows a problem found outside the copy, such as a sign-in that couldn't be read.
    func report(_ problem: String) {
        self.problem = problem
        notify()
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
        if update.connection == .following, before.0 != .following {
            requestDrain()
            if restoring {
                endFillWait()
                hydrate()
            }
        }
        if case .parts(let parts) = update.reread, parts.queue {
            if await releaseSpentKeys() { requestDrain() }
            await refreshUnsent()
        }
        if (connectionStatus, filling) != before || (!filling && !update.reread.isEmpty) { notify() }
    }

    /// Fills the copy, unless a fill runs, waits after a failure, or the key was refused: asking again can't clear
    /// that, so only a new sign-in, which opens the store again, does. The core can still ask for a hydration
    /// after the refusal, so the store holds this itself.
    private func hydrate() {
        guard hasServer, hydrating == nil, fillWait == nil, !keyRefused, !closed, !frozen else { return }
        hydrating = Task {
            var failed = false
            var wait: Duration?
            do {
                try await fillCopy(tier: place.tier)
                fillFailures = 0
            } catch {
                failed = true
                marfaLog.error("hydration: \(error.localizedDescription, privacy: .public)")
                if (error as? MarfaError)?.isKeyRefusal == true {
                    keyRefused = true
                } else {
                    fillFailures += 1
                    wait = Self.fillDelay(after: fillFailures)
                }
            }
            hydrating = nil
            if let wait { holdFills(for: wait) }
            if restoring, await sliceIsRight() {
                restoring = false
                notify()
            } else if failed {
                notify()
            }
        }
    }

    /// One second, doubling with each failure in a row, up to five minutes.
    static func fillDelay(after failures: Int) -> Duration {
        min(.seconds(1 << min(max(failures, 1) - 1, 9)), .seconds(300))
    }

    private func holdFills(for delay: Duration) {
        guard !closed else { return }
        let wait = calls.wait
        fillWait = Task {
            do { try await wait(delay) } catch { return }
            guard !Task.isCancelled else { return }
            fillWait = nil
            if case .needsHydration = connection { hydrate() } else if restoring { hydrate() }
        }
    }

    private func endFillWait() {
        fillWait?.cancel()
        fillWait = nil
    }

    /// Whether the copy holds the place's tier. The core writes the tier in the step that clears the slice, so after a
    /// fill fails it names the tier the fill was for once that fill started. A copy never filled holds no tier, and
    /// the follow asks for its first fill itself.
    private func sliceIsRight() async -> Bool {
        guard let tier = try? await calls.sliceTier(copy) else { return true }
        return tier == SliceTier(place.marfaTier)
    }

    /// Fills the copy for the place when it holds another tier, as a crash between a fill and the manifest write, or a
    /// fill that failed partway, leaves it. Offline, the follow fills it once Marfa answers.
    func restore() async {
        guard !closed, !(await sliceIsRight()) else { return }
        if !restoring {
            restoring = true
            notify()
        }
        hydrate()
    }

    /// Fills the copy for the place now, when it holds another tier, and says why when it can't.
    func repair() async throws {
        try writable()
        // The person asks, so a wait after a failure doesn't hold this try back.
        endFillWait()
        await restore()
        await hydrating?.value
        guard restoring else { return }
        let words = switch connectionStatus {
        case .offline: "Memos can't reach Marfa right now."
        case .needsSignIn: "Sign in to Marfa again."
        case .following, .connecting, .stopped: "Memos couldn't get your \(place.tier.rawValue) from Marfa."
        }
        let tail = connectionStatus == .needsSignIn ? "" : " It tries again when Marfa answers."
        throw StorageError.invalid(words + tail)
    }

    /// Fills the copy from the server before a conversion brings memos in, so it knows which memos Marfa
    /// already holds. Moving to Marfa needs the server this once.
    func fill() async throws {
        guard hasServer else {
            throw StorageError.invalid("Memos needs to sign in to Marfa to move your memos there. Storage has not changed.")
        }
        do {
            try await fillCopy(tier: place.tier)
        } catch let error as MarfaError where error.isKeyRefusal {
            throw StorageError.invalid("Marfa didn't accept the sign-in. Sign in again, then move your memos. Storage has not changed.")
        } catch {
            throw StorageError.invalid("Memos needs to reach Marfa once to move your memos there, and couldn't\(Self.reason(error)) Storage has not changed.")
        }
    }

    /// Takes a new place for the memos, once the copy holds what it needs. The library calls this in the same step
    /// as the manifest write, so the two never differ.
    nonisolated func adopt(_ place: MarfaPlace) { current.withLock { $0 = place } }

    /// Tells everything showing the memos that the place changed.
    func placeChanged() async {
        if restoring, await sliceIsRight() { restoring = false }
        notify()
    }

    /// Fills the copy for another tier with the same hydration the copy was made with, which keeps every queued
    /// write, so a memo with text still on its way reaches Marfa. Changes nothing when the copy can't be filled now:
    /// offline, signed out, busy or refused all leave the copy, and the place, as they were. A fill that fails after
    /// it started has cleared the copy, so the copy is filled for the place again.
    func refill(tier: MarfaPlace.Tier) async throws {
        try writable()
        var words: String? = switch connectionStatus {
        case .following: nil
        case .offline: "Memos can't reach Marfa right now, and needs it to change where memos are kept."
        case .needsSignIn: "Sign in to Marfa again to change where memos are kept."
        case .connecting: "Memos is still getting your memos from Marfa. Try again in a moment."
        case .stopped: "Marfa has stopped sending to this Mac, so where memos are kept can't change now."
        }
        if words == nil, hydrating != nil { words = "Memos is still getting your memos from Marfa. Try again in a moment." }
        if let words { throw StorageError.invalid("\(words) Nothing has changed.") }
        do {
            try await fillCopy(tier: tier)
            fillFailures = 0
            endFillWait()
        } catch {
            let refused = (error as? MarfaError)?.isKeyRefusal == true
            if refused { keyRefused = true }
            let started = !(await sliceIsRight())
            if started {
                restoring = true
                endFillWait()
                hydrate()
            }
            if started || refused { notify() }
            let tail = started
                ? " Memos is getting your \(place.tier.rawValue) again, and shows its memos when that finishes."
                : " Nothing has changed."
            if refused {
                throw StorageError.invalid("Marfa didn't accept the sign-in. Sign in again to change where memos are kept.\(tail)")
            }
            throw StorageError.invalid("Memos couldn't get the \(tier.rawValue) from Marfa\(Self.reason(error))\(tail)")
        }
    }

    // A full hydration can adopt a replacement instance. Keep it outside every read-and-recover operation.
    private func fillCopy(tier: MarfaPlace.Tier) async throws {
        try await withWritableText { try await calls.fill(copy, place, tier) }
    }

    // MARK: A copy that can't answer

    /// Why a copy can't be read or written now, and what the person can do. A copy never filled, one still filling
    /// and one whose key Marfa refused all answer nothing.
    private var unreadable: MemoStoreError {
        let words = switch connectionStatus {
        case .needsSignIn: "Sign in to Marfa again to see and save your memos. In Settings, open Storage and choose Sign In Again."
        case .offline: "Memos can't reach Marfa to get your memos. It tries again when you're online."
        case .following, .connecting, .stopped:
            fillFailures > 0 ? "Memos couldn't get your memos from Marfa. It will try again."
                : "Memos is still getting your memos from Marfa. Try again in a moment."
        }
        return .unavailable(words)
    }

    /// The core's own words for a copy that can't answer mean nothing to a person, so they are replaced here.
    private func readable<T>(_ operation: () async throws -> T) async throws -> T {
        do {
            if let readFailure { try readFailure() }
            return try await operation()
        } catch MarfaError.hydrationIncomplete { throw unreadable }
    }

    /// The end of a sentence about a failed fill: the error's own words, except where they speak of the copy.
    private static func reason(_ error: any Error) -> String {
        switch error as? MarfaError {
        case .hydrationIncomplete?, .copyExpired?, .streamIncomplete?: "."
        default: ": \(error.localizedDescription)"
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
        let found: Memo?
        if let item = try await held(id) { found = memo(of: item) } else { found = try await refusedMemos()[id]?.memo }
        guard let found else { return nil }
        observed[id] = found.markdown
        return found
    }

    /// Every memo, refused while a hydration is still filling the copy, or the copy holds another tier, since some
    /// would be missing.
    func allMemos() async throws -> [Memo] {
        guard !restoring else {
            throw StorageError.invalid("Memos is still getting your \(place.tier.rawValue) from Marfa. Try again when it finishes.")
        }
        let (rows, completeness) = try await memos()
        guard completeness != .partial else {
            throw StorageError.invalid("Memos is still getting your memos from Marfa. Try again when it finishes.")
        }
        return rows
    }

    /// A local export is the only automatic recovery for text that belongs to a different instance.
    struct LocalExport {
        var memos: [Memo]
        var instanceWrites: Set<QueuedWrite> = []
    }

    func localExport() async throws -> LocalExport {
        let projected = try await allMemos()
        let writes = Self.textForOtherInstances(in: try await copy.queue.all())
        guard !writes.isEmpty else { return LocalExport(memos: projected) }
        let confirmed = try await confirmedMemosForExport()
        var memos = Dictionary(uniqueKeysWithValues: projected.map { ($0.id, $0) })
        for (item, drafts) in Dictionary(grouping: writes, by: \.itemId) {
            guard let id = item.flatMap(UUID.init(uuidString:)) else { throw StorageError.changedDuringConversion }
            let visible = memos[id]
            memos[id] = confirmed[id] ?? visible
            var bodies = Set([memos[id]?.markdown].compactMap { $0 })
            for write in drafts {
                guard let text = Self.body(of: write), bodies.insert(text).inserted else { continue }
                let date = MemoFile.canonicalDate(Self.date(write.queuedAt) ?? .distantPast)
                let kept = memos[id] == nil ? id : Self.keptID(for: write)
                if memos[kept]?.markdown == text { continue }
                // A recovery from before this hold may itself have been edited.
                let key = memos[kept] == nil ? kept : UUID.memoID()
                memos[key] = Memo(id: key, markdown: text, favorite: visible?.favorite ?? false, createdAt: date, updatedAt: date)
            }
            if var visible, bodies.insert(visible.markdown).inserted {
                visible = Memo(id: .memoID(), markdown: visible.markdown, favorite: visible.favorite,
                               createdAt: visible.createdAt, updatedAt: visible.updatedAt)
                memos[visible.id] = visible
            }
        }
        return LocalExport(memos: Array(memos.values), instanceWrites: Set(writes))
    }

    /// The working copy projects old drafts over rows in the replacement instance. An empty copy reads
    /// the confirmed bodies without releasing, withdrawing or sending anything from the owner's copy.
    private func confirmedMemosForExport() async throws -> [Memo.ID: Memo] {
        guard let server else {
            throw StorageError.invalid("Memos needs to reach Marfa to copy changes held for a different instance. Your memos are still here.")
        }
        let folder = cache.appending(path: "replacement-read-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let answer = try await calls.readReplacement(copy, server, folder, place)
        // Only the instance has to match. An event after the freeze, such as the freeze's own drain or another app's
        // write, moves the position, and each held draft is exported as a memo of its own, so a newer row costs nothing.
        guard answer.frozen.instanceId != nil, answer.read.instanceId == answer.frozen.instanceId else {
            throw StorageError.changedDuringConversion
        }
        guard answer.rows.completeness == .complete else { throw StorageError.changedDuringConversion }
        let result = answer.rows.rows.filter(isMemo).compactMap { item -> Memo? in
            guard var memo = memo(of: item) else { return nil }
            memo.favorite = item.tags.contains(MarfaPlace.favoriteTag)
            return memo
        }
        return Dictionary(uniqueKeysWithValues: result.map { ($0.id, $0) })
    }

    private func memos() async throws -> (rows: [Memo], completeness: Completeness) {
        let rows = try await readable { try await copy.items.list(ListFilters(types: [MarfaPlace.noteType], tier: place.marfaTier)) }
        let memos = rows.rows.filter(isMemo).compactMap(memo(of:))
        let shown = Set(memos.map(\.id))
        let refused = try await refusedMemos().values.map(\.memo).filter { !shown.contains($0.id) }
        // Nothing from a copy still filling says nothing about what Marfa holds, so it isn't shown as a library with
        // no memos, which the window would answer with a new one.
        if memos.isEmpty, refused.isEmpty, rows.completeness == .partial { throw unreadable }
        return (memos + refused, rows.completeness)
    }

    private func isMemo(_ item: Item) -> Bool {
        item.type == MarfaPlace.noteType && item.tier == place.marfaTier && item.state == .active
    }

    private func held(_ id: Memo.ID) async throws -> Item? {
        guard let item = try await readable({ try await copy.items.get(id.marfaID) }), isMemo(item) else { return nil }
        return item
    }

    private func memo(of item: Item) -> Memo? {
        guard let id = UUID(uuidString: item.id) else { return nil }
        let created = item.occurredDate ?? item.createdDate ?? .distantPast
        // The copy keeps showing a favorite change Marfa holds back, so the memo shows what Marfa holds instead.
        let favorite = favoriteNotSaved[item.id] ?? item.tags.contains(MarfaPlace.favoriteTag)
        return Memo(id: id, markdown: item.properties["body"]?.string ?? "", favorite: favorite,
                    createdAt: MemoFile.canonicalDate(created),
                    updatedAt: MemoFile.canonicalDate(item.updatedDate ?? created))
    }

    /// A memo just written, as it was queued. A drain may already have met Marfa's refusal of its create or its
    /// edit, or have kept a text of Marfa's beside it, so the copy may show another text or none; the caller gets
    /// what it saved.
    private func queuedMemo(_ id: Memo.ID, markdown: String, favorite: Bool) async throws -> Memo {
        var memo: Memo
        if let item = try await held(id), let held = self.memo(of: item) { memo = held }
        else if let refused = try await refusedMemos()[id] { memo = refused.memo }
        else {
            let now = MemoFile.canonicalDate(.now)
            memo = Memo(id: id, markdown: markdown, favorite: favorite, createdAt: now, updatedAt: now)
        }
        memo.markdown = markdown
        memo.favorite = favorite
        return memo
    }

    // MARK: Writes

    func create(markdown: String) async throws -> Memo {
        let memo = try await withWritableText {
            let id = try await queueCreate(markdown, favorite: false, createdAt: .now)
            observed[id] = markdown
            return try await queuedMemo(id, markdown: markdown, favorite: false)
        }
        await publishCountThenDrain()
        return memo
    }

    /// Queues a new memo, under a new ID unless `id` names one, with its title, its creation date as `occurred_at`,
    /// and its images.
    private func queueCreate(_ markdown: String, favorite: Bool, createdAt: Date, id given: UUID? = nil,
                             countFailedImage: Bool = true) async throws -> UUID {
        let id = try await queueItem(markdown, favorite: favorite, createdAt: createdAt, id: given)
        try await attachQueued(ImageReference.references(in: markdown), to: id, countFailure: countFailedImage)
        return id
    }

    /// Queues a new memo without its images.
    private func queueItem(_ markdown: String, favorite: Bool, createdAt: Date, id given: UUID?) async throws -> UUID {
        let created = MemoFile.canonicalDate(createdAt)
        let id = given ?? UUID.memoID(at: created)
        _ = try await copy.items.create(Draft(type: MarfaPlace.noteType, properties: Self.properties(markdown),
                                              tags: place.tags + (favorite ? [MarfaPlace.favoriteTag] : []),
                                              tier: place.marfaTier, id: id.marfaID, occurredAt: ItemDate.instant(created)))
        return id
    }

    /// A memo's body and the title Memos shows for it.
    private static func properties(_ markdown: String) -> JSONObject {
        ["body": .string(markdown), "title": .string(Memo.title(for: markdown))]
    }

    /// A new body for `item`. The title follows it only while it is the one Memos would write for the body
    /// before, or there is none, so a title another app or the person chose stays.
    private static func edit(_ markdown: String, of item: Item) -> JSONObject {
        let title = item.properties["title"]?.string ?? ""
        guard title.isEmpty || title == Memo.title(for: item.properties["body"]?.string ?? "") else { return ["body": .string(markdown)] }
        return properties(markdown)
    }

    func update(_ id: Memo.ID, markdown: String) async throws -> Memo {
        try await update(id, markdown: markdown, expecting: observed[id])
    }

    func update(_ id: Memo.ID, markdown: String, expecting baseline: String?) async throws -> Memo {
        try await withWritableText {
            try await vanishing { try await self.write(id, markdown: markdown, expecting: baseline) }
        }
    }

    /// Runs a write once more when the row it read leaves the copy before the write lands, which a drain that
    /// meets Marfa's refusal of the memo's create does; the second run finds the memo among those Marfa refused.
    private func vanishing<T>(_ write: () async throws -> T) async throws -> T {
        do { return try await write() } catch MarfaError.notFound { return try await write() }
    }

    private func write(_ id: Memo.ID, markdown: String, expecting baseline: String?) async throws -> Memo {
        // The caller keeps the text as a memo of its own on either error, as the rule's keepApart says.
        guard let item = try await held(id), let current = memo(of: item) else {
            guard let refused = try await refusedMemos()[id] else { throw MemoStoreError.missing(id) }
            switch TextRule.decide(here: markdown, there: refused.memo.markdown, base: baseline) {
            case .keepApart: throw StorageError.conflict(nil)
            case .nothing:
                if refused.memo.markdown == markdown { observed[id] = markdown }
                return refused.memo
            case .write: return try await sendAgain(refused, markdown: markdown, favorite: refused.memo.favorite)
            }
        }
        switch TextRule.decide(here: markdown, there: current.markdown, base: baseline) {
        case .keepApart: throw StorageError.conflict(nil)
        case .nothing:
            if current.markdown == markdown { observed[id] = markdown }
            return current
        case .write: break
        }
        // A drain or the follow may move the row on before this lands; the edit goes on the version read, and Marfa
        // keeps both texts if its own changed since, where the type's merge policy keeps both copies of `body`.
        _ = try await copy.items.updateAsRead(id.marfaID, Edit(properties: Self.edit(markdown, of: item), baseVersion: item.version))
        let added = ImageReference.references(in: markdown).subtracting(ImageReference.references(in: current.markdown))
        try await attachQueued(added, to: id)
        observed[id] = markdown
        let memo = try await queuedMemo(id, markdown: markdown, favorite: current.favorite)
        await publishCountThenDrain()
        return memo
    }

    func setFavorite(_ id: Memo.ID, _ favorite: Bool) async throws -> Memo {
        try await withWritableText {
            try await vanishing { try await self.mark(id, favorite) }
        }
    }

    private func mark(_ id: Memo.ID, _ favorite: Bool) async throws -> Memo {
        guard var item = try await held(id) else {
            guard let refused = try await refusedMemos()[id] else { throw MemoStoreError.missing(id) }
            guard refused.memo.favorite != favorite else { return refused.memo }
            return try await sendAgain(refused, markdown: refused.memo.markdown, favorite: favorite)
        }
        // A favorite change Marfa didn't take gives way to the new one, so the tag starts from what Marfa holds.
        if favoriteNotSaved[item.id] != nil {
            await letGo(try await queued().filter { write in
                write.itemId == item.id && Self.isFavorite(write) && [.refused, .held].contains(Self.answer(write.verdict))
            })
            await refreshUnsent()
            guard let again = try await held(id) else { throw MemoStoreError.missing(id) }
            item = again
        }
        let tagged = item.tags.contains(MarfaPlace.favoriteTag)
        if favorite, !tagged { _ = try await copy.tags.add(MarfaPlace.favoriteTag, to: id.marfaID) }
        if !favorite, tagged { _ = try await copy.tags.remove(MarfaPlace.favoriteTag, from: id.marfaID) }
        let memo = try await queuedMemo(id, markdown: item.properties["body"]?.string ?? "", favorite: favorite)
        await publishCountThenDrain()
        return memo
    }

    /// A memo whose create Marfa refused, which deleting discards rather than moving to the Trash.
    func isOnlyHere(_ id: Memo.ID) async throws -> Bool {
        if try await held(id) != nil { return false }
        return try await refusedMemos()[id] != nil
    }

    func delete(_ id: Memo.ID) async throws {
        try await withWritableText {
            try await vanishing { try await self.remove(id) }
        }
    }

    private func remove(_ id: Memo.ID) async throws {
        guard try await held(id) != nil else {
            guard let refused = try await refusedMemos()[id] else { return }
            await letGo(refused.writes)
            observed[id] = nil
            await refreshUnsent()
            notify()
            return
        }
        _ = try await copy.items.delete(id.marfaID)
        observed[id] = nil
        await publishCountThenDrain()
    }

    // MARK: Trash

    /// A delete still on its way shows only in the copy; every other is read from Marfa, so listing needs it.
    func trashed() async throws -> [TrashedMemo] {
        let signIn = StorageError.invalid("Sign in to Marfa again to see the Trash. Choose Done, then Sign In Again.")
        let offline = StorageError.invalid("Memos can't reach the Trash right now. Try again when you're online.")
        let unread = StorageError.invalid("Memos couldn't get the Trash from Marfa. Try again in a moment.")
        if connectionStatus == .needsSignIn { throw signIn }
        var items: [Item]
        do {
            items = try await copy.items.list(ListFilters(types: [MarfaPlace.noteType], states: [.trashed], tier: place.marfaTier)).rows
            var cursor: String?
            repeat {
                let page = try await calls.bin(copy, cursor)
                items += page.items
                cursor = page.nextCursor
            } while cursor != nil
        } catch let error as MarfaError where error.isKeyRefusal {
            throw signIn
        } catch {
            marfaLog.error("trash: \(error.localizedDescription, privacy: .public)")
            if (error as? MarfaError)?.isOffline == true || connectionStatus == .offline { throw offline }
            // The refusal of the key may have arrived while the Trash was being read.
            throw connectionStatus == .needsSignIn ? signIn : unread
        }
        // Marfa lists a memo until it has taken the restore.
        let restoring = Set(try await queued().filter { $0.kind == .restoreItem && Self.answer($0.verdict) == .unanswered }
            .compactMap(\.itemId))
        var seen = restoring
        return items.compactMap { item -> TrashedMemo? in
            guard item.type == MarfaPlace.noteType, item.tier == place.marfaTier, item.state == .trashed,
                  seen.insert(item.id).inserted, let memo = memo(of: item) else { return nil }
            return TrashedMemo(memo: memo, trashedAt: Self.date(item.trashedAt) ?? item.updatedDate ?? memo.updatedAt)
        }.sorted { $0.trashedAt > $1.trashedAt }
    }

    func restore(_ id: Memo.ID) async throws {
        try await withWritableText {
            _ = try await copy.items.restore(id.marfaID)
            observed[id] = nil
            await publishCountThenDrain()
        }
        notify()
    }

    /// Destroying an item takes a power Memos doesn't ask for at sign-in.
    func deletePermanently(_ id: Memo.ID) async throws {
        throw StorageError.invalid("Memos can't delete this memo permanently.")
    }

    private func writable() throws {
        guard !frozen, !closed else { throw StorageError.invalid("Memos is moving your memos. Try again when it finishes.") }
    }

    // A save compares the text and enqueues it across two SDK calls. Another save, recovery or freeze
    // must see both steps together, including when a refused create has to be sent again.
    private func beginTextMutation() async {
        if mutatingText {
            await withCheckedContinuation { textWaiters.append($0) }
        } else {
            mutatingText = true
        }
    }

    private func endTextMutation() {
        if textWaiters.isEmpty { mutatingText = false }
        else { textWaiters.removeFirst().resume() }
    }

    private func withWritableText<T>(_ operation: () async throws -> T) async throws -> T {
        await beginTextMutation()
        defer { endTextMutation() }
        try writable()
        return try await readable(operation)
    }

    /// Writes are refused while a conversion reads the memos, and nothing is sent: the follow is let go, since a
    /// followed copy drains by itself. A drain already running finishes first, and an edit it finds Marfa didn't
    /// keep becomes a new memo before the read, so what the conversion copies is everything the copy holds.
    func freeze() async {
        frozen = true
        endFillWait()
        following?.cancel()
        await following?.value
        following = nil
        await drained()
        if let first = await keepLostEdits().problems.first { problem = first }
    }

    func thaw() {
        frozen = false
        if following == nil, !closed { follow() }
        requestDrain()
    }

    /// Why a conversion would leave text behind in the queue, or nil when it wouldn't: an edit Marfa won't hold, or the
    /// text a put-back hides, that couldn't be kept as a memo, or a text Marfa hasn't answered for a memo the copy no longer shows and the
    /// person didn't delete. A memo Marfa refused to create isn't: it is among the memos, with the newest text queued for it, as
    /// long as the queue keeps it.
    func textLeftBehind(exportedInstanceWrites: Set<QueuedWrite> = []) async throws -> StorageError? {
        let writes = try await queued()
        let fromOtherInstances = Set(Self.textForOtherInstances(in: writes))
        guard fromOtherInstances == exportedInstanceWrites else { return .changedDuringConversion }
        let refused = await refusedCreates(in: writes)
        let deleted = Set(writes.filter { $0.kind == .deleteItem }.compactMap(\.itemId))
        for (item, texts) in Self.texts(in: writes.filter { !fromOtherInstances.contains($0) }) {
            let unsent = TextRule.unsent(texts)
            let lost = refused.contains(item) ? [] : unsent.lost
            if !unsent.reconstructing && !lost.isEmpty { return .changedDuringConversion }
            for draft in unsent.beforeReconstruction + lost {
                guard let write = writes.first(where: { $0.seq == draft.seq }) else { return .changedDuringConversion }
                let kept = Self.keptID(for: write).marfaID
                if !refused.contains(kept), try await !shows(kept), try await !binned(kept) { return .changedDuringConversion }
            }
            if refused.contains(item) { continue }
            guard let newest = unsent.newest, !deleted.contains(item), try await !shows(item) else { continue }
            let last = writes.first { $0.seq == newest.seq }
            if case .blocked(.credentialRefused, _)? = last?.verdict {
                return .invalid("A change to “\(Memo.title(for: newest.text))” can't be sent until you sign in to Marfa again. Sign in again, then move your memos. Storage has not changed.")
            }
            return .changedDuringConversion
        }
        return nil
    }

    /// Whether the person moved a memo of this place to the bin, which is as good as keeping it.
    private func binned(_ item: String) async throws -> Bool {
        if let held = try await copy.items.get(item), held.state == .trashed { return held.type == MarfaPlace.noteType && held.tier == place.marfaTier }
        let bin = try await copy.items.list(ListFilters(types: [MarfaPlace.noteType], states: [.trashed], tier: place.marfaTier))
        return bin.rows.contains { $0.id == item }
    }

    private func shows(_ item: String) async throws -> Bool {
        guard let held = try await copy.items.get(item) else { return false }
        return isMemo(held)
    }

    /// Why Marfa didn't take a memo that stays only on this Mac, or nil when Marfa took it or hasn't answered yet.
    func notSent(_ id: Memo.ID) async -> String? {
        if let refused = try? await refusedMemos()[id] {
            return "Marfa didn't accept this memo: \(Self.detail(refused.refusal)). It stays on this Mac, and Memos sends it again when you change it."
        }
        guard favoriteNotSaved[id.marfaID] != nil else { return nil }
        return "Marfa didn't accept the change to this memo's favorite."
    }

    // MARK: Memos Marfa refused

    /// A memo whose create Marfa refused. The copy no longer shows it, so it is read from the writes the queue keeps
    /// for it until it is sent again or deleted, whether or not a drain has answered them yet.
    private struct Refused {
        var memo: Memo
        var refusal: Refusal
        /// Its writes, in queue order.
        var writes: [QueuedWrite]
    }

    /// The queue, without the writes being let go of. Everything that asks what the queue holds reads it here.
    private func queued() async throws -> [QueuedWrite] {
        try await copy.queue.all().filter { !beingLetGo($0) }
    }

    // A restore can make a previously hidden edit depend on a new create. Reconsider it with that create.
    private func beingLetGo(_ write: QueuedWrite) -> Bool {
        !Self.heldForAnotherInstance(write) && lettingGo[write.id] == write.dependsOn
    }

    /// A write blocked on the credential goes at the next drain after the person signs in again, and one blocked on
    /// a spent key at the drain after Memos releases it under a fresh key, so each stays the memo's text. Every other
    /// blocked write, and a dead one, goes only when released, which Memos never asks for, so Marfa won't hold it.
    private static func answer(_ verdict: Verdict?) -> TextRule.Answer {
        switch verdict {
        case .accepted?, .merged?, .conflicted?: .taken
        case .refused?: .refused
        case nil, .blocked(.credentialRefused, _)?, .blocked(.keySpent, _)?: .unanswered
        case .blocked?, .dead?: .held
        }
    }

    /// Each item's queued texts, in queue order, items in the order their first text was queued.
    static func texts(in writes: [QueuedWrite]) -> [(item: String, texts: [TextRule.Queued])] {
        var texts: [(item: String, texts: [TextRule.Queued])] = []
        var earlierDependencies: Set<String> = []
        for write in writes.sorted(by: { $0.seq < $1.seq }) where write.kind == .createItem || write.kind == .updateItem {
            guard let item = write.itemId, let body = body(of: write) else { continue }
            let reconstructs: Bool
            if write.kind == .updateItem {
                // Memos never replaces a memo's properties, so such an edit is the core putting back a restored row.
                reconstructs = write.body["properties_mode"]?.string == "replace"
            } else if case .blocked(.serverRestored, _)? = write.verdict { reconstructs = true }
            else { reconstructs = earlierDependencies.contains(write.id) }
            earlierDependencies.formUnion(write.dependsOn)
            let text = TextRule.Queued(text: body, answer: answer(write.verdict), creates: write.kind == .createItem,
                                       reconstructs: reconstructs,
                                       seq: write.seq, answeredAfterSeq: write.answeredAfterSeq)
            if let index = texts.firstIndex(where: { $0.item == item }) { texts[index].texts.append(text) }
            else { texts.append((item, [text])) }
        }
        return texts
    }

    /// The items of refused creates the copy doesn't hold: memos Marfa refused, whose edits stay their text.
    private func refusedCreates(in writes: [QueuedWrite]) async -> Set<String> {
        var items: Set<String> = []
        for write in writes where write.kind == .createItem && !beingLetGo(write) {
            guard case .refused? = write.verdict, let item = write.itemId, (try? await copy.items.get(item)) ?? nil == nil else { continue }
            items.insert(item)
        }
        return items
    }

    private static func body(of write: QueuedWrite) -> String? { write.body["properties"]?.object?["body"]?.string }

    private static func heldForAnotherInstance(_ write: QueuedWrite) -> Bool {
        if case .blocked(.instanceChanged, _)? = write.verdict { true } else { false }
    }

    /// The text writes blocked as `instanceChanged`, and only those: a held tag write sets nothing aside, and an edit
    /// written for the instance now there follows `TextRule` like any other.
    private static func textForOtherInstances(in writes: [QueuedWrite]) -> [QueuedWrite] {
        writes.filter { ($0.kind == .createItem || $0.kind == .updateItem) && heldForAnotherInstance($0) && body(of: $0) != nil }
    }

    /// Every memo Marfa refused to create and the copy doesn't hold, read from every write the queue
    /// keeps for it, answered or not: its newest text, its favorite, and whether the person deleted it.
    private func refusedMemos() async throws -> [Memo.ID: Refused] {
        let writes = try await queued()
        var found: [Memo.ID: Refused] = [:]
        for write in writes where write.kind == .createItem {
            guard case .refused(let refusal)? = write.verdict, let item = write.itemId, let id = UUID(uuidString: item),
                  write.body["type"]?.string == MarfaPlace.noteType,
                  let body = Self.body(of: write), (try? await copy.items.get(item)) ?? nil == nil else { continue }
            let created = Self.date(write.body["occurred_at"]?.string) ?? Self.date(write.queuedAt) ?? .now
            found[id] = Refused(memo: Memo(id: id, markdown: body, favorite: false, createdAt: MemoFile.canonicalDate(created),
                                           updatedAt: MemoFile.canonicalDate(Self.date(write.queuedAt) ?? created)),
                                refusal: refusal, writes: [])
        }
        guard !found.isEmpty else { return [:] }
        var deleted: Set<Memo.ID> = []
        for write in writes {
            guard let id = write.itemId.flatMap(UUID.init(uuidString:)), found[id] != nil else { continue }
            found[id]?.writes.append(write)
            switch write.kind {
            case .createItem, .updateItem:
                guard Self.body(of: write) != nil else { continue }
                found[id]?.memo.updatedAt = MemoFile.canonicalDate(Self.date(write.queuedAt) ?? .now)
            case .addTag where write.tag == MarfaPlace.favoriteTag:
                found[id]?.memo.favorite = true
            case .removeTag where write.tag == MarfaPlace.favoriteTag:
                found[id]?.memo.favorite = false
            case .deleteItem:
                deleted.insert(id)
            default:
                break
            }
        }
        for (item, texts) in Self.texts(in: writes) {
            guard let id = UUID(uuidString: item), let newest = TextRule.unsent(texts).newest else { continue }
            found[id]?.memo.markdown = newest.text
        }
        for id in deleted { found[id] = nil }
        return found
    }

    private static func date(_ text: String?) -> Date? { text.flatMap { try? Date($0, strategy: .iso8601) } }

    /// Queues a refused memo again with `markdown`, under its own ID when the copy takes that, and lets go of the
    /// writes Marfa refused.
    private func sendAgain(_ refused: Refused, markdown: String, favorite: Bool) async throws -> Memo {
        let id: UUID
        do {
            id = try await queueCreate(markdown, favorite: favorite, createdAt: refused.memo.createdAt, id: refused.memo.id)
        } catch {
            id = try await queueCreate(markdown, favorite: favorite, createdAt: refused.memo.createdAt)
            recreated[refused.memo.id] = id
        }
        await letGo(refused.writes)
        observed[refused.memo.id] = nil
        observed[id] = markdown
        let memo = try await queuedMemo(id, markdown: markdown, favorite: favorite)
        await publishCountThenDrain()
        return memo
    }

    /// Lets go of writes, each before any it depends on: a refused write is discarded, and a held one withdrawn,
    /// which puts its row back to what Marfa holds. A write the queue doesn't let go of yet, because it is unanswered,
    /// a write waits on it, or withdrawing it needs the server, counts for nothing until it does.
    private func letGo(_ writes: [QueuedWrite]) async {
        for write in writes.reversed() where !Self.heldForAnotherInstance(write) {
            let gone: Bool
            switch Self.answer(write.verdict) {
            case .refused: gone = (try? await copy.queue.discard(write.id)) == true
            case .held: gone = (try? await copy.queue.withdraw(write.id))?.contains(write.id) == true
            case .unanswered, .taken: gone = false
            }
            if !gone { lettingGo[write.id] = write.dependsOn }
        }
    }

    /// Takes the memos whose lost text became a new memo, old ID to new.
    func takeRecreated() -> [Memo.ID: Memo.ID] {
        defer { recreated.removeAll() }
        return recreated
    }

    // MARK: Sending

    /// Holds the store's drains while `held`, then runs one if any was asked for meanwhile. The followed copy drains by
    /// itself only after a drain left a write undelivered, so a test can see a write still queued.
    func holdDrains(_ held: Bool) {
        drainsHeld = held
        if !held, drainAsked {
            drainAsked = false
            requestDrain()
        }
    }

    /// Publishes the count, then asks for a drain. The drain counts again afterwards, so asking first holds the write.
    private func publishCountThenDrain() async {
        await refreshUnsent()
        requestDrain()
    }

    /// Drains run one at a time; a request during one runs another after it. None runs while frozen.
    func requestDrain() {
        guard hasServer, !closed, !frozen else { return }
        guard !drainsHeld else {
            drainAsked = true
            return
        }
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
                if await releaseSpentKeys() { drainAgain = true }
            } catch let error as MarfaError where error.isKeyRefusal {
                keyRefused = true
            } catch {
                marfaLog.error("drain: \(error.localizedDescription, privacy: .public)")
            }
        } while drainAgain && !closed && !frozen
        await refreshUnsent()
        draining = nil
        // A request made while the queue was counted found this drain still running.
        if drainAgain { requestDrain() }
        notify()
    }

    private func settle(_ report: DrainReport) async {
        if report.stopped != nil { keyRefused = true }
        var problems: [String] = []
        let refusedCreate = report.verdicts.contains { verdict in
            guard verdict.kind == .createItem, case .refused? = verdict.verdict else { return false }
            return true
        }
        let refused = refusedCreate ? (try? await refusedMemos()) ?? [:] : [:]
        // A frozen copy is being read by a conversion, which keeps the lost edits itself before it reads.
        let kept = frozen ? (problems: [], told: []) : await keepLostEdits()
        let queue = try? await copy.queue.all()
        let left = queue.map { Set($0.map(\.id)) }
        for verdict in report.verdicts {
            // A held edit whose text is in a new memo is told there, and one withdrawn because Marfa took a later
            // edit typed over it isn't told at all. One still in the queue is told here.
            if verdict.kind == .updateItem, Self.answer(verdict.verdict) == .held,
               kept.told.contains(verdict.id) || left.map({ !$0.contains(verdict.id) }) == true { continue }
            switch verdict.verdict {
            case .conflicted?:
                problems.append("This memo changed in Marfa while you were editing it. Marfa kept both versions, and your edit is in a separate memo.")
            case .refused(let refusal)?:
                if Self.deletedAlready(verdict.kind, verdict.verdict) { continue }
                // A memo Marfa refused is told once, by its create; the writes that waited on it were refused with it.
                if let id = verdict.itemId.flatMap(UUID.init(uuidString:)), let memo = refused[id]?.memo {
                    if verdict.kind == .createItem {
                        problems.append("Marfa didn't accept “\(memo.title)”: \(Self.detail(refusal)). It stays in Memos on this Mac.")
                    }
                // A refused edit is told once, when its text is kept, and not at all when a later text holds it.
                } else if verdict.kind != .updateItem {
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
        let binned = queue?.filter { Self.deletedAlready($0.kind, $0.verdict) || Self.refusedRestore($0) } ?? []
        if !frozen, !binned.isEmpty {
            await beginTextMutation()
            await letGo(binned)
            endTextMutation()
        }
        problems = kept.problems + problems
        // Writes that waited on a refused one are refused after it, so the first problem is the cause. It stays
        // until a newer one replaces it, since a later clean drain doesn't undo it.
        if let first = problems.first { problem = first }
    }

    private static func isGone(_ refusal: Refusal) -> Bool {
        refusal.trashed || refusal.code == "not_found" || refusal.reason == "not_found"
    }

    /// A delete Marfa refused because the item is already in the bin or gone, as when the memo it was attached to took
    /// it there, has done what it was for.
    private static func deletedAlready(_ kind: WriteKind, _ verdict: Verdict?) -> Bool {
        guard kind == .deleteItem, case .refused(let refusal)? = verdict else { return false }
        return isGone(refusal)
    }

    /// A restore Marfa refused changed nothing and holds no text, so it is told once and let go of.
    private static func refusedRestore(_ write: QueuedWrite) -> Bool {
        guard write.kind == .restoreItem, case .refused? = write.verdict else { return false }
        return true
    }

    /// Keeps each edit Marfa won't hold as a new memo, then lets go of the memo's texts Marfa refused, and of those
    /// it held back once no later text may still be sent. A memo Marfa refused to create keeps its texts where they
    /// are. Returns a problem for each edit kept, and the writes those problems tell of.
    private func keepLostEdits() async -> (problems: [String], told: Set<String>) {
        await beginTextMutation()
        defer { endTextMutation() }
        guard !closed, let all = try? await copy.queue.all() else { return ([], []) }
        let retried = all.filter(beingLetGo)
        lettingGo.removeAll()
        await letGo(retried)
        let writes = all.filter { !retried.contains($0) }
        let fromOtherInstances = Set(Self.textForOtherInstances(in: all).map(\.id))
        let refusedCreates = await refusedCreates(in: writes)
        var problems: [String] = []
        var told: Set<String> = []
        // A taken edit a put-back hides is found again only from its own write, so a memo whose keep failed keeps
        // every write until the next try.
        var unkept: Set<String> = []
        let current = writes.filter { !fromOtherInstances.contains($0.id) }
        for (item, texts) in Self.texts(in: current) {
            let unsent = TextRule.unsent(texts)
            let lostWrites = current.filter { write in
                guard write.itemId == item, Self.body(of: write) != nil else { return false }
                if refusedCreates.contains(item) { return false }
                switch Self.answer(write.verdict) {
                case .refused: return write.kind == .createItem || write.kind == .updateItem
                case .held: return write.kind == .updateItem
                case .unanswered, .taken: return false
                }
            }
            let drafts = unsent.beforeReconstruction + (refusedCreates.contains(item) ? [] : unsent.lost)
            guard !lostWrites.isEmpty || !drafts.isEmpty else { continue }
            var keptAll = true
            var keptTexts: Set<String> = []
            // Marfa won't hold a lost edit, so under the rule it becomes a memo of its own.
            for draft in drafts {
                let lost = draft.text
                guard let carrier = writes.first(where: { $0.seq == draft.seq }),
                      TextRule.decide(here: lost, there: nil, base: nil) == .keepApart else { continue }
                let title = Memo.title(for: lost)
                var cause = "A change to “\(title)” couldn't be sent to Marfa"
                if case .refused(let refusal)? = carrier.verdict { cause = Self.cause(refusal, title: title) }
                else if Self.answer(carrier.verdict) == .taken {
                    cause = "Marfa went back to an earlier point and put back an older text of “\(title)”"
                }
                // The kept memo's ID comes from the write, so a write the queue let go of only after a relaunch is
                // never kept twice.
                let kept = Self.keptID(for: carrier)
                do {
                    if let keepFailure { try keepFailure() }
                    guard try await !holds(kept, queue: all) else {
                        keptTexts.insert(lost)
                        continue
                    }
                    _ = try await queueItem(lost, favorite: false, createdAt: .now, id: kept)
                } catch {
                    problems.append("\(cause), and your changes couldn't be saved: \(error.localizedDescription)")
                    keptAll = false
                    told.formUnion(lostWrites.filter { Self.body(of: $0) == lost }.map(\.id))
                    continue
                }
                observed[kept] = lost
                requestDrain()
                if let old = UUID(uuidString: item) { recreated[old] = kept }
                keptTexts.insert(lost)
                told.formUnion(lostWrites.filter { Self.body(of: $0) == lost }.map(\.id))
                // The new memo may be refused in turn, so this says only where the text is.
                do {
                    try await attach(ImageReference.references(in: lost), to: kept)
                    problems.append("\(cause), so your changes are in a new memo.")
                } catch {
                    problems.append("\(cause), so your changes are in a new memo. Its images couldn't be added to Marfa: \(error.localizedDescription)")
                }
            }
            if !keptAll { unkept.insert(item) }
            // Withdrawing an edit while its reconstruction waits can remove the still-missing item's local row.
            guard keptAll, !unsent.reconstructing else { continue }
            // Withdrawing a held edit puts back the row Marfa holds, so it waits while the memo's newest text is
            // unanswered and may still be sent.
            let pending = unsent.newest?.answer == .unanswered
            await letGo(lostWrites.filter { write in
                !pending || Self.answer(write.verdict) == .refused || Self.body(of: write).map(keptTexts.contains) == true
            })
        }
        // A drain since the read, such as the follow's own, leaves its answers for the next read.
        _ = try? await copy.queue.forgetAnswered(ids: writes.filter { $0.itemId.map(unkept.contains) != true }.map(\.id))
        await refreshUnsent()
        return (problems, told)
    }

    private static func keptID(for write: QueuedWrite) -> UUID {
        UUID(uuidString: ItemID.make(at: date(write.queuedAt) ?? .distantPast, seed: write.id))!
    }

    /// Whether the copy or the queue holds the item, in any state, the bin included.
    private func holds(_ id: UUID, queue: [QueuedWrite]) async throws -> Bool {
        if queue.contains(where: { $0.itemId == id.marfaID }) { return true }
        if try await copy.items.get(id.marfaID) != nil { return true }
        return try await copy.items.list(ListFilters(types: [MarfaPlace.noteType], states: [.trashed])).rows.contains { $0.id == id.marfaID }
    }

    private static func cause(_ refusal: Refusal?, title: String) -> String {
        guard let refusal, !isGone(refusal) else { return "“\(title)” was deleted in Marfa" }
        return "Marfa didn't accept a change to “\(title)”: \(detail(refusal))"
    }

    /// A refusal in words: Marfa's message, or else its reason.
    private static func detail(_ refusal: Refusal) -> String {
        let message = refusal.message?.trimmingCharacters(in: CharacterSet(charactersIn: ". ")) ?? ""
        return message.isEmpty ? refusal.reason.replacingOccurrences(of: "_", with: " ") : message
    }

    private static func words(for refusal: Refusal) -> String {
        if let message = refusal.message, !message.isEmpty { return "Marfa didn't accept a change: \(message)" }
        return "Marfa didn't accept a change (\(refusal.reason.replacingOccurrences(of: "_", with: " ")))."
    }

    /// Sets the test pause. Nil in the app.
    func setRefreshPause(_ pause: (@Sendable () async -> Void)?) {
        refreshPause = pause
    }

    /// Sets the test failure for a count read. Nil in the app.
    func setRefreshCountFailure(_ failure: (@Sendable () throws -> Void)?) {
        refreshCountFailure = failure
    }

    /// Sets the test failure that makes the copy unreadable. Nil in the app.
    func setReadFailure(_ failure: (@Sendable () throws -> Void)?) {
        readFailure = failure
    }

    /// Sets the test failure for keeping a lost edit. Nil in the app.
    func setKeepFailure(_ failure: (@Sendable () throws -> Void)?) {
        keepFailure = failure
    }

    /// Sets the test notice for a superseded refresh that is waiting. Nil in the app.
    func setRefreshWaiting(_ waiting: (@Sendable () -> Void)?) {
        refreshWaiting = waiting
    }

    /// Counts the queue: every write Marfa hasn't taken, those that can still go, and those that can't, by why.
    /// `status` reads this cache, so a method that changes the queue awaits this before it returns. The follow
    /// refreshes too, once the copy reports the change, and that report can arrive after the method has returned.
    /// A refresh publishes only while it is still the latest. An older one waits for that publish, then writes nothing.
    /// A failed read tries this generation again and publishes nothing.
    private func refreshUnsent() async {
        refreshGeneration += 1
        let generation = refreshGeneration
        guard let all = await queueForCount(generation) else { return }
        if let refreshPause { await refreshPause() }
        guard generation == refreshGeneration else {
            await deferToNewer(generation)
            return
        }
        let writes = all.filter { !beingLetGo($0) }
        let unsent = writes.filter {
            switch $0.verdict {
            case nil, .blocked?: true
            default: false
            }
        }.count
        let byID = Dictionary(writes.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        let refusedItems = await refusedCreates(in: writes)
        guard generation == refreshGeneration else {
            await deferToNewer(generation)
            return
        }
        var stuck: [MarfaStatus.Stuck: Int] = [:]
        var waiting = 0
        var shown: Set<String> = []
        for write in writes {
            if let reason = Self.stuck(write, in: byID, refused: refusedItems, seen: []) {
                stuck[reason, default: 0] += 1
                if reason == .tagsOrImages, write.verdict != nil, !Self.heldForAnotherInstance(write) { shown.insert(write.id) }
            } else if write.verdict == nil || Self.onSpentKey(write) {
                waiting += 1
            }
        }
        let favoriteNotSaved = Self.favoritesNotSaved(in: writes)
        self.unsent = unsent
        self.waiting = waiting
        self.stuck = stuck
        self.tagOrImageWrites = shown
        self.favoriteNotSaved = favoriteNotSaved
        refreshGate.settle(generation)
    }

    /// The queue for this generation. A failed read tries again; a newer refresh ends it.
    /// A cancelled read stops. While this generation is still the latest, it settles without a count, so an older refresh is not left waiting.
    private func queueForCount(_ generation: Int) async -> [QueuedWrite]? {
        while generation == refreshGeneration {
            do {
                if let refreshCountFailure { try refreshCountFailure() }
                return try await copy.queue.all()
            } catch {
                if Task.isCancelled || Self.readWasCancelled(error) { break }
                guard generation == refreshGeneration else { break }
                // Lets another refresh start before this generation reads again.
                await Task.yield()
            }
        }
        guard generation == refreshGeneration else {
            await deferToNewer(generation)
            return nil
        }
        refreshGate.settle(generation)
        return nil
    }

    /// The queue throws this when the task that asked was cancelled, which is not a failed count.
    private static func readWasCancelled(_ error: any Error) -> Bool {
        if error is CancellationError { return true }
        if case .canceled = error as? MarfaError { return true }
        return false
    }

    /// Publishes nothing. Waits until a newer refresh has published.
    private func deferToNewer(_ generation: Int) async {
        await refreshGate.wait(after: generation, onWait: refreshWaiting)
    }

    /// Why a write can't go to Marfa, or nil when it can or Marfa took it. A write waiting behind another can't go
    /// for the reason that one can't: behind a write it depends on that has no answer or is blocked, or behind the
    /// write it follows while that has no answer or waits for a sign-in. Behind a write it only follows that is
    /// held back for any other reason, the core sends it (`queue-and-verdicts/answer-frees-follower`). A write on a
    /// spent key can go: Memos releases it under a fresh key. A refused or held change to a memo's tags or images is
    /// counted apart, unless its memo is one Marfa refused to create.
    private static func stuck(_ write: QueuedWrite, in writes: [String: QueuedWrite], refused: Set<String>,
                              seen: Set<String>) -> MarfaStatus.Stuck? {
        switch write.verdict {
        case .blocked(.instanceChanged, _)?:
            if isTagOrImage(write) && !(write.itemId.map(refused.contains) ?? false) { return .tagsOrImages }
            return write.kind == .createItem || write.kind == .updateItem ? .heldBack : .heldForOtherInstance
        case .blocked(.credentialRefused, _)?: return .signIn
        case .blocked(.keySpent, _)?: return nil
        case .refused?, .blocked?, .dead?:
            if deletedAlready(write.kind, write.verdict) { return nil }
            if isTagOrImage(write), !(write.itemId.map(refused.contains) ?? false) { return .tagsOrImages }
            if case .refused? = write.verdict { return .refused }
            return .heldBack
        case .accepted?, .merged?, .conflicted?: return nil
        case nil:
            guard write.waiting else { return nil }
            let seen = seen.union([write.id])
            let depended = write.dependsOn.filter { !seen.contains($0) }.compactMap { writes[$0] }.filter { ahead in
                switch ahead.verdict {
                case nil, .blocked?: true
                default: false
                }
            }
            let followed = [write.follows].compactMap(\.self).filter { !seen.contains($0) }.compactMap { writes[$0] }.filter { ahead in
                switch ahead.verdict {
                case nil, .blocked(.credentialRefused, _)?, .blocked(.keySpent, _)?: true
                default: false
                }
            }
            return (depended + followed).lazy.compactMap { stuck($0, in: writes, refused: refused, seen: seen) }.first
        }
    }

    /// A write that changes a memo's tags or images rather than its text.
    private static func isTagOrImage(_ write: QueuedWrite) -> Bool {
        switch write.kind {
        case .addTag, .removeTag, .replaceTags, .uploadBlob, .createEdge, .updateEdge, .deleteEdge: true
        case .createItem: write.body["type"]?.string != MarfaPlace.noteType
        default: false
        }
    }

    private static func isFavorite(_ write: QueuedWrite) -> Bool {
        (write.kind == .addTag || write.kind == .removeTag) && write.tag == MarfaPlace.favoriteTag
    }

    /// The favorite Marfa holds for each memo whose last favorite change it refused or holds back: the opposite of
    /// what that change asked for.
    private static func favoritesNotSaved(in writes: [QueuedWrite]) -> [String: Bool] {
        var last: [String: QueuedWrite] = [:]
        for write in writes where isFavorite(write) {
            if let item = write.itemId { last[item] = write }
        }
        return last.compactMapValues { write in
            switch answer(write.verdict) {
            case .refused, .held: write.kind == .removeTag
            case .unanswered, .taken: nil
            }
        }
    }

    // MARK: Conversion

    enum Brought: Equatable {
        /// The memo was created under this new ID, with its creation date.
        case created(Memo.ID)
        /// Marfa holds the memo, which now carries this Mac's body and favorite.
        case updated
        /// Marfa's version stays and nothing is sent.
        case keptMarfa
        /// Both changed it: Marfa's version stays, and this Mac's text is a new memo under this ID.
        case keptBoth(Memo.ID)
    }

    /// Brings a memo from this Mac in. A memo the filled copy holds is reconciled with it by `TextRule`, against
    /// `base`, the body Marfa had when the memos last left it, when that is known. Every other memo is created under
    /// a new ID, so no create ever names an ID Marfa may hold out of the copy's sight. Nothing is sent until the
    /// conversion is committed. The queue is counted when the store starts, not once for each memo.
    func bring(_ memo: Memo, base: String?) async throws -> Brought {
        guard memo.id.isVersion7, let item = try await held(memo.id), let current = self.memo(of: item) else {
            return .created(try await queueCreate(memo.markdown, favorite: memo.favorite, createdAt: memo.createdAt, countFailedImage: false))
        }
        switch TextRule.decide(here: memo.markdown, there: current.markdown, base: base) {
        case .keepApart:
            return .keptBoth(try await queueCreate(memo.markdown, favorite: memo.favorite, createdAt: memo.createdAt, countFailedImage: false))
        case .nothing:
            return .keptMarfa
        case .write:
            _ = try await copy.items.update(memo.id.marfaID, Edit(properties: Self.edit(memo.markdown, of: item), baseVersion: item.version))
        }
        if memo.favorite, !current.favorite { _ = try await copy.tags.add(MarfaPlace.favoriteTag, to: memo.id.marfaID) }
        if !memo.favorite, current.favorite { _ = try await copy.tags.remove(MarfaPlace.favoriteTag, from: memo.id.marfaID) }
        try await attach(ImageReference.references(in: memo.markdown), to: memo.id)
        return .updated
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

    /// Whether Marfa has the bytes, not only the image cache: the copy holds them, or the server serves them
    /// because a memo there already has the image attached.
    func holdsImage(_ path: String) async -> Bool {
        let hash = Self.hash(of: path)
        if (try? await copy.blobs.isHeld("sha256:\(hash)")) == true { return true }
        return (try? await copy.blobs.withFile("sha256:\(hash)") { Self.digest(try Data(contentsOf: $0)) == hash }) ?? false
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

    /// Attaches images after the memo's text is queued. A failure still counts that text, then throws, unless the
    /// caller is about to discard the copy.
    private func attachQueued(_ paths: Set<String>, to id: UUID, countFailure: Bool = true) async throws {
        do { try await attach(paths, to: id) } catch {
            if countFailure { await refreshUnsent() }
            throw error
        }
    }

    private func attach(_ paths: Set<String>, to id: UUID) async throws {
        var attached: Set<String>?
        for path in paths.sorted() {
            let file = cachedURL(path)
            // Bytes only in Marfa are already attached to the memo that brought them.
            guard FileManager.default.fileExists(atPath: file.path),
                  let type = ImageType.named(file.pathExtension) else { continue }
            if attached == nil { attached = try await attachedImages(of: id) }
            // An image removed from the memo and added back is still attached to it.
            guard attached?.contains(Self.hash(of: path)) == false else { continue }
            _ = try await copy.items.attach(to: id.marfaID, file: file, Attachment(
                mimeType: type.mimeType, title: file.lastPathComponent, type: MarfaPlace.imageType, tier: place.marfaTier))
            attached?.insert(Self.hash(of: path))
        }
    }

    /// The hashes of the images attached to a memo. The copy holds every `attached-to` edge to a memo, and the
    /// image items it made itself; one made elsewhere is pinned for the read. Offline, such an image can't be
    /// read, so it is left out and the image may be attached again: a second copy, never a lost one.
    private func attachedImages(of id: UUID) async throws -> Set<String> {
        var hashes: Set<String> = []
        for edge in try await copy.edges.to(id.marfaID) where edge.edgeType == MarfaPlace.attachedTo {
            guard let file = try await heldOrPinned(edge.fromId), file.type == MarfaPlace.imageType else { continue }
            let named = file.properties["blob_ref"]?.string ?? file.properties["title"]?.string ?? ""
            if let hash = named.split(separator: ":").last.map({ String($0.prefix(64)) }), hash.count == 64 { hashes.insert(hash) }
        }
        return hashes
    }

    private func heldOrPinned(_ id: String) async throws -> Item? {
        if let item = try await copy.items.get(id) { return item }
        guard hasServer, (try? await copy.pin(id)) != nil else { return nil }
        let item = try await copy.items.get(id)
        _ = try? await copy.unpin(id)
        return item
    }

    private func cachedURL(_ path: String) -> URL { cache.appending(path: path) }

    private static func hash(of path: String) -> String {
        String(path.dropFirst(ImageReference.folder.count + 1).prefix(64))
    }

    static func digest(_ data: Data) -> String { SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined() }
}
