import AppKit
import Darwin
import XCTest

@MainActor
final class MemosUITests: XCTestCase {
    func testWrappedSelectionAndUnclosedWikiLinkSurviveRelaunch() throws {
        let previousClipboard = captureClipboard()
        defer { restoreClipboard(previousClipboard) }
        let fixture = try launchMemos()
        let app = fixture.app
        let editor = app.webViews.textViews.firstMatch
        waitForEditorInput(app)
        let paragraph = String(repeating: "A wrapped memo keeps its caret and selection beside the text. ", count: 5)
        let brackets = "Unclosed [[ beside [[Valid note|Readable label]] and [a link](https://example.com)."
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(paragraph + "\n\n" + brackets, forType: .string)
        app.typeKey("v", modifierFlags: .command)
        expectText("Unclosed [[ beside [[Valid note|Readable label]]", in: editor)
        app.typeKey(.upArrow, modifierFlags: .command)
        app.typeKey(.rightArrow, modifierFlags: [])
        app.typeKey(.downArrow, modifierFlags: [])
        func record(_ name: String) {
            let image = XCTAttachment(screenshot: app.screenshot())
            image.name = name
            image.lifetime = .keepAlways
            add(image)
        }
        record("Caret on a wrapped memo line")
        app.typeKey(.downArrow, modifierFlags: .shift)
        app.typeKey(.downArrow, modifierFlags: .shift)
        record("Selection across wrapped memo lines")
        NSPasteboard.general.clearContents()
        app.typeKey("c", modifierFlags: .command)
        expectClipboard { $0.count > 20 && paragraph.contains($0) }
        app.typeKey("c", modifierFlags: [.command, .shift])
        expectClipboard { $0.contains(brackets) }
        let saved = try XCTUnwrap(NSPasteboard.general.string(forType: .string))
        app.terminate()
        app.launch()
        XCTAssertTrue(editor.waitForExistence(timeout: 15))
        expectText("Unclosed [[ beside [[Valid note|Readable label]]", in: editor)
        record("Unclosed brackets beside a valid wiki link after relaunch")
        NSPasteboard.general.clearContents()
        app.typeKey("c", modifierFlags: [.command, .shift])
        expectClipboard { $0 == saved }
    }

    func testCompactFindDisclosureNavigationReplacementAndNewMemo() throws {
        let fixture = try launchMemos()
        let app = fixture.app
        let editor = app.webViews.textViews.firstMatch
        waitForEditorInput(app)
        app.typeText("Garden one. Garden two. Garden three.")
        app.typeKey("f", modifierFlags: .command)
        let find = app.textFields["Find"]
        XCTAssertTrue(find.waitForExistence(timeout: 5), app.debugDescription)
        XCTAssertFalse(app.textFields["Replace with"].exists)
        app.typeText("Garden")
        XCTAssertTrue(app.staticTexts["1 of 3 matches"].waitForExistence(timeout: 5), app.debugDescription)
        attach(app, name: "Compact find collapsed")
        app.buttons["Next Match"].click()
        XCTAssertTrue(app.staticTexts["2 of 3 matches"].waitForExistence(timeout: 5), app.debugDescription)
        app.buttons["Previous Match"].click()
        XCTAssertTrue(app.staticTexts["1 of 3 matches"].waitForExistence(timeout: 5), app.debugDescription)
        app.buttons["find.disclosure"].click()
        let replacement = app.textFields["Replace with"]
        XCTAssertTrue(replacement.waitForExistence(timeout: 5), app.debugDescription)
        XCTAssertEqual(find.frame.minX, replacement.frame.minX, accuracy: 1)
        replacement.click()
        app.typeText("Park")
        attach(app, name: "Compact find expanded with aligned fields")
        app.buttons["Replace"].click()
        expectText("Park one", in: editor)
        XCTAssertTrue(app.staticTexts["1 of 2 matches"].waitForExistence(timeout: 5), app.debugDescription)
        app.buttons["Replace All"].click()
        expectText("Park two. Park three.", in: editor)
        app.typeKey("n", modifierFlags: .command)
        XCTAssertTrue(find.waitForNonExistence(timeout: 5), app.debugDescription)
        app.typeText("New memo accepts typing")
        expectText("New memo accepts typing", in: editor)
        attach(app, name: "New memo dismisses search")
    }

