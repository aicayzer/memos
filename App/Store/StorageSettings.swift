import AppKit
import Marfa
import SwiftUI

/// What the person is shown before signing out: the alert's words and the writes it counted, which the store
/// checks are still all that is unsent.
struct PendingSignOut: Equatable {
    var prompt: SignOutPrompt
    var writes: UnsentWrites?
}

struct ChosenFolder {
    let folder: URL
    let count: Int
}

extension AppModel {
    func refreshStorage() async {
        guard let library = store as? LibraryStore else { return }
        do { storageStatus = try await library.status() }
        catch {
            storageError = error.localizedDescription
            storageStatus = try? await library.storedStatus()
        }
        marfaStatus = await library.marfaStatus()
        guard marfaOwnerName == nil, !AppDelegate.isTestHost,
              let place = storageStatus?.marfa ?? storageStatus?.retiredMarfa, let server = URL(string: place.server) else { return }
        marfaOwnerName = await MarfaAccount.ownerName(server: server)
    }

    /// Clears what the last action said. A warning stays until the person dismisses it or another result takes
    /// its place.
    private func beginSettingsAction() {
        storageError = nil
        if settingsToast?.kind != .warning { settingsToast = nil }
    }

    private func failSettingsAction(_ message: String) {
        settingsToast = SettingsToast(kind: .failure, message: message)
    }

    /// How many memos the library holds, for the words of an alert.
    func memoCount() async -> Int {
        (try? await store.list(matching: nil).count) ?? 0
    }

    /// Asks for a folder Memos made and says how many memos it holds, refusing any other folder.
    func chooseMarkdownFolder() async -> ChosenFolder? {
        guard let library = store as? LibraryStore, !convertingStorage else { return nil }
        NSApp.activate()
        let panel = NSOpenPanel()
        panel.canChooseFiles = false
        panel.canChooseDirectories = true
        panel.prompt = "Choose Folder"
        panel.message = "Choose a folder of Markdown memos that Memos made."
        guard await panel.begin() == .OK, let folder = panel.url else { return nil }
        let accessing = folder.startAccessingSecurityScopedResource()
        defer { if accessing { folder.stopAccessingSecurityScopedResource() } }
        do {
            beginSettingsAction()
            return ChosenFolder(folder: folder, count: try await library.folderMemoCount(folder))
        } catch {
            failSettingsAction(error.localizedDescription)
            return nil
        }
    }

    func useMarkdownFolder(_ folder: URL) async {
        guard let library = store as? LibraryStore, !convertingStorage, await flush() else { return }
        let accessing = folder.startAccessingSecurityScopedResource()
        defer { if accessing { folder.stopAccessingSecurityScopedResource() } }
        beginSettingsAction()
        do {
            storageStatus = try await library.useFolder(folder)
            settingsToast = SettingsToast(kind: .success, message: "Memos now uses the folder you chose.")
            didConvertStorage()
        } catch { failSettingsAction(error.localizedDescription) }
    }

    func setMarkdownStorage(_ enabled: Bool) async {
        guard !convertingStorage, let library = store as? LibraryStore else { return }
        convertingStorage = true
        defer { convertingStorage = false }
        var parent: URL?
        var bookmark: Data?
        var accessing = false
        if enabled {
            NSApp.activate()
            let panel = NSOpenPanel()
            panel.canChooseFiles = false
            panel.canChooseDirectories = true
            panel.canCreateDirectories = true
            panel.prompt = "Choose Folder"
            panel.message = storageStatus?.mode == .markdown
                ? "Memos will create a new folder here and copy your memos into it. Your current folder is kept as the previous storage."
                : "Memos will create a new folder here and convert all your memos to Markdown files."
            guard await panel.begin() == .OK, let url = panel.url else { return }
            parent = url
            accessing = url.startAccessingSecurityScopedResource()
            do { bookmark = try url.bookmarkData(options: .withSecurityScope, includingResourceValuesForKeys: nil, relativeTo: nil) }
            catch { failSettingsAction(error.localizedDescription); if accessing { url.stopAccessingSecurityScopedResource() }; return }
        }
        defer { if accessing { parent?.stopAccessingSecurityScopedResource() } }
        guard await flush() else { return }
        beginSettingsAction()
        do {
            storageStatus = try await library.convert(toMarkdown: enabled, parent: parent, bookmark: bookmark)
            await followRecreatedMemos()
            settingsToast = SettingsToast(kind: .success, message: "Storage updated and verified.")
            didConvertStorage()
        } catch { failSettingsAction(error.localizedDescription) }
        marfaStatus = await library.marfaStatus()
    }

