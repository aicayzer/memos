import SwiftUI

struct MainView: View {
    @Environment(AppModel.self) private var model
    @State private var paletteQuery = ""
    @State private var browseQuery = ""
    @State private var browseItems: [PaletteItem] = []
    @State private var active = false

    var body: some View {
        Group {
            if model.sidePane {
                HSplitView {
                    SidePane(active: active)
                        .ignoresSafeArea(edges: .top)
                        .frame(minWidth: Chrome.paneWidth, idealWidth: model.sidePaneWidth, maxWidth: Chrome.maximumPaneWidth)
                        .background(SidebarInitialWidth(width: model.sidePaneWidth))
                        .onGeometryChange(for: CGFloat.self) { $0.size.width } action: { if model.sidePane { model.sidePaneWidth = $0 } }
                    editorPane.ignoresSafeArea(edges: .top)
                }
            } else {
                editorPane
            }
        }
        // Before the safe area is ignored below, so the reader's height includes the title bar, which the top-
        // row floor counts on.
        .overlay {
            GeometryReader { geometry in
                palette
                    .padding(paletteInsets(in: geometry.size.height))
                    .frame(maxWidth: .infinity, alignment: .top)
            }
        }
        // The hidden title bar still reserves its height; the top row takes that space.
        .ignoresSafeArea(edges: .top)
        .frame(minHeight: 240)
        // The backdrop fills the title bar too; a background alone stops at the safe area in a hosting view.
        .background { WindowBackdrop(opacity: model.windowOpacity, tint: model.backdropTint, blur: model.backdropBlur).ignoresSafeArea() }
        // Hidden, but the title is what accessibility and Mission Control call the window.
        .onChange(of: model.title, initial: true) { model.window?.title = model.title }

        .onReceive(NotificationCenter.default.publisher(for: NSWindow.didBecomeKeyNotification)) { note in
            if (note.object as? NSWindow) === model.window { active = true }
        }
        .onReceive(NotificationCenter.default.publisher(for: NSWindow.didResignKeyNotification)) { note in
            guard (note.object as? NSWindow) === model.window else { return }
            active = false
            // A palette left open in a window that lost focus would still take the next keystrokes.
            if model.overlay == .palette || model.overlay == .browse { model.overlay = nil }
        }
        .onChange(of: model.overlay) { _, _ in
            paletteQuery = ""
            browseQuery = ""
            browseItems = []
        }
        .disabled(model.convertingStorage)
        .overlay { if model.convertingStorage { ProgressView("Converting storage…").padding().background(.regularMaterial) } }
        .tint(model.accentColor)
        .environment(\.chrome, model.chromeMetrics)
    }

    private var editorPane: some View {
        VStack(spacing: 0) {
            TopRow(active: active)
            if let warning = model.textWarning {
                HStack {
                    Text(warning).font(.caption).foregroundStyle(.secondary)
                    Button("Dismiss") { model.textWarning = nil }
                }.padding(8)
            }
            if let copy = model.conflictedCopy { conflictedCopyBanner(copy) }
            if let made = model.conflictNotice { conflictNoticeBanner(made) }
            if let error = model.storageError {
                Text(error).font(.caption).foregroundStyle(.red).padding(8)
            }
            if let notSent = model.notSent {
                Text(notSent).font(.caption).foregroundStyle(.secondary).textSelection(.enabled).padding(8)
            }
            if let words = model.current != nil ? model.unavailable ?? model.signInPrompt : nil {
                Text(words).font(.caption).foregroundStyle(.secondary).textSelection(.enabled).padding(8)
            }
            // With no memo to show, typing would be kept nowhere, so the editor gives way to the reason.
            let noMemo = model.current == nil ? model.unavailable : nil
            EditorView(editor: model.editor)
                .opacity(noMemo == nil ? 1 : 0)
                .allowsHitTesting(noMemo == nil)
                .overlay {
                    if let noMemo {
                        ContentUnavailableView("No Memos to Show", systemImage: "note.text", description: Text(noMemo))
                    }
                }
                .overlay(alignment: .bottom) { bottomBar }
                .overlay(alignment: .bottom) {
                    if let notice = model.editNotice {
                        Text(notice)
                            .font(.system(size: 11))
                            .foregroundStyle(.secondary)
                            .padding(.horizontal, 10)
                            .padding(.vertical, 4)
                            .glassEffect(.regular, in: .capsule)
                            .padding(.bottom, model.formatBarHidden ? 12 : model.chromeMetrics.barHeight + 20)
                            .accessibilityHidden(true)
                    } else if model.showEditorCount && model.formatBarHidden, let counts = model.editor.counts {
                        Button {
                            model.editorCountUnit = model.editorCountUnit == .characters ? .words : .characters
                        } label: {
                            Text(counts.label(for: model.editorCountUnit))
                                .font(.system(size: 11))
                                .monospacedDigit()
                                .foregroundStyle(.secondary)
                                .padding(.horizontal, 8)
                                .padding(.vertical, 4)
                        }
                        .buttonStyle(.plain)
                        .help(model.editorCountUnit == .characters ? "Show Word Count" : "Show Character Count")
                        .padding(.bottom, 12)
                    }
                }
                .overlay(alignment: .topTrailing) {
                    if model.overlay == .find {
                        FindBar(model: model)
                            .padding(12)
                            .onGeometryChange(for: Double.self) { Double($0.size.height) } action: { height in
                                if model.overlay == .find { model.editor.setFindInset(height) }
                            }
                    }
                }
        }
        .frame(minWidth: model.chromeMetrics.minWidth)
    }

