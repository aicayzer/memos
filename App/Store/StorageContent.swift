import Foundation

struct MarfaMoveProgress: Equatable, Sendable {
    var done: Int
    var total: Int

    var words: String { "\(done) of \(total)" }
    var fraction: Double { total == 0 ? 0 : min(1, Double(done) / Double(total)) }
}

struct StorageContent: Equatable {
    enum Light: Equatable { case green, orange }

    struct Account: Equatable {
        var name: String?
        var address: String
    }

    struct Status: Equatable {
        var text: String
        var light: Light?
        var needsSignIn = false
    }

    struct Place: Equatable {
        var tier: MarfaPlace.Tier
        var saveAs = "Note"
        var tags: String
        var footer: String
    }

    var choice: StorageStatus.Mode
    var folder: String?
    var account: Account?
    var status: Status?
    var storageFooter: String
    var heldLines: [String]
    var restoringLine: String?
    var problem: String?
    var place: Place?
    var moving: MarfaMoveProgress?
    var recoveryAvailable: Bool
    var showsTrash: Bool
    var trashDeletes: Bool
    var choosable: Bool

    var recoveryFooter: String { recoveryAvailable ? "A copy of your memos from before the last change." : "Available after you change storage." }

    init(status storage: StorageStatus?, marfa: MarfaStatus?, ownerName: String?, move: MarfaMoveProgress?, converting: Bool) {
        let mode = storage?.mode ?? .inside
        moving = move
        choice = move == nil ? mode : .marfa
        choosable = storage != nil && !converting && move == nil
        recoveryAvailable = storage?.recovery != nil
        showsTrash = storage != nil && mode != .markdown && move == nil
        trashDeletes = mode == .inside
        folder = storage?.markdown == true ? storage?.location.lastPathComponent : nil
        let place = storage?.marfa ?? storage?.retiredMarfa
        account = place.map { Account(name: ownerName, address: MarfaAccount.displayAddress($0.server)) }
        let showsStatus = mode == .marfa && move == nil
        status = showsStatus ? Self.status(of: marfa) : nil
        heldLines = showsStatus ? marfa?.stuckLines ?? [] : []
        restoringLine = showsStatus ? marfa.flatMap(Self.restoringLine(of:)) : nil
        problem = showsStatus ? marfa?.problem : nil
        if move != nil {
            storageFooter = "Each memo is checked after it arrives."
        } else if showsStatus {
            storageFooter = marfa?.connection == .offline && (marfa?.waiting ?? 0) > 0
                ? "Your changes are safe on this Mac and send when Marfa answers."
                : "Memos keeps a copy on this Mac, so it works offline."
        } else {
            storageFooter = "Applies to the whole library."
        }
        if mode == .marfa, move == nil, let marfaPlace = storage?.marfa {
            self.place = Place(tier: marfaPlace.tier, tags: marfaPlace.tags.joined(separator: ", "),
                               footer: "Memos shows every note in your \(marfaPlace.tier.rawValue), from any app.")
        }
    }

    private static func status(of marfa: MarfaStatus?) -> Status {
        guard let marfa else { return Status(text: "Connecting…") }
        let waiting = marfa.waiting
        let held = marfa.stuck.values.reduce(0, +)
        let forSignIn = marfa.stuck[.signIn] ?? 0
        let changes = waiting == 1 ? "1 change" : "\(waiting) changes"
        var status: Status
        switch marfa.connection {
        case .following, .connecting:
            if held > 0 {
                status = Status(text: "\(held == 1 ? "1 change" : "\(held) changes") not sent", light: .orange)
            } else if let tier = marfa.restoring {
                status = Status(text: "Getting your \(tier.rawValue) from Marfa…")
            } else if marfa.connection == .connecting {
                status = Status(text: "Connecting…")
            } else {
                status = waiting == 0 ? Status(text: "Up to date", light: .green) : Status(text: "Sending \(changes)…")
            }
        case .offline:
            status = Status(text: waiting == 0 ? "Offline" : "Offline, \(changes) to send", light: .orange)
        case .stopped:
            status = Status(text: "Not syncing. Memos will try again.", light: .orange)
        case .needsSignIn:
            status = Status(text: waiting + forSignIn > 0 ? "Sign in to send your changes." : "Sign in to Marfa again.", light: .orange)
        }
        // A change Marfa refused for its credential goes only after a new sign-in, whatever the connection.
        status.needsSignIn = marfa.connection == .needsSignIn || forSignIn > 0
        return status
    }

    private static func restoringLine(of marfa: MarfaStatus) -> String? {
        guard let tier = marfa.restoring?.rawValue else { return nil }
        switch marfa.connection {
        case .needsSignIn:
            return "Memos shows your \(tier) again after you sign in."
        case .following, .connecting:
            return marfa.stuck.values.reduce(0, +) > 0 ? "Memos is getting your \(tier) from Marfa." : nil
        case .offline, .stopped:
            return "Memos shows your \(tier) again once it reaches Marfa."
        }
    }
}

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

struct SignOutPrompt: Equatable {
    var memos: Int
    var unsent: Int
    var copies: Bool

    var title: String { "Sign out of Marfa?" }
    var copyTitle: String? { copies ? "Copy and Sign Out" : nil }
    var leaveTitle: String { copies ? "Sign Out Without Copying" : "Sign Out" }
    var leaveIsDestructive: Bool { unsent > 0 }

    var message: String {
        var lines: [String] = []
        if copies {
            let count = memos == 1 ? "your memo" : "your \(memos) memos"
            lines.append("Memos can keep a copy of \(count) on this Mac, so you can keep writing.")
        } else {
            lines.append("Your memos are already on this Mac.")
        }
        if unsent > 0 {
            let changes = unsent == 1 ? "1 change hasn't" : "\(unsent) changes haven't"
            lines.append("\(changes) reached Marfa, and \(leaveTitle) deletes \(unsent == 1 ? "it" : "them").")
        }
        lines.append("Your notes in Marfa don't change.")
        return lines.joined(separator: " ")
    }
}