    func moveToMarfa(server: URL) async {
        guard !convertingStorage, let library = store as? LibraryStore else { return }
        convertingStorage = true
        defer {
            convertingStorage = false
            marfaMove = nil
        }
        guard await flush() else { return }
        beginSettingsAction()
        marfaMove = MarfaMoveProgress(done: 0, total: await memoCount())
        do {
            let move = try await library.convertToMarfa(server: server.absoluteString) { [weak self] done, total in
                Task { @MainActor in
                    guard let self, done >= self.marfaMove?.done ?? 0 else { return }
                    self.marfaMove = MarfaMoveProgress(done: done, total: total)
                }
            }
            storageStatus = move.status
            marfaOwnerName = nil
            await followMovedIDs(move.remapped)
            settingsToast = .movedToMarfa(keptApart: move.keptApart)
            didConvertStorage()
        } catch { failSettingsAction(error.localizedDescription) }
        marfaStatus = await library.marfaStatus()
        await refreshStorage()
    }

    /// Chooses whether Memos shows the notes in the Library or the Feed, and where new memos go. Nothing moves in
    /// Marfa. Memos that leave the view stay in Marfa, and any text still on its way to them is sent.
    func setMarfaPlace(_ tier: MarfaPlace.Tier) async {
        guard !convertingStorage, let library = store as? LibraryStore, let old = storageStatus?.marfa?.tier, old != tier else { return }
        convertingStorage = true
        defer { convertingStorage = false }
        beginSettingsAction()
        guard await flush() else { return }
        do {
            storageStatus = try await library.setPlace(tier)
            await followPlace(from: old, to: tier)
            didConvertStorage()
        } catch { failSettingsAction(error.localizedDescription) }
        marfaStatus = await library.marfaStatus()
        await refreshStorage()
    }

    /// Sets the tags new memos get, typed separated by commas. Memos already there keep theirs.
    func setNewMemoTags(_ text: String) async {
        guard !convertingStorage, let library = store as? LibraryStore else { return }
        let tags = MarfaPlace.tags(from: text)
        guard tags != storageStatus?.marfa?.tags else { return }
        beginSettingsAction()
        do { storageStatus = try await library.setNewMemoTags(tags) }
        catch { failSettingsAction(error.localizedDescription) }
        await refreshStorage()
    }

    /// After a new sign-in, the copy is opened again with it; queued changes are kept and sent.
    func marfaSignedIn() async {
        guard let library = store as? LibraryStore else { return }
        await library.signedIn()
        marfaOwnerName = nil
        storeChanged()
        await refreshStorage()
    }

    /// Lets go of the refused or held changes to tags and images that Settings has shown, so each memo shows what
    /// Marfa holds.
    func letGoOfShownMarfaChanges(_ ids: Set<String>) async {
        guard !ids.isEmpty, let library = store as? LibraryStore else { return }
        await library.letGoOfShownMarfaChanges(ids)
        storeChanged()
        await refreshStorage()
    }

    /// The words of the sign-out alert and the writes they count, or nil when there is no Marfa to sign out of.
    func prepareSignOut() async -> PendingSignOut? {
        guard let library = store as? LibraryStore, let status = storageStatus else { return nil }
        let inMarfa = status.mode == .marfa
        do {
            let writes = inMarfa ? try await library.marfaUnsent() : try await library.retiredMarfaUnsent()
            let memos = inMarfa ? await memoCount() : 0
            return PendingSignOut(prompt: SignOutPrompt(memos: memos, unsent: writes?.writes.count ?? 0, copies: inMarfa), writes: writes)
        } catch {
            failSettingsAction(error.localizedDescription)
            return nil
        }
    }

