import AppKit
import Marfa
import SwiftUI

extension AppModel {
    func refreshStorage() async {
        guard let library = store as? LibraryStore else { return }
        do { storageStatus = try await library.status() }
        catch {
            storageError = error.localizedDescription
            storageStatus = try? await library.storedStatus()
        }
        marfaStatus = await library.marfaStatus()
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
            storageError = nil
            return ChosenFolder(folder: folder, count: try await library.folderMemoCount(folder))
        } catch {
            storageError = error.localizedDescription
            return nil
        }
    }

    func useMarkdownFolder(_ folder: URL) async {
        guard let library = store as? LibraryStore, !convertingStorage, await flush() else { return }
        let accessing = folder.startAccessingSecurityScopedResource()
        defer { if accessing { folder.stopAccessingSecurityScopedResource() } }
        do {
            storageStatus = try await library.useFolder(folder)
            storageError = nil
            storageNotice = "Memos now uses the folder you chose."
            didConvertStorage()
        } catch { storageError = error.localizedDescription }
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
            panel.message = "Memos will create a new folder here and convert all your memos to Markdown files."
            guard await panel.begin() == .OK, let url = panel.url else { return }
            parent = url
            accessing = url.startAccessingSecurityScopedResource()
            do { bookmark = try url.bookmarkData(options: .withSecurityScope, includingResourceValuesForKeys: nil, relativeTo: nil) }
            catch { storageError = error.localizedDescription; if accessing { url.stopAccessingSecurityScopedResource() }; return }
        }
        defer { if accessing { parent?.stopAccessingSecurityScopedResource() } }
        guard await flush() else { return }
        storageError = nil
        do {
            storageStatus = try await library.convert(toMarkdown: enabled, parent: parent, bookmark: bookmark)
            await followRecreatedMemos()
            storageNotice = "Storage updated and verified."
            didConvertStorage()
        } catch { storageError = error.localizedDescription }
        marfaStatus = await library.marfaStatus()
    }

    func moveToMarfa(server: URL, type: String, tier: MarfaPlace.Tier, tags: [String]) async {
        guard !convertingStorage, let library = store as? LibraryStore else { return }
        convertingStorage = true
        defer { convertingStorage = false }
        guard await flush() else { return }
        storageError = nil
        do {
            let move = try await library.convertToMarfa(server: server.absoluteString, type: type, tier: tier, tags: tags)
            storageStatus = move.status
            await followMovedIDs(move.remapped)
            storageNotice = "Your memos are in Marfa. Changes are sent whenever Marfa can be reached."
            if move.keptApart > 0 {
                let memos = move.keptApart == 1 ? "1 memo was" : "\(move.keptApart) memos were"
                storageNotice! += " \(memos) changed in Marfa after you last changed them here, so Marfa's version stays and your text is in a separate memo."
            }
            didConvertStorage()
        } catch { storageError = error.localizedDescription }
        marfaStatus = await library.marfaStatus()
    }

    /// After a new sign-in, the copy is opened again with it; queued changes are kept and sent.
    func marfaSignedIn() async {
        guard let library = store as? LibraryStore else { return }
        await library.reconnectMarfa()
        storeChanged()
    }

    func retiredMarfaUnsent() async -> UnsentWrites? {
        guard let library = store as? LibraryStore else { return nil }
        do { return try await library.retiredMarfaUnsent() }
        catch { storageError = error.localizedDescription; return nil }
    }

    func signOutOfMarfa(confirming unsent: UnsentWrites) async {
        guard let library = store as? LibraryStore, let place = storageStatus?.retiredMarfa else { return }
        do {
            try await library.forgetRetiredMarfa(confirming: unsent)
            if let server = URL(string: place.server) { try await MarfaAccount.signOut(server: server, type: place.type) }
            storageNotice = "Signed out of Marfa."
        } catch { storageError = MarfaAccount.message(for: error) }
        await refreshStorage()
    }
}

struct ChosenFolder {
    let folder: URL
    let count: Int
}

