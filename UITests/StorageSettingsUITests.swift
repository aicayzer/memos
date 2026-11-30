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
        /// Opens the storage menu before the screenshot.
        var opensMenu = false
    }

    private static let scenes = [
        Scene(preview: "inside", name: "Three choices", opensMenu: true),
        Scene(preview: "inside", name: "Inside Memos"),
        Scene(preview: "markdown", name: "As Markdown files"),
        Scene(preview: "marfa", name: "In Marfa up to date"),
        Scene(preview: "offline", name: "In Marfa offline with changes"),
        Scene(preview: "held", name: "In Marfa with held changes"),
        Scene(preview: "signin", name: "Sign In"),
        Scene(preview: "move", name: "Move to Marfa"),
        Scene(preview: "moving", name: "Moving to Marfa"),
        Scene(preview: "signout", name: "Sign out"),
        Scene(preview: "signout-unsent", name: "Sign out with unsent changes"),
    ]

    func testStorageStatesInLight() throws { try capture(dark: false) }

    func testStorageStatesInDark() throws { try capture(dark: true) }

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
            app.launchArguments = ["-showInDock", "YES", "-menuBarItem", "NO", "-floating", "NO", "-sidePaneAtLaunch", "NO",
                                   "-shortcuts", "invalid"]
                + (dark ? ["-AppleInterfaceStyle", "Dark"] : ["-AppleInterfaceStyle", "Aqua"])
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
            if scene.opensMenu {
                let popup = settings.popUpButtons.firstMatch
                XCTAssertTrue(popup.waitForExistence(timeout: 5), settings.debugDescription)
                popup.click()
                XCTAssertTrue(app.menuItems["As Markdown files"].waitForExistence(timeout: 5), app.debugDescription)
            }
            RunLoop.current.run(until: Date().addingTimeInterval(1.5))
            let shot = scene.opensMenu ? XCUIScreen.main.screenshot() : settings.screenshot()
            let image = XCTAttachment(screenshot: shot)
            image.name = "\(scene.name) \(dark ? "dark" : "light")"
            image.lifetime = .keepAlways
            add(image)
            if scene.opensMenu { app.typeKey(.escape, modifierFlags: []) }
        }
    }
}
