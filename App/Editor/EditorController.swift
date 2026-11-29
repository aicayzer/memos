import AppKit
import Observation
import OSLog
import WebKit

private let log = Logger(subsystem: Bundle.main.bundleIdentifier!, category: "editor")
private let retryableSnapshotCodes: Set<String> = ["not-ready", "stale-document", "composition", "operation-pending", "preservation"]

/// The memo's text size, in points. The stylesheet's own default is Medium's.
enum TextSize: Double, CaseIterable, Identifiable {
    case small = 13, medium = 15, large = 17

    var id: Double { rawValue }
    var points: Double { rawValue }

    var title: String {
        switch self {
        case .small: "Small"
        case .medium: "Medium"
        case .large: "Large"
        }
    }

    /// The nearest size to a stored one, which may come from another version or an edited preference.
    init(nearest points: Double) {
        self = Self.allCases.min { abs($0.rawValue - points) < abs($1.rawValue - points) } ?? .medium
    }
}

@MainActor
@Observable
final class EditorController: NSObject, Editing {
    var diagnostics: EditorDiagnostics? {
        didSet {
            guard pageReady else { return }
            call("setDiagnosticsEnabled", diagnostics?.enabled == true ? "true" : "false")
        }
    }
    @ObservationIgnored private var incidentCapture: Task<Void, Never>?
    private(set) var caret = CaretState()
    private(set) var counts: EditorCounts?
    private(set) var searchState = EditorSearchState()
    @ObservationIgnored private var searchQuery = ""
    @ObservationIgnored private var findInset = 0.0
    private(set) var isReady = false
    /// True once the current document is loaded and the page holds keyboard focus, so typed keys reach the text.
    @ObservationIgnored private var acceptsInput = false {
        didSet { publishInputReadiness() }
    }
    var allowsFocus = true
    var documentID = ""

    var onChanged: (String) -> Void = { _ in }
    var onOpenLink: (URL) -> Void = { _ in }
    var onCopy: (String) -> Void = { _ in }
    var onWarning: (String) -> Void = { _ in }
    var onRefusal: (String) -> Void = { _ in }
    var onEditRefused: (String) -> Void = { _ in }
    var onDropFiles: ([URL], CGPoint) -> Void = { _, _ in }
    var accentOverride: NSColor? {
        didSet { applyAccent() }
    }
    var textSize = TextSize.medium.points {
        didSet { applyTextSize() }
    }
    var slashCommands = false {
        didSet { applySlashCommands() }
    }
    var preferences = EditorPreferences() {
        didSet { if preferences != oldValue { applyPreferences() } }
    }
    /// The editor's key bindings, by shortcut name; the app owns them, since Settings edits them.
    var keymap: [String: [String]] = [:] {
        didSet { applyKeymap() }
    }

    @ObservationIgnored let webView: EditorWebView
    var contentView: NSView { webView }

    @ObservationIgnored private var pendingMarkdown: String?
    @ObservationIgnored private var wantsFocus = false
    @ObservationIgnored private let pendingFocusInput = PendingInputResponder()
    @ObservationIgnored private var generation = 0
    @ObservationIgnored private var refreshPreviousGeneration: Int?
    @ObservationIgnored private var refreshCounts: [Int: (documentID: String, value: EditorCounts)] = [:]
    @ObservationIgnored private var refreshChanges: [(text: String, generation: Int, sequence: Int)] = []
    @ObservationIgnored private var lastChangeSequence = 0
    @ObservationIgnored private var loadTask: Task<Void, any Error>?
    @ObservationIgnored private var failure: (any Error)?
    @ObservationIgnored private var pageReady = false
    @ObservationIgnored private var editorURL: URL?
    @ObservationIgnored private var appearanceObservation: NSKeyValueObservation?
    @ObservationIgnored private var imageHandler: ImageSchemeHandler?

    @ObservationIgnored private var printRenderer: MemoPrintRenderer?

    @ObservationIgnored private let images: any ImageStore

    init(images: any ImageStore) {
        self.images = images
        let configuration = WKWebViewConfiguration()
        configuration.preferences.isElementFullscreenEnabled = false
        let handler = ImageSchemeHandler(images: images)
        configuration.setURLSchemeHandler(handler, forURLScheme: ImageSchemeHandler.scheme)
        imageHandler = handler
        webView = EditorWebView(frame: .zero, configuration: configuration)
        super.init()
        webView.onInputActivity = { [weak self] in
            guard let self else { return }
            self.diagnostics?.record(.input, generation: self.generation)
        }
        webView.onFocusActivity = { [weak self] focused in
            guard let self else { return }
            self.diagnostics?.record(focused ? .focus : .blur, generation: self.generation)
            if !focused { self.acceptsInput = false }
        }
        webView.onPaste = { [weak self] in self?.pasteCapturedClipboard(requiringFocus: true) ?? false }
        webView.onDropFiles = { [weak self] urls, point in self?.onDropFiles(urls, point) }
        #if DEBUG
        webView.isInspectable = true
        #endif
        // The content controller retains its handlers, so a proxy keeps the cycle out.
        configuration.userContentController.add(MessageProxy(target: self), name: "host")
        configuration.userContentController.addUserScript(WKUserScript(
            source: """
            window.addEventListener('error', () => {
              webkit.messageHandlers.host.postMessage({ type: 'error', classification: 'script-error' })
            })
            window.addEventListener('unhandledrejection', () => {
              webkit.messageHandlers.host.postMessage({ type: 'error', classification: 'unhandled-rejection' })
            })
            """,
            injectionTime: .atDocumentStart, forMainFrameOnly: true
        ))
        webView.navigationDelegate = self
        webView.allowsMagnification = false
        webView.allowsBackForwardNavigationGestures = false
        // Lets the window's own background show through the page.
        webView.setValue(false, forKey: "drawsBackground")

        appearanceObservation = NSApplication.shared.observe(\.effectiveAppearance) { [weak self] _, _ in
            MainActor.assumeIsolated { self?.applyAccent() }
        }
        NotificationCenter.default.addObserver(
            self, selector: #selector(systemColorsDidChange), name: NSColor.systemColorsDidChangeNotification, object: nil
        )

        guard let url = Bundle.main.url(forResource: "index", withExtension: "html", subdirectory: "Editor") else {
            preconditionFailure("Editor/index.html missing from the bundle")
        }
        editorURL = url
        log.info("loading editor")
        webView.loadFileURL(url, allowingReadAccessTo: url.deletingLastPathComponent())
    }

