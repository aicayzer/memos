import Marfa
import SwiftUI

/// What an action in Settings says when it ends.
struct SettingsToast: Equatable, Identifiable {
    enum Kind: Equatable {
        case success, warning, failure

        var symbol: String {
            switch self {
            case .success: "checkmark.circle.fill"
            case .warning: "exclamationmark.circle.fill"
            case .failure: "xmark.circle.fill"
            }
        }

        var color: Color {
            switch self {
            case .success: .green
            case .warning: .orange
            case .failure: .red
            }
        }
    }

    let id = UUID()
    var kind: Kind
    var message: String

    /// Only good news goes by itself. The rest takes reading, so it waits to be dismissed.
    var fades: Bool { kind == .success }

    /// Added to a sign-out's toast when text the store couldn't take went to a file.
    static let savedAsideNote = " Text that couldn\u{2019}t be saved is in a file in Unsaved Text."

    /// Says what a sign-out did. Memos claims the sign-in ended at Marfa only when Marfa's answers proved it.
    /// Text the store couldn't take and that went to a file is a reason to read the toast, so it stays until dismissed.
    static func signedOut(_ outcome: SignOutOutcome?, savedAside: Bool = false) -> SettingsToast {
        switch outcome {
        case .notConfirmed, .nothingKept:
            return SettingsToast(kind: .warning,
                                 message: "Signed out of Marfa on this Mac. Marfa may still list Little Memos as a connected app. To end its access, disconnect it in Marfa."
                                    + (savedAside ? savedAsideNote : ""))
        case .endedAtServer, nil:
            return savedAside ? SettingsToast(kind: .warning, message: "Signed out of Marfa." + savedAsideNote)
                : SettingsToast(kind: .success, message: "Signed out of Marfa.")
        }
    }

    /// A sign-out that stopped after text went to a file: the file is the news.
    static func notSignedOut(savedAside: Bool) -> SettingsToast {
        SettingsToast(kind: .warning, message: "Memos didn\u{2019}t sign out of Marfa." + (savedAside ? savedAsideNote : ""))
    }

    static func movedToMarfa(keptApart: Int) -> SettingsToast {
        let moved = "Your memos are in Marfa. Changes are sent whenever Marfa can be reached."
        guard keptApart > 0 else { return SettingsToast(kind: .success, message: moved) }
        let memos = keptApart == 1 ? "1 memo was" : "\(keptApart) memos were"
        return SettingsToast(kind: .warning,
                             message: "\(moved) \(memos) different in Marfa, so Marfa's version stays and your text is in a separate memo.")
    }
}

/// The toast at the foot of the Settings window.
struct SettingsToastHost: View {
    /// How far up the window the toast reaches.
    @Binding var height: CGFloat
    @Environment(AppModel.self) private var model
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    private static let margin: CGFloat = 12

    var body: some View {
        ZStack {
            if let toast = model.settingsToast {
                card(toast)
                    .onGeometryChange(for: CGFloat.self, of: { $0.size.height }) { height = $0 + Self.margin }
                    .id(toast.id)
                    .transition(reduceMotion ? .opacity : .move(edge: .bottom).combined(with: .opacity))
                    .task(id: toast.id) { await present(toast) }
            }
        }
        .padding(Self.margin)
        .animation(.easeOut(duration: 0.2), value: model.settingsToast?.id)
    }

    private func card(_ toast: SettingsToast) -> some View {
        HStack(spacing: 8) {
            Image(systemName: toast.kind.symbol)
                .font(.system(size: 16))
                .symbolRenderingMode(.palette)
                .foregroundStyle(.white, toast.kind.color)
                .accessibilityHidden(true)
            Text(toast.message)
                .font(.callout)
                .fixedSize(horizontal: false, vertical: true)
                .textSelection(.enabled)
            if !toast.fades {
                Button { model.settingsToast = nil } label: {
                    Image(systemName: "xmark")
                        .font(.system(size: 10, weight: .semibold))
                        .foregroundStyle(.secondary)
                        .frame(width: 18, height: 18)
                        .contentShape(.rect)
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Dismiss")
            }
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 9)
        .background(.regularMaterial, in: .rect(cornerRadius: 18))
        .overlay { RoundedRectangle(cornerRadius: 18).strokeBorder(.quaternary) }
        .shadow(color: .black.opacity(0.15), radius: 8, y: 3)
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("settingsToast")
    }

    private func present(_ toast: SettingsToast) async {
        AccessibilityNotification.Announcement(toast.message).post()
        guard toast.fades else { return }
        do { try await Task.sleep(for: .seconds(4)) } catch { return }
        if model.settingsToast?.id == toast.id { model.settingsToast = nil }
    }
}
