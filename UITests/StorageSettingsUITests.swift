import AppKit
import Darwin
import XCTest

/// Draws the Storage tab in each of its states in a real window, from the fixed values the Debug app shows under
/// `MEMOS_STORAGE_PREVIEW`, and keeps a screenshot of each in light and dark. Without a Marfa to reach, the words and
/// layout are what these look at; `StorageSettingsTests` covers what decides the words.
@MainActor
final class StorageSettingsUITests: XCTestCase {
    private enum Appearance: String {
        case light, dark
    }

    private struct Scene {
        enum Presentation {
            case signIn
            case alert(button: String)
        }

        let preview: String
        let name: String
        var menu: (popup: Int, item: String)?
        var presentation: Presentation?

        static let threeChoices = Scene(preview: "inside", name: "Three choices", menu: (0, "As Markdown files"))
        static let insideMemos = Scene(preview: "inside", name: "Inside Memos")
        static let markdownFiles = Scene(preview: "markdown", name: "As Markdown files")
        static let marfaUpToDate = Scene(preview: "marfa", name: "In Marfa up to date")
        static let placeMenu = Scene(preview: "marfa", name: "Place menu", menu: (1, "Feed"))
        static let tags = Scene(preview: "tags", name: "Tags")
        static let offline = Scene(preview: "offline", name: "In Marfa offline with changes")
        static let heldChanges = Scene(preview: "held", name: "In Marfa with held changes")
        static let restoring = Scene(preview: "restoring", name: "In Marfa getting the library again")
        static let restoringOffline = Scene(preview: "restoring-offline", name: "In Marfa offline getting the library again")
        static let needsSignIn = Scene(preview: "signin-again", name: "In Marfa needing a sign-in")
        static let signInAgainSheet = Scene(preview: "signin-again-sheet", name: "Sign In Again", presentation: .signIn)
        static let signInSheet = Scene(preview: "signin", name: "Sign In", presentation: .signIn)
        static let moveToMarfa = Scene(preview: "move", name: "Move to Marfa", presentation: .alert(button: "Move to Marfa"))
        static let movingToMarfa = Scene(preview: "moving", name: "Moving to Marfa")
        static let signOut = Scene(preview: "signout", name: "Sign out", presentation: .alert(button: "Copy and Sign Out"))
        static let signOutWithUnsentChanges = Scene(preview: "signout-unsent", name: "Sign out with unsent changes", presentation: .alert(button: "Copy and Sign Out"))
    }

    func testThreeChoicesInLight() throws { try capture(.threeChoices, .light) }
    func testThreeChoicesInDark() throws { try capture(.threeChoices, .dark) }

    func testInsideMemosInLight() throws { try capture(.insideMemos, .light) }
    func testInsideMemosInDark() throws { try capture(.insideMemos, .dark) }

    func testMarkdownFilesInLight() throws { try capture(.markdownFiles, .light) }
    func testMarkdownFilesInDark() throws { try capture(.markdownFiles, .dark) }

    func testMarfaUpToDateInLight() throws { try capture(.marfaUpToDate, .light) }
    func testMarfaUpToDateInDark() throws { try capture(.marfaUpToDate, .dark) }

    func testPlaceMenuInLight() throws { try capture(.placeMenu, .light) }
    func testPlaceMenuInDark() throws { try capture(.placeMenu, .dark) }

    func testTagsInLight() throws { try capture(.tags, .light) }
    func testTagsInDark() throws { try capture(.tags, .dark) }

    func testOfflineInLight() throws { try capture(.offline, .light) }
    func testOfflineInDark() throws { try capture(.offline, .dark) }

    func testHeldChangesInLight() throws { try capture(.heldChanges, .light) }
    func testHeldChangesInDark() throws { try capture(.heldChanges, .dark) }

    func testRestoringInLight() throws { try capture(.restoring, .light) }
    func testRestoringInDark() throws { try capture(.restoring, .dark) }

    func testRestoringOfflineInLight() throws { try capture(.restoringOffline, .light) }
    func testRestoringOfflineInDark() throws { try capture(.restoringOffline, .dark) }

    func testNeedsSignInInLight() throws { try capture(.needsSignIn, .light) }
    func testNeedsSignInInDark() throws { try capture(.needsSignIn, .dark) }

    func testSignInAgainSheetInLight() throws { try capture(.signInAgainSheet, .light) }
    func testSignInAgainSheetInDark() throws { try capture(.signInAgainSheet, .dark) }

    func testSignInSheetInLight() throws { try capture(.signInSheet, .light) }
    func testSignInSheetInDark() throws { try capture(.signInSheet, .dark) }

    func testMoveToMarfaInLight() throws { try capture(.moveToMarfa, .light) }
    func testMoveToMarfaInDark() throws { try capture(.moveToMarfa, .dark) }

