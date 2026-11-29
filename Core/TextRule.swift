import Foundation

/// The one rule for a memo whose text may differ between two places: here, the text a write brings, and there,
/// the text the store holds, which is Marfa's or a file's. Every path that writes over text another place may
/// have changed decides with it.
///
/// - The texts match, or only there changed: there stays and nothing is written.
/// - Only here changed: here replaces there.
/// - Both changed, or there no longer holds the memo or refused the text: there stays, and here becomes a separate
///   memo.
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
        /// Not answered yet, or held back: the text is still on its way.
        case unanswered
        /// There holds the text: as the memo's, merged into it, or as a conflicted copy beside it.
        case taken
        /// There refused the text, so it doesn't hold it.
        case refused
    }

    /// A text queued for one memo, with there's answer. A create sends the memo's newest text.
    struct Queued: Equatable, Sendable {
        var text: String
        var answer: Answer
        var creates = false
    }

    /// The texts of one memo's queue that there doesn't hold.
    struct Unsent: Equatable, Sendable {
        /// The newest text queued, answered or not, unless there took it. While there holds none of the memo, such
        /// as when it refused the memo's create, this is the memo's text.
        var newest: Queued?
        /// The newest edit there refused. There doesn't hold it, so under the rule it becomes a memo of its own. No
        /// edit queued after it replaces it, even one there took: that edit may have been typed over the text there
        /// kept, which is not this one.
        var refused: String?
    }

    /// Reads one memo's queued texts, in queue order. A create sends the memo's newest text, so what was queued
    /// before it is in it.
    static func unsent(_ queued: [Queued]) -> Unsent {
        let open = queued[(queued.lastIndex(where: \.creates) ?? queued.startIndex)...]
        return Unsent(newest: open.last.flatMap { $0.answer == .taken ? nil : $0 },
                      refused: open.last { $0.answer == .refused && !$0.creates }?.text)
    }
}
