import Foundation

// "Here" is the text a write brings; "there" is the text the store holds, which is Marfa's or a file's. Every path
// that writes over text another place may have changed decides with `decide`.
// A side changed when its text differs from `base`, the text both last held. With no base, a differing text counts as
// changed on both sides: a file's time or a server's clock can't tell which side changed.
// Texts here sends wait in a queue until there answers; `unsent` says which there doesn't hold yet.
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

    enum Answer: Equatable, Sendable {
        // Not answered yet, or held until a sign-in or a fresh key releases it: there may still take the text.
        case unanswered
        // There holds the text: as the memo's, merged into it, or as a conflicted copy beside it.
        case taken
        // There refused the text; once the refusal reaches here, here goes back to the text there kept.
        case refused
        // There won't take the text unless it is sent again, which nothing here asks for. Here keeps showing it until it is
        // let go of or there accepts a later edit covering its body.
        case held
    }

    // A reconstruction (a create or an edit putting back what a restored server lost) sends the last confirmed body, so
    // no text is typed over it.
    struct Queued: Equatable, Sendable {
        var text: String
        var answer: Answer
        var creates = false
        var reconstructs = false
        let seq: Int64
        // The highest queue number when the answer was recorded; nil for an older answer, which keeps both texts.
        var answeredAfterSeq: Int64?
    }

    struct Unsent: Equatable, Sendable {
        // While there holds none of the memo, such as when it refused the create, this is the memo's text.
        var newest: Queued?
        // Edits there refused or holds back, in queue order, less each that a later text was typed over.
        var lost: [Queued]
        // Earlier drafts hidden when the core laid the confirmed body back over them after a restore.
        var beforeReconstruction: [Queued]
        var reconstructing: Bool
    }

    // When the queue can't tell whether a later text was typed over a lost edit, it counts as lost: kept twice rather
    // than not at all.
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

    // The core queues a put-back edit after the texts already waiting and shows it over them. The newest of them is
    // kept apart even once there took it, because the put-back replaces it there when it lands.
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

    // Here shows a held text until it is let go of or there accepts a later edit covering its body, and a refused one
    // until the refusal reaches here.
    private static func typed(_ later: Queued, over earlier: Queued) -> Bool {
        guard earlier.answer == .refused else { return true }
        guard let boundary = earlier.answeredAfterSeq else { return false }
        return later.seq <= boundary
    }
}
