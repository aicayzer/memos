import AppKit
import KeyboardShortcuts

struct GlobalHotkey {
    var title: String
    var chord: KeyboardShortcuts.Shortcut?
}

@MainActor
enum ShortcutClash {
    static func holder(of key: KeyCombo, globals: [GlobalHotkey]) -> String? {
        globals.first { $0.chord.flatMap(KeyCombo.init(hotkey:)) == key }.map { "the global shortcut “\($0.title)”" }
    }

    static func holder(
        of chord: KeyboardShortcuts.Shortcut, others: [GlobalHotkey], app: ShortcutSettings, menu: NSMenu?
    ) -> String? {
        let key = KeyCombo(hotkey: chord)
        if let other = others.first(where: { $0.chord == chord }) { return "the global shortcut “\(other.title)”" }
        if let key, let shortcut = Shortcut.allCases.first(where: { app.keys(for: $0).contains(key) }) {
            return "“\(shortcut.title)”"
        }
        // The menu catches up with a changed shortcut only when it next opens.
        let mirrored = Set(Shortcut.allCases.flatMap(\.menuTitles))
        if let key, let item = menu.flatMap({ key.menuItem(in: $0, skipping: mirrored) }) { return "the menu item “\(item.title)”" }
        return chord.isTakenBySystem ? "macOS" : nil
    }

    static func refusal(_ key: String, usedBy holder: String) -> String {
        "Default not restored. \(key) is used by \(holder)."
    }
}

extension KeyCombo {
    init?(hotkey: KeyboardShortcuts.Shortcut) {
        guard let typed = CGEvent(keyboardEventSource: nil, virtualKey: CGKeyCode(hotkey.carbonKeyCode), keyDown: true) else { return nil }
        var flags: CGEventFlags = []
        if hotkey.modifiers.contains(.control) { flags.insert(.maskControl) }
        if hotkey.modifiers.contains(.option) { flags.insert(.maskAlternate) }
        if hotkey.modifiers.contains(.shift) { flags.insert(.maskShift) }
        if hotkey.modifiers.contains(.command) { flags.insert(.maskCommand) }
        typed.flags = flags
        guard let event = NSEvent(cgEvent: typed) else { return nil }
        self.init(event: event)
    }
}
