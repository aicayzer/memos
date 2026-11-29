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
/// A side changed when its text differs from the text both last held. When that text is unknown, the side that
/// changed later counts as changed, and here counts as changed too unless it is known not to be. Text is given up
/// only when the person confirms it, at a sign-out that shows it.
enum TextRule {
    enum Outcome: Equatable, Sendable {
        case nothing
        case write
        case keepApart
    }

    enum Base: Equatable, Sendable {
        /// The text both places last held.
        case text(String)
        /// No common text is known. `changedHere` is nil when whether here changed is unknown too.
        case times(thereIsNewer: Bool, changedHere: Bool?)
    }

    static func decide(here: String, there: String?, base: Base) -> Outcome {
        guard let there else { return .keepApart }
        guard here != there else { return .nothing }
        let changedHere: Bool
        let changedThere: Bool
        switch base {
        case .text(let base):
            changedHere = here != base
            changedThere = there != base
        case .times(let thereIsNewer, let known):
            changedHere = !thereIsNewer || (known ?? true)
            changedThere = thereIsNewer
        }
        guard changedHere else { return .nothing }
        return changedThere ? .keepApart : .write
    }
}