    /// Signs out of Marfa. Copying first leaves the memos inside Memos, so what was typed is kept; without
    /// copying, Marfa's copy is removed from this Mac and the changes the alert counted are lost.
    func signOutOfMarfa(_ pending: PendingSignOut, copying: Bool) async {
        guard let library = store as? LibraryStore, !convertingStorage, let status = storageStatus,
              let place = status.marfa ?? status.retiredMarfa else { return }
        convertingStorage = true
        defer { convertingStorage = false }
        // Without copying, text the store can't take goes to a file, so the sign-out isn't held up by it.
        var savedAside: URL?
        if copying {
            guard await flush() else { return }
        } else {
            switch await flushOutcome(answeringUnavailable: true) {
            case .saved: break
            case .failed: return
            case .unavailable:
                guard hasUnsavedText else { return }
                do { savedAside = try keepUnsavedAside() } catch { failSettingsAction(error.localizedDescription); return }
            }
        }
        beginSettingsAction()
        do {
            if status.mode == .marfa, copying {
                storageStatus = try await library.convert(toMarkdown: false)
                await followRecreatedMemos()
                didConvertStorage()
                if let writes = try await library.retiredMarfaUnsent() { try await library.forgetRetiredMarfa(confirming: writes) }
            } else if status.mode == .marfa {
                guard let writes = pending.writes else {
                    // Nothing was signed out, but the text already went to a file, so it is shown and named.
                    if let savedAside {
                        settingsToast = SettingsToast.notSignedOut(savedAside: true)
                        revealRecovered(savedAside)
                    }
                    return
                }
                storageStatus = try await library.leaveMarfa(confirming: writes)
                await followRecreatedMemos()
                didConvertStorage()
            } else if let writes = pending.writes {
                try await library.forgetRetiredMarfa(confirming: writes)
            }
            var outcome: SignOutOutcome?
            if let server = URL(string: place.server) { outcome = try await endMarfaSignIn(server) }
            marfaOwnerName = nil
            settingsToast = SettingsToast.signedOut(outcome, savedAside: savedAside != nil)
            if let savedAside { revealRecovered(savedAside) }
        } catch {
            failSettingsAction(MarfaAccount.message(for: error) + (savedAside == nil ? "" : SettingsToast.savedAsideNote))
            if let savedAside { revealRecovered(savedAside) }
        }
        await refreshStorage()
    }
}

struct StorageSettingsView: View {
    /// What a sign-in sheet is for.
    private struct SignInRequest: Identifiable {
        let id = UUID()
        var address: String
        var purpose: MarfaSignInSheet.Purpose
    }

    private struct PendingMove: Identifiable {
        let id = UUID()
        var server: URL
        var prompt: MovePrompt
    }

    @Environment(AppModel.self) private var model
    @State private var requested: StorageStatus.Mode?
    @State private var showingTrash = false
    @State private var signIn: SignInRequest?
    @State private var signedInTo: URL?
    @State private var move: PendingMove?
    @State private var signOut: PendingSignOut?
    @State private var chosenFolder: ChosenFolder?
    @State private var tags = ""
    /// The tag and image changes the tab has shown as not accepted, let go of when it closes.
    @State private var shownChanges: Set<String> = []
    @FocusState private var tagsFocused: Bool

    private var content: StorageContent {
        #if DEBUG
        if let preview = StoragePreview.current { return preview.content }
        #endif
        return StorageContent(status: model.storageStatus, marfa: model.marfaStatus, ownerName: model.marfaOwnerName,
                              move: model.marfaMove, converting: model.convertingStorage)
    }

    private var mode: StorageStatus.Mode? { model.storageStatus?.mode }

    private func choose(_ choice: StorageStatus.Mode) {
        guard choice != mode else { return }
        if choice == .marfa {
            signIn = SignInRequest(address: model.storageStatus?.retiredMarfa?.server ?? "", purpose: .move)
        } else {
            requested = choice
        }
    }

