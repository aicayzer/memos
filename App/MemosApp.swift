import SwiftUI

@main
struct MemosApp: App {
    @NSApplicationDelegateAdaptor private var delegate: AppDelegate

    private var model: AppModel { delegate.model }

    // The memo window is the delegate's panel, not a scene; the commands hang off Settings.
    var body: some Scene {
        Settings {
            SettingsView()
                .environment(model)
        }
        .windowResizability(.contentSize)
        .commands { AppCommands(model: model) }

        MenuBarExtra(isInserted: Binding(get: { model.menuBarItem }, set: { model.menuBarItem = $0 })) {
            Button("Open \(Bundle.main.displayName)") { model.showWindow() }
            Button("New Memo") { Task { await model.newMemo() } }
            Divider()
            SettingsLink { Text("Settings…") }
            Divider()
            Button("Quit \(Bundle.main.displayName)") { NSApp.terminate(nil) }
        } label: {
            MenuBarLabel(model: model)
        }
    }
}

extension Bundle {
    var displayName: String {
        object(forInfoDictionaryKey: "CFBundleDisplayName") as? String ?? ""
    }

    var shortVersion: String {
        object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? ""
    }

    var buildNumber: String {
        object(forInfoDictionaryKey: "CFBundleVersion") as? String ?? ""
    }
}

// The image alone: a label with text draws that text in the menu bar too.
private struct MenuBarLabel: View {
    let model: AppModel

    var body: some View {
        model.menuBarIcon.image.accessibilityLabel(Bundle.main.displayName)
    }
}

enum MenuBarIcon: String, CaseIterable, Identifiable {
    case squiggle, scribble, note, compose

    var id: String { rawValue }

    var title: String {
        switch self {
        case .squiggle: "Squiggle"
        case .scribble: "Scribble"
        case .note: "Note"
        case .compose: "Compose"
        }
    }

    // Held to the symbols' size, which the app's asset would otherwise overrun.
    @ViewBuilder var image: some View {
        if let systemImage {
            Image(systemName: systemImage)
        } else {
            Image(Self.asset).renderingMode(.template).resizable().scaledToFit().frame(height: 13)
        }
    }

    var systemImage: String? {
        switch self {
        case .squiggle: nil
        case .scribble: "scribble"
        case .note: "note.text"
        case .compose: "square.and.pencil"
        }
    }

    static let asset = "MenuBarIcon"
}
