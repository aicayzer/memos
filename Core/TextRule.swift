import Foundation

/// The one rule for a memo whose text may differ between two places: here, the text a write brings, and there,
/// the text the store holds, which is Marfa's or a file's. Every path that writes over text another place may
/// have changed decides with it.
///
/// - The texts match, or only there changed: there stays and nothing is written.
/// - Only here changed: here replaces there.
/// - Both changed, or there no longer holds the memo, refused the text or won't take it: there stays, and here
///   becomes a separate memo.
///
/// A side changed when its text differs from `base`, the text both last held. When that text is unknown, a text
/// that differs counts as changed on both sides, so neither is written over: a file's time or a server's clock
/// can't tell which side changed. Text is given up only when the person confirms it, at a sign-out that shows it.
///
/// Texts here sends there wait in a queue until there answers. `unsent` says which of them there doesn't hold yet,
/// so a memo is read, and moved out, with every text the person typed, whatever there has answered so far.
enum TextRule {
    enum Outcome: Equatable, Sendable {
        case nothing
        case write
        case keepApart
    }

    static func decide(here: String, there: String?, base: String?) -> Outcome {
        guard let there else { return .keepApart }
        guard here != there else { return .nothing }
        guard let base else { return .keepApart }
        guard here != base else { return .nothing }
        return there == base ? .write : .keepApart
    }

    /// What there answered to a text queued for it.
    enum Answer: Equatable, Sendable {
        /// Not answered yet, or held until the person signs in again or a fresh key releases it: there may still
        /// take the text, so it stays the memo's.
        case unanswered
        /// There holds the text: as the memo's, merged into it, or as a conflicted copy beside it.
        case taken
        /// There refused the text, so it doesn't hold it, and once the refusal reaches here, here goes back to the
        /// text there kept.
        case refused
        /// There won't take the text unless it is sent again, which nothing here asks for, so there doesn't hold
        /// it. Here keeps showing it until it is let go of, or, when it is dead, until there takes a later text.
        case held
    }

    /// A text queued for one memo, with there's answer. A create sends the memo's newest text.
    struct Queued: Equatable, Sendable {
        var text: String
        var answer: Answer
        var creates = false
        /// When here queued it, by here's clock, or nil when unknown.
        var queuedAt: Date?
        /// When there's answer reached here, by the same clock, or nil when unknown or unanswered.
        var answeredAt: Date?
    }

    /// The texts of one memo's queue that there doesn't hold.
    struct Unsent: Equatable, Sendable {
        /// The newest text queued, answered or not, unless there took it. While there holds none of the memo, such
        /// as when it refused the memo's create, this is the memo's text.
        var newest: Queued?
        /// The edits there refused or holds back, in queue order, less each that a later text was typed over.
        /// Under the rule each becomes a memo of its own.
        var lost: [String]
    }

    /// Reads one memo's queued texts, in queue order. A create sends the memo's newest text, so what was queued
    /// before it is in it.
    ///
    /// An edit there refused or holds back is lost unless a later text queued here was typed over it, since then
    /// the later text holds it. When the queue can't tell, the edit is lost, so it is kept twice rather than not at
    /// all.
    static func unsent(_ queued: [Queued]) -> Unsent {
        let open = Array(queued[(queued.lastIndex(where: \.creates) ?? queued.startIndex)...])
        var lost: [String] = []
        for (index, text) in open.enumerated() where !text.creates && (text.answer == .refused || text.answer == .held) {
            let replaced = open[(index + 1)...].contains { typed($0, over: text) }
            if !replaced, !lost.contains(text.text) { lost.append(text.text) }
        }
        return Unsent(newest: open.last.flatMap { $0.answer == .taken ? nil : $0 }, lost: lost)
    }

    /// Whether here still showed `earlier`'s text when `later` was queued, or a text typed over it. Here shows a
    /// held text until it is let go of, or a dead one until there takes a later text, and a refused one until the
    /// refusal reaches here, which only both times tell. A clock set back between the two queuings makes them
    /// unreadable.
    private static func typed(_ later: Queued, over earlier: Queued) -> Bool {
        guard earlier.answer == .refused else { return true }
        guard let queued = later.queuedAt, let refused = earlier.answeredAt, let earlierQueued = earlier.queuedAt,
              earlierQueued <= queued else { return false }
        return queued < refused
    }
}
