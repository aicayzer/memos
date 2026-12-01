import AppKit
import KeyboardShortcuts

/// A global hotkey as Settings knows it: what its row is called and the chord it is on.
struct GlobalHotkey {
    var title: String
    var chord: KeyboardShortcuts.Shortcut?
}

/// What already has a chord a shortcut is about to be given, said as the end of "… is used by". Recording and every
/// way of restoring one default ask here, so neither can make a clash the other refuses.
@MainActor
enum ShortcutClash {
    /// For one of the app's shortcuts. A global hotkey takes its chord before the menu could, so no shortcut may
    /// share it. Two of the app's own may, and Settings marks them.
    static func holder(of key: KeyCombo, globals: [GlobalHotkey]) -> String? {
        globals.first { $0.chord.flatMap(KeyCombo.init(hotkey:)) == key }.map { "the global shortcut “\($0.title)”" }
    }

    /// For a global hotkey, which can't share its chord with the other one, the app's shortcuts, its menu or the
    /// system. `others` are the other global hotkeys.
    static func holder(
        of chord: KeyboardShortcuts.Shortcut, others: [GlobalHotkey], app: ShortcutSettings, menu: NSMenu?
    ) -> String? {
        let key = KeyCombo(hotkey: chord)
        if let other = others.first(where: { $0.chord == chord }) { return "the global shortcut “\(other.title)”" }
        if let key, let shortcut = Shortcut.allCases.first(where: { app.keys(for: $0).contains(key) }) {
            return "“\(shortcut.title)”"
        }
        // The menu catches up with a changed shortcut only when it next opens, so its items for the app's shortcuts
        // may still show a key they gave up. The settings above already answered for those.
        let mirrored = Set(Shortcut.allCases.flatMap(\.menuTitles))
        if let key, let item = menu.flatMap({ key.menuItem(in: $0, skipping: mirrored) }) { return "the menu item “\(item.title)”" }
        return chord.isTakenBySystem ? "macOS" : nil
    }

    static func refusal(_ key: String, usedBy holder: String) -> String {
        "Default not restored. \(key) is used by \(holder)."
    }
}

extension KeyCombo {
    /// The hotkey's chord as typing it would record it, so hotkeys and the app's keys compare alike, shifted
    /// punctuation included.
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