    var body: some View {
        let content = content
        Group {
            storageSection(content)
            if let place = content.place { placeSection(place) }
            // Markdown files have it in the folder's menu.
            if content.folder == nil { recoverySection(content) }
        }
        .tint(.primary)
        // AppKit gives the tab's only text field focus when it opens, which would select the tags and let a key
        // press replace them.
        .background(WindowReader { window in
            DispatchQueue.main.async {
                if window.firstResponder is NSText { window.makeFirstResponder(nil) }
            }
        })
        .confirmationDialog("Change memo storage?", isPresented: shown($requested), titleVisibility: .visible,
                            presenting: requested) { (choice: StorageStatus.Mode) in
            conversionButtons(choice)
        } message: { (choice: StorageStatus.Mode) in
            Text(conversionMessage(to: choice))
        }
        .confirmationDialog("Use this folder?", isPresented: shown($chosenFolder), titleVisibility: .visible,
                            presenting: chosenFolder) { (chosen: ChosenFolder) in
            Button("Use Folder") { Task { await model.useMarkdownFolder(chosen.folder) } }
            Button("Cancel", role: .cancel) {}
        } message: { (chosen: ChosenFolder) in
            Text(Self.folderMessage(chosen))
        }
        .alert(MovePrompt(memos: 0).title, isPresented: shown($move), presenting: move) { (pending: PendingMove) in
            Button(pending.prompt.move) { Task { await model.moveToMarfa(server: pending.server) } }
            Button("Cancel", role: .cancel) {}
        } message: { (pending: PendingMove) in
            Text(pending.prompt.message)
        }
        .alert(SignOutPrompt(memos: 0, unsent: 0, copies: true).title, isPresented: shown($signOut), presenting: signOut) { (pending: PendingSignOut) in
            signOutButtons(pending)
        } message: { (pending: PendingSignOut) in
            Text(pending.prompt.message)
        }
        .sheet(isPresented: $showingTrash) {
            TrashSheet(deletes: content.trashDeletes)
        }
        .sheet(item: $signIn, onDismiss: signInDismissed) { request in
            MarfaSignInSheet(address: request.address, purpose: request.purpose) { server in
                signedInTo = request.purpose == .move ? server : nil
                if request.purpose == .again { Task { await model.marfaSignedIn() } }
            }
        }
        .task {
            #if DEBUG
            if let preview = StoragePreview.current { apply(preview); return }
            #endif
            while !Task.isCancelled {
                if !model.convertingStorage { await model.refreshStorage() }
                if self.content.status != nil { shownChanges.formUnion(model.marfaStatus?.letGoOnceShown ?? []) }
                try? await Task.sleep(for: .seconds(3))
            }
        }
        .onDisappear {
            let shown = shownChanges
            shownChanges = []
            Task { await model.letGoOfShownMarfaChanges(shown) }
        }
    }

    private func shown<Value>(_ value: Binding<Value?>) -> Binding<Bool> {
        Binding(get: { value.wrappedValue != nil }, set: { if !$0 { value.wrappedValue = nil } })
    }

    /// Asks to move only once the sign-in sheet has gone, since an alert can't open over a closing sheet.
    private func signInDismissed() {
        guard let server = signedInTo else { return }
        signedInTo = nil
        Task { move = PendingMove(server: server, prompt: MovePrompt(memos: await model.memoCount())) }
    }

    private func signOutTapped() {
        Task { signOut = await model.prepareSignOut() }
    }

