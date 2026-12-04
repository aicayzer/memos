import AppKit

@MainActor
protocol Editing: AnyObject {
    var diagnostics: EditorDiagnostics? { get set }
    func diagnosticReport() async throws -> Data
    var caret: CaretState { get }
    var counts: EditorCounts? { get }
    var searchState: EditorSearchState { get }
    var allowsFocus: Bool { get set }
    var documentID: String { get set }

    var onChanged: (String) -> Void { get set }
    var onOpenLink: (URL) -> Void { get set }
    var onCopy: (String) -> Void { get set }
    var onWarning: (String) -> Void { get set }
    var onRefusal: (String) -> Void { get set }
    // Repeats with each key press, so it is not an alert.
    var onEditRefused: (String) -> Void { get set }
    var onDropFiles: ([URL], CGPoint) -> Void { get set }

    var accentOverride: NSColor? { get set }
    var textSize: Double { get set }
    var slashCommands: Bool { get set }
    var preferences: EditorPreferences { get set }
    var keymap: [String: [String]] { get set }

    func load(_ markdown: String)
    func reload(_ markdown: String)
    func format(_ command: FormatCommand, argument: String?)
    func moveBlock(up: Bool)
    func releaseFocus()
    func focus()
    func find(_ text: String, direction: Int)
    func setFindInset(_ height: Double)
    func insertPaths(_ paths: [String], at point: CGPoint)
    func insertImages(_ references: [ImageReference], at point: CGPoint?)
    // Retrieval failures must stop snapshot-dependent actions.
    func snapshot() async throws -> String
    func rebind(to documentID: String) async throws -> String
    func refresh(_ markdown: String, documentID: String, expecting source: String) async throws -> EditorRefresh
    func pasteAsPlainText(_ text: String)
    func table(_ command: String)
    func sortTable(order: String, numeric: Bool)
    func setSourceMode(_ source: Bool)
    func undo()
    func redo()
    func replace(_ search: String, with replacement: String, all: Bool)
    func printDocument() async throws

    var contentView: NSView { get }
}

struct EditorPreferences: Codable, Equatable {
    var pairBrackets = false
    var continueLists = true
    var foldHeadings = false
    var plainTextPaste = false
}

enum EditorRefresh {
    case applied
    case edited(String)
}

extension Editing {
    func find(_ text: String) { find(text, direction: 0) }

    func format(_ command: FormatCommand) {
        format(command, argument: nil)
    }
}

extension NSView {
    func ownsFirstResponder(in keyWindow: NSWindow?) -> Bool {
        guard let keyWindow, window === keyWindow,
              let responder = keyWindow.firstResponder as? NSView else { return false }
        return responder === self || responder.isDescendant(of: self)
    }
}

struct EditorWarning: LocalizedError {
    let message: String
    var errorDescription: String? { message }
}