    func load(_ markdown: String) { replace(markdown, keepingCaret: false) }

    func reload(_ markdown: String) { replace(markdown, keepingCaret: true) }

    private func replace(_ markdown: String, keepingCaret: Bool) {
        if !keepingCaret { wantsFocus = false; pendingFocusInput.discardEvents() }
        refreshPreviousGeneration = nil
        refreshChanges.removeAll()
        refreshCounts.removeAll()
        generation += 1
        diagnostics?.record(.loaded, operation: keepingCaret ? .reload : .load, generation: generation)
        pendingMarkdown = markdown
        isReady = false
        acceptsInput = false
        caret = CaretState()
        counts = nil
        searchState = EditorSearchState()
        if !keepingCaret { searchQuery = "" }
        guard pageReady else { return }
        applyDocument(markdown, keepingCaret: keepingCaret)
    }

    private func applyDocument(_ markdown: String, keepingCaret: Bool) {
        pendingMarkdown = nil
        let expectedGeneration = generation
        let expectedDocumentID = documentID
        let method = keepingCaret ? "reload" : "load"
        loadTask = Task { @MainActor [weak self] in
            guard let self else { throw MemoEditorError.unavailable }
            do {
                guard self.generation == expectedGeneration, self.documentID == expectedDocumentID else { throw MemoEditorError.documentChanged }
                _ = try await self.webView.evaluateJavaScript("window.editor.\(method)(\(json(markdown)), \(expectedGeneration), \(json(expectedDocumentID)))")
                guard self.generation == expectedGeneration, self.documentID == expectedDocumentID else { throw MemoEditorError.documentChanged }
                self.failure = nil
                self.isReady = true
                self.setFindInset(self.findInset)
                if keepingCaret, self.webView.ownsFirstResponder(in: self.webView.window) { self.acceptsInput = true }
                if self.wantsFocus {
                    if self.webView.window?.firstResponder === self.pendingFocusInput { self.focus() }
                    else { self.wantsFocus = false; self.pendingFocusInput.discardEvents() }
                }
            } catch {
                if self.generation == expectedGeneration, self.documentID == expectedDocumentID { self.failure = error }
                throw error
            }
        }
    }

    func format(_ command: FormatCommand, argument: String?) {
        guard caret.formats[command.rawValue] == true else { return }
        guardedCall("format", json(command.rawValue), argument.map { json($0) } ?? "null", String(generation))
    }

    func moveBlock(up: Bool) {
        guard caret.commands[up ? "moveBlockUp" : "moveBlockDown"] == true else { return }
        guardedCall("moveBlock", json(up ? "up" : "down"), String(generation), requiringFocus: true)
    }

    func releaseFocus() {
        diagnostics?.record(.blur, operation: .blur, generation: generation)
        wantsFocus = false
        acceptsInput = false
        pendingFocusInput.discardEvents()
        if pageReady { call("blur", String(generation)) }
        guard let window = webView.window, let responder = window.firstResponder as? NSView,
              responder === webView || responder.isDescendant(of: webView) else { return }
        window.makeFirstResponder(nil)
    }

    func focus() {
        diagnostics?.record(.focus, operation: .focus, generation: generation)
        guard allowsFocus, let window = webView.window, window.isKeyWindow else {
            wantsFocus = false
            pendingFocusInput.discardEvents()
            return
        }
        guard isReady else {
            wantsFocus = true
            window.makeFirstResponder(pendingFocusInput)
            return
        }
        wantsFocus = false
        let buffering = window.firstResponder === pendingFocusInput
        if !buffering { window.makeFirstResponder(webView) }
        call("focus", String(generation)) { [weak self, weak window] in
            guard let self, let window, self.allowsFocus, window.isKeyWindow,
                  window.firstResponder === self.pendingFocusInput || self.webView.ownsFirstResponder(in: window) else { return }
            window.makeFirstResponder(self.webView)
            for event in self.pendingFocusInput.takeEvents() { window.sendEvent(event) }
            self.acceptsInput = true
        }
    }