    func testFormatShortcutsStayWithNativeFields() throws {
        let fixture = try launchMemos()
        let app = fixture.app
        let editor = app.webViews.textViews.firstMatch
        waitForEditorInput(app)
        let previousClipboard = captureClipboard()
        defer { restoreClipboard(previousClipboard) }
        app.typeText("First block\nMiddle block\nLast block")
        expectText("Last block", in: editor)
        app.typeKey("c", modifierFlags: [.command, .shift])
        expectClipboard { $0.contains("Middle block") }
        let source = try XCTUnwrap(NSPasteboard.general.string(forType: .string))

        func check(_ field: XCUIElement, verifyMenu: Bool = false) {
            XCTAssertTrue(field.waitForExistence(timeout: 5), app.debugDescription)
            field.click()
            app.typeKey(.upArrow, modifierFlags: .option)
            app.typeKey(.downArrow, modifierFlags: .option)
            app.typeKey("e", modifierFlags: .command)
            app.typeText("Field token")
            expectText("Field token", in: field)
            if verifyMenu {
                app.menuBars.menuBarItems["Format"].click()
                for title in ["Heading 1", "Heading 2", "Heading 3", "Paragraph", "Bold", "Italic", "Strikethrough",
                              "Inline Code", "Code Block", "Quote", "Bulleted List", "Numbered List", "Task List", "Move Up", "Move Down"] {
                    XCTAssertFalse(app.menuItems[title].isEnabled, title)
                }
                app.typeKey(.escape, modifierFlags: [])
            }
            app.typeKey("c", modifierFlags: [.command, .shift])
            expectClipboard { $0 == source }
        }

        app.typeKey("f", modifierFlags: .command)
        let find = app.textFields["Find"]
        XCTAssertTrue(find.waitForExistence(timeout: 5), app.debugDescription)
        app.typeText("Middle")
        check(find, verifyMenu: true)
        app.buttons["find.disclosure"].click()
        check(app.textFields["Replace with"])
        app.typeKey("f", modifierFlags: .command)
        editor.click()
        let link = app.buttons["Link"]
        if !link.exists {
            app.menuBars.menuBarItems["View"].click()
            app.menuItems["Formatting Bar"].click()
        }
        XCTAssertTrue(link.waitForExistence(timeout: 5), app.debugDescription)
        link.click()
        check(app.textFields["https://"])
        app.typeKey(.escape, modifierFlags: [])
        editor.click()
        app.typeKey(".", modifierFlags: .command)
        check(app.textFields["Search"])
        attach(app, name: "Native fields retain formatting shortcuts")
    }

    func testInkKitEditingPreferencesAndBlockMovement() throws {
        let fixture = try launchMemos()
        let app = fixture.app
        let editor = app.webViews.textViews.firstMatch
        waitForEditorInput(app)
        let previousClipboard = captureClipboard()
        defer { restoreClipboard(previousClipboard) }

        app.typeText("First block")
        app.typeKey(.return, modifierFlags: [])
        app.typeText("Second block")
        app.typeKey(.upArrow, modifierFlags: .option)
        app.typeKey("c", modifierFlags: [.command, .shift])
        expectClipboard { $0.hasPrefix("Second block\n\nFirst block") }
        app.typeKey(.downArrow, modifierFlags: .option)
        app.typeKey("c", modifierFlags: [.command, .shift])
        expectClipboard { $0.hasPrefix("First block\n\nSecond block") }

        app.menuBars.menuBarItems["Format"].click()
        app.menuItems["Move Up"].click()
        app.typeKey("c", modifierFlags: [.command, .shift])
        expectClipboard { $0.hasPrefix("Second block\n\nFirst block") }
        app.menuBars.menuBarItems["Format"].click()
        app.menuItems["Move Down"].click()
        app.typeKey("c", modifierFlags: [.command, .shift])
        expectClipboard { $0.hasPrefix("First block\n\nSecond block") }

        for key in [XCUIKeyboardKey.return, .tab] {
            app.typeKey("n", modifierFlags: .command)
            app.typeText("| Name | Date |")
            app.typeKey(key, modifierFlags: [])
            app.typeText("Cell")
            app.typeKey("c", modifierFlags: [.command, .shift])
            expectClipboard { $0.contains("| Name | Date |") && $0.contains("---") && $0.contains("Cell") }
        }

        app.typeKey("n", modifierFlags: .command)
        app.typeText("/heading")
        app.typeKey(.return, modifierFlags: [])
        expectText("/heading", in: editor)
        app.typeText("[[No note suggestions]]")
        expectText("[[No note suggestions]]", in: editor)

        app.typeKey("n", modifierFlags: .command)
        app.menuBars.menuBarItems["View"].click()
        app.menuItems["Markdown Source"].click()
        app.typeText("- milk")
        app.typeKey(.return, modifierFlags: [])
        app.typeText("bread (fresh")
        app.typeKey("c", modifierFlags: [.command, .shift])
        expectClipboard { $0.contains("- milk\n- bread (fresh") && !$0.contains("(fresh)") }
        attach(app, name: "InkKit editing preferences")
    }