struct StorageSettingsView: View {
    @Environment(AppModel.self) private var model
    @State private var requested: StorageStatus.Mode?
    @State private var settingUpMarfa = false
    @State private var signingInAgain = false
    @State private var chosenFolder: ChosenFolder?
    @State private var signOutWrites: UnsentWrites?

    private var mode: StorageStatus.Mode? { model.storageStatus?.mode }

    private var modeChoice: Binding<StorageStatus.Mode> {
        Binding(get: { mode ?? .inside }, set: choose)
    }

    private func choose(_ choice: StorageStatus.Mode) {
        guard choice != mode else { return }
        if choice == .marfa { settingUpMarfa = true } else { requested = choice }
    }

    private var unavailable: Bool { model.convertingStorage || model.storageStatus == nil }

    var body: some View {
        Group {
            storageSection
            recoverySection
        }
        .tint(.primary)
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
        .confirmationDialog("Sign out of Marfa?", isPresented: shown($signOutWrites), titleVisibility: .visible,
                            presenting: signOutWrites) { (unsent: UnsentWrites) in
            signOutButtons(unsent)
        } message: { (unsent: UnsentWrites) in
            Text(Self.signOutMessage(unsent))
        }
        .sheet(isPresented: $settingUpMarfa) {
            MarfaSetupView()
        }
        .sheet(isPresented: $signingInAgain) {
            if let place = model.storageStatus?.marfa, let server = URL(string: place.server) {
                MarfaSignInSheet(server: server, type: place.type)
            }
        }
        .task { await model.refreshStorage() }
    }