    func testMovingToMarfaInLight() throws { try capture(.movingToMarfa, .light) }
    func testMovingToMarfaInDark() throws { try capture(.movingToMarfa, .dark) }

    func testSignOutInLight() throws { try capture(.signOut, .light) }
    func testSignOutInDark() throws { try capture(.signOut, .dark) }

    func testSignOutWithUnsentChangesInLight() throws { try capture(.signOutWithUnsentChanges, .light) }
    func testSignOutWithUnsentChangesInDark() throws { try capture(.signOutWithUnsentChanges, .dark) }

    /// The open menu is its own window, so it is only in a screenshot of the screen. This keeps the part over Settings.
    private func croppedScreen(to frame: CGRect) throws -> NSImage {
        let screen = XCUIScreen.main.screenshot().image
        let cgImage = try XCTUnwrap(screen.cgImage(forProposedRect: nil, context: nil, hints: nil))
        let scale = Double(cgImage.width) / Double(try XCTUnwrap(NSScreen.screens.first).frame.width)
        let region = CGRect(x: frame.minX * scale, y: frame.minY * scale, width: frame.width * scale, height: frame.height * scale)
        let cropped = try XCTUnwrap(cgImage.cropping(to: region))
        return NSImage(cgImage: cropped, size: NSSize(width: region.width, height: region.height))
    }

    private func assertNoStore(at folder: URL, file: StaticString = #filePath, line: UInt = #line) {
        var info = stat()
        let result = lstat(folder.path, &info)
        let code = errno
        XCTAssertTrue(result < 0 && code == ENOENT,
                      result == 0 ? "A Storage preview must not create its store folder." : String(cString: strerror(code)),
                      file: file, line: line)
    }

    private func capture(_ scene: Scene, _ appearance: Appearance) throws {
        continueAfterFailure = false
        try IsolatedSession.require()
        XCTAssertEqual(Bundle(for: Self.self).bundleIdentifier, "\(IsolatedSession.developmentIdentifier).uitests")
        let app = XCUIApplication()
        XCTAssertEqual(app.state, .notRunning, "Leave an existing development app untouched.")
        let account = try XCTUnwrap(getpwuid(getuid()))
        let home = URL(fileURLWithPath: String(cString: account.pointee.pw_dir), isDirectory: true)
        let folder = home.appending(path: "Library/Containers/\(IsolatedSession.developmentIdentifier)/Data/tmp/memos-ui-\(UUID().uuidString)",
                                    directoryHint: .isDirectory)
        assertNoStore(at: folder)
        app.launchEnvironment["MEMOS_STORE"] = folder.appending(path: "store.json").path
        app.launchEnvironment["MEMOS_STORAGE_PREVIEW"] = scene.preview
        app.launchEnvironment["MEMOS_STORAGE_PREVIEW_APPEARANCE"] = appearance.rawValue
        app.launchArguments = ["-showInDock", "YES", "-menuBarItem", "NO", "-floating", "NO", "-sidePaneAtLaunch", "NO",
                               "-shortcuts", "invalid"]
        addTeardownBlock { @MainActor in
            app.terminate()
            self.assertNoStore(at: folder)
        }
        app.launch()
        app.typeKey(",", modifierFlags: .command)
        let settings = app.windows["com_apple_SwiftUI_Settings_window"]
        XCTAssertTrue(settings.exists || settings.waitForExistence(timeout: 15), app.debugDescription)
        let tab = settings.toolbars.buttons["Storage"]
        XCTAssertTrue(tab.exists || tab.waitForExistence(timeout: 5), settings.debugDescription)
        tab.click()
        XCTAssertTrue(settings.staticTexts["Memo Storage"].waitForExistence(timeout: 5), settings.debugDescription)
        switch scene.presentation {
        case .signIn:
            let answered = app.descendants(matching: .any).matching(identifier: "Marfa answers at this address").firstMatch
            XCTAssertTrue(answered.waitForExistence(timeout: 5), app.debugDescription)
        case .alert(let button):
            XCTAssertTrue(app.buttons[button].waitForExistence(timeout: 5), app.debugDescription)
        case nil: break
        }

        let image: XCTAttachment
        if let menu = scene.menu {
            let popup = settings.popUpButtons.element(boundBy: menu.popup)
            XCTAssertTrue(popup.exists || popup.waitForExistence(timeout: 5), settings.debugDescription)
            popup.click()
            XCTAssertTrue(app.menuItems[menu.item].waitForExistence(timeout: 5), app.debugDescription)
            image = try XCTAttachment(image: croppedScreen(to: settings.frame))
        } else {
            image = XCTAttachment(screenshot: settings.screenshot())
        }
        image.name = "\(scene.name) \(appearance.rawValue)"
        image.lifetime = .keepAlways
        add(image)
        if scene.menu != nil { app.typeKey(.escape, modifierFlags: []) }
    }
}
