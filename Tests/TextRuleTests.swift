import Foundation
import Marfa
import MarfaTesting
import Synchronization
import Testing
@testable import Memos

@Suite struct TextRuleTests {
    @Test func theRuleDecidesEveryCaseOnce() {
        typealias Case = (here: String, there: String?, base: String?, outcome: TextRule.Outcome)
        let cases: [Case] = [
            ("A", "A", "O", .nothing),
            ("A", nil, "A", .keepApart),
            ("O", "B", "O", .nothing),
            ("A", "O", "O", .write),
            ("A", "B", "O", .keepApart),
            ("A", "A", nil, .nothing),
            ("A", "B", nil, .keepApart),
            ("A", nil, nil, .keepApart),
        ]
        for (here, there, base, outcome) in cases {
            #expect(TextRule.decide(here: here, there: there, base: base) == outcome, "\(here) over \(there ?? "nothing") from \(base ?? "nothing known")")
        }
    }

    @Test func theQueueSaysWhichTextsThereDoesntHold() {
        typealias Q = TextRule.Queued
        func create(_ text: String, _ answer: TextRule.Answer) -> Q { Q(text: text, answer: answer, creates: true) }
        func edit(_ text: String, _ answer: TextRule.Answer) -> Q { Q(text: text, answer: answer) }
        let cases: [(queued: [Q], newest: String?, lost: [String])] = [
            ([], nil, []),
            ([create("A", .unanswered)], "A", []),
            ([create("A", .taken), edit("B", .taken)], nil, []),
            // Typed while a drain refused the create: the memo's text is the edit, which no drain answered yet.
            ([create("A", .refused), edit("B", .unanswered)], "B", []),
            ([create("A", .refused), edit("B", .refused)], "B", ["B"]),
            ([edit("A", .taken), edit("B", .unanswered)], "B", []),
            // With no times, the queue can't tell whether a later text was typed over a refused one or over the text
            // there kept, so it keeps both.
            ([edit("A", .refused), edit("B", .taken)], nil, ["A"]),
            ([edit("A", .refused), edit("B", .unanswered)], "B", ["A"]),
            ([edit("A", .taken), edit("B", .refused), edit("C", .refused), edit("D", .taken)], nil, ["B", "C"]),
            // A create sends the memo's newest text, so it holds every text queued before it.
            ([edit("A", .refused), create("B", .unanswered)], "B", []),
            ([create("A", .refused), edit("B", .refused), create("B", .taken)], nil, []),
            // A held edit there won't take, and here still shows, so a later edit was typed over it.
            ([edit("A", .held)], "A", ["A"]),
            ([edit("A", .held), edit("B", .taken)], nil, []),
            ([edit("A", .held), edit("B", .unanswered)], "B", []),
            ([edit("A", .held), edit("B", .held)], "B", ["B"]),
            ([edit("A", .held), edit("B", .refused)], "B", ["B"]),
            // A refused edit stays its own memo when the held edit after it does too.
            ([edit("A", .refused), edit("B", .held)], "B", ["A", "B"]),
            ([edit("A", .refused), edit("B", .held), edit("C", .held)], "C", ["A", "C"]),
            ([edit("A", .held), edit("B", .refused), edit("C", .held)], "C", ["B", "C"]),
            ([edit("A", .refused), edit("B", .held), edit("C", .unanswered)], "C", ["A"]),
            ([edit("A", .refused), edit("A", .held)], "A", ["A"]),
            ([edit("A", .refused), edit("B", .held), edit("C", .taken)], nil, ["A"]),
            // A held create is the memo's text: there holds none of the memo, and no other place shows it.
            ([create("A", .held)], "A", []),
        ]
        for (queued, newest, lost) in cases {
            let unsent = TextRule.unsent(queued)
            #expect(unsent.newest?.text == newest, "\(queued)")
            #expect(unsent.lost == lost, "\(queued)")
        }
    }