    private func conflictedCopyBanner(_ copy: ConflictedCopy) -> some View {
        HStack {
            Text(copy.originalTitle.map { "This is a conflicted copy of \u{201C}\($0)\u{201D}. Marfa made it when two edits to that memo clashed." }
                ?? "This is a conflicted copy. Marfa made it when two edits to a memo clashed, and that memo isn\u{2019}t here now.")
                .font(.caption).foregroundStyle(.secondary).textSelection(.enabled)
            if copy.original != nil { Button("Open Original") { Task { await model.openOriginal() } } }
        }.padding(8)
    }

    private func conflictNoticeBanner(_ copy: Memo.ID) -> some View {
        HStack {
            Text("This memo changed somewhere else as you edited it. Marfa kept that version on this memo and saved your edit as a conflicted copy.")
                .font(.caption).foregroundStyle(.secondary).textSelection(.enabled)
            Button("Open Copy") { Task { await model.openConflictedCopy() } }
            Button("Dismiss") { model.dismissConflictNotice() }
        }.padding(8)
    }

    private var bottomBar: some View {
        GlassEffectContainer {
            ZStack(alignment: .trailing) {
                if !model.formatBarHidden {
                    FormatBar(editor: model.editor)
                        .frame(maxWidth: .infinity)
                        .padding(.horizontal, model.chromeMetrics.circleSize + 8)
                        .transition(.opacity.combined(with: .scale(scale: 0.96)))
                }
                Button {
                    withAnimation(.easeOut(duration: 0.15)) { model.formatBarHidden.toggle() }
                } label: {
                    Image(systemName: model.formatBarHidden ? "textformat" : "xmark")
                        .font(.system(size: model.chromeMetrics.iconSize - 4, weight: .semibold))
                        .foregroundStyle(.secondary)
                        .frame(width: model.chromeMetrics.circleSize, height: model.chromeMetrics.circleSize)
                        .glassEffect(.regular, in: .circle)
                }
                .buttonStyle(.plain)
                .accessibilityLabel(model.formatBarHidden ? "Show Formatting Bar" : "Hide Formatting Bar")
                .help(model.formatBarHidden ? "Show Formatting Bar" : "Hide Formatting Bar")
            }
            // A set height: the bar's controls can ask for more than the capsule draws, and the button would
            // move with them.
            .frame(height: model.chromeMetrics.barHeight)
            .frame(maxWidth: .infinity, alignment: .trailing)
        }
        .padding(.horizontal, 12)
        .padding(.bottom, 12)
        // Opacity goes on the container: the glass it draws for its children ignores theirs.
        .opacity(model.formatBarHidden && !active ? 0 : 1)
        .allowsHitTesting(!model.formatBarHidden || active)
        .animation(.easeOut(duration: 0.15), value: active)
    }

    // The top is where a full palette puts it, so the field never moves under the typing as results come and go.
    private func paletteInsets(in height: CGFloat) -> EdgeInsets {
        let top = max(Chrome.rowHeight + 8, height * 0.4 - PaletteView.maxHeight / 2)
        return EdgeInsets(top: top, leading: 22, bottom: 16, trailing: 22)
    }

    @ViewBuilder private var palette: some View {
        switch model.overlay {
        case .palette:
            PaletteView(
                placeholder: "Search for actions…",
                items: model.filteredPaletteItems(paletteQuery),
                query: $paletteQuery,
                isCurrent: { model.overlay == .palette },
                dismiss: model.dismissOverlay,
                dismissForAction: { model.dismissOverlay(restoringEditor: false) },
                restoreEditor: model.editor.focus
            )
            .id(Overlay.palette)
        case .browse:
            PaletteView(
                placeholder: "Search memos…", items: browseItems, query: $browseQuery,
                isCurrent: { model.overlay == .browse }, dismiss: model.dismissOverlay,
                dismissForAction: { model.dismissOverlay(restoringEditor: false) },
                restoreEditor: model.editor.focus
            )
                .id(Overlay.browse)
                .task(id: "\(model.storeGeneration) \(browseQuery)") { browseItems = await model.browseItems(browseQuery) }
        default:
            EmptyView()
        }
    }
}