    func testEditingSettingsReachTheEditor() throws {
        let fixture = try launchMemos(["-continueLists", "NO", "-pairBrackets", "YES", "-plainTextPaste", "YES", "-foldHeadings", "YES"])
        let app = fixture.app
        let editor = app.webViews.textViews.firstMatch
        waitForEditorInput(app)
        let previousClipboard = captureClipboard()
        defer { restoreClipboard(previousClipboard) }
        app.menuBars.menuBarItems["View"].click()
        app.menuItems["Markdown Source"].click()
        app.typeText("- milk")
        app.typeKey(.return, modifierFlags: [])
        app.typeText("bread (fresh")
        app.typeKey("c", modifierFlags: [.command, .shift])
        expectClipboard { $0.contains("- milk\nbread (fresh)") }

        app.typeKey("n", modifierFlags: .command)
        let rich = NSPasteboardItem()
        rich.setString("<b>Bold</b> words", forType: .html)
        rich.setString("Bold words", forType: .string)
        NSPasteboard.general.clearContents()
        NSPasteboard.general.writeObjects([rich])
        app.typeKey("v", modifierFlags: .command)
        expectText("Bold words", in: editor)
        app.typeKey("c", modifierFlags: [.command, .shift])
        expectClipboard { $0.hasPrefix("Bold words") }

        app.typeKey("n", modifierFlags: .command)
        app.typeText("# Groceries\nMilk")
        let fold = app.webViews.buttons.matching(NSPredicate(format: "label BEGINSWITH %@", "Fold section")).firstMatch
        XCTAssertTrue(fold.waitForExistence(timeout: 5), app.debugDescription)
        attach(app, name: "Editing settings")
    }

    func testAFinalSpaceSurvivesTheMemoBeingSaved() throws {
        let fixture = try launchMemos()
        let app = fixture.app
        let editor = app.webViews.textViews.firstMatch
        waitForEditorInput(app)
        let previousClipboard = captureClipboard()
        defer { restoreClipboard(previousClipboard) }
        app.typeText("Milk and ")
        app.typeKey("c", modifierFlags: [.command, .shift])
        expectClipboard { $0 == "Milk and\n" }
        // Past the save and the store watcher, which rereads the memo the app has just written.
        Thread.sleep(forTimeInterval: 3)
        app.typeText("bread")
        app.typeKey("c", modifierFlags: [.command, .shift])
        expectClipboard { $0 == "Milk and bread\n" }
    }

    func testLinkAddressIsPreparedBeforeItIsStored() throws {
        let fixture = try launchMemos()
        let app = fixture.app
        let editor = app.webViews.textViews.firstMatch
        waitForEditorInput(app)
        let previousClipboard = captureClipboard()
        defer { restoreClipboard(previousClipboard) }
        app.typeText("Docs")
        app.typeKey("a", modifierFlags: .command)
        let link = app.buttons["Link"]
        if !link.exists {
            app.menuBars.menuBarItems["View"].click()
            app.menuItems["Formatting Bar"].click()
        }
        XCTAssertTrue(link.waitForExistence(timeout: 5), app.debugDescription)
        link.click()
        XCTAssertTrue(app.textFields["https://"].waitForExistence(timeout: 5), app.debugDescription)
        app.typeText("example.com\n")
        app.typeKey("c", modifierFlags: [.command, .shift])
        expectClipboard { $0.contains("[Docs](https://example.com)") }

        let anchor = app.webViews.links.firstMatch
        XCTAssertTrue(anchor.waitForExistence(timeout: 5), app.debugDescription)
        anchor.rightClick()
        for title in ["Open Link", "Copy Link", "Remove Link"] {
            XCTAssertTrue(app.menuItems[title].waitForExistence(timeout: 5), app.debugDescription)
        }
        app.menuItems["Edit Link…"].click()
        let field = app.sheets.textFields.firstMatch
        XCTAssertTrue(field.waitForExistence(timeout: 5), app.debugDescription)
        field.click()
        app.typeKey("a", modifierFlags: .command)
        app.typeText("example.org")
        app.sheets.buttons["Save"].click()
        app.typeKey("c", modifierFlags: [.command, .shift])
        expectClipboard { $0.contains("[Docs](https://example.org)") }

        anchor.rightClick()
        app.menuItems["Remove Link"].click()
        app.typeKey("c", modifierFlags: [.command, .shift])
        expectClipboard { $0.hasPrefix("Docs") && !$0.contains("](") }
    }