    /// A text there didn't take is kept unless a later text was typed over it: queued while here still showed it.
    /// Here shows a refused text until the refusal is answered, and a held text until it is let go of.
    @Test func aLaterTextReplacesALostOneOnlyWhenItWasTypedOverIt() {
        typealias Q = TextRule.Queued
        func at(_ seconds: Double?) -> Date? { seconds.map { Date(timeIntervalSinceReferenceDate: $0) } }
        func edit(_ text: String, _ answer: TextRule.Answer, queued: Double?, answered: Double? = nil) -> Q {
            Q(text: text, answer: answer, queuedAt: at(queued), answeredAt: at(answered))
        }
        let cases: [(queued: [Q], newest: String?, lost: [String])] = [
            // Two refused edits: the second typed after the first's refusal came back, over there's text, or before it.
            ([edit("A", .refused, queued: 1, answered: 3), edit("B", .refused, queued: 4, answered: 5)], "B", ["A", "B"]),
            ([edit("A", .refused, queued: 1, answered: 3), edit("B", .refused, queued: 2, answered: 4)], "B", ["B"]),
            // A refused edit, then a held one.
            ([edit("A", .refused, queued: 1, answered: 3), edit("B", .held, queued: 4, answered: 5)], "B", ["A", "B"]),
            ([edit("A", .refused, queued: 1, answered: 3), edit("B", .held, queued: 2, answered: 4)], "B", ["B"]),
            // A held edit, then a refused one: here still showed the held text, however late the second was typed.
            ([edit("A", .held, queued: 1, answered: 3), edit("B", .refused, queued: 4, answered: 5)], "B", ["B"]),
            ([edit("A", .held, queued: 1, answered: 3), edit("B", .refused, queued: 2, answered: 4)], "B", ["B"]),
            // A text there took, or hasn't answered, replaces a refused one only when typed over it.
            ([edit("A", .refused, queued: 1, answered: 3), edit("B", .taken, queued: 2, answered: 4)], nil, []),
            ([edit("A", .refused, queued: 1, answered: 3), edit("B", .taken, queued: 4, answered: 5)], nil, ["A"]),
            ([edit("A", .refused, queued: 1, answered: 3), edit("B", .unanswered, queued: 2)], "B", []),
            ([edit("A", .refused, queued: 1, answered: 3), edit("B", .unanswered, queued: 4)], "B", ["A"]),
            // Each refused edit is judged by the text after it.
            ([edit("A", .refused, queued: 1, answered: 3), edit("B", .refused, queued: 2, answered: 6),
              edit("C", .refused, queued: 7, answered: 8)], "C", ["B", "C"]),
            // The queue can't tell, so both stay: queued in the same instant as the refusal, a refusal with no time,
            // a later text with no time, or a clock that went back.
            ([edit("A", .refused, queued: 1, answered: 3), edit("B", .refused, queued: 3, answered: 4)], "B", ["A", "B"]),
            ([edit("A", .refused, queued: 1), edit("B", .refused, queued: 2, answered: 4)], "B", ["A", "B"]),
            ([edit("A", .refused, queued: 1, answered: 3), edit("B", .refused, queued: nil, answered: 4)], "B", ["A", "B"]),
            ([edit("A", .refused, queued: 5, answered: 7), edit("B", .refused, queued: 3, answered: 8)], "B", ["A", "B"]),
        ]
        for (queued, newest, lost) in cases {
            let unsent = TextRule.unsent(queued)
            #expect(unsent.newest?.text == newest, "\(queued)")
            #expect(unsent.lost == lost, "\(queued)")
        }
    }
}

/// A small, seeded generator, so a failing sequence can be run again from its seed.
struct SeededRandom: RandomNumberGenerator {
    private var state: UInt64
    init(seed: UInt64) { state = seed }
    mutating func next() -> UInt64 {
        state &+= 0x9E37_79B9_7F4A_7C15
        var z = state
        z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
        z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
        return z ^ (z >> 31)
    }
}

/// Marfa as the drain meets it: which memos it deleted, which edits it refuses, holds back until they are sent
/// again, or meets with a change of its own, whether it refuses or holds back new memos, and whether it can be
/// reached. It keeps each conflicted copy's text, as Marfa keeps the copy, and every text it took.
///
/// Behind a held-back edit it sends the later edit to the same row in the same pass, as the core does
/// (`queue-and-verdicts/answer-frees-follower`). With the fake copy, it holds what the core holds
/// (`held-behind-ahead`, `held-reason`): a write behind one sent without an answer, and one that depends on a
/// held-back create; one that depends on a dead create is refused unsent.
///
/// It doesn't model a write blocked on the credential, which stops the drain and holds every write behind it, a
/// write blocked on a spent key, a merged answer, or a held-back or refused tag, move or delete.
final class MarfaServerDouble: Sendable {
    private struct State {
        var online = true
        var gone: Set<String> = []
        var neverCreated: Set<String> = []
        var refusing: Set<String> = []
        var holding: [String: Verdict] = [:]
        var refusingCreates = false
        var holdingCreates: Verdict?
        var changedThere: Set<String> = []
        var conflictedCopies: [String] = []
        var taken: [String: [String]] = [:]
    }

