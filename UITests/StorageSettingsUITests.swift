import AppKit
import Darwin
import XCTest

/// Draws the Storage tab in each of its states in a real window, from the fixed values the Debug app shows under
/// `MEMOS_STORAGE_PREVIEW`, and keeps a screenshot of each in light and dark. Without a Marfa to reach, the words and
/// layout are what these look at; `StorageSettingsTests` covers what decides the words.
@MainActor
final class StorageSettingsUITests: XCTestCase {
    private struct Scene {
        let preview: String
        let name: String
        /// Opens a menu before the screenshot: which of the tab's menus, and an item it holds.
        var menu: (popup: Int, item: String)?
        var opensMenu: Bool { menu != nil }
    }

    private static let scenes = [
        Scene(preview: "inside", name: "Three choices", menu: (0, "As Markdown files")),
        Scene(preview: "inside", name: "Inside Memos"),
        Scene(preview: "markdown", name: "As Markdown files"),
        Scene(preview: "marfa", name: "In Marfa up to date"),
        Scene(preview: "marfa", name: "Place menu", menu: (1, "Feed")),
        Scene(preview: "tags", name: "Tags"),
        Scene(preview: "offline", name: "In Marfa offline with changes"),
        Scene(preview: "held", name: "In Marfa with held changes"),
        Scene(preview: "restoring", name: "In Marfa getting the library again"),
        Scene(preview: "restoring-offline", name: "In Marfa offline getting the library again"),
        Scene(preview: "signin-again", name: "In Marfa needing a sign-in"),
        Scene(preview: "signin-again-sheet", name: "Sign In Again"),
        Scene(preview: "signin", name: "Sign In"),
        Scene(preview: "move", name: "Move to Marfa"),
        Scene(preview: "moving", name: "Moving to Marfa"),
        Scene(preview: "signout", name: "Sign out"),
        Scene(preview: "signout-unsent", name: "Sign out with unsent changes"),
    ]

    func testStorageStatesInLight() throws { try capture(dark: false) }

    func testStorageStatesInDark() throws { try capture(dark: true) }

    /// The open menu is its own window, so it is only in a screenshot of the screen. This keeps the part over Settings.
    private func croppedScreen(to frame: CGRect) throws -> NSImage {
        let screen = XCUIScreen.main.screenshot().image
        let cgImage = try XCTUnwrap(screen.cgImage(forProposedRect: nil, context: nil, hints: nil))
        let scale = Double(cgImage.width) / Double(try XCTUnwrap(NSScreen.screens.first).frame.width)
        let region = CGRect(x: frame.minX * scale, y: frame.minY * scale, width: frame.width * scale, height: frame.height * scale)
        let cropped = try XCTUnwrap(cgImage.cropping(to: region))
        return NSImage(cgImage: cropped, size: NSSize(width: region.width, height: region.height))
    }

    private func capture(dark: Bool) throws {
        continueAfterFailure = false
        try IsolatedSession.require()
        for scene in Self.scenes {
            let app = XCUIApplication()
            XCTAssertEqual(app.state, .notRunning, "Leave an existing development app untouched.")
            let account = try XCTUnwrap(getpwuid(getuid()))
            let home = URL(fileURLWithPath: String(cString: account.pointee.pw_dir), isDirectory: true)
            let folder = home.appending(path: "Library/Containers/\(IsolatedSession.developmentIdentifier)/Data/tmp/memos-ui-\(UUID().uuidString)",
                                        directoryHint: .isDirectory)
            app.launchEnvironment["MEMOS_STORE"] = folder.appending(path: "store.json").path
            app.launchEnvironment["MEMOS_STORAGE_PREVIEW"] = scene.preview
            app.launchEnvironment["MEMOS_STORAGE_PREVIEW_APPEARANCE"] = dark ? "dark" : "light"
            app.launchArguments = ["-showInDock", "YES", "-menuBarItem", "NO", "-floating", "NO", "-sidePaneAtLaunch", "NO",
                                   "-shortcuts", "invalid"]
            app.launch()
            defer {
                app.terminate()
                try? FileManager.default.removeItem(at: folder)
            }
            app.typeKey(",", modifierFlags: .command)
            let settings = app.windows["com_apple_SwiftUI_Settings_window"]
            XCTAssertTrue(settings.waitForExistence(timeout: 15), app.debugDescription)
            let tab = settings.toolbars.buttons["Storage"]
            XCTAssertTrue(tab.waitForExistence(timeout: 5), settings.debugDescription)
            tab.click()
            XCTAssertTrue(settings.staticTexts["Memo Storage"].waitForExistence(timeout: 5), settings.debugDescription)
            if let menu = scene.menu {
                let popup = settings.popUpButtons.element(boundBy: menu.popup)
                XCTAssertTrue(popup.waitForExistence(timeout: 5), settings.debugDescription)
                popup.click()
                XCTAssertTrue(app.menuItems[menu.item].waitForExistence(timeout: 5), app.debugDescription)
            }
            RunLoop.current.run(until: Date().addingTimeInterval(1.5))
            let image = scene.opensMenu ? try XCTAttachment(image: croppedScreen(to: settings.frame)) : XCTAttachment(screenshot: settings.screenshot())
            image.name = "\(scene.name) \(dark ? "dark" : "light")"
            image.lifetime = .keepAlways
            add(image)
            if scene.opensMenu { app.typeKey(.escape, modifierFlags: []) }
        }
    }
}
