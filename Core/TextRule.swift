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
}
