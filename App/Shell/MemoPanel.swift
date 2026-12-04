import AppKit
import SwiftUI

// Takes the keyboard without activating the app, as a launcher does: the app in front stays in front.
final class MemoPanel: NSPanel {
    private let pendingOverlayInput = PendingInputResponder()
    init<Content: View>(content: Content, restoresFrame: Bool = true) {
        super.init(
            contentRect: NSRect(x: 0, y: 0, width: 520, height: 640),
            styleMask: [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        isReleasedWhenClosed = false
        // A panel hides with its app by default; this one is the app.
        hidesOnDeactivate = false
        let hosting = NSHostingView(rootView: content)
        hosting.sizingOptions = [.minSize]
        contentView = hosting
        if restoresFrame {
            if !setFrameUsingName(Self.frameName) { center() }
            setFrameAutosaveName(Self.frameName)
        } else {
            center()
        }
    }

    // The web view claims every Command chord and swallows some (⌘. and ⌘⌫), so the app's shortcuts match here first.
    var keys: () -> [(key: KeyCombo, shortcut: Shortcut)] = { [] }
    var perform: (Shortcut) -> Void = { _ in }
    var onRequestClose: () async -> Bool = { true }
    private var closing = false

    override func performClose(_ sender: Any?) {
        guard !closing else { return }
        closing = true
        Task {
            defer { closing = false }
            guard await onRequestClose() else { return }
            finishClose()
        }
    }

    private func finishClose() { super.performClose(nil) }

    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        if let pressed = KeyCombo(event: event), let match = keys().first(where: { $0.key == pressed }) {
            perform(match.shortcut)
            return true
        }
        return super.performKeyEquivalent(with: event)
    }

    override func becomeKey() {
        super.becomeKey()
    }

    func prepareOverlayFocus() {
        pendingOverlayInput.discardEvents()
        makeFirstResponder(pendingOverlayInput)
    }

    func cancelPendingOverlayInput() { pendingOverlayInput.discardEvents() }

    override func resignKey() {
        cancelPendingOverlayInput()
        super.resignKey()
    }

    private static let frameName = "main"
}
