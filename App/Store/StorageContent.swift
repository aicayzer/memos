import Foundation

/// How far a move into Marfa has got.
struct MarfaMoveProgress: Equatable, Sendable {
    var done: Int
    var total: Int

    var words: String { "\(done) of \(total)" }
    var fraction: Double { total == 0 ? 0 : min(1, Double(done) / Double(total)) }
}

/// What the Storage tab says for the store's state. Decided here, apart from any view, so each state's words can
/// be tested without a window.
struct StorageContent: Equatable {
    enum Light: Equatable { case green, orange }

    struct Account: Equatable {
        /// The name the person gave themselves in Marfa, when Marfa has told it.
        var name: String?
        var address: String
    }

    struct Status: Equatable {
        var text: String
        var light: Light?
        /// The sign-in Marfa refused, which only signing in again mends.
        var needsSignIn = false
    }

    struct Place: Equatable {
        var place: String
        var saveAs = "Note"
        var tags: String
        var footer: String
    }

    var choice: StorageStatus.Mode
    /// The folder's name, while the memos are Markdown files.
    var folder: String?
    var account: Account?
    var status: Status?
    var storageFooter: String
    /// One quiet line for each reason a change can't be sent.
    var heldLines: [String]
    var problem: String?
    var place: Place?
    var moving: MarfaMoveProgress?
    var recoveryAvailable: Bool
    /// The picker is held while the storage is unknown or being changed.
    var choosable: Bool

    var recoveryFooter: String { recoveryAvailable ? "A copy of your memos from before the last change." : "Available after you change storage." }

    init(status storage: StorageStatus?, marfa: MarfaStatus?, ownerName: String?, move: MarfaMoveProgress?, converting: Bool) {
        let mode = storage?.mode ?? .inside
        moving = move
        choice = move == nil ? mode : .marfa
        choosable = storage != nil && !converting && move == nil
        recoveryAvailable = storage?.recovery != nil
        folder = storage?.markdown == true ? storage?.location.lastPathComponent : nil
        // A library moved out of Marfa keeps the sign-in until it is signed out, so the account stays reachable.
        let place = storage?.marfa ?? storage?.retiredMarfa
        account = place.map { Account(name: ownerName, address: MarfaAccount.displayAddress($0.server)) }
        let showsStatus = mode == .marfa && move == nil
        status = showsStatus ? Self.status(of: marfa) : nil
        heldLines = showsStatus ? marfa?.stuckLines ?? [] : []
        problem = showsStatus ? marfa?.problem : nil
        if move != nil {
            storageFooter = "Each memo is checked after it arrives."
        } else if showsStatus {
            storageFooter = marfa?.connection == .offline && Self.pending(marfa) > 0
                ? "Your changes are safe on this Mac and send when Marfa answers."
                : "Memos keeps a copy on this Mac, so it works offline."
        } else {
            storageFooter = "Applies to the whole library."
        }
        if mode == .marfa, move == nil, let marfaPlace = storage?.marfa {
            let name = marfaPlace.tier == .library ? "library" : "feed"
            self.place = Place(place: name.capitalized, tags: marfaPlace.tags.isEmpty ? "None" : marfaPlace.tags.joined(separator: ", "),
                               footer: "Memos shows every note in your \(name), from any app.")
        }
    }

    /// The changes that are waiting for Marfa to answer. Changes that can't be sent whatever Marfa does are counted
    /// by their own lines.
    static func pending(_ marfa: MarfaStatus?) -> Int {
        guard let marfa else { return 0 }
        let held = (marfa.stuck[.heldBack] ?? 0) + (marfa.stuck[.signIn] ?? 0)
        return max(0, marfa.unsent - held)
    }

    private static func status(of marfa: MarfaStatus?) -> Status {
        guard let marfa else { return Status(text: "Connecting…") }
        let waiting = pending(marfa)
        let changes = waiting == 1 ? "1 change" : "\(waiting) changes"
        switch marfa.connection {
        case .following:
            return waiting == 0 ? Status(text: "Up to date", light: .green) : Status(text: "Sending \(changes)…")
        case .connecting:
            return Status(text: "Connecting…")
        case .offline:
            return Status(text: waiting == 0 ? "Offline" : "Offline, \(changes) to send", light: .orange)
        case .stopped:
            return Status(text: "Not syncing. Memos will try again.", light: .orange)
        case .needsSignIn:
            return Status(text: "Sign in to send your changes.", light: .orange, needsSignIn: true)
        }
    }
}

/// The alert before moving the memos into Marfa.
struct MovePrompt: Equatable {
    var memos: Int

    var title: String { "Move your memos to Marfa?" }
    var move: String { "Move to Marfa" }

    var message: String {
        let tail = "Notes already there appear in Memos too. Your current storage is kept for recovery."
        switch memos {
        case 0: return "Memos has none to move. \(tail)"
        case 1: return "Your memo goes to your Marfa library. \(tail)"
        default: return "All \(memos) memos go to your Marfa library. \(tail)"
        }
    }
}

/// The alert before signing out of Marfa, and what each button does.
struct SignOutPrompt: Equatable {
    /// How many memos are in Marfa's copy on this Mac, which Copy and Sign Out keeps.
    var memos: Int
    /// How many changes have not reached Marfa.
    var unsent: Int
    /// Whether the memos still need copying out of Marfa. False when an earlier move out already did.
    var copies: Bool

    var title: String { "Sign out of Marfa?" }
    var copyTitle: String? { copies ? "Copy and Sign Out" : nil }
    var leaveTitle: String {
        if unsent > 0 { return "Sign Out and Delete Changes" }
        return copies ? "Sign Out Without Copying" : "Sign Out"
    }
    /// Deleting the changes can't be undone.
    var leaveIsDestructive: Bool { unsent > 0 }

    var message: String {
        var lines: [String] = []
        let they = unsent == 1 ? "it" : "them"
        if unsent > 0 {
            let changes = unsent == 1 ? "1 change hasn't" : "\(unsent) changes haven't"
            lines.append("\(changes) reached Marfa, and Marfa won't get \(they) once you sign out.")
        }
        if copies {
            let count = memos == 1 ? "your memo" : "your \(memos) memos"
            let text = unsent > 0 ? "with the newest text of every memo in it, " : ""
            lines.append("Memos can copy \(count) into Memos first, \(text)so you can keep writing here.")
            if unsent > 0 {
                lines.append("Signing out without copying deletes the \(unsent == 1 ? "change" : "changes") and removes Marfa's copy of your memos from this Mac.")
            }
        } else if unsent > 0 {
            lines.append("Your memos on this Mac already have that text. Signing out deletes the \(unsent == 1 ? "change" : "changes") that waited to be sent.")
        } else {
            lines.append("Your memos are already on this Mac.")
        }
        lines.append("Your notes in Marfa don't change.")
        return lines.joined(separator: " ")
    }
}