    /// The answers that hold an edit back until it is sent again: given up, or blocked for a reason only a release
    /// clears.
    static let holds: [Verdict] = [.dead] + [BlockedReason.ancestorUnavailable, .conflictUnresolved, .failingAlone,
                                            .instanceChanged, .recordUnread, .serverRestored].map { .blocked(reason: $0) }

    private let state = Mutex(State())

    func set(online: Bool) { state.withLock { $0.online = online } }
    func delete(_ id: Memo.ID) { _ = state.withLock { $0.gone.insert(id.marfaID) } }
    func refuse(_ id: Memo.ID, _ refusing: Bool) {
        state.withLock { if refusing { $0.refusing.insert(id.marfaID) } else { $0.refusing.remove(id.marfaID) } }
    }
    func hold(_ id: Memo.ID, as verdict: Verdict?) { state.withLock { $0.holding[id.marfaID] = verdict } }
    func refuseCreates(_ refusing: Bool) { state.withLock { $0.refusingCreates = refusing } }
    func holdCreates(as verdict: Verdict?) { state.withLock { $0.holdingCreates = verdict } }
    func change(_ id: Memo.ID) { _ = state.withLock { $0.changedThere.insert(id.marfaID) } }
    func settle() {
        state.withLock { state in
            state.changedThere.removeAll()
            state.holding.removeAll()
            state.holdingCreates = nil
        }
    }
    var conflictedCopies: [String] { state.withLock { $0.conflictedCopies } }
    /// Every text Marfa took for these items.
    func taken(_ items: Set<String>) -> Set<String> { state.withLock { state in Set(items.flatMap { state.taken[$0] ?? [] }) } }

    func verdict(_ write: QueuedWrite) -> Verdict? {
        state.withLock { state in
            guard state.online else { return nil }
            if write.kind == .createItem, state.refusingCreates {
                if let id = write.itemId { state.neverCreated.insert(id) }
                return .refused(Refusal(reason: "invalid_properties", code: "invalid_properties", message: "The memo is not allowed.", trashed: false))
            }
            if write.kind == .createItem, let held = state.holdingCreates { return held }
            let body = write.body["properties"]?.object?["body"]?.string
            guard write.kind == .updateItem, let id = write.itemId else {
                if write.kind == .createItem, let id = write.itemId {
                    state.neverCreated.remove(id)
                    if let body { state.taken[id, default: []].append(body) }
                }
                return .accepted
            }
            if state.gone.contains(id) { return .refused(MarfaFixture.gone) }
            // A create refused once leaves no item, so an edit that raced past the refusal finds none.
            if state.neverCreated.contains(id) {
                return .refused(Refusal(reason: "not_found", code: "item_not_found", message: "No such item.", trashed: false))
            }
            if state.refusing.contains(id) {
                return .refused(Refusal(reason: "invalid_properties", code: "invalid_properties", message: "The body is not allowed.", trashed: false))
            }
            if let held = state.holding[id] { return held }
            if state.changedThere.remove(id) != nil, let body {
                state.conflictedCopies.append(body)
                return .conflicted(siblingId: UUID.v7().marfaID, fields: ["body"])
            }
            if let body { state.taken[id, default: []].append(body) }
            return .accepted
        }
    }
}