    private func storageSection(_ content: StorageContent) -> some View {
        Section {
            Picker("Keep memos", selection: Binding(get: { content.choice }, set: choose)) {
                Text("Inside Memos").tag(StorageStatus.Mode.inside)
                Text("As Markdown files").tag(StorageStatus.Mode.markdown)
                // Choosing it asks for a sign-in first, which the ellipsis says; once chosen it is only a name.
                Text(content.choice == .marfa ? "In Marfa" : "In Marfa…").tag(StorageStatus.Mode.marfa)
            }
            .disabled(!content.choosable)
            if let moving = content.moving {
                movingRow(moving)
            }
            if let folder = content.folder {
                folderRow(folder, content: content)
            }
            if let account = content.account {
                accountRow(account)
            }
            if let status = content.status {
                statusRows(status, content: content)
            }
            if content.showsTrash {
                Button("View Trash…") { showingTrash = true }
                    .disabled(model.convertingStorage)
                    .accessibilityIdentifier("viewTrash")
            }
            if let error = model.storageError {
                Text(error).foregroundStyle(.red).textSelection(.enabled)
            }
        } header: {
            Text("Memo Storage")
        } footer: {
            Text(content.storageFooter)
        }
    }

    private func placeSection(_ place: StorageContent.Place) -> some View {
        Section {
            Picker("Place", selection: Binding(get: { place.tier }, set: { tier in Task { await model.setMarfaPlace(tier) } })) {
                Text("Library").tag(MarfaPlace.Tier.library)
                Text("Feed").tag(MarfaPlace.Tier.feed)
            }
            .disabled(model.convertingStorage)
            LabeledContent("Save as") { Text(place.saveAs) }
            LabeledContent("Tags for new memos") {
                TextField("Tags for new memos", text: $tags, prompt: Text("None"))
                    .labelsHidden()
                    .multilineTextAlignment(.trailing)
                    .focused($tagsFocused)
                    .onSubmit { commitTags() }
                    .disabled(model.convertingStorage)
            }
        } header: {
            Text("Memos in Marfa")
        } footer: {
            Text(place.footer)
        }
        .onChange(of: place.tags, initial: true) { if !tagsFocused { tags = place.tags } }
        .onChange(of: tagsFocused) {
            guard !tagsFocused else { return }
            if MarfaPlace.tags(from: tags) == MarfaPlace.tags(from: place.tags) { tags = place.tags } else { commitTags() }
        }
    }

    /// Keeps the tags typed, then shows them as stored.
    private func commitTags() {
        let typed = tags
        Task {
            await model.setNewMemoTags(typed)
            tags = model.storageStatus?.marfa?.tags.joined(separator: ", ") ?? typed
        }
    }

    private func recoverySection(_ content: StorageContent) -> some View {
        Section {
            showPreviousStorage(content)
        } header: {
            Text("Recovery")
        } footer: {
            Text(content.recoveryFooter)
        }
    }

