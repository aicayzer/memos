import AppKit
import KeyboardShortcuts
import SwiftUI

struct KeyRecorder: View {
    let label: String?
    let conflict: String?
    var recordsOnAppear = false
    var onRestore: (() -> Void)?
    let onRecord: (NSEvent) -> Bool
    let onClear: () -> Void
    var onCancel: () -> Void = {}

    @State private var recording = false
    @State private var monitor: Any?
    @State private var anchor = Anchor()

    // A recorder starting ends any other, so a chord never lands in two boxes.
    @MainActor private static var stopActive: (() -> Void)?

    static let width: CGFloat = 150
    static let height: CGFloat = 24
    private static let controlWidth: CGFloat = 24

    var body: some View {
        HStack(spacing: 6) {
            if let conflict, !recording {
                Image(systemName: "exclamationmark.triangle.fill")
                    .foregroundStyle(.tint)
                    .help(conflict)
                    .accessibilityLabel(conflict)
            }
            // Side by side rather than one over the other, so accessibility finds the control where it is drawn.
            HStack(spacing: 0) {
                Color.clear.frame(width: Self.controlWidth)
                // A space rather than nothing when there is no shortcut: an empty string carries no baseline, and
                // the row's label is aligned to the pill's, so the two would stack and the row would grow.
                Text(recording ? "Type shortcut…" : label ?? " ")
                    .foregroundStyle(recording ? .secondary : .primary)
                    .lineLimit(1)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .accessibilityElement(children: .ignore)
                    .accessibilityAddTraits(.isButton)
                    .accessibilityLabel(recording ? "Recording" : label ?? "No shortcut")
                    .accessibilityAction { if !recording { start() } }
                ZStack { control }.frame(width: Self.controlWidth)
            }
            .frame(width: Self.width, height: Self.height)
            .background(Color(nsColor: .textBackgroundColor), in: .capsule)
            .overlay {
                Capsule().strokeBorder(recording ? AnyShapeStyle(.tint) : AnyShapeStyle(.quaternary), lineWidth: recording ? 2 : 1)
            }
            .background(AnchorView(anchor: anchor))
            .contentShape(.rect)
            .onTapGesture { if !recording { start() } }
        }
        .onAppear { if recordsOnAppear { start() } }
        .onDisappear(perform: stop)
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didResignActiveNotification)) { _ in
            if recording { cancel() }
        }
    }

    @ViewBuilder private var control: some View {
        if label != nil {
            controlButton("Remove Shortcut", symbol: "xmark.circle.fill", size: 13, action: clear)
        } else if let onRestore {
            controlButton("Restore Default", symbol: "arrow.counterclockwise", size: 11) {
                stop()
                onRestore()
            }
        }
    }

    private func controlButton(_ title: String, symbol: String, size: CGFloat, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: symbol)
                .font(.system(size: size))
                .foregroundStyle(.secondary)
                .frame(width: Self.controlWidth, height: Self.height)
                .contentShape(.rect)
        }
        .buttonStyle(.plain)
        .accessibilityLabel(title)
        .help(title)
    }

    private func start() {
        guard monitor == nil else { return }
        Self.stopActive?()
        Self.stopActive = cancel
        recording = true
        // A registered hotkey takes its key before any window sees it, so it could not be recorded again.
        KeyboardShortcuts.isEnabled = false
        // A click outside ends the recording; a right-click is kept from opening the row's menu, whose actions
        // would move the keys under it.
        monitor = NSEvent.addLocalMonitorForEvents(matching: [.keyDown, .leftMouseDown, .rightMouseDown, .otherMouseDown]) { event in
            if event.type == .keyDown {
                handle(event)
                return nil
            }
            guard anchor.contains(event) else {
                cancel()
                return event
            }
            return event.type == .leftMouseDown ? event : nil
        }
    }

    private func handle(_ event: NSEvent) {
        guard !event.isARepeat else { return }
        if event.keyCode == 53 { return cancel() }
        if event.modifierFlags.isDisjoint(with: [.command, .control, .option]),
           event.specialKey == .delete || event.specialKey == .deleteForward {
            return clear()
        }
        if onRecord(event) {
            stop()
        } else {
            NSSound.beep()
        }
    }

    private func clear() {
        stop()
        onClear()
    }

    private func cancel() {
        stop()
        onCancel()
    }

    private func stop() {
        recording = false
        // Every row's disappearance comes through here; only the one with the monitor owns the hotkeys.
        guard let monitor else { return }
        NSEvent.removeMonitor(monitor)
        self.monitor = nil
        Self.stopActive = nil
        KeyboardShortcuts.isEnabled = true
    }
}

@MainActor
private final class Anchor {
    weak var view: NSView?

    func contains(_ event: NSEvent) -> Bool {
        guard let view, event.window === view.window else { return false }
        return view.isMousePoint(view.convert(event.locationInWindow, from: nil), in: view.bounds)
    }
}

private struct AnchorView: NSViewRepresentable {
    let anchor: Anchor

    func makeNSView(context: Context) -> NSView {
        let view = NSView()
        anchor.view = view
        return view
    }

    func updateNSView(_ view: NSView, context: Context) {}
}