    private func shown<Value>(_ value: Binding<Value?>) -> Binding<Bool> {
        Binding(get: { value.wrappedValue != nil }, set: { if !$0 { value.wrappedValue = nil } })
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
    private func signOutButtons(_ unsent: UnsentWrites) -> some View {
        if unsent.writes.isEmpty {
            Button("Sign Out") { Task { await model.signOutOfMarfa(confirming: unsent) } }
        } else {
            Button("Sign Out Without Sending", role: .destructive) { Task { await model.signOutOfMarfa(confirming: unsent) } }
        }
        Button("Cancel", role: .cancel) {}
    }

    private var storageSection: some View {
        Section {
            Picker("Keep memos", selection: modeChoice) {
                Text("Inside Memos").tag(StorageStatus.Mode.inside)
                Text("As Markdown files").tag(StorageStatus.Mode.markdown)
                Text("In Marfa").tag(StorageStatus.Mode.marfa)
            }
            .disabled(unavailable)
            if model.convertingStorage {
                ProgressView("Converting and verifying memos…")
            }
            if let status = model.storageStatus, status.markdown {
                folderRows(status.location)
            }
            if let place = model.storageStatus?.marfa {
                marfaRows(place)
            }
            if mode != .marfa {
                Button("Use Markdown Folder…") {
                    Task { chosenFolder = await model.chooseMarkdownFolder() }
                }
                .disabled(unavailable)
            }
            if let error = model.storageError {
                Text(error).foregroundStyle(.red).textSelection(.enabled)
            }
            if let notice = model.storageNotice {
                Text(notice).foregroundStyle(.secondary)
            }
        } header: {
            Text("Memo Storage")
        } footer: {
            Text("Applies to the whole library. Changing storage converts and verifies all memos and keeps the previous storage for recovery.")
        }
    }

    private var recoverySection: some View {
        Section {
            Button("Show Previous Storage") {
                guard let recovery = model.storageStatus?.recovery else { return }
                NSWorkspace.shared.activateFileViewerSelecting([recovery])
            }
            .disabled(model.storageStatus?.recovery == nil)
            if model.storageStatus?.retiredMarfa != nil, mode != .marfa {
                Button("Sign Out of Marfa…") {
                    Task { signOutWrites = await model.retiredMarfaUnsent() }
                }
            }
        } header: {
            Text("Recovery")
        } footer: {
            Text("Available after a storage conversion. This is a recovery copy, not an automatic backup.")
        }
    }

    @ViewBuilder
    private func folderRows(_ location: URL) -> some View {
        LabeledContent("Folder") {
            Text(location.path).textSelection(.enabled).lineLimit(2).truncationMode(.middle)
        }
        Button("Reveal in Finder") { NSWorkspace.shared.activateFileViewerSelecting([location]) }
    }

    private static func folderMessage(_ chosen: ChosenFolder) -> String {
        let count = chosen.count == 1 ? "1 memo" : "\(chosen.count) memos"
        return "“\(chosen.folder.lastPathComponent)” holds \(count). Memos will use these files as they are, without converting anything. Your current memos stay where they are, as the previous storage."
    }

    private static func signOutMessage(_ unsent: UnsentWrites) -> String {
        let count = unsent.writes.count
        if count == 0 {
            return "Memos will forget your Marfa sign-in and remove its copy of your Marfa memos from this Mac. Your memos in Marfa don't change."
        }
        let changes = count == 1 ? "1 change hasn't" : "\(count) changes haven't"
        let them = count == 1 ? "it" : "them"
        return "\(changes) reached Marfa. Your memos on this Mac keep \(them), but Marfa won't get \(them) once you sign out."
    }

    @ViewBuilder
    private func marfaRows(_ place: MarfaPlace) -> some View {
        LabeledContent("Server") { Text(place.server).textSelection(.enabled).lineLimit(1).truncationMode(.middle) }
        LabeledContent("Status") { Text(connectionText) }
        LabeledContent("Changes Not Sent") { Text("\(model.marfaStatus?.unsent ?? 0)") }
        if let problem = model.marfaStatus?.problem {
            Text(problem).foregroundStyle(.secondary).textSelection(.enabled)
        }
        if model.marfaStatus?.connection == .needsSignIn {
            Button("Sign In Again…") { signingInAgain = true }
        }
    }

    private var connectionText: String {
        switch model.marfaStatus?.connection {
        case .following?: "Up to date"
        case .connecting?, nil: "Connecting…"
        case .offline?: "Offline. Changes stay on this Mac until Marfa can be reached."
        case .stopped?: "Not syncing. Memos will try again."
        case .needsSignIn?: "Sign in to send your changes."
        }
    }

    private func conversionMessage(to choice: StorageStatus.Mode) -> String {
        if mode == .marfa {
            return "All memos and images will be copied from Marfa to this Mac. Your memos stay in Marfa, but changes you make in Memos will no longer reach it."
        }
        return choice == .markdown
            ? "All memos and images will be converted to files. Previous storage is kept for recovery."
            : "All memos and images will move into Memos. The Markdown folder is kept for recovery; edits there will no longer appear in Memos."
    }
}

/// Choosing where in Marfa the memos go, signing in, and moving them.
private struct MarfaSetupView: View {
    @Environment(AppModel.self) private var model
    @Environment(\.dismiss) private var dismiss
    @State private var server = ""
    @State private var type = MarfaPlace.defaultType
    @State private var tier = MarfaPlace.defaultTier
    @State private var tags = MarfaPlace.defaultTags.joined(separator: ", ")
    @State private var signedIn = false

    private var serverURL: URL? {
        guard let url = URL(string: server.trimmingCharacters(in: .whitespaces)), ["http", "https"].contains(url.scheme?.lowercased()),
              url.host() != nil else { return nil }
        return url
    }