    func testExistingMemoSelectionReadsUntilClickAndNewMemoComposes() throws {
        let fixture = try launchMemos()
        let app = fixture.app
        let editor = app.webViews.textViews.firstMatch
        waitForEditorInput(app)
        let first = "First reading memo"
        app.typeText(first)
        expectText(first, in: editor)
        app.typeKey("n", modifierFlags: .command)
        app.typeText("Second reading memo")
        expectText("Second reading memo", in: editor)
        app.typeKey(".", modifierFlags: .command)
        let row = app.buttons.matching(NSPredicate(format: "label BEGINSWITH %@", first)).firstMatch
        XCTAssertTrue(row.waitForExistence(timeout: 5), app.debugDescription)
        row.click()
        expectText(first, in: editor)
        let before = editor.value as? String
        app.typeKey("q", modifierFlags: [])
        XCTAssertEqual(editor.value as? String, before)
        editor.click()
        app.typeKey(.downArrow, modifierFlags: .command)
        app.typeText(" after click")
        expectText("after click", in: editor)
        row.click()
        let afterClick = editor.value as? String
        app.typeKey("q", modifierFlags: [])
        XCTAssertEqual(editor.value as? String, afterClick)
        app.typeKey("p", modifierFlags: .command)
        let search = app.textFields["Search memos…"]
        XCTAssertTrue(search.waitForExistence(timeout: 5), app.debugDescription)
        app.typeText(first)
        app.typeKey(.return, modifierFlags: [])
        app.typeKey("q", modifierFlags: [])
        XCTAssertEqual(editor.value as? String, afterClick)
        attach(app, name: "Existing memo selections remain in reading")
        app.typeKey("n", modifierFlags: .command)
        app.typeText("New memo composes immediately")
        expectText("New memo composes immediately", in: editor)
    }

    func testEditingSearchSettingsAndDockPreserveMemo() throws {
        let fixture = try launchMemos()
        let app = fixture.app
        let editor = app.webViews.textViews.firstMatch
        waitForEditorInput(app)
        let first = "Disposable first memo \(UUID().uuidString)"
        app.typeText(first)
        expectText(first, in: editor)
        app.typeKey("n", modifierFlags: .command)
        let second = "Disposable second memo"
        app.typeText(second)
        expectText(second, in: editor)
        XCTAssertFalse((editor.value as? String ?? "").contains(first))

        app.typeKey("p", modifierFlags: .command)
        let search = app.textFields["Search memos…"]
        XCTAssertTrue(search.waitForExistence(timeout: 5), app.debugDescription)
        // The overlay must take the first keystroke without an extra click.
        app.typeText(first)
        expectValue(first, in: search)
        app.typeKey(.return, modifierFlags: [])
        expectText(first, in: editor)
        editor.click()
        app.typeKey(.downArrow, modifierFlags: .command)
        app.typeText(" Continued after search.")
        expectText("Continued after search.", in: editor)
        attach(app, name: "Memo edited after search")

        app.typeKey(",", modifierFlags: .command)
        let settings = app.windows["com_apple_SwiftUI_Settings_window"]
        XCTAssertTrue(settings.waitForExistence(timeout: 5), app.debugDescription)
        selectTab("General", in: settings)
        XCTAssertFalse(settings.staticTexts["Version"].exists)
        XCTAssertFalse(settings.switches["recordDiagnosticActivity"].exists)
        XCTAssertFalse(settings.staticTexts["Accent"].exists)
        XCTAssertFalse(settings.buttons["Check for Updates…"].exists)
        XCTAssertFalse(settings.toolbars.buttons["TextPad"].exists)
        attach(app, name: "Memos General settings")
        let dock = settings.switches["showInDock"]
        XCTAssertTrue(dock.waitForExistence(timeout: 5), settings.debugDescription)
        let process = try XCTUnwrap(NSRunningApplication.runningApplications(withBundleIdentifier: fixture.bundleIdentifier).first)
        expectPolicy(.regular, process: process)
        dock.click()
        expectPolicy(.accessory, process: process)
        selectTab("Appearance", in: settings)
        XCTAssertTrue(settings.staticTexts["Opacity"].exists)
        XCTAssertTrue(settings.staticTexts["Accent"].exists)
        attach(app, name: "Memos Appearance settings without Dock icon")
        selectTab("Storage", in: settings)
        XCTAssertTrue(settings.staticTexts["Keep memos"].exists)
        attach(app, name: "Memos Storage settings")
        selectTab("Shortcuts", in: settings)
        XCTAssertFalse(settings.staticTexts["Show or hide TextPad"].exists)
        attach(app, name: "Memos Shortcuts settings")
        selectTab("About", in: settings)
        XCTAssertTrue(settings.staticTexts["Version"].exists)
        XCTAssertTrue(settings.switches["recordDiagnosticActivity"].exists)
        XCTAssertTrue(settings.buttons["copyDiagnosticReport"].exists)
        attach(app, name: "Memos About settings")
        selectTab("General", in: settings)
        dock.click()
        expectPolicy(.regular, process: process)
        settings.buttons["_XCUI:CloseWindow"].click()
        editor.click()
        expectText(first, in: editor)
        expectText("Continued after search.", in: editor)
        app.typeKey(.downArrow, modifierFlags: .command)
        app.typeText(" Continued after Settings.")
        expectText("Continued after Settings.", in: editor)
        app.typeKey("s", modifierFlags: .command)
        attach(app, name: "Memo preserved after Settings and Dock changes")
    }