/// Replays generated sequences of events and checks that every text the person typed survives: in a memo of the
/// active library, in a memo Marfa holds, or among the unsent writes shown and given up at a sign-out without
/// copying. Each sequence comes from a seed, printed with the steps when the check fails.
@Suite struct TextInterleavingTests {
    /// Edits, creates and deletes, the editor's conflict answer, an App Intent appending, another app archiving a
    /// memo Marfa took, drains with every verdict (accepted, conflicted, refused, deleted in Marfa, edits and new
    /// memos given up or held back until sent again with the writes held behind them, unanswered while offline, and
    /// new memos refused), the copy draining by itself before an edit, as the follow does, and the freeze a move
    /// out reads under, all against one store over a fake copy. Under the freeze every text must be among the memos
    /// a move out copies, or held by Marfa for a memo archived elsewhere, and only a text Marfa hasn't answered for
    /// such a memo may stop the move out. Once Marfa answers everything,
    /// every new memo it still holds back is counted among the changes that can't be sent.
    ///
    /// The fake copy does not follow a server: a memo Marfa deleted or changed stays in the copy as it was, and a
    /// conflicted edit stays applied there while the double keeps the conflicted copy's text.
    @Test(arguments: (UInt64(1)...64).map { $0 })
    func everyTypedTextSurvivesTheDrain(seed: UInt64) async throws {
        var random = SeededRandom(seed: seed)
        let server = MarfaServerDouble()
        let seeded = (0..<4).map { MarfaFixture.item("Marfa \($0)") }
        let (store, fake, cache) = try await MarfaFixture.store(items: seeded)
        defer { try? FileManager.default.removeItem(at: cache) }
        fake.verdict = { server.verdict($0) }
        var required: Set<String> = []
        var archived: Set<String> = []
        var stops = 0
        var reads: [Memo.ID: String] = [:]
        var steps: [String] = []
        var count = 0
        func typed() -> String {
            count += 1
            return "typed \(count)."
        }
        /// What the app does with a save: the text stays in place, or becomes a memo of its own. What the store
        /// queued decides what must survive, not what it returns: every text queued is required, and the baseline is
        /// given up only when the queued write replaces it, as one for the memo itself or for the memo it moved to.
        func save(_ id: Memo.ID, _ text: String, expecting baseline: String?) async throws {
            let before = fake.writes.count
            let saved: Memo
            do {
                saved = try await store.update(id, markdown: text, expecting: baseline)
            } catch StorageError.conflict, MemoStoreError.missing {
                _ = try await store.create(markdown: text)
                required.insert(text)
                return
            }
            let queued = fake.writes.dropFirst(before).filter {
                ($0.kind == .createItem || $0.kind == .updateItem) && $0.body["properties"]?.object?["body"]?.string == text
            }
            // Typed texts are unique, so a save the rule allows always writes.
            #expect(!queued.isEmpty, "seed \(seed): saving \(text) queued nothing")
            #expect(saved.markdown == text, "seed \(seed): saving \(text) returned \(saved.markdown)")
            guard !queued.isEmpty else { return }
            required.insert(text)
            let moved = await store.takeRecreated()[id]?.marfaID
            if let baseline, queued.contains(where: { $0.itemId == id.marfaID || ($0.kind == .createItem && $0.itemId == moved) }) {
                required.remove(baseline)
            }
        }

        for _ in 0..<300 {
            let memos = try await store.list(matching: nil)
            let memo = memos.randomElement(using: &random)
            switch Int.random(in: 0..<19, using: &random) {
            case 0, 1:
                guard let memo else { continue }
                let text = typed()
                steps.append("type \(text) in \(memo.id)")
                reads[memo.id] = memo.markdown
                try await save(memo.id, text, expecting: memo.markdown)
            case 2:
                guard let memo, let stale = reads[memo.id] else { continue }
                let text = typed()
                steps.append("type \(text) in \(memo.id) over an old read")
                try await save(memo.id, text, expecting: stale)
            case 3:
                guard let memo else { continue }
                let text = memo.markdown + " +\(count)."
                count += 1
                steps.append("append to \(memo.id)")
                try await save(memo.id, text, expecting: memo.markdown)
            case 4:
                let text = typed()
                steps.append("create \(text)")
                _ = try await store.create(markdown: text)
                required.insert(text)
            case 5:
                guard let memo else { continue }
                steps.append("delete \(memo.id)")
                try await store.delete(memo.id)
                required.remove(memo.markdown)
            case 6:
                guard let memo else { continue }
                steps.append("Marfa deletes \(memo.id)")
                server.delete(memo.id)
            case 7:
                guard let memo else { continue }
                let refusing = Bool.random(using: &random)
                steps.append("Marfa \(refusing ? "refuses" : "takes") edits of \(memo.id)")
                server.refuse(memo.id, refusing)
            case 8:
                guard let memo else { continue }
                steps.append("Marfa changes \(memo.id)")
                server.change(memo.id)
            case 9:
                let online = Bool.random(using: &random)
                steps.append(online ? "online" : "offline")
                server.set(online: online)
            case 10, 11:
                steps.append("drain")
                await store.requestDrain()
                await store.drained()
            case 12:
                steps.append("freeze for a move out")
                await store.freeze()
                if let stop = try await store.textLeftBehind() {
                    stops += 1
                    let waiting = try await fake.copy.queue.all().contains { write in
                        guard let item = write.itemId, archived.contains(item), write.kind == .createItem || write.kind == .updateItem else { return false }
                        return write.verdict == nil
                    }
                    #expect(waiting, "seed \(seed): a move out stopped (\(stop.localizedDescription)) after:\n\(steps.joined(separator: "\n"))")
                } else {
                    let copied = Set(try await store.allMemos().map(\.markdown)).union(server.conflictedCopies).union(server.taken(archived))
                    let left = required.subtracting(copied)
                    #expect(left.isEmpty, "seed \(seed): a move out would leave \(left.sorted()) behind after:\n\(steps.joined(separator: "\n"))")
                }
                await store.thaw()
            case 13:
                let refusing = Bool.random(using: &random)
                steps.append("Marfa \(refusing ? "refuses" : "takes") new memos")
                server.refuseCreates(refusing)
            case 14:
                guard let memo else { continue }
                let held = Bool.random(using: &random) ? MarfaServerDouble.holds.randomElement(using: &random) : nil
                steps.append("Marfa \(held.map { "holds back edits of \(memo.id) as \($0)" } ?? "stops holding back edits of \(memo.id)")")
                server.hold(memo.id, as: held)
            case 15:
                // Another app sees a memo only once Marfa took it.
                guard let memo, Int.random(in: 0..<4, using: &random) == 0,
                      try await !fake.copy.queue.all().contains(where: { $0.kind == .createItem && $0.itemId == memo.id.marfaID && !Self.took($0.verdict) }),
                      (try? await fake.copy.items.transition(memo.id.marfaID, to: .archived)) != nil else { continue }
                steps.append("another app archives \(memo.id)")
                archived.insert(memo.id.marfaID)
            case 16:
                let held = Bool.random(using: &random) ? MarfaServerDouble.holds.randomElement(using: &random) : nil
                steps.append(held.map { "Marfa holds back new memos as \($0)" } ?? "Marfa stops holding back new memos")
                server.holdCreates(as: held)
            case 17:
                // The copy's own drain, as the follow runs it, answers without the store settling, so a refusal
                // can come back between two edits and the edit after it is typed over the text Marfa kept.
                guard let memo else { continue }
                steps.append("the copy drains by itself")
                await store.drained()
                _ = try await fake.copy.queue.drain()
                try await Task.sleep(for: .milliseconds(2))
                guard let shown = try await store.get(memo.id)?.markdown else { continue }
                let text = typed()
                steps.append("type \(text) in \(memo.id)")
                reads[memo.id] = shown
                try await save(memo.id, text, expecting: shown)
            default:
                steps.append("pause")
                await Task.yield()
            }
        }
        server.set(online: true)
        server.refuseCreates(false)
        server.settle()
        for _ in 0..<5 {
            await store.requestDrain()
            await store.drained()
        }
        // Nothing lets go of a held-back create, so the status must count each.
        let heldCreates = try await fake.copy.queue.all().filter { write in
            write.kind == .createItem && MarfaServerDouble.holds.contains { $0 == write.verdict }
        }.count
        let counted = await store.status().stuck[.heldBack] ?? 0
        #expect(counted >= heldCreates, "seed \(seed): \(heldCreates) new memos held back, \(counted) counted, after:\n\(steps.joined(separator: "\n"))")
        await store.freeze()
        let stop = try await store.textLeftBehind()
        #expect(stop == nil, "seed \(seed): a move out stopped once Marfa answered everything (\(stop?.localizedDescription ?? "")) after:\n\(steps.joined(separator: "\n"))")
        await store.thaw()
        let held = Set(try await store.list(matching: nil).map(\.markdown)).union(server.conflictedCopies).union(server.taken(archived))
        let missing = required.subtracting(held)
        let heldBack = fake.writes.filter { write in MarfaServerDouble.holds.contains { $0 == write.verdict } }.count
        print("everyTypedTextSurvivesTheDrain seed \(seed): \(steps.count) steps, \(required.count) texts, \(heldBack) writes held back, \(heldCreates) new memos still held back, \(archived.count) archived, \(stops) move outs stopped, \(missing.count) lost")
        #expect(missing.isEmpty, "seed \(seed) lost \(missing.sorted()) after:\n\(steps.joined(separator: "\n"))")
    }