    /// The identifier tells UI tests when typing is safe; it is invisible, and the generation lets a test tell a
    /// new memo's readiness from the previous memo's.
    private func publishInputReadiness() {
        webView.setAccessibilityIdentifier(acceptsInput ? "editor.ready.\(generation)" : "editor.loading")
    }

    func find(_ text: String, direction: Int) {
        searchQuery = text
        if searchState.query != text { searchState = EditorSearchState(query: text) }
        guardedCall("find", json(text), String(generation), String(direction))
    }

    func setFindInset(_ height: Double) {
        findInset = height
        guardedCall("setFindInset", String(height), String(generation))
    }
    func setSourceMode(_ source: Bool) { guardedCall("setEditingMode", json(source ? "source" : "formatted"), String(generation)) }
    func undo() { guardedCall("undo", String(generation)) }
    func redo() { guardedCall("redo", String(generation)) }
    func replace(_ search: String, with replacement: String, all: Bool) {
        guardedCall(all ? "replaceAll" : "replace", json(search), json(replacement), String(generation))
    }

    private func guardedCall(_ function: String, _ arguments: String..., requiringFocus: Bool = false, notAppliedWarning: String? = nil) {
        guard isReady else { return }
        let expectedGeneration = generation
        let expectedDocumentID = documentID
        diagnostics?.record(.command, operation: EditorDiagnostics.Operation(rawValue: function), generation: generation)
        let expectedWindow = NSApp.keyWindow
        let expectedResponder = expectedWindow?.firstResponder
        Task { @MainActor [weak self, weak expectedWindow, weak expectedResponder] in
            guard let self else { return }
            do {
                guard expectedGeneration == generation, expectedDocumentID == documentID, isReady else { return }
                if requiringFocus {
                    guard let expectedWindow, let expectedResponder,
                          expectedWindow === NSApp.keyWindow, expectedWindow.firstResponder === expectedResponder,
                          webView.ownsFirstResponder(in: expectedWindow) else { return }
                }
                let result = try await webView.evaluateJavaScript("window.editor.\(function)(\(arguments.joined(separator: ", ")))")
                guard expectedGeneration == generation, expectedDocumentID == documentID else { return }
                if let rejection = result as? [String: Any], let incident = EditorIncident(rejection, codeKey: "commandError") {
                    handleRefusal(incident)
                } else if let notAppliedWarning, result as? Bool == false {
                    onWarning(notAppliedWarning)
                }
            } catch {
                guard expectedGeneration == generation, expectedDocumentID == documentID else { return }
                handleRefusal(EditorIncident(code: "script", generation: expectedGeneration))
            }
        }
    }

    func printDocument() async throws {
        guard printRenderer == nil else { return }
        let renderer = MemoPrintRenderer()
        printRenderer = renderer
        defer { printRenderer = nil }
        let expectedGeneration = generation
        let expectedDocumentID = documentID
        _ = try await snapshot()
        let result = try await webView.callAsyncJavaScript("return await window.editor.printable(expected)", arguments: ["expected": expectedGeneration], in: nil, contentWorld: .page)
        guard expectedGeneration == generation, expectedDocumentID == documentID else { throw MemoEditorError.documentChanged }
        guard let output = result as? [String: Any] else { throw MemoEditorError.invalidResponse }
        if let message = output["message"] as? String { throw MemoEditorError.script(message) }
        guard output["generation"] as? Int == expectedGeneration, output["documentId"] as? String == expectedDocumentID,
              let revision = output["revision"] as? Int, let html = output["html"] as? String else { throw MemoEditorError.invalidResponse }
        try await renderer.load(html)
        let current = try await webView.evaluateJavaScript("window.editor.snapshot(\(expectedGeneration))") as? [String: Any]
        guard current?["revision"] as? Int == revision,
              current?["documentId"] as? String == expectedDocumentID else { throw MemoEditorError.documentChanged }
        guard expectedGeneration == generation, expectedDocumentID == documentID,
              let window = webView.window else { throw MemoEditorError.documentChanged }
        if let warnings = output["warnings"] as? [[String: Any]], !warnings.isEmpty {
            onWarning(warnings.compactMap { $0["message"] as? String }.joined(separator: "\n"))
        }
        _ = await renderer.printDocument(in: window)
    }

    /// Inserts the paths as lines at a point in the view, and takes the keyboard, as typing there would.
    func insertPaths(_ paths: [String], at point: CGPoint) {
        webView.window?.makeFirstResponder(webView)
        guardedCall("insertPaths", json(paths), String(Double(point.x)), String(Double(point.y)), String(generation))
    }

    /// Inserts the images at a point in the view, or where the caret is when a paste brought them.
    func insertImages(_ references: [ImageReference], at point: CGPoint?) {
        webView.window?.makeFirstResponder(webView)
        let payload = references.map { ["reference": $0.path, "alt": $0.alt] }
        guardedCall("insertImages", json(payload), point.map { String(Double($0.x)) } ?? "null", point.map { String(Double($0.y)) } ?? "null", String(generation))
    }

    func table(_ command: String) {
        guard isReady else { return }
        guardedCall("table", json(command), "null", String(generation))
    }

    func sortTable(order: String, numeric: Bool) {
        guard caret.tables["sortRows"] == true else { return }
        // InkKit leaves the table alone and answers false when a number sort meets a value that is not a number.
        guardedCall(
            "table", json("sortRows"), json(["order": order, "comparison": numeric ? "number" : "text"]), String(generation),
            notAppliedWarning: numeric ? "Couldn’t sort by number. Every value in that column needs to be a number." : nil
        )
    }