    func testShortcutPillClearsAndRestoresTheDefault() throws {
        let app = try launchMemos().app
        // The memo window comes forward as its editor loads, which would put it over Settings.
        waitForEditorInput(app)
        app.typeKey(",", modifierFlags: .command)
        let settings = app.windows["com_apple_SwiftUI_Settings_window"]
        XCTAssertTrue(settings.waitForExistence(timeout: 5), app.debugDescription)
        selectTab("Shortcuts", in: settings)
        // The first of the app's own shortcuts, after the two global ones.
        let remove = settings.buttons.matching(identifier: "Remove Shortcut").element(boundBy: 2)
        XCTAssertTrue(remove.waitForExistence(timeout: 5), settings.debugDescription)
        XCTAssertFalse(settings.buttons["Restore Default"].exists)
        let defaultKey = settings.buttons["⌘N"]
        XCTAssertTrue(defaultKey.exists, settings.debugDescription)
        remove.click()
        let restore = settings.buttons["Restore Default"]
        XCTAssertTrue(restore.waitForExistence(timeout: 5), settings.debugDescription)
        XCTAssertFalse(defaultKey.exists, settings.debugDescription)
        attach(app, name: "Cleared shortcut")
        restore.click()
        XCTAssertTrue(defaultKey.waitForExistence(timeout: 5), settings.debugDescription)
        XCTAssertFalse(restore.exists, settings.debugDescription)
        attach(app, name: "Restored shortcut")
    }

    func testMarkdownFolderRowOffersItsActionsFromOneMenu() throws {
        let app = try launchMemos(environment: ["MEMOS_STORAGE_PREVIEW": "markdown"]).app
        app.typeKey(",", modifierFlags: .command)
        let settings = app.windows["com_apple_SwiftUI_Settings_window"]
        XCTAssertTrue(settings.waitForExistence(timeout: 5), app.debugDescription)
        selectTab("Storage", in: settings)
        let actions = settings.descendants(matching: .any).matching(identifier: "folderActions").firstMatch
        XCTAssertTrue(actions.waitForExistence(timeout: 5), settings.debugDescription)
        XCTAssertFalse(settings.staticTexts["Recovery"].exists)
        actions.click()
        for item in ["Show in Finder", "Change Folder…", "Use Existing Folder…", "Show Previous Storage"] {
            XCTAssertTrue(app.menuItems[item].waitForExistence(timeout: 5), app.debugDescription)
        }
        attach(app, name: "Markdown folder menu")
        app.typeKey(.escape, modifierFlags: [])
    }

    func testBlankParagraphsSurviveMemoSwitchAndRelaunch() throws {
        let previousClipboard = captureClipboard()
        defer { restoreClipboard(previousClipboard) }
        let fixture = try launchMemos()
        let app = fixture.app
        let editor = app.webViews.textViews.firstMatch
        let firstGeneration = waitForEditorInput(app)
        app.typeText("Spacing example")
        app.typeKey(.return, modifierFlags: [])
        app.typeKey(.return, modifierFlags: [])
        app.typeText("First section")
        app.typeKey(.return, modifierFlags: [])
        app.typeKey(.return, modifierFlags: [])
        app.typeKey(.return, modifierFlags: [])
        app.typeText("Last paragraph")
        expectText("Last paragraph", in: editor)
        let before = try XCTUnwrap(editor.value as? String)
        attach(app, name: "Authored paragraph spacing")
        NSPasteboard.general.clearContents()
        app.typeKey("c", modifierFlags: [.command, .shift])
        expectClipboard { $0.contains("<br />") && $0.contains("Last paragraph") }
        let sourceBefore = try XCTUnwrap(NSPasteboard.general.string(forType: .string))
        app.typeKey("n", modifierFlags: .command)
        waitForEditorInput(app, after: firstGeneration)
        app.typeText("Other disposable memo")
        expectText("Other disposable memo", in: editor)
        app.typeKey("p", modifierFlags: .command)
        let search = app.textFields["Search memos…"]
        XCTAssertTrue(search.waitForExistence(timeout: 5))
        app.typeText("Spacing example")
        app.typeKey(.return, modifierFlags: [])
        expectValue(before, in: editor)
        attach(app, name: "Paragraph spacing after switching back")
        app.terminate()
        app.launch()
        XCTAssertTrue(editor.waitForExistence(timeout: 15))
        expectValue(before, in: editor)
        attach(app, name: "Paragraph spacing after relaunch")
        // Read persisted source through the app, without crossing its protected container.
        NSPasteboard.general.clearContents()
        app.typeKey("c", modifierFlags: [.command, .shift])
        expectClipboard { $0 == sourceBefore }
    }

