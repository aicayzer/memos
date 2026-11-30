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
        /// it. Here keeps showing it until it is let go of or there accepts a later edit covering its body.
        case held
    }

    /// A create normally sends the memo's newest text. A reconstruction, a create or an edit putting back what a
    /// restored server lost, sends the last confirmed body instead, so no text is typed over it.
    struct Queued: Equatable, Sendable {
        var text: String
        var answer: Answer
        var creates = false
        var reconstructs = false
        let seq: Int64
        /// The highest number assigned when the answer was recorded. Older answers have no boundary.
        var answeredAfterSeq: Int64?
    }

    /// The texts of one memo's queue that there doesn't hold.
    struct Unsent: Equatable, Sendable {
        /// The newest text queued, answered or not, unless there took it. While there holds none of the memo, such
        /// as when it refused the memo's create, this is the memo's text.
        var newest: Queued?
        /// The edits there refused or holds back, in queue order, less each that a later text was typed over.
        /// Under the rule each becomes a memo of its own.
        var lost: [Queued]
        /// Earlier drafts hidden when the core laid the confirmed body back over them after a restore.
        var beforeReconstruction: [Queued]
        var reconstructing: Bool
    }

    /// Reads one memo's texts in the order the store assigned their queue numbers.
    ///
    /// An edit there refused or holds back is lost unless a later text queued here was typed over it, since then
    /// the later text holds it. When the queue can't tell, the edit is lost, so it is kept twice rather than not at
    /// all.
    static func unsent(_ queued: [Queued]) -> Unsent {
        let creation = queued.lastIndex(where: \.creates)
        if let putBack = queued.lastIndex(where: { $0.reconstructs && !$0.creates }), putBack > (creation ?? -1) {
            return unsent(queued[(creation ?? queued.startIndex)...], puttingBackAt: putBack)
        }
        let reconstruction = creation.flatMap { queued[$0].reconstructs ? queued[$0] : nil }
        let earlier = queued[..<(creation ?? queued.startIndex)]
        let replaced = earlier.lastIndex { $0.creates && !$0.reconstructs } ?? earlier.startIndex
        // Once the reconstructed create lands, the copy shows the newest edit that waited for it.
        let typed = queued.filter { !($0.reconstructs && $0.answer == .taken) }
        let start = typed.lastIndex(where: \.creates) ?? typed.startIndex
        let open = Array(typed[start...])
        var lost: [Queued] = []
        for (index, text) in open.enumerated() where !text.creates && (text.answer == .refused || text.answer == .held) {
            let replaced = open[(index + 1)...].contains { Self.typed($0, over: text) }
            if !replaced {
                if let duplicate = lost.firstIndex(where: { $0.text == text.text }) { lost[duplicate] = text }
                else { lost.append(text) }
            }
        }
        let newest = open.last.flatMap { $0.answer == .taken ? nil : $0 }
        let reconstructing = reconstruction != nil && reconstruction?.answer != .taken
        let beforeReconstruction = reconstruction == nil ? [] : earlier[replaced...].filter { write in
            guard !write.creates, write.answer != .taken, !lost.contains(write) else { return false }
            return reconstructing || newest?.seq != write.seq
        }
        return Unsent(newest: newest, lost: lost,
                      beforeReconstruction: beforeReconstruction, reconstructing: reconstructing)
    }

    /// The core queues a put-back edit after the texts already waiting and shows it over them, so nothing queued
    /// after it was typed over them. The newest of them is kept apart even once there took it, because the put-back
    /// replaces it there when it lands.
    private static func unsent(_ open: ArraySlice<Queued>, puttingBackAt putBack: Int) -> Unsent {
        let before = lostAndNewest(Array(open[..<putBack]))
        let after = lostAndNewest(Array(open[putBack...]))
        var lost = before.lost
        for text in after.lost {
            if let duplicate = lost.firstIndex(where: { $0.text == text.text }) { lost[duplicate] = text }
            else { lost.append(text) }
        }
        let hidden = open[..<putBack].last { !$0.creates }
        let beforeReconstruction = hidden.map { lost.contains($0) ? [] : [$0] } ?? []
        return Unsent(newest: after.newest, lost: lost, beforeReconstruction: beforeReconstruction,
                      reconstructing: open[putBack].answer != .taken)
    }

    private static func lostAndNewest(_ open: [Queued]) -> (lost: [Queued], newest: Queued?) {
        var lost: [Queued] = []
        for (index, text) in open.enumerated()
        where !text.creates && !text.reconstructs && (text.answer == .refused || text.answer == .held) {
            if open[(index + 1)...].contains(where: { Self.typed($0, over: text) }) { continue }
            if let duplicate = lost.firstIndex(where: { $0.text == text.text }) { lost[duplicate] = text }
            else { lost.append(text) }
        }
        return (lost, open.last.flatMap { $0.answer == .taken ? nil : $0 })
    }

    /// Whether here still showed `earlier`'s text when `later` was queued, or a text typed over it. Here shows a
    /// held text until it is let go of or there accepts a later edit covering its body, and a refused one until the
    /// refusal reaches here.
    private static func typed(_ later: Queued, over earlier: Queued) -> Bool {
        guard earlier.answer == .refused else { return true }
        guard let boundary = earlier.answeredAfterSeq else { return false }
        return later.seq <= boundary
    }
}