    private func movingRow(_ moving: MarfaMoveProgress) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            LabeledContent("Moving memos to Marfa…") {
                Text(moving.words).monospacedDigit().foregroundStyle(.secondary)
            }
            ProgressView(value: moving.fraction)
        }
        .accessibilityElement(children: .combine)
    }

    private func showPreviousStorage(_ content: StorageContent) -> some View {
        Button("Show Previous Storage") {
            guard let recovery = model.storageStatus?.recovery else { return }
            NSWorkspace.shared.activateFileViewerSelecting([recovery])
        }
        .disabled(!content.recoveryAvailable)
    }

    private func folderRow(_ name: String, content: StorageContent) -> some View {
        LabeledContent {
            Menu {
                Button("Show in Finder") {
                    guard let location = model.storageStatus?.location else { return }
                    NSWorkspace.shared.activateFileViewerSelecting([location])
                }
                Button("Change Folder…") { Task { await model.setMarkdownStorage(true) } }
                    .disabled(!content.choosable)
                Button("Use Existing Folder…") { Task { chosenFolder = await model.chooseMarkdownFolder() } }
                    .disabled(!content.choosable)
                Divider()
                showPreviousStorage(content)
                    .help(content.recoveryFooter)
            } label: {
                Image(systemName: "ellipsis")
                    .frame(width: 20, height: 16)
                    .contentShape(.rect)
            }
            .menuStyle(.button)
            .buttonStyle(.borderless)
            .menuIndicator(.hidden)
            .fixedSize()
            .accessibilityIdentifier("folderActions")
        } label: {
            Label(name, systemImage: "folder").lineLimit(1).truncationMode(.middle)
        }
    }

    private func accountRow(_ account: StorageContent.Account) -> some View {
        LabeledContent {
            Button("Sign Out…", action: signOutTapped)
                .disabled(model.convertingStorage)
        } label: {
            VStack(alignment: .leading, spacing: 1) {
                Text(account.name ?? account.address)
                if account.name != nil {
                    Text(account.address).font(.callout).foregroundStyle(.secondary)
                }
            }
            .textSelection(.enabled)
        }
    }

    @ViewBuilder
    private func statusRows(_ status: StorageContent.Status, content: StorageContent) -> some View {
        LabeledContent("Status") {
            HStack(spacing: 6) {
                if let light = status.light {
                    Circle().fill(light == .green ? Color.green : Color.orange).frame(width: 8, height: 8)
                        .accessibilityHidden(true)
                }
                Text(status.text).foregroundStyle(.secondary)
            }
        }
        if status.needsSignIn {
            Button("Sign In Again…") {
                signIn = SignInRequest(address: model.storageStatus?.marfa?.server ?? "", purpose: .again)
            }
        }
        ForEach(content.heldLines, id: \.self) { line in
            Text(line).font(.callout).foregroundStyle(.secondary)
        }
        if let line = content.restoringLine {
            Text(line).font(.callout).foregroundStyle(.secondary)
        }
        if let problem = content.problem {
            Text(problem).font(.callout).foregroundStyle(.secondary).textSelection(.enabled)
        }
    }

    @ViewBuilder
    private func conversionButtons(_ choice: StorageStatus.Mode) -> some View {
        let markdown = choice == .markdown
        Button(markdown ? "Use Markdown Files…" as String : "Keep Memos Inside Memos") {
            Task { await model.setMarkdownStorage(markdown) }
        }
        Button("Cancel", role: .cancel) {}
    }

    @ViewBuilder
    private func signOutButtons(_ pending: PendingSignOut) -> some View {
        if let copy = pending.prompt.copyTitle {
            Button(copy) { Task { await model.signOutOfMarfa(pending, copying: true) } }
        }
        Button(pending.prompt.leaveTitle, role: pending.prompt.leaveIsDestructive ? .destructive : nil) {
            Task { await model.signOutOfMarfa(pending, copying: false) }
        }
        Button("Cancel", role: .cancel) {}
    }

    private static func folderMessage(_ chosen: ChosenFolder) -> String {
        let count = chosen.count == 1 ? "1 memo" : "\(chosen.count) memos"
        return "“\(chosen.folder.lastPathComponent)” holds \(count). Memos will use these files as they are, without converting anything. Your current memos stay where they are, as the previous storage."
    }

    private func conversionMessage(to choice: StorageStatus.Mode) -> String {
        if mode == .marfa {
            return "All memos and images will be copied from Marfa to this Mac, including memos Marfa didn't accept. Your memos stay in Marfa, but changes you make in Memos will no longer reach it."
        }
        return choice == .markdown
            ? "All memos and images will be converted to files. Previous storage is kept for recovery."
            : "All memos and images will move into Memos. The Markdown folder is kept for recovery; edits there will no longer appear in Memos."
    }

    #if DEBUG
    /// Opens what a preview shows over the tab, so a screenshot can be taken of it.
    private func apply(_ preview: StoragePreview) {
        if let appearance = StoragePreview.appearance { NSApp.appearance = NSAppearance(named: appearance) }
        switch preview.dialog {
        case .none: break
        case .signIn: signIn = SignInRequest(address: "marfa.castell.example", purpose: .move)
        case .signInAgain: signIn = SignInRequest(address: "marfa.castell.example", purpose: .again)
        case .move(let memos): move = PendingMove(server: URL(string: "https://marfa.castell.example")!, prompt: MovePrompt(memos: memos))
        case .signOut(let prompt): signOut = PendingSignOut(prompt: prompt, writes: nil)
        }
    }
    #endif
}