    private static func took(_ verdict: Verdict?) -> Bool {
        switch verdict {
        case .accepted?, .merged?: true
        default: false
        }
    }

    /// Moves into Marfa and out to the app's own file or a Markdown folder, edits on this Mac in each mode, edits
    /// and new notes in Marfa, file times set ahead or back by another app, and both sign-outs, through real working
    /// copies opened offline. Every text typed on this Mac or in Marfa must survive.
    ///
    /// Marfa is a double the fill seeds into each new copy. The copy is offline, so the double takes the copy's
    /// queued writes itself, as a server would: an edit made over the text Marfa still holds replaces it, and one
    /// made over a text Marfa has since changed is kept beside it, as Marfa keeps both. The fill's own creates are
    /// already in Marfa. The copy never hears back, so a retired copy always holds unsent writes and moving in always
    /// follows a sign-out: the base a retired copy gives is not reached here.
    @Test(arguments: (UInt64(11)...50).map { $0 })
    func everyTypedTextSurvivesMovesAndSignOuts(seed: UInt64) async throws {
        var random = SeededRandom(seed: seed)
        let root = FileManager.default.temporaryDirectory.appending(path: "text-interleaving-\(UUID().uuidString)")
        let folder = root.appending(path: "Markdown")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let marfa = Mutex<[String: String]>([:])
        /// What the active copy last had from Marfa for each item, at the fill or when Marfa took its edit.
        let known = Mutex<[String: String]>([:])
        let filled = Mutex<Set<String>>([])
        let store = LibraryStore(fileURL: root.appending(path: "store.json"), settleTime: .zero, fill: { store in
            let held = marfa.withLock { $0 }
            known.withLock { $0 = held }
            for (id, body) in held {
                _ = try await store.copy.items.create(Draft(type: MarfaPlace.noteType, properties: ["body": .string(body)],
                                                            tags: MarfaPlace.defaultTags, tier: .library, id: id))
                filled.withLock { _ = $0.insert(id) }
            }
        })
        var sent: Set<String> = []
        /// Marfa takes what the active copy queued since it last looked.
        func send() async throws {
            guard let copy = try await store.marfaStore()?.copy else { return }
            for write in try await copy.queue.all() where !sent.contains(write.id) {
                sent.insert(write.id)
                guard let id = write.itemId else { continue }
                let body = write.body["properties"]?.object?["body"]?.string
                switch write.kind {
                case .createItem:
                    guard let body, !filled.withLock({ $0.contains(id) }) else { continue }
                    marfa.withLock { $0[id] = body }
                    known.withLock { $0[id] = body }
                case .updateItem:
                    guard let body else { continue }
                    if marfa.withLock({ $0[id] }) == known.withLock({ $0[id] }) {
                        marfa.withLock { $0[id] = body }
                        known.withLock { $0[id] = body }
                    } else {
                        marfa.withLock { $0[UUID.v7().marfaID] = body }
                    }
                case .deleteItem:
                    if marfa.withLock({ $0[id] }) == known.withLock({ $0[id] }) { marfa.withLock { $0[id] = nil } }
                default:
                    continue
                }
            }
        }
        var required: Set<String> = []
        var givenUp: Set<String> = []
        var reads: [Memo.ID: String] = [:]
        var steps: [String] = []
        var count = 0
        func text(_ prefix: String) -> String {
            count += 1
            return "\(prefix) \(count)."
        }
        /// Typed texts are unique, so a save the rule allows always writes, and returns the text it wrote.
        func save(_ id: Memo.ID, _ text: String, expecting baseline: String?) async throws {
            do {
                let saved = try await store.update(id, markdown: text, expecting: baseline)
                #expect(saved.markdown == text, "seed \(seed): saving \(text) returned \(saved.markdown)")
                if let baseline { required.remove(baseline) }
                required.insert(text)
            } catch StorageError.conflict, MemoStoreError.missing {
                _ = try await store.create(markdown: text)
                required.insert(text)
            }
        }

        for _ in 0..<150 {
            try await send()
            let status = try await store.status()
            let memos = try await store.list(matching: nil)
            let memo = memos.randomElement(using: &random)
            switch Int.random(in: 0..<12, using: &random) {
            case 0, 1:
                guard let memo else { continue }
                let typed = text("typed")
                steps.append("type \(typed) in \(memo.id) (\(status.mode))")
                reads[memo.id] = memo.markdown
                try await save(memo.id, typed, expecting: memo.markdown)
            case 2:
                guard let memo, let stale = reads[memo.id] else { continue }
                let typed = text("typed")
                steps.append("type \(typed) in \(memo.id) over an old read (\(status.mode))")
                try await save(memo.id, typed, expecting: stale)
            case 3:
                let typed = text("typed")
                steps.append("create \(typed) (\(status.mode))")
                _ = try await store.create(markdown: typed)
                required.insert(typed)
            case 4:
                guard let memo else { continue }
                steps.append("delete \(memo.id) (\(status.mode))")
                try await store.delete(memo.id)
                required.remove(memo.markdown)
            case 5:
                let body = text("Marfa")
                if let id = marfa.withLock({ $0.keys.sorted().randomElement(using: &random) }), Bool.random(using: &random) {
                    steps.append("Marfa changes \(id) to \(body)")
                    if let old = marfa.withLock({ $0[id] }) { required.remove(old) }
                    marfa.withLock { $0[id] = body }
                } else {
                    steps.append("Marfa makes \(body)")
                    marfa.withLock { $0[UUID.v7().marfaID] = body }
                }
                required.insert(body)
            case 6:
                guard status.mode != .marfa else { continue }
                if let retired = try await store.retiredMarfaUnsent() {
                    steps.append("sign out of the retired library")
                    try await store.forgetRetiredMarfa(confirming: retired)
                }
                steps.append("move in")
                _ = try await store.convertToMarfa(server: MarfaFixture.place().server)
            case 7:
                guard status.mode == .marfa else { continue }
                let markdown = Bool.random(using: &random)
                steps.append("move out to \(markdown ? "Markdown" : "the app's file")")
                _ = try await store.convert(toMarkdown: markdown, parent: markdown ? folder : nil)
            case 8:
                guard status.mode == .marfa else { continue }
                let unsent = try #require(try await store.marfaUnsent())
                steps.append("sign out without copying, giving up \(unsent.writes.count) writes")
                // Marfa already took every write the double has seen, so only a write it never saw gives text up.
                for typed in required where unsent.writes.contains(where: { !sent.contains($0.id) && $0.body.contains(typed) }) {
                    givenUp.insert(typed)
                }
                _ = try await store.leaveMarfa(confirming: unsent)
            case 9:
                guard status.mode == .markdown else { continue }
                let ahead = Bool.random(using: &random)
                steps.append("another app sets the file times \(ahead ? "ahead" : "back")")
                let files = try FileManager.default.contentsOfDirectory(at: status.location, includingPropertiesForKeys: nil)
                for file in files where file.pathExtension == "md" {
                    try FileManager.default.setAttributes([.modificationDate: Date.now.addingTimeInterval(ahead ? 60 : -86_400)], ofItemAtPath: file.path)
                }
            case 10:
                guard status.mode != .marfa else { continue }
                let markdown = status.mode == .inside
                steps.append("convert to \(markdown ? "Markdown" : "the app's file")")
                _ = try await store.convert(toMarkdown: markdown, parent: markdown ? folder : nil)
            default:
                guard let retired = try await store.retiredMarfaUnsent() else { continue }
                steps.append("sign out of the retired library")
                try await store.forgetRetiredMarfa(confirming: retired)
            }
        }
        try await send()
        let held = Set(try await store.list(matching: nil).map(\.markdown)).union(marfa.withLock { $0.values })
        let missing = required.subtracting(held).subtracting(givenUp)
        print("everyTypedTextSurvivesMovesAndSignOuts seed \(seed): \(steps.count) steps, \(required.count) texts, \(missing.count) lost")
        #expect(missing.isEmpty, "seed \(seed) lost \(missing.sorted()) after:\n\(steps.joined(separator: "\n"))")
    }
}
