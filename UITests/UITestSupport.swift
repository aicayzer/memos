import AppKit
import XCTest

enum IsolatedSession {
    static let variable = "MEMOS_UI_TESTS"
    static let developmentIdentifier = "com.withmarfa.memos.dev"

    static func require() throws {
        guard ProcessInfo.processInfo.environment[variable] == "1" else {
            throw NSError(domain: "MemosUITests", code: 2, userInfo: [NSLocalizedDescriptionKey:
                "UI tests take over the screen, keyboard and clipboard. Run them only in an isolated session, with TEST_RUNNER_\(variable)=1 in the environment of xcodebuild."])
        }
    }
}

enum GlobalShortcut {
    private static let finder = "com.apple.finder"

    // Resolving Finder's menu bar first makes XCTest snapshot Finder before the key; a CGEvent needs an
    // Accessibility grant the runner lacks.
    @MainActor
    static func pressFromFinder(_ key: String, modifiers: XCUIElement.KeyModifierFlags) throws {
        let app = try XCTUnwrap(NSRunningApplication.runningApplications(withBundleIdentifier: finder).first)
        app.activate()
        let deadline = Date().addingTimeInterval(5)
        while NSWorkspace.shared.frontmostApplication?.bundleIdentifier != finder, Date() < deadline {
            RunLoop.current.run(until: Date().addingTimeInterval(0.05))
        }
        XCTAssertEqual(NSWorkspace.shared.frontmostApplication?.bundleIdentifier, finder, "Finder did not become frontmost.")
        XCUIApplication(bundleIdentifier: finder).typeKey(key, modifierFlags: modifiers)
    }
}