    func testDevelopmentGlobalShortcutsWorkFromAnotherApp() throws {
        let fixture = try launchMemos()
        let app = fixture.app
        let editor = app.webViews.textViews.firstMatch
        waitForEditorInput(app)
        app.typeText("Disposable global shortcut memo")
        expectText("Disposable global shortcut memo", in: editor)
        let modifiers: XCUIElement.KeyModifierFlags = [.control, .option, .command]
        // The shortcuts are Control-Option-Command-B (toggle) and -M (new memo), as launchMemos registers them.
        try GlobalShortcut.pressFromFinder("b", modifiers: modifiers)
        let visible = XCTNSPredicateExpectation(predicate: NSPredicate(format: "exists == true AND hittable == true"), object: editor)
        XCTAssertEqual(XCTWaiter.wait(for: [visible], timeout: 5), .completed)
        expectText("Disposable global shortcut memo", in: editor)
        try GlobalShortcut.pressFromFinder("b", modifiers: modifiers)
        let hidden = XCTNSPredicateExpectation(predicate: NSPredicate(format: "exists == false OR hittable == false"), object: editor)
        XCTAssertEqual(XCTWaiter.wait(for: [hidden], timeout: 5), .completed)
        try GlobalShortcut.pressFromFinder("m", modifiers: modifiers)
        let empty = XCTNSPredicateExpectation(predicate: NSPredicate(format: "value MATCHES %@", "\\s*"), object: editor)
        XCTAssertEqual(XCTWaiter.wait(for: [empty], timeout: 5), .completed, editor.debugDescription)
        attach(app, name: "Memos development global shortcuts")
    }

    func testTableAndLiteralPasteSurviveSwitchAndRelaunch() throws {
        let fixture = try launchMemos()
        let app = fixture.app
        let editor = app.webViews.textViews.firstMatch
        waitForEditorInput(app)
        let previousClipboard = captureClipboard()
        defer { restoreClipboard(previousClipboard) }
        let pasteboard = NSPasteboard.general
        pasteboard.clearContents()
        pasteboard.setString("Name\tValue\nAlice\t42", forType: .string)
        pasteboard.setString("<table><tr><th>Name</th><th>Value</th></tr><tr><td>Alice</td><td>42</td></tr></table>", forType: .html)
        app.typeKey("v", modifierFlags: .command)
        expectText("Alice", in: editor)
        app.typeKey("c", modifierFlags: [.command, .shift])
        expectClipboard { $0.contains("| Alice") && $0.contains("42") }
        app.typeKey("n", modifierFlags: .command)
        pasteboard.clearContents()
        pasteboard.setString("Literal fixture\n**literal**\nLast line", forType: .string)
        app.typeKey("v", modifierFlags: [.command, .option, .shift])
        expectText("**literal**", in: editor)
        expectText("Last line", in: editor)
        app.typeKey("c", modifierFlags: [.command, .shift])
        expectClipboard { $0.contains("\\*\\*literal\\*\\*") && $0.contains("Last line") }
        let before = try XCTUnwrap(editor.value as? String)
        app.typeKey("n", modifierFlags: .command)
        app.typeText("Another fixture")
        app.typeKey("p", modifierFlags: .command)
        let search = app.textFields["Search memos…"]
        XCTAssertTrue(search.waitForExistence(timeout: 5))
        app.typeText("Literal fixture")
        app.typeKey(.return, modifierFlags: [])
        expectValue(before, in: editor)
        app.terminate()
        app.launch()
        XCTAssertTrue(editor.waitForExistence(timeout: 15))
        expectValue(before, in: editor)
    }