    func pasteAsPlainText(_ text: String) {
        guardedCall("pasteAsPlainText", json(text), String(generation), requiringFocus: true)
    }

    func snapshot() async throws -> String {
        diagnostics?.record(.snapshot, operation: .snapshot, generation: generation)
        let expectedGeneration = generation
        let deadline = ContinuousClock.now + .seconds(15)
        while !pageReady, failure == nil, ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(20))
            guard expectedGeneration == generation else { throw MemoEditorError.documentChanged }
        }
        if let loadTask { try await loadTask.value }
        guard expectedGeneration == generation else { throw MemoEditorError.documentChanged }
        if let failure { throw failure }
        guard isReady else { throw MemoEditorError.notReady }
        let result = try await webView.evaluateJavaScript("window.editor.snapshot(\(expectedGeneration))")
        guard expectedGeneration == generation else { throw MemoEditorError.documentChanged }
        if let rejected = result as? [String: Any],
           let code = rejected["snapshotError"] as? String, let message = rejected["message"] as? String {
            captureIncident(EditorIncident(rejected, codeKey: "snapshotError") ?? EditorIncident(code: code, generation: expectedGeneration))
            if retryableSnapshotCodes.contains(code) {
                throw MemoEditorError.snapshotRejected(code: code, message: message)
            }
            let error = MemoEditorError.script(message)
            failure = error
            isReady = false
            throw error
        }
        guard let value = result as? [String: Any],
              let text = value["text"] as? String,
              value["format"] as? String == "md",
              value["revision"] is Int, value["dirty"] is Bool,
              value["documentId"] as? String == documentID,
              value["generation"] as? Int == expectedGeneration else { throw MemoEditorError.invalidResponse }
        return text
    }

    func rebind(to nextDocumentID: String) async throws -> String {
        let previousGeneration = generation
        let previousDocumentID = documentID
        if let loadTask { try await loadTask.value }
        guard previousGeneration == generation, previousDocumentID == documentID else { throw MemoEditorError.documentChanged }
        if let failure { throw failure }
        guard isReady else { throw MemoEditorError.notReady }
        let nextGeneration = previousGeneration + 1
        generation = nextGeneration
        documentID = nextDocumentID
        isReady = false
        do {
            let result = try await webView.evaluateJavaScript("window.editor.rebind(\(previousGeneration), \(nextGeneration), \(json(previousDocumentID)), \(json(nextDocumentID)))")
            guard generation == nextGeneration, documentID == nextDocumentID else { throw MemoEditorError.documentChanged }
            if let rejected = result as? [String: Any], rejected["rejected"] as? Bool == true,
               let code = rejected["snapshotError"] as? String, retryableSnapshotCodes.contains(code),
               rejected["generation"] as? Int == previousGeneration,
               rejected["documentId"] as? String == previousDocumentID,
               let message = rejected["message"] as? String {
                generation = previousGeneration
                documentID = previousDocumentID
                isReady = true
                throw MemoEditorError.script(message)
            }
            guard let value = result as? [String: Any],
                  let text = value["text"] as? String,
                  value["documentId"] as? String == nextDocumentID,
                  value["generation"] as? Int == nextGeneration else { throw MemoEditorError.invalidResponse }
            isReady = true
            loadTask = nil
            return text
        } catch {
            // Unknown script failures may have committed a new page scope; do not claim the old one.
            if generation == nextGeneration, documentID == nextDocumentID {
                failure = error
            }
            throw error
        }
    }

    func refresh(_ markdown: String, documentID nextDocumentID: String, expecting source: String) async throws -> EditorRefresh {
        let previousGeneration = generation
        let previousDocumentID = documentID
        if let loadTask { try await loadTask.value }
        guard previousGeneration == generation, previousDocumentID == documentID else { throw MemoEditorError.documentChanged }
        if let failure { throw failure }
        guard isReady else { throw MemoEditorError.notReady }
        let nextGeneration = previousGeneration + 1
        generation = nextGeneration
        documentID = nextDocumentID
        refreshPreviousGeneration = previousGeneration
        refreshChanges.removeAll()
        refreshCounts.removeAll()
        isReady = false
        defer {
            if generation == nextGeneration || generation == previousGeneration {
                if let buffered = refreshCounts[generation], buffered.documentID == documentID {
                    counts = buffered.value
                }
                refreshPreviousGeneration = nil
                refreshChanges.removeAll()
                refreshCounts.removeAll()
            }
        }
        do {
            let result = try await webView.evaluateJavaScript("window.editor.refresh(\(previousGeneration), \(nextGeneration), \(json(previousDocumentID)), \(json(nextDocumentID)), \(json(source)), \(json(markdown)))")
            guard generation == nextGeneration, documentID == nextDocumentID else { throw MemoEditorError.documentChanged }
            if let value = result as? [String: Any],
               value["generation"] as? Int == previousGeneration,
               value["documentId"] as? String == previousDocumentID {
                if value["rejected"] as? Bool == true,
                   let code = value["snapshotError"] as? String, retryableSnapshotCodes.contains(code),
                   let message = value["message"] as? String {
                    generation = previousGeneration
                    documentID = previousDocumentID
                    isReady = true
                    if let newer = refreshChanges.filter({ $0.generation == previousGeneration && $0.sequence > lastChangeSequence }).max(by: { $0.sequence < $1.sequence }) {
                        lastChangeSequence = newer.sequence
                        onChanged(newer.text)
                    }
                    throw MemoEditorError.snapshotRejected(code: code, message: message)
                }
                if value["applied"] as? Bool == false, let live = value["text"] as? String,
                   let sequence = value["sequence"] as? Int {
                    generation = previousGeneration
                    documentID = previousDocumentID
                    isReady = true
                    lastChangeSequence = max(lastChangeSequence, sequence)
                    let newer = refreshChanges.filter { $0.generation == previousGeneration && $0.sequence > sequence }.max { $0.sequence < $1.sequence }
                    if let newer { lastChangeSequence = max(lastChangeSequence, newer.sequence) }
                    return .edited(newer?.text ?? live)
                }
            }
            guard let value = result as? [String: Any], value["applied"] as? Bool == true,
                  value["text"] as? String == markdown,
                  value["documentId"] as? String == nextDocumentID,
                  value["generation"] as? Int == nextGeneration,
                  let sequence = value["sequence"] as? Int else { throw MemoEditorError.invalidResponse }
            lastChangeSequence = max(lastChangeSequence, sequence)
            isReady = true
            loadTask = nil
            if let newer = refreshChanges.filter({ $0.generation == nextGeneration && $0.sequence > sequence }).max(by: { $0.sequence < $1.sequence }) {
                lastChangeSequence = max(lastChangeSequence, newer.sequence)
                onChanged(newer.text)
            }
            return .applied
        } catch {
            if generation == nextGeneration, documentID == nextDocumentID { failure = error }
            throw error
        }
    }

    func pasteCapturedClipboard(from pasteboard: NSPasteboard = .general, requiringFocus: Bool = false) -> Bool {
        guard isReady else { return false }
        if requiringFocus, !webView.ownsFirstResponder(in: NSApp.keyWindow) { return false }
        let expectedGeneration = generation
        let expectedDocumentID = documentID
        var capturedImages: [[String: String]] = []
        // One item is one picture: a screenshot tool offers the same pixels as a file URL, PNG and TIFF.
        var coveredFiles = Set<URL>()
        for item in pasteboard.pasteboardItems ?? [] {
            if let location = item.string(forType: .fileURL), let url = URL(string: location), url.isFileURL {
                coveredFiles.insert(url.standardizedFileURL)
                if let data = try? Data(contentsOf: url), let type = ImageType(sniffing: data) {
                    capturedImages.append(["bytesBase64": data.base64EncodedString(), "mimeType": type.mimeType, "filename": url.lastPathComponent])
                }
                continue
            }
            for type in [NSPasteboard.PasteboardType.png, .tiff] {
                guard let data = item.data(forType: type) else { continue }
                capturedImages.append(["bytesBase64": data.base64EncodedString(), "mimeType": type == .png ? "image/png" : "image/tiff"])
                break
            }
        }
        var text = pasteboard.string(forType: .string) ?? ""
        var html = pasteboard.string(forType: .html)
        let richData = pasteboard.data(forType: .rtfd) ?? pasteboard.data(forType: .rtf)
        let richType: NSAttributedString.DocumentType = pasteboard.data(forType: .rtfd) == nil ? .rtf : .rtfd
        if let richData, let rich = try? NSAttributedString(data: richData, options: [.documentType: richType], documentAttributes: nil) {
            if text.isEmpty { text = rich.string.replacingOccurrences(of: "\u{FFFC}", with: "") }
            var attachments: [[String: String]] = []
            rich.enumerateAttribute(.attachment, in: NSRange(location: 0, length: rich.length)) { value, _, _ in
                guard let attachment = value as? NSTextAttachment,
                      let original = attachment.fileWrapper?.regularFileContents ?? attachment.contents,
                      let image = MemoClipboard.supportedImage(original) else { return }
                let bytes = image.bytes
                let type = image.type
                let encoded = bytes.base64EncodedString()
                attachments.append(["bytesBase64": encoded, "mimeType": type.mimeType, "source": "data:\(type.mimeType);base64,\(encoded)"])
            }
            if !attachments.isEmpty {
                capturedImages = attachments
                if let supplied = html, let matched = try? MemoClipboard.replacingImageSources(in: supplied, attachments: attachments) {
                    html = matched
                }
            }
            if html == nil, let generated = try? MemoClipboard.formattedHTML(from: rich) {
                html = try? MemoClipboard.replacingImageSources(in: generated, attachments: attachments)
            }
        }
        let urls = pasteboard.readObjects(forClasses: [NSURL.self], options: [.urlReadingFileURLsOnly: true]) as? [URL] ?? []
        for url in urls where !coveredFiles.contains(url.standardizedFileURL) {
            guard let data = try? Data(contentsOf: url), let type = ImageType(sniffing: data) else { continue }
            capturedImages.append(["bytesBase64": data.base64EncodedString(), "mimeType": type.mimeType, "filename": url.lastPathComponent])
        }
        if html != nil {
            for index in capturedImages.indices where capturedImages[index]["source"] == nil {
                capturedImages[index]["source"] = "native-unassociated:\(index)"
            }
        }
        guard !text.isEmpty || html != nil || !capturedImages.isEmpty else { return false }
        struct CapturedPaste: Encodable {
            let text: String
            let html: String?
            let generation: Int
            let images: [[String: String]]
        }
        guard expectedGeneration == generation, expectedDocumentID == documentID else {
            onWarning(MemoEditorError.documentChanged.localizedDescription)
            return true
        }
        guardedCall("pasteNative", json(CapturedPaste(text: text, html: html, generation: expectedGeneration, images: capturedImages)), requiringFocus: requiringFocus)
        return true
    }

    func imageRequest(_ body: [String: Any]) async {
        guard let requestID = body["requestId"] as? String,
              let expectedGeneration = body["generation"] as? Int,
              let capturedDocumentID = body["documentId"] as? String else { return }
        var response: [String: String] = [:]
        do {
            if let failure { throw failure }
            guard generation == expectedGeneration, documentID == capturedDocumentID else { throw MemoEditorError.documentChanged }
            if body["action"] as? String == "import" {
                guard let encoded = body["bytesBase64"] as? String, let captured = Data(base64Encoded: encoded) else {
                    throw MemoEditorError.invalidResponse
                }
                guard let image = MemoClipboard.supportedImage(captured) else { throw ImageStoreError.unsupported }
                let reference = try await images.save(image.bytes).path
                response = ["reference": reference]
            } else if body["action"] as? String == "export" {
                guard let reference = body["reference"] as? String else { throw MemoEditorError.invalidResponse }
                guard let url = await images.url(for: reference) else { throw MemoEditorError.unavailable }
                let data = try Data(contentsOf: url)
                guard let type = ImageType(sniffing: data) else { throw MemoEditorError.invalidResponse }
                response = ["bytesBase64": data.base64EncodedString(), "mimeType": type.mimeType]
            } else { throw MemoEditorError.invalidResponse }
            if let failure { throw failure }
            guard generation == expectedGeneration, documentID == capturedDocumentID else { throw MemoEditorError.documentChanged }
        } catch { response = ["error": error.localizedDescription] }
        call("imageResponse", json(requestID), json(response))
    }

    private func showImageMenu(for reference: String, at point: CGPoint) {
        guard webView.window != nil,
              let menu = ImageMenu.make(for: reference, target: self, action: #selector(saveImageFromMenu)) else { return }
        menu.popUp(positioning: nil, at: webView.mirrored(point), in: webView)
    }

    /// InkKit has already selected the link, so editing and removing act on it through `format`.
    private func showLinkMenu(href: String, openable: Bool, at point: CGPoint) {
        guard webView.window != nil else { return }
        let scope = LinkMenu.Scope(href: href, generation: generation, documentID: documentID)
        let menu = LinkMenu.make(for: scope, openable: openable, target: self,
                                 open: #selector(openLinkFromMenu), copy: #selector(copyLinkFromMenu),
                                 edit: #selector(editLinkFromMenu), remove: #selector(removeLinkFromMenu))
        menu.popUp(positioning: nil, at: webView.mirrored(point), in: webView)
    }

    private func linkScope(_ item: NSMenuItem) -> LinkMenu.Scope? {
        guard let scope = item.representedObject as? LinkMenu.Scope,
              scope.generation == generation, scope.documentID == documentID else { return nil }
        return scope
    }

    @objc private func openLinkFromMenu(_ item: NSMenuItem) {
        guard let scope = linkScope(item), let url = URL(string: scope.href) else { return }
        onOpenLink(url)
    }

    @objc private func copyLinkFromMenu(_ item: NSMenuItem) {
        guard let scope = item.representedObject as? LinkMenu.Scope else { return }
        onCopy(scope.href)
    }

    @objc private func editLinkFromMenu(_ item: NSMenuItem) {
        guard let scope = linkScope(item), let window = webView.window else { return }
        let alert = NSAlert()
        alert.messageText = "Edit Link"
        alert.addButton(withTitle: "Save")
        alert.addButton(withTitle: "Cancel")
        let field = NSTextField(string: scope.href)
        field.placeholderString = "https://"
        field.frame = NSRect(x: 0, y: 0, width: 260, height: 22)
        alert.accessoryView = field
        alert.window.initialFirstResponder = field
        alert.beginSheetModal(for: window) { [weak self] response in
            guard let self, response == .alertFirstButtonReturn,
                  scope.generation == self.generation, scope.documentID == self.documentID else { return }
            let address = field.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
            if address.isEmpty { self.format(.link) } else { self.format(.link, argument: address) }
        }
    }

    @objc private func removeLinkFromMenu(_ item: NSMenuItem) {
        guard linkScope(item) != nil else { return }
        format(.link)
    }

    @objc private func saveImageFromMenu(_ item: NSMenuItem) {
        guard let reference = item.representedObject as? String else { return }
        Task { await saveImage(reference, choosingDestination: { await self.chooseDestination(for: $0) }) }
    }

    func saveImage(_ reference: String, choosingDestination choose: (ImageExport) async -> URL?) async {
        do {
            let image = try await ImageExport.load(reference, from: images)
            guard let destination = await choose(image) else { return }
            try image.write(to: destination)
        } catch {
            log.error("image not saved")
            onWarning("Couldn’t save the image.")
        }
    }

    private func chooseDestination(for image: ImageExport) async -> URL? {
        let panel = NSSavePanel()
        panel.nameFieldStringValue = image.suggestedName
        panel.allowedContentTypes = [image.contentType]
        let response = if let window = webView.window { await panel.beginSheetModal(for: window) } else { await panel.begin() }
        return response == .OK ? panel.url : nil
    }

    func writeClipboard(_ body: [String: Any], to pasteboard: NSPasteboard = .general) {
        guard let requestID = body["requestId"] as? String else { return }
        var response: [String: String] = [:]
        do {
            if let failure { throw failure }
            guard let expectedGeneration = body["generation"] as? Int, expectedGeneration == generation,
                  body["documentId"] as? String == documentID,
                  let text = body["text"] as? String, let html = body["html"] as? String else { throw MemoEditorError.documentChanged }
            let item = try MemoClipboard.item(text: text, html: html, images: body["images"] as? [[String: String]] ?? [])
            if let failure { throw failure }
            guard expectedGeneration == generation, body["documentId"] as? String == documentID else { throw MemoEditorError.documentChanged }
            try MemoClipboard.write(item, to: pasteboard)
        } catch { response = ["error": error.localizedDescription] }
        call("clipboardResponse", json(requestID), json(response))
    }

    private func call(_ function: String, _ arguments: String..., completion: (() -> Void)? = nil) {
        let expectedGeneration = generation
        let expectedDocumentID = documentID
        diagnostics?.record(.command, operation: EditorDiagnostics.Operation(rawValue: function), generation: generation)
        webView.evaluateJavaScript("window.editor.\(function)(\(arguments.joined(separator: ", ")))") { [weak self] result, error in
            guard let self, self.generation == expectedGeneration, self.documentID == expectedDocumentID else { return }
            if let rejection = result as? [String: Any], let incident = EditorIncident(rejection, codeKey: "commandError") {
                self.handleRefusal(incident)
            } else if error != nil {
                self.captureIncident(EditorIncident(code: "script", generation: expectedGeneration))
                log.error("editor command failed")
            } else {
                completion?()
            }
        }
    }

    private func handleRefusal(_ incident: EditorIncident, typed: Bool = false) {
        guard incident.generation == nil || incident.generation == generation else { return }
        captureIncident(incident)
        if typed { onEditRefused(incident.userMessage) } else { onRefusal(incident.userMessage) }
    }

    private func captureIncident(_ incident: EditorIncident) {
        diagnostics?.record(.rejected, generation: generation, incident: incident)
        guard let diagnostics, diagnostics.enabled, incidentCapture == nil else { return }
        let epoch = diagnostics.recordingEpoch
        incidentCapture = Task { @MainActor [weak self] in
            guard let self else { return }
            defer { self.incidentCapture = nil }
            guard let data = try? await self.diagnosticReport(), diagnostics.enabled, diagnostics.recordingEpoch == epoch,
                  let report = try? JSONSerialization.jsonObject(with: data) else { return }
            diagnostics.acceptEngineReport(report)
            diagnostics.persistIncident()
        }
    }

    /// Report retrieval is independent of document snapshots, composition, and generation changes.
    func diagnosticReport() async throws -> Data {
        guard let diagnostics, diagnostics.enabled else { throw MemoEditorError.unavailable }
        let epoch = diagnostics.recordingEpoch
        return try await withCheckedThrowingContinuation { continuation in
            let request = DiagnosticReportRequest(continuation)
            webView.evaluateJavaScript("window.editor.diagnosticReport()") { [weak self] value, error in
                guard let self, self.diagnostics === diagnostics, diagnostics.enabled, diagnostics.recordingEpoch == epoch,
                      error == nil, let raw = value as? [String: Any],
                      let data = try? JSONSerialization.data(withJSONObject: EditorDiagnostics.sanitizeReport(raw), options: [.sortedKeys]) else {
                    request.finish(.failure(MemoEditorError.unavailable))
                    return
                }
                request.finish(.success(data))
            }
            request.timeout = Task { @MainActor in
                try? await Task.sleep(for: .seconds(2))
                guard !Task.isCancelled else { return }
                request.finish(.failure(MemoEditorError.unavailable))
            }
        }
    }

    private func json(_ value: some Encodable) -> String {
        let data = try! JSONEncoder().encode(value)
        return String(decoding: data, as: UTF8.self)
    }

    private func applyKeymap() {
        guard isReady else { return }
        call("setKeymap", json(keymap))
    }

    private func applyTextSize() {
        guard isReady else { return }
        call("setTextSize", json(textSize))
    }

    private func applySlashCommands() {
        guard isReady else { return }
        call("setSlashMenuEnabled", json(slashCommands))
    }

    private func applyPreferences() {
        guard isReady else { return }
        call("setPreferences", json(preferences))
    }

    @objc private func systemColorsDidChange() {
        applyAccent()
    }

    private func applyAccent() {
        guard isReady else { return }
        var hex: String?
        // The standard and system accents are dynamic; a hex needs an appearance to resolve in.
        NSApp.effectiveAppearance.performAsCurrentDrawingAppearance {
            hex = (accentOverride ?? NSColor.controlAccentColor).hexString
        }
        guard let hex else { return }
        call("setAccent", json(hex))
    }

    func receive(_ message: EditorMessage) {
        switch message {
        case .ready:
            log.info("editor ready")
            pageReady = true
            lastChangeSequence = 0
            isReady = true
            applyAccent()
            applyTextSize()
            applySlashCommands()
            applyPreferences()
            applyKeymap()
            call("setDiagnosticsEnabled", diagnostics?.enabled == true ? "true" : "false")
            if let pendingMarkdown {
                self.pendingMarkdown = nil
                applyDocument(pendingMarkdown, keepingCaret: false)
            }
        case .changed(let markdown, let generation, let sequence):
            guard failure == nil else { return }
            if let previous = refreshPreviousGeneration {
                if (generation == self.generation || generation == previous), let sequence {
                    refreshChanges.append((markdown, generation, sequence))
                }
                return
            }
            guard generation == self.generation else { return }
            if let sequence {
                guard sequence > lastChangeSequence else { return }
                lastChangeSequence = sequence
            }
            diagnostics?.record(.changed, generation: generation)
            onChanged(markdown)
        case .commandState(let state, let documentID, let generation):
            guard generation == self.generation, documentID == self.documentID else { return }
            if state != caret { caret = state }
        case .searchState(let state, let documentID, let generation):
            guard generation == self.generation, documentID == self.documentID, state.query == searchQuery else { return }
            searchState = state
        case .textCounts(let counts, let documentID, let generation):
            if let previous = refreshPreviousGeneration, generation == previous || generation == self.generation {
                refreshCounts[generation] = (documentID, counts)
                return
            }
            guard generation == self.generation, documentID == self.documentID else { return }
            self.counts = counts
        case .openLink(let href):
            if let url = URL(string: href) { onOpenLink(url) }
        case .imageMenu(let reference, let point):
            showImageMenu(for: reference, at: point)
        case .linkMenu(let href, let openable, let point):
            showLinkMenu(href: href, openable: openable, at: point)
        case .copy(let text):
            onCopy(text)
        case .warning(let message):
            onWarning(message)
        case .incident(let incident):
            handleRefusal(incident, typed: true)
        case .error(let classification):
            captureIncident(EditorIncident(code: "script", reason: classification, generation: generation))
            failure = MemoEditorError.script("script-error")
            log.error("editor script error")
        }
    }
}

enum MemoEditorError: LocalizedError {
    case notReady, unavailable, documentChanged, invalidResponse
    case script(String)
    case snapshotRejected(code: String, message: String)
    var errorDescription: String? {
        switch self {
        case .notReady: "The editor is still loading. Try again in a moment."
        case .documentChanged: "Your memo changed. Try again."
        case .invalidResponse, .unavailable: "Couldn’t read your memo. Your text is still open."
        case .script: "The editor couldn’t complete that action. Your text is still open."
        case .snapshotRejected(let code, _):
            switch code {
            case "composition": "Finish entering text before trying again."
            case "operation-pending": "An image is still being added. Try again in a moment."
            case "not-ready": "The editor is still loading. Try again in a moment."
            case "stale-document": "Your memo changed. Try again."
            default: "That edit couldn’t be applied. Your previous text is unchanged."
            }
        }
    }
}

private final class MessageProxy: NSObject, WKScriptMessageHandler {
    weak var target: EditorController?

    init(target: EditorController) {
        self.target = target
    }

    func userContentController(_ controller: WKUserContentController, didReceive message: WKScriptMessage) {
        guard message.frameInfo.isMainFrame else { return }
        if let body = message.body as? [String: Any] {
            if body["type"] as? String == "imageRequest" {
                Task { await target?.imageRequest(body) }
                return
            }
            if body["type"] as? String == "writeClipboard" {
                target?.writeClipboard(body)
                return
            }
        }
        guard let parsed = EditorMessage(body: message.body) else {
            // A malformed body or type may contain memo content.
            log.error("unreadable editor message")
            return
        }
        target?.receive(parsed)
    }
}

extension EditorController: WKNavigationDelegate {
    func webView(
        _ webView: WKWebView,
        decidePolicyFor action: WKNavigationAction,
        decisionHandler: @escaping @MainActor (WKNavigationActionPolicy) -> Void
    ) {
        decisionHandler(action.request.url == editorURL ? .allow : .cancel)
    }

    func webViewWebContentProcessDidTerminate(_ webView: WKWebView) {
        diagnostics?.record(.processTerminated, generation: generation)
        pageReady = false
        isReady = false
        acceptsInput = false
        failure = MemoEditorError.unavailable
    }

    func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
        log.info("editor page loaded")
    }

    func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: any Error) {
        failure = error
        isReady = false
        acceptsInput = false
        captureIncident(EditorIncident(code: "navigation", generation: generation))
        log.error("editor navigation failed")
    }

    func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: any Error) {
        captureIncident(EditorIncident(code: "navigation", generation: generation))
        log.error("editor load failed")
    }
}

@MainActor
private final class DiagnosticReportRequest {
    private var continuation: CheckedContinuation<Data, any Error>?
    var timeout: Task<Void, Never>?
    init(_ continuation: CheckedContinuation<Data, any Error>) { self.continuation = continuation }
    func finish(_ result: Result<Data, any Error>) {
        guard let continuation else { return }
        self.continuation = nil
        timeout?.cancel()
        timeout = nil
        continuation.resume(with: result)
    }
}
