#if DEBUG
import AppKit
import Foundation

/// A state of the Storage tab drawn from fixed values, chosen with `MEMOS_STORAGE_PREVIEW`, so every state can be
/// looked at in a real window without a Marfa to reach. Debug builds only.
struct StoragePreview {
    enum Dialog {
        case none
        case signIn
        case signInAgain
        case move(memos: Int)
        case signOut(SignOutPrompt)
    }

    let content: StorageContent
    let dialog: Dialog

    static let variable = "MEMOS_STORAGE_PREVIEW"

    /// Forces light or dark, because a launch argument cannot ask for light on a Mac that is set to dark.
    static let appearance: NSAppearance.Name? = switch ProcessInfo.processInfo.environment["MEMOS_STORAGE_PREVIEW_APPEARANCE"] {
    case "dark": .darkAqua
    case "light": .aqua
    default: nil
    }

    static let current: StoragePreview? = ProcessInfo.processInfo.environment[variable].flatMap(named)

    private static func place(tags: [String] = []) -> MarfaPlace {
        MarfaPlace(server: "https://marfa.castell.example", tier: .library, tags: tags, store: "")
    }
    private static let recovery = URL(fileURLWithPath: "/Previous Storage")

    private static func status(_ mode: StorageStatus.Mode, recovery: Bool = true, tags: [String] = []) -> StorageStatus {
        StorageStatus(mode: mode, location: URL(fileURLWithPath: mode == .markdown ? "/Memos" : "/Library"),
                      recovery: recovery ? Self.recovery : nil, marfa: mode == .marfa ? place(tags: tags) : nil)
    }

    private static func content(_ marfa: MarfaStatus?, move: MarfaMoveProgress? = nil, tags: [String] = []) -> StorageContent {
        StorageContent(status: status(.marfa, tags: tags), marfa: marfa, ownerName: "Mira Castell", move: move, converting: move != nil)
    }

    static func named(_ name: String) -> StoragePreview? {
        let upToDate = MarfaStatus(connection: .following, unsent: 0)
        switch name {
        case "inside":
            return StoragePreview(content: StorageContent(status: status(.inside, recovery: false), marfa: nil, ownerName: nil, move: nil, converting: false), dialog: .none)
        case "markdown":
            return StoragePreview(content: StorageContent(status: status(.markdown), marfa: nil, ownerName: nil, move: nil, converting: false), dialog: .none)
        case "marfa":
            return StoragePreview(content: content(upToDate), dialog: .none)
        case "tags":
            return StoragePreview(content: content(upToDate, tags: ["ideas", "from memos"]), dialog: .none)
        case "offline":
            return StoragePreview(content: content(MarfaStatus(connection: .offline, unsent: 3, waiting: 3)), dialog: .none)
        case "held":
            let held = MarfaStatus(connection: .following, unsent: 2, stuck: [.refused: 2, .tagsOrImages: 1, .heldBack: 1, .signIn: 1])
            return StoragePreview(content: content(held), dialog: .none)
        case "restoring":
            return StoragePreview(content: content(MarfaStatus(connection: .following, unsent: 0, restoring: .library)), dialog: .none)
        case "restoring-offline":
            return StoragePreview(content: content(MarfaStatus(connection: .offline, unsent: 0, restoring: .library)), dialog: .none)
        case "signin-again":
            return StoragePreview(content: content(MarfaStatus(connection: .needsSignIn, unsent: 0)), dialog: .none)
        case "signin-again-sheet":
            return StoragePreview(content: content(MarfaStatus(connection: .needsSignIn, unsent: 1, waiting: 1)), dialog: .signInAgain)
        case "signin":
            return StoragePreview(content: StorageContent(status: status(.inside, recovery: false), marfa: nil, ownerName: nil, move: nil, converting: false),
                                  dialog: .signIn)
        case "move":
            return StoragePreview(content: StorageContent(status: status(.inside, recovery: false), marfa: nil, ownerName: nil, move: nil, converting: false),
                                  dialog: .move(memos: 342))
        case "moving":
            return StoragePreview(content: content(nil, move: MarfaMoveProgress(done: 120, total: 342)), dialog: .none)
        case "signout":
            return StoragePreview(content: content(upToDate), dialog: .signOut(SignOutPrompt(memos: 342, unsent: 0, copies: true)))
        case "signout-unsent":
            return StoragePreview(content: content(MarfaStatus(connection: .offline, unsent: 3, waiting: 3)),
                                  dialog: .signOut(SignOutPrompt(memos: 342, unsent: 3, copies: true)))
        default:
            return nil
        }
    }
}
#endif