    func testMixedImagePasteRetainsHeadingAndExportsPortableAttachments() throws {
        let fixture = try launchMemos()
        let app = fixture.app
        let editor = app.webViews.textViews.firstMatch
        waitForEditorInput(app)
        let previousClipboard = captureClipboard()
        defer { restoreClipboard(previousClipboard) }
        let bitmap = try XCTUnwrap(NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: 1, pixelsHigh: 1, bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0))
        bitmap.setColor(.blue, atX: 0, y: 0)
        let image = try XCTUnwrap(bitmap.representation(using: .png, properties: [:]))
        let pasteboard = NSPasteboard.general
        pasteboard.clearContents()
        pasteboard.setString("Before Photo After", forType: .string)
        pasteboard.setString("<h2>Before</h2><p><img src='data:image/png;base64,\(image.base64EncodedString())' alt='Photo'></p><p>After</p>", forType: .html)
        let input = NSMutableAttributedString(string: "Before\n\u{FFFC}\nAfter")
        let wrapper = FileWrapper(regularFileWithContents: image)
        wrapper.preferredFilename = "fixture.png"
        let attachment = NSTextAttachment(fileWrapper: wrapper)
        input.replaceCharacters(in: NSRange(location: 7, length: 1), with: NSAttributedString(attachment: attachment))
        pasteboard.setData(try input.data(from: NSRange(location: 0, length: input.length), documentAttributes: [.documentType: NSAttributedString.DocumentType.rtfd]), forType: .rtfd)
        app.typeKey("v", modifierFlags: .command)
        expectText("After", in: editor)
        app.typeKey("c", modifierFlags: [.command, .shift])
        expectClipboard { $0.contains("## Before") && $0.contains("![Photo](images/") && $0.contains("After") }
        app.typeKey("a", modifierFlags: .command)
        app.typeKey("c", modifierFlags: .command)
        let exported = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in pasteboard.data(forType: .rtfd) != nil }, object: nil)
        XCTAssertEqual(XCTWaiter.wait(for: [exported], timeout: 10), .completed)
        let html = try XCTUnwrap(pasteboard.string(forType: .html))
        XCTAssertTrue(html.contains("data:image/png;base64,"))
        XCTAssertFalse(html.contains("memo-image:"))
        let rich = try NSAttributedString(data: XCTUnwrap(pasteboard.data(forType: .rtfd)), options: [.documentType: NSAttributedString.DocumentType.rtfd], documentAttributes: nil)
        XCTAssertTrue(rich.string.contains("Before"))
        XCTAssertTrue(rich.string.contains("After"))
        var attachments = 0
        rich.enumerateAttribute(.attachment, in: NSRange(location: 0, length: rich.length)) { value, _, _ in
            if value is NSTextAttachment { attachments += 1 }
        }
        XCTAssertEqual(attachments, 1)
    }

    func testNewMemoAcceptsImmediateTyping() throws {
        let fixture = try launchMemos()
        let app = fixture.app
        let editor = app.webViews.textViews.firstMatch
        XCTAssertTrue(editor.waitForExistence(timeout: 15))
        app.typeText("Spacing example")
        app.typeKey(.return, modifierFlags: [])
        app.typeKey(.return, modifierFlags: [])
        app.typeText("First section")
        app.typeKey(.return, modifierFlags: [])
        app.typeKey(.return, modifierFlags: [])
        app.typeKey(.return, modifierFlags: [])
        app.typeText("Last paragraph")
        expectText("Last paragraph", in: editor)
        for index in 0..<5 {
            app.typeKey("n", modifierFlags: .command)
            let text = "Other disposable memo \(index) \(UUID().uuidString)"
            app.typeText(text)
            expectText(text, in: editor)
        }
    }

    private func expectClipboard(_ matches: @escaping (String) -> Bool) {
        let expectation = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in
            matches(NSPasteboard.general.string(forType: .string) ?? "")
        }, object: nil)
        XCTAssertEqual(XCTWaiter.wait(for: [expectation], timeout: 10), .completed,
                       "Clipboard: \(NSPasteboard.general.string(forType: .string)?.debugDescription ?? "none")")
    }

    private func captureClipboard() -> [NSPasteboardItem] {
        (NSPasteboard.general.pasteboardItems ?? []).map { original in
            let item = NSPasteboardItem()
            for type in original.types {
                if let data = original.data(forType: type) { item.setData(data, forType: type) }
            }
            return item
        }
    }

    private func restoreClipboard(_ items: [NSPasteboardItem]) {
        NSPasteboard.general.clearContents()
        if !items.isEmpty { NSPasteboard.general.writeObjects(items) }
    }

    private struct Fixture {
        let app: XCUIApplication
        let folder: URL
        let bundleIdentifier: String
    }

    private func launchMemos(_ settings: [String] = [], environment: [String: String] = [:]) throws -> Fixture {
        continueAfterFailure = false
        try IsolatedSession.require()
        let testBundleID = try XCTUnwrap(Bundle(for: Self.self).bundleIdentifier)
        guard testBundleID.hasSuffix(".uitests") else {
            throw NSError(domain: "MemosUITests", code: 1,
                          userInfo: [NSLocalizedDescriptionKey: "Unexpected UI test bundle identifier: \(testBundleID)"])
        }
        let bundleIdentifier = String(testBundleID.dropLast(".uitests".count))
        guard bundleIdentifier == IsolatedSession.developmentIdentifier else {
            throw NSError(domain: "MemosUITests", code: 3, userInfo: [NSLocalizedDescriptionKey:
                "UI tests must run the Debug app \(IsolatedSession.developmentIdentifier), not \(bundleIdentifier). Use the Debug configuration."])
        }
        let app = XCUIApplication()
        XCTAssertEqual(app.state, .notRunning, "Leave an existing development app untouched.")
        let account = try XCTUnwrap(getpwuid(getuid()))
        let home = URL(fileURLWithPath: String(cString: account.pointee.pw_dir), isDirectory: true)
        let folder = home
            .appending(path: "Library/Containers/\(bundleIdentifier)/Data/tmp/memos-ui-\(UUID().uuidString)", directoryHint: .isDirectory)
        let store = folder.appending(path: "store.json")
        XCTAssertFalse(FileManager.default.fileExists(atPath: folder.path), "The test store must start empty.")
        app.launchEnvironment["MEMOS_STORE"] = store.path
        app.launchEnvironment.merge(environment) { $1 }
        app.launchArguments = ["-showInDock", "YES", "-menuBarItem", "NO", "-floating", "NO",
                               "-sidePaneAtLaunch", "NO", "-shortcuts", "invalid",
                               "-KeyboardShortcuts_toggleWindow", #""{\"carbonKeyCode\":11,\"carbonModifiers\":6400}""#,
                               "-KeyboardShortcuts_newMemo", #""{\"carbonKeyCode\":46,\"carbonModifiers\":6400}""#] + settings
        let fixture = Fixture(app: app, folder: folder, bundleIdentifier: bundleIdentifier)
        addTeardownBlock { @MainActor in self.finish(fixture) }
        app.launch()
        let running = NSRunningApplication.runningApplications(withBundleIdentifier: IsolatedSession.developmentIdentifier)
        XCTAssertEqual(running.count, 1, "The app under test is not the development build.")
        return fixture
    }

    private func finish(_ fixture: Fixture) {
        attach(fixture.app, name: "Final Memos accessibility state")
        fixture.app.terminate()
    }

    private func selectTab(_ title: String, in settings: XCUIElement) {
        let tab = settings.toolbars.buttons[title]
        XCTAssertTrue(tab.waitForExistence(timeout: 5), settings.debugDescription)
        tab.click()
    }

    /// Waits until the editor has loaded its memo and holds keyboard focus, which the app reports through the editor
    /// view's accessibility identifier, and returns that document's generation. Typing earlier loses keys on a slow
    /// runner. Pass the previous generation to wait for the next memo instead of the one already on screen.
    /// A timeout is reported at the calling line and names the identifier last seen and the app's state, which tell
    /// an editor that never took focus (`editor.loading`) from an app or a runner that stopped answering.
    @discardableResult
    private func waitForEditorInput(_ app: XCUIApplication, after previous: Int = 0,
                                    file: StaticString = #filePath, line: UInt = #line) -> Int {
        let prefix = "editor.ready."
        let host = app.groups.matching(NSPredicate(format: "identifier BEGINSWITH 'editor.'")).firstMatch
        var lastIdentifier = "none read"
        func generation() -> Int? {
            let identifier = host.identifier
            lastIdentifier = identifier
            return identifier.hasPrefix(prefix) ? Int(identifier.dropFirst(prefix.count)) : nil
        }
        let ready = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in (generation() ?? 0) > previous }, object: nil)
        let result = XCTWaiter.wait(for: [ready], timeout: 15)
        XCTAssertEqual(result, .completed, """
            The editor never accepted input within 15 seconds (waiting for a generation after \(previous)). \
            Last identifier seen: \(lastIdentifier). App state: \(app.state.rawValue) (4 is running in the foreground).
            \(app.debugDescription)
            """, file: file, line: line)
        return generation() ?? 0
    }

    private func expectText(_ text: String, in editor: XCUIElement) {
        let expectation = XCTNSPredicateExpectation(predicate: NSPredicate(format: "value CONTAINS %@", text), object: editor)
        XCTAssertEqual(XCTWaiter.wait(for: [expectation], timeout: 5), .completed, editor.debugDescription)
    }

    private func expectValue(_ value: String, in element: XCUIElement) {
        let expectation = XCTNSPredicateExpectation(predicate: NSPredicate(format: "value == %@", value), object: element)
        XCTAssertEqual(XCTWaiter.wait(for: [expectation], timeout: 5), .completed, element.debugDescription)
    }

    private func expectPolicy(_ policy: NSApplication.ActivationPolicy, process: NSRunningApplication) {
        let expectation = XCTNSPredicateExpectation(predicate: NSPredicate(format: "activationPolicy == %d", policy.rawValue), object: process)
        XCTAssertEqual(XCTWaiter.wait(for: [expectation], timeout: 5), .completed)
    }

    private func attach(_ app: XCUIApplication, name: String) {
        let hierarchy = XCTAttachment(string: app.debugDescription)
        hierarchy.name = name
        hierarchy.lifetime = .deleteOnSuccess
        add(hierarchy)
        let image = XCTAttachment(screenshot: app.screenshot())
        image.name = name
        image.lifetime = .deleteOnSuccess
        add(image)
    }
}
