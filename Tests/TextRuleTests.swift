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

    @Test func reconstructingAMemoDoesNotReplaceEarlierDrafts() {
        let prior: [TextRule.Queued] = [
            .init(text: "Refused", answer: .refused, seq: 1, answeredAfterSeq: 1),
            .init(text: "Held", answer: .held, seq: 2),
            .init(text: "Waiting", answer: .unanswered, seq: 3),
        ]
        let restored = TextRule.Queued(text: "Confirmed", answer: .held, creates: true, reconstructs: true, seq: 4)
        for tail: [TextRule.Queued] in [[], [.init(text: "Typed after restore", answer: .unanswered, seq: 5)]] {
            let result = TextRule.unsent(prior + [restored] + tail)
            #expect(result.beforeReconstruction == prior)
            #expect(result.newest?.text == (tail.last?.text ?? "Confirmed"))
        }
    }

    // The live device restore orders the edit before the create that puts its last confirmed body back.
    @Test func restoredQueueKeepsItsMeaningAsEachWriteIsReleasedAndSent() throws {
        func write(_ id: String, _ kind: WriteKind, _ body: String, _ seq: Int64) -> QueuedWrite {
            QueuedWrite(id: id, kind: kind, itemId: "note", idempotencyKey: id,
                        body: ["properties": .object(["body": .string(body)])], seq: seq, queuedAt: MarfaFixture.changed)
        }
        var edit = write("edit", .updateItem, "Typed after the restore", 2)
        var create = write("create", .createItem, "Last confirmed", 3)
        edit.dependsOn = [create.id]
        func result() throws -> TextRule.Unsent {
            TextRule.unsent(try #require(MarfaMemoStore.texts(in: [edit, create]).first).texts)
        }
        edit.verdict = .blocked(reason: .serverRestored)
        create.verdict = .blocked(reason: .serverRestored)
        #expect(try result().beforeReconstruction.map(\.text) == ["Typed after the restore"])
        #expect(try result().newest?.text == "Last confirmed")
        edit.verdict = nil
        create.verdict = nil
        #expect(try result().beforeReconstruction.map(\.text) == ["Typed after the restore"])
        create.verdict = .accepted
        edit.waiting = true
        #expect(try result().beforeReconstruction.isEmpty)
        #expect(try result().newest?.text == "Typed after the restore")
        edit.verdict = .accepted
        edit.waiting = false
        #expect(try result().newest == nil)
        #expect(try result().lost.isEmpty)
    }

    // The shapes the 0.0.120 core gives when a restored server lost an accepted edit and another edit still waits:
    // the put-back replaces the properties, is numbered after the waiting edit and shows over it. Released and
    // drained, the put-back lands and the waiting edit is blocked on a version the server no longer holds.
    @Test func aPutBackEditDoesNotReplaceTheEditWaitingBeforeIt() throws {
        var pending = QueuedWrite(id: "pending", kind: .updateItem, itemId: "note", idempotencyKey: "pending",
                                  body: ["properties": .object(["body": .string("Independent pending")]), "version": .integer(2)],
                                  seq: 2, queuedAt: MarfaFixture.changed)
        var putBack = QueuedWrite(id: "put-back", kind: .updateItem, itemId: "note", idempotencyKey: "put-back",
                                  body: ["properties": .object(["title": .string("Confirmed"), "body": .string("Confirmed")]),
                                         "version": .integer(1), "properties_mode": .string("replace")],
                                  seq: 3, queuedAt: MarfaFixture.changed)
        putBack.follows = pending.id
        var later: QueuedWrite?
        func result() throws -> TextRule.Unsent {
            TextRule.unsent(try #require(MarfaMemoStore.texts(in: [pending, putBack] + (later.map { [$0] } ?? [])).first).texts)
        }
        putBack.verdict = .blocked(reason: .serverRestored)
        putBack.answeredAfterSeq = 3
        #expect(try result().beforeReconstruction.map(\.text) == ["Independent pending"])
        #expect(try result().lost.isEmpty)
        #expect(try result().newest?.text == "Confirmed")
        #expect(try result().reconstructing)
        putBack.verdict = nil
        putBack.answeredAfterSeq = nil
        #expect(try result().beforeReconstruction.map(\.text) == ["Independent pending"])
        #expect(try result().newest?.text == "Confirmed")
        later = QueuedWrite(id: "later", kind: .updateItem, itemId: "note", idempotencyKey: "later",
                            body: ["properties": .object(["body": .string("Later edit")]), "version": .integer(2)],
                            seq: 4, queuedAt: MarfaFixture.changed)
        #expect(try result().beforeReconstruction.map(\.text) == ["Independent pending"])
        #expect(try result().newest?.text == "Later edit")
        later = nil
        pending.verdict = .blocked(reason: .ancestorUnavailable)
        pending.answeredAfterSeq = 3
        putBack.verdict = .accepted
        putBack.answeredAfterSeq = 3
        #expect(try result().lost.map(\.text) == ["Independent pending"])
        #expect(try result().newest == nil)
        #expect(try !result().reconstructing)
    }

    // The input is a working copy the 0.0.120 server and command line leave after a restore lost an accepted edit
    // while another edit waited: the restored-server device suite, with that edit queued before the restore and the
    // SQLite store exported after the hydration that queued the put-back.
    @Test(.enabled(if: ProcessInfo.processInfo.environment["MEMOS_RESTORED_UPDATE_COPY"] != nil),
          arguments: ["held", "released", "edited"])
    func movingAReconstructedUpdateCopiesTheIndependentDraft(phase: String) async throws {
        let source = URL(fileURLWithPath: try #require(ProcessInfo.processInfo.environment["MEMOS_RESTORED_UPDATE_COPY"]))
        let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let library = LibraryStore(fileURL: root.appending(path: "store.json"), fill: { _ in }, open: { place, _, cache in
            let url = URL(fileURLWithPath: place.store)
            if !FileManager.default.fileExists(atPath: url.path) {
                try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
                try FileManager.default.copyItem(at: source, to: url)
                let copy = try await WorkingCopy.open(store: url, server: nil)
                let queue = try await copy.queue.all()
                let restore = try #require(queue.first { $0.verdict == .blocked(reason: .serverRestored) })
                let draft = try #require(queue.first { $0.id == restore.follows })
                try #require(restore.kind == .updateItem && draft.kind == .updateItem && draft.verdict == nil)
                if phase != "held" {
                    try #require(try await copy.queue.release(restore.id, ifBlockedFor: .serverRestored))
                }
                if phase == "edited" {
                    let id = try #require(restore.itemId)
                    let row = try #require(try await copy.items.get(id))
                    try #require(row.properties["body"]?.string == "confirmed")
                    _ = try await copy.items.updateAsRead(id, Edit(properties: ["body": .string("later edit")], baseVersion: row.version))
                }
                await copy.close()
            }
            return try await MarfaMemoStore.open(place: place, server: nil, cache: cache)
        })
        _ = try await library.convertToMarfa(server: MarfaFixture.place().server)
        _ = try await library.convert(toMarkdown: false)
        let bodies = try await library.list(matching: nil).map(\.markdown).sorted()
        #expect(bodies == ["independent pending", phase == "edited" ? "later edit" : "confirmed"].sorted())
    }

    // The input is the same restore, but another app wrote the note after it, so the drain sent the waiting edit on
    // a version the server held again and Marfa accepted it while the put-back stayed held. Keeping that edit fails
    // once; the accepted write must outlive the failure, or nothing keeps its text on the next try.
    @Test(.enabled(if: ProcessInfo.processInfo.environment["MEMOS_RESTORED_ACCEPTED_COPY"] != nil))
    func aFailedKeepDoesNotForgetTheEditAPutBackHides() async throws {
        let source = URL(fileURLWithPath: try #require(ProcessInfo.processInfo.environment["MEMOS_RESTORED_ACCEPTED_COPY"]))
        let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let failures = Mutex(0)
        let library = LibraryStore(fileURL: root.appending(path: "store.json"), fill: { _ in }, open: { place, _, cache in
            let url = URL(fileURLWithPath: place.store)
            if !FileManager.default.fileExists(atPath: url.path) {
                try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
                try FileManager.default.copyItem(at: source, to: url)
                let copy = try await WorkingCopy.open(store: url, server: nil)
                let queue = try await copy.queue.all()
                let putBack = try #require(queue.first { $0.verdict == .blocked(reason: .serverRestored) })
                let hidden = try #require(queue.first { $0.id == putBack.follows })
                try #require(hidden.verdict == .accepted && hidden.seq < putBack.seq)
                await copy.close()
            }
            let store = try await MarfaMemoStore.open(place: place, server: nil, cache: cache)
            await store.setKeepFailure {
                let first = failures.withLock { count -> Bool in
                    count += 1
                    return count == 1
                }
                if first { throw CocoaError(.fileWriteUnknown) }
            }
            return store
        })
        _ = try await library.convertToMarfa(server: MarfaFixture.place().server)
        // A move out that couldn't keep the edit stops, and the next one keeps it.
        do { _ = try await library.convert(toMarkdown: false) } catch is StorageError {
            _ = try await library.convert(toMarkdown: false)
        }
        #expect(failures.withLock { $0 } >= 1)
        let bodies = try await library.list(matching: nil).map(\.markdown).sorted()
        #expect(bodies == ["confirmed", "independent pending"])
    }

    @Test func theQueueSaysWhichTextsThereDoesntHold() {
        typealias Q = TextRule.Queued
        func create(_ text: String, _ answer: TextRule.Answer) -> Q { Q(text: text, answer: answer, creates: true, seq: 1) }
        func edit(_ text: String, _ answer: TextRule.Answer) -> Q { Q(text: text, answer: answer, seq: 2) }
        let cases: [(queued: [Q], newest: String?, lost: [String])] = [
            ([], nil, []),
            ([create("A", .unanswered)], "A", []),
            ([create("A", .taken), edit("B", .taken)], nil, []),
            // Typed while a drain refused the create: the memo's text is the edit, which no drain answered yet.
            ([create("A", .refused), edit("B", .unanswered)], "B", []),
            ([create("A", .refused), edit("B", .refused)], "B", ["B"]),
            ([edit("A", .taken), edit("B", .unanswered)], "B", []),
            // With no answer boundary, the queue can't tell whether a later text was typed over a refused one or over the text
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
            #expect(unsent.lost.map(\.text) == lost, "\(queued)")
        }
    }

    /// A text there didn't take is kept unless a later text was typed over it: queued while here still showed it.
    /// Here shows a refused text until the refusal is answered, and a held text until it is let go of.
    @Test func aLaterTextReplacesALostOneOnlyWhenItWasTypedOverIt() {
        typealias Q = TextRule.Queued
        func edit(_ text: String, _ answer: TextRule.Answer, queued: Int64, answered: Int64? = nil) -> Q {
            Q(text: text, answer: answer, seq: queued, answeredAfterSeq: answered)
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
            // The boundary includes a write queued exactly at the high-water mark.
            ([edit("A", .refused, queued: 1, answered: 3), edit("B", .refused, queued: 3, answered: 4)], "B", ["B"]),
            // An answer recorded before the store tracked the boundary retains both texts.
            ([edit("A", .refused, queued: 1), edit("B", .refused, queued: 2, answered: 4)], "B", ["A", "B"]),
        ]
        for (queued, newest, lost) in cases {
            let unsent = TextRule.unsent(queued)
            #expect(unsent.newest?.text == newest, "\(queued)")
            #expect(unsent.lost.map(\.text) == lost, "\(queued)")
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

/// Replays generated sequences of events and checks that every text the person typed survives: in a memo of the
/// active library, in a memo Marfa holds, or among the unsent writes shown and given up at a sign-out without
/// copying. Each sequence comes from a seed, printed with the steps when the check fails.
@Suite struct TextInterleavingTests {
    /// Offset the default ranges to replay additional, disjoint batches.
    static func seeds(_ range: ClosedRange<UInt64>) -> [UInt64] {
        let offset = ProcessInfo.processInfo.environment["MEMOS_SEED_OFFSET"].flatMap(UInt64.init) ?? 0
        return range.map { $0 &+ offset }
    }

    /// Edits, creates and deletes, the editor's conflict answer, an App Intent appending, another app archiving a
    /// memo Marfa took, drains with every verdict (accepted, conflicted, refused, deleted in Marfa, edits and new
    /// memos given up or held back until sent again with the writes held behind them, unanswered while offline, and
    /// new memos refused), the copy draining by itself between two edits, as the follow does, and the freeze a move
    /// out reads under, all against one store over a fake copy. Under the freeze every text must be among the memos
    /// a move out copies, or held by Marfa for a memo archived elsewhere, and only a text Marfa hasn't answered for
    /// such a memo may stop the move out. Once Marfa answers everything,
    /// every new memo it still holds back is counted among the changes that can't be sent.
    ///
    /// The fake owns queue ordering, answers, held followers and withdrawal. Its recorded conflict receipts
    /// identify the bodies kept on siblings that it does not materialize.
    @Test(arguments: Self.seeds(1...64))
    func everyTypedTextSurvivesTheDrain(seed: UInt64) async throws {
        var random = SeededRandom(seed: seed)
        let seeded = (0..<4).map { MarfaFixture.item("Marfa \($0)") }
        let (store, fake, cache) = try await MarfaFixture.store(items: seeded)
        defer { try? FileManager.default.removeItem(at: cache) }
        let refusal = Verdict.refused(Refusal(reason: "invalid_properties", code: "invalid_properties", message: "Body refused."))
        let holds: [Verdict] = [.dead] + [BlockedReason.ancestorUnavailable, .conflictUnresolved, .failingAlone,
                                         .instanceChanged, .recordUnread, .serverRestored].map { .blocked(reason: $0) }
        let existing = Mutex(Set(seeded.map(\.id)))
        let online = Mutex(true)
        let createAnswer = Mutex(Verdict.accepted)
        let editAnswers = Mutex<[String: Verdict]>([:])
        fake.verdict = { write in
            guard online.withLock({ $0 }) else { return nil }
            guard let id = write.itemId else { return .accepted }
            if write.kind == .createItem {
                let answer = createAnswer.withLock { $0 }
                if answer == .accepted { _ = existing.withLock { $0.insert(id) } }
                return answer
            }
            if write.kind == .deleteItem { _ = existing.withLock { $0.remove(id) } }
            guard write.kind == .updateItem else { return .accepted }
            // An edit can race the refusal of its create and reach the chooser without a dependency.
            guard existing.withLock({ $0.contains(id) }) else { return .refused(MarfaFixture.gone) }
            return editAnswers.withLock { $0[id] ?? .accepted }
        }
        var required: Set<String> = []
        var archived: Set<String> = []
        func heldElsewhere() -> Set<String> {
            var siblings: Set<String> = []
            var archivedBodies: [String: String] = [:]
            for write in fake.writes {
                guard let id = write.itemId, let body = write.body["properties"]?.object?["body"]?.string else { continue }
                if case .conflicted? = write.verdict { siblings.insert(body) }
                if archived.contains(id), Self.took(write.verdict) { archivedBodies[id] = body }
            }
            return siblings.union(archivedBodies.values)
        }
        func history(of bodies: Set<String>) -> String {
            let writes = fake.writes
            let ids = Set(writes.compactMap { write -> String? in
                guard let body = write.body["properties"]?.object?["body"]?.string, bodies.contains(body) else { return nil }
                return write.itemId
            })
            return writes.filter { $0.itemId.map(ids.contains) == true }.map {
                "\($0.seq) \($0.itemId ?? "") \($0.kind) \($0.body["properties"]?.object?["body"]?.string ?? "") \(String(describing: $0.verdict)) after \(String(describing: $0.answeredAfterSeq))"
            }.joined(separator: "\n")
        }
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

        /// What a move out copies, read as `LibraryStore` reads it, or why it stops.
        func moveOut() async throws -> (stop: StorageError?, memos: [Memo]) {
            let exported: MarfaMemoStore.LocalExport
            do { exported = try await store.localExport() } catch let error as StorageError { return (error, []) }
            if let stop = try await store.textLeftBehind(exportedInstanceWrites: exported.instanceWrites) { return (stop, []) }
            return (nil, exported.memos)
        }
        /// Text held for another instance is copied only after reading that instance, which this fake has none of.
        func heldForAnotherInstance() async throws -> Bool {
            try await !textHeldForAnotherInstance().isEmpty
        }
        /// The texts the queue still keeps for a memo with a write held for another instance. They stay there until
        /// the owner releases them, and a move out copies them after reading that instance.
        func textHeldForAnotherInstance() async throws -> Set<String> {
            let queue = try await fake.copy.queue.all()
            let items = Set(queue.filter { $0.verdict == .blocked(reason: .instanceChanged) }.compactMap(\.itemId))
            return Set(queue.compactMap { write -> String? in
                guard let item = write.itemId, items.contains(item), !Self.took(write.verdict) else { return nil }
                return write.body["properties"]?.object?["body"]?.string
            })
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
                _ = existing.withLock { $0.remove(memo.id.marfaID) }
            case 7:
                guard let memo else { continue }
                let refusing = Bool.random(using: &random)
                steps.append("Marfa \(refusing ? "refuses" : "takes") edits of \(memo.id)")
                editAnswers.withLock { $0[memo.id.marfaID] = refusing ? refusal : nil }
            case 8:
                guard let memo else { continue }
                // A lone edit can receive a conflict receipt. Following an unsent edit onto the sibling
                // is explicitly unsupported by FakeCopy, so this event finishes before another edit is typed.
                await store.drained()
                guard try await !fake.copy.queue.all().contains(where: { $0.itemId == memo.id.marfaID && $0.verdict == nil }),
                      online.withLock({ $0 }) else { continue }
                let text = typed()
                steps.append("concurrent change while typing \(text) in \(memo.id)")
                let old = editAnswers.withLock { $0.updateValue(.conflicted(siblingId: ItemID.make(), fields: ["body"]), forKey: memo.id.marfaID) }
                try await save(memo.id, text, expecting: memo.markdown)
                await store.drained()
                editAnswers.withLock { $0[memo.id.marfaID] = old }
            case 9:
                let connected = Bool.random(using: &random)
                steps.append(connected ? "online" : "offline")
                online.withLock { $0 = connected }
            case 10, 11:
                steps.append("drain")
                await store.requestDrain()
                await store.drained()
            case 12:
                steps.append("freeze for a move out")
                await store.freeze()
                let (stop, exported) = try await moveOut()
                if let stop {
                    stops += 1
                    let waiting = try await fake.copy.queue.all().contains { write in
                        guard let item = write.itemId, archived.contains(item), write.kind == .createItem || write.kind == .updateItem else { return false }
                        return write.verdict == nil
                    }
                    let needsReplacement = try await heldForAnotherInstance()
                    #expect(waiting || needsReplacement, "seed \(seed): a move out stopped (\(stop.localizedDescription)) after:\n\(steps.joined(separator: "\n"))")
                } else {
                    let copied = Set(exported.map(\.markdown)).union(heldElsewhere())
                    let left = required.subtracting(copied)
                    #expect(left.isEmpty, "seed \(seed): a move out would leave \(left.sorted()) behind. Queue history:\n\(history(of: left))\nSteps:\n\(steps.joined(separator: "\n"))")
                }
                await store.thaw()
            case 13:
                let refusing = Bool.random(using: &random)
                steps.append("Marfa \(refusing ? "refuses" : "takes") new memos")
                createAnswer.withLock { $0 = refusing ? refusal : .accepted }
            case 14:
                guard let memo else { continue }
                let held = Bool.random(using: &random) ? holds.randomElement(using: &random) : nil
                steps.append("Marfa \(held.map { "holds back edits of \(memo.id) as \($0)" } ?? "stops holding back edits of \(memo.id)")")
                editAnswers.withLock { $0[memo.id.marfaID] = held }
            case 15:
                // Another app sees a memo only once Marfa took it.
                guard let memo, Int.random(in: 0..<4, using: &random) == 0,
                      existing.withLock({ $0.contains(memo.id.marfaID) }),
                      (try? await fake.copy.items.transition(memo.id.marfaID, to: .archived)) != nil else { continue }
                steps.append("another app archives \(memo.id)")
                archived.insert(memo.id.marfaID)
            case 16:
                let held = Bool.random(using: &random) ? holds.randomElement(using: &random) : nil
                steps.append(held.map { "Marfa holds back new memos as \($0)" } ?? "Marfa stops holding back new memos")
                createAnswer.withLock { $0 = held ?? .accepted }
            case 17:
                // The copy's own drain, as the follow runs it, answers an edit without the store settling, so a
                // refusal can come back between two edits and the edit after it is typed over the text Marfa kept.
                // The store's drains wait meanwhile, so the copy's drain is the one that answers the first edit.
                guard let memo else { continue }
                await store.drained()
                await store.holdDrains(true)
                let first = typed()
                steps.append("type \(first) in \(memo.id)")
                reads[memo.id] = memo.markdown
                try await save(memo.id, first, expecting: memo.markdown)
                steps.append("the copy drains by itself")
                _ = try await fake.copy.queue.drain()
                if let shown = try await store.get(memo.id)?.markdown {
                    let text = typed()
                    steps.append("type \(text) in \(memo.id)")
                    reads[memo.id] = shown
                    try await save(memo.id, text, expecting: shown)
                }
                await store.holdDrains(false)
            default:
                steps.append("pause")
                await Task.yield()
            }
        }
        online.withLock { $0 = true }
        createAnswer.withLock { $0 = .accepted }
        editAnswers.withLock { $0.removeAll() }
        for _ in 0..<5 {
            await store.requestDrain()
            await store.drained()
        }
        // Nothing lets go of a held-back create, so the status must count each.
        let heldCreates = try await fake.copy.queue.all().filter { write in
            write.kind == .createItem && holds.contains { $0 == write.verdict }
        }.count
        let counted = await store.status().stuck[.heldBack] ?? 0
        #expect(counted >= heldCreates, "seed \(seed): \(heldCreates) new memos held back, \(counted) counted, after:\n\(steps.joined(separator: "\n"))")
        await store.freeze()
        let (stop, _) = try await moveOut()
        let needsReplacement = try await heldForAnotherInstance()
        #expect(stop == nil || needsReplacement, "seed \(seed): a move out stopped once Marfa answered everything (\(stop?.localizedDescription ?? "")) after:\n\(steps.joined(separator: "\n"))")
        await store.thaw()
        // Only the owner's release sends text held for another instance, so no new memo carries it there.
        let instanceBodies = Set(fake.writes.compactMap { write -> String? in
            guard write.verdict == .blocked(reason: .instanceChanged) else { return nil }
            return write.body["properties"]?.object?["body"]?.string
        })
        let resent = fake.writes.filter { write in
            write.kind == .createItem && write.verdict != .blocked(reason: .instanceChanged)
                && write.body["properties"]?.object?["body"]?.string.map(instanceBodies.contains) == true
        }
        #expect(resent.isEmpty, "seed \(seed): text held for another instance went out again in \(resent.map(\.id)) after:\n\(steps.joined(separator: "\n"))")
        let held = Set(try await store.list(matching: nil).map(\.markdown)).union(heldElsewhere())
            .union(try await textHeldForAnotherInstance())
        let missing = required.subtracting(held)
        let heldBack = fake.writes.filter { write in holds.contains { $0 == write.verdict } }.count
        print("everyTypedTextSurvivesTheDrain seed \(seed): \(steps.count) steps, \(required.count) texts, \(heldBack) writes held back, \(heldCreates) new memos still held back, \(archived.count) archived, \(stops) move outs stopped, \(missing.count) lost")
        #expect(missing.isEmpty, "seed \(seed) lost \(missing.sorted()). Queue history:\n\(history(of: missing))\nSteps:\n\(steps.joined(separator: "\n"))")
    }

    private static func took(_ verdict: Verdict?) -> Bool {
        switch verdict {
        case .accepted?, .merged?: true
        default: false
        }
    }

    /// Moves into Marfa and out to the app's own file or a Markdown folder, edits on this Mac in each mode, edits
    /// and new notes in Marfa, file times set ahead or back, and both sign-outs. The released fake handles
    /// connected writes. A copy that goes offline after its fill uses a disposable on-disk store because
    /// sign-out reads and confirms its unsent writes after closing it.
    @Test(arguments: Self.seeds(11...50))
    func everyTypedTextSurvivesMovesAndSignOuts(seed: UInt64) async throws {
        var random = SeededRandom(seed: seed)
        let root = FileManager.default.temporaryDirectory.appending(path: "text-interleaving-\(UUID().uuidString)")
        let folder = root.appending(path: "Markdown")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let marfa = Mutex<[String: String]>([:])
        let noteType = try await MarfaFixture.noteType()
        let connected = Mutex(true)
        let active = Mutex<FakeCopy?>(nil)
        let store = LibraryStore(fileURL: root.appending(path: "store.json"), settleTime: .zero, fill: { store in
            guard !connected.withLock({ $0 }) else { return }
            for (id, body) in marfa.withLock({ $0 }) {
                _ = try await store.copy.items.create(Draft(type: MarfaPlace.noteType, properties: ["body": .string(body)],
                                                            tags: MarfaPlace.defaultTags, tier: .library, id: id))
            }
        }, open: { place, _, cache in
            guard connected.withLock({ $0 }) else {
                active.withLock { $0 = nil }
                return try await MarfaMemoStore.open(place: place, server: nil, cache: cache)
            }
            let items = try marfa.withLock { rows in
                try rows.map { id, body in MarfaFixture.item(body, id: try #require(UUID(uuidString: id))) }
            }
            let fake = WorkingCopy.fake(items: items, itemTypes: [noteType])
            active.withLock { $0 = fake }
            return try MarfaMemoStore(copy: fake.copy, place: place, cache: cache, hasServer: true)
        }, trash: { try FileManager.default.removeItem(at: $0); return nil })
        var sent: Set<String> = []
        // Only accepted writes change what the next fill will see. Local rows and unsent bodies cannot
        // satisfy the remote half of the oracle.
        func send() async throws {
            guard let current = try await store.marfaStore(), let fake = active.withLock({ $0 }) else { return }
            await current.requestDrain()
            await current.drained()
            for write in fake.writes where !sent.contains(write.id) {
                try #require(Self.took(write.verdict), "seed \(seed): connected write was not taken")
                sent.insert(write.id)
                guard let id = write.itemId else { continue }
                switch write.kind {
                case .createItem, .updateItem:
                    let body = try #require(write.body["properties"]?.object?["body"]?.string)
                    marfa.withLock { $0[id] = body }
                case .deleteItem:
                    marfa.withLock { $0[id] = nil }
                default: break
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
                let fake = status.mode == .marfa ? active.withLock { $0 } : nil
                if let id = marfa.withLock({ $0.keys.sorted().randomElement(using: &random) }), Bool.random(using: &random) {
                    steps.append("Marfa changes \(id) to \(body)")
                    if let old = marfa.withLock({ $0[id] }) { required.remove(old) }
                    if let fake {
                        let row = try #require(try await fake.copy.items.get(id))
                        _ = try await fake.copy.items.updateAsRead(id, Edit(properties: ["body": .string(body)], baseVersion: row.version))
                    } else {
                        marfa.withLock { $0[id] = body }
                    }
                } else {
                    steps.append("Marfa makes \(body)")
                    let id = ItemID.make()
                    if let fake {
                        _ = try await fake.copy.items.create(Draft(type: MarfaPlace.noteType, properties: ["body": .string(body)],
                                                                   tier: .library, id: id))
                    } else {
                        marfa.withLock { $0[id] = body }
                    }
                }
                required.insert(body)
            case 6:
                guard status.mode != .marfa else { continue }
                if let retired = try await store.retiredMarfaUnsent() {
                    steps.append("sign out of the retired library")
                    try await store.forgetRetiredMarfa(confirming: retired)
                }
                let staysOnline = Bool.random(using: &random)
                connected.withLock { $0 = staysOnline }
                steps.append(staysOnline ? "move in online" : "move in and lose the connection after the fill")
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
                // Only the exact bodies shown for confirmation may be given up. Uploaded bodies still
                // belong to the remote library, including rows used to seed an offline copy's fill.
                let remote = Set(marfa.withLock { $0.values })
                for write in unsent.writes where !sent.contains(write.id) {
                    let fields = try JSONObject(json: write.body)
                    if let body = fields["properties"]?.object?["body"]?.string, !remote.contains(body) {
                        givenUp.insert(body)
                    }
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