    private var itemType: String { type.trimmingCharacters(in: .whitespaces) }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            Form {
                Section {
                    TextField("Server", text: $server, prompt: Text("https://marfa.example.com"))
                        .textContentType(.URL)
                } footer: {
                    Text("The address of your Marfa.")
                }
                Section {
                    TextField("Item Type", text: $type)
                    Picker("Tier", selection: $tier) {
                        Text("Library").tag(MarfaPlace.Tier.library)
                        Text("Feed").tag(MarfaPlace.Tier.feed)
                    }
                    TextField("Tags for New Memos", text: $tags, prompt: Text("None"))
                } footer: {
                    Text("Every note of this type in this tier is a memo, whichever app made it. New memos get these tags.")
                }
                if let serverURL, !itemType.isEmpty {
                    if signedIn {
                        Section { Label("Signed in", systemImage: "checkmark.circle") }
                    } else {
                        MarfaSignInControls(server: serverURL, type: itemType) { signedIn = true }
                    }
                }
                Section {
                    Text("Notes already there appear in Memos too. A memo that came from Marfa keeps whichever version changed last; if both changed, Marfa's version stays and yours becomes a separate memo. Every other memo is added as new. Memos needs to reach Marfa to move your memos.")
                        .foregroundStyle(.secondary)
                }
            }
            .formStyle(.grouped)
            HStack {
                Spacer()
                Button("Cancel", role: .cancel) { dismiss() }
                    .keyboardShortcut(.cancelAction)
                Button("Move Memos to Marfa") {
                    guard let serverURL else { return }
                    let (type, tier, tags) = (itemType, tier, MarfaPlace.tags(from: tags))
                    dismiss()
                    Task { await model.moveToMarfa(server: serverURL, type: type, tier: tier, tags: tags) }
                }
                .keyboardShortcut(.defaultAction)
                .disabled(serverURL == nil || itemType.isEmpty || !signedIn)
            }
            .padding()
        }
        .frame(width: 460)
        .onChange(of: server) { checkSignIn() }
        .onChange(of: type) { checkSignIn() }
    }

    private func checkSignIn() {
        guard let serverURL, !itemType.isEmpty else { signedIn = false; return }
        do { signedIn = try MarfaAccount.isSignedIn(server: serverURL, type: itemType) }
        catch {
            signedIn = false
            model.storageError = MarfaAccount.message(for: error)
        }
    }
}

/// Signing in again after Marfa refused the sign-in the copy had.
private struct MarfaSignInSheet: View {
    let server: URL
    let type: String
    @Environment(AppModel.self) private var model
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            Form {
                MarfaSignInControls(server: server, type: type) {
                    dismiss()
                    Task { await model.marfaSignedIn() }
                }
            }
            .formStyle(.grouped)
            HStack {
                Spacer()
                Button("Cancel", role: .cancel) { dismiss() }
                    .keyboardShortcut(.cancelAction)
            }
            .padding()
        }
        .frame(width: 420)
    }
}

/// Sign in through the browser, or with a code entered on another device.
private struct MarfaSignInControls: View {
    let server: URL
    let type: String
    let signedIn: () -> Void
    @State private var deviceSignIn: DeviceSignIn?
    @State private var working = false
    @State private var error: String?

    var body: some View {
        Section {
            if let deviceSignIn {
                LabeledContent("Code") { Text(deviceSignIn.userCode).font(.title3.monospaced()).textSelection(.enabled) }
                Link("Open \(deviceSignIn.verificationURL.host() ?? "Marfa") to Enter the Code",
                     destination: deviceSignIn.verificationURLComplete ?? deviceSignIn.verificationURL)
                ProgressView("Waiting for you to approve the sign-in…")
            } else {
                HStack {
                    Button("Sign In with Browser…") { run { try await MarfaAccount.signIn(server: server, type: type) } }
                    Button("Sign In with a Code…") {
                        run {
                            let sign = try await MarfaAccount.startDeviceSignIn(server: server, type: type)
                            deviceSignIn = sign
                            defer { deviceSignIn = nil }
                            return try await sign.credential()
                        }
                    }
                }
                .disabled(working)
            }
            if let error {
                Text(error).foregroundStyle(.red).textSelection(.enabled)
            }
        } header: {
            Text("Sign In")
        } footer: {
            Text("Memos asks only to keep memos of this type and their images.")
        }
    }

    /// Checks the scopes of the credential the sign-in returned, not whatever the keychain holds.
    private func run(_ body: @escaping @MainActor () async throws -> Credential) {
        working = true
        error = nil
        Task { @MainActor in
            defer { working = false }
            do {
                let credential = try await body()
                guard MarfaAccount.isGranted(credential, type: type) else {
                    self.error = "Marfa allowed Memos less than it needs to keep your memos. Sign in again and allow everything Memos asks for."
                    return
                }
                signedIn()
            } catch {
                self.error = MarfaAccount.message(for: error)
            }
        }
    }
}
