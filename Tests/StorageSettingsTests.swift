import Foundation
import Marfa
import MarfaTesting
import Synchronization
import Testing
@testable import Memos

/// What the Storage tab says in each state, decided from the store's state alone.
@Suite struct StorageSettingsTests {
    private static let place = MarfaPlace(server: "https://marfa.castell.example", tier: .library, tags: [], store: "")
    private static let recovery = URL(fileURLWithPath: "/Previous Storage")

    private static func storage(_ mode: StorageStatus.Mode, recovery: Bool = true, place: MarfaPlace = place,
                                retired: MarfaPlace? = nil) -> StorageStatus {
        StorageStatus(mode: mode, location: URL(fileURLWithPath: mode == .markdown ? "/Memos" : "/Library"),
                      recovery: recovery ? Self.recovery : nil, marfa: mode == .marfa ? place : nil, retiredMarfa: retired)
    }

    private static func content(_ marfa: MarfaStatus?, name: String? = "Mira Castell", place: MarfaPlace = place,
                                move: MarfaMoveProgress? = nil) -> StorageContent {
        StorageContent(status: storage(.marfa, place: place), marfa: marfa, ownerName: name, move: move, converting: move != nil)
    }

    @Test(arguments: [StorageStatus.Mode.inside, .markdown, .marfa])
    func theTrashShowsWhereTheAppHasOne(mode: StorageStatus.Mode) {
        let content = StorageContent(status: Self.storage(mode), marfa: nil, ownerName: nil, move: nil, converting: false)
        #expect(content.showsTrash == (mode != .markdown))
        #expect(content.trashDeletes == (mode == .inside))
    }

    // MARK: Not in Marfa

    @Test func insideMemosShowsOnlyTheChoiceAndAnUnavailableRecovery() {
        let content = StorageContent(status: Self.storage(.inside, recovery: false), marfa: nil, ownerName: nil, move: nil, converting: false)
        #expect(content.choice == .inside)
        #expect(content.account == nil && content.status == nil && content.place == nil && content.folder == nil)
        #expect(content.storageFooter == "Applies to the whole library.")
        #expect(!content.recoveryAvailable)
        #expect(content.recoveryFooter == "Available after you change storage.")
        #expect(content.choosable)
    }

    @Test func markdownFilesShowTheFolder() {
        let content = StorageContent(status: Self.storage(.markdown), marfa: nil, ownerName: nil, move: nil, converting: false)
        #expect(content.choice == .markdown)
        #expect(content.folder == "Memos")
        #expect(content.storageFooter == "Applies to the whole library.")
        #expect(content.recoveryAvailable)
        #expect(content.recoveryFooter == "A copy of your memos from before the last change.")
    }

    @Test func theChoiceIsHeldWhileStorageIsUnknownOrChanging() {
        #expect(!StorageContent(status: nil, marfa: nil, ownerName: nil, move: nil, converting: false).choosable)
        #expect(!StorageContent(status: Self.storage(.inside), marfa: nil, ownerName: nil, move: nil, converting: true).choosable)
    }

    // MARK: In Marfa

    @Test func upToDateShowsTheAccountAndWhereMemosAreKept() throws {
        let content = Self.content(MarfaStatus(connection: .following, unsent: 0))
        #expect(content.choice == .marfa)
        #expect(content.account == StorageContent.Account(name: "Mira Castell", address: "marfa.castell.example"))
        #expect(content.status == StorageContent.Status(text: "Up to date", light: .green))
        #expect(content.storageFooter == "Memos keeps a copy on this Mac, so it works offline.")
        #expect(content.heldLines.isEmpty)
        let place = try #require(content.place)
        #expect(place == StorageContent.Place(tier: .library, saveAs: "Note", tags: "",
                                              footer: "Memos shows every note in your library, from any app."))
    }

    @Test func theAccountShowsOnlyTheAddressWithoutAName() {
        let content = Self.content(MarfaStatus(connection: .following, unsent: 0), name: nil)
        #expect(content.account == StorageContent.Account(name: nil, address: "marfa.castell.example"))
    }

    @Test func theAddressKeepsAPortAndDropsTheScheme() {
        let place = MarfaPlace(server: "http://localhost:8080", tier: .feed, tags: ["inbox", "memo"], store: "")
        let content = Self.content(MarfaStatus(connection: .following, unsent: 0), place: place)
        #expect(content.account?.address == "localhost:8080")
        #expect(content.place?.tier == .feed)
        #expect(content.place?.tags == "inbox, memo")
        #expect(content.place?.footer == "Memos shows every note in your feed, from any app.")
    }

    @Test func offlineCountsTheChangesToSend() {
        let content = Self.content(MarfaStatus(connection: .offline, unsent: 3, waiting: 3))
        #expect(content.status == StorageContent.Status(text: "Offline, 3 changes to send", light: .orange))
        #expect(content.storageFooter == "Your changes are safe on this Mac and send when Marfa answers.")
        #expect(Self.content(MarfaStatus(connection: .offline, unsent: 1, waiting: 1)).status?.text == "Offline, 1 change to send")
    }

    @Test func offlineWithNothingToSendSaysOnlyOffline() {
        let content = Self.content(MarfaStatus(connection: .offline, unsent: 0))
        #expect(content.status == StorageContent.Status(text: "Offline", light: .orange))
        #expect(content.storageFooter == "Memos keeps a copy on this Mac, so it works offline.")
    }

    @Test func changesGoingToMarfaShowAsSending() {
        #expect(Self.content(MarfaStatus(connection: .following, unsent: 2, waiting: 2)).status == StorageContent.Status(text: "Sending 2 changes…"))
        #expect(Self.content(MarfaStatus(connection: .following, unsent: 1, waiting: 1)).status?.text == "Sending 1 change…")
        #expect(Self.content(MarfaStatus(connection: .connecting, unsent: 0)).status?.text == "Connecting…")
        #expect(Self.content(nil).status?.text == "Connecting…")
    }

    @Test func eachReasonAChangeIsHeldGetsOneQuietLine() {
        let refused = Self.content(MarfaStatus(connection: .following, unsent: 0, stuck: [.refused: 1]))
        #expect(refused.heldLines == ["Marfa didn't accept 1 change. Its memo stays on this Mac, marked as not sent, and is sent again when you change it."])
        let held = Self.content(MarfaStatus(connection: .following, unsent: 2, stuck: [.heldBack: 2]))
        #expect(held.heldLines == ["2 changes couldn't be sent to Marfa. Memos keeps their text on this Mac."])
        let waiting = Self.content(MarfaStatus(connection: .following, unsent: 1, stuck: [.signIn: 1]))
        #expect(waiting.heldLines == ["1 change is waiting. Sign in again to send it."])
        let all = Self.content(MarfaStatus(connection: .following, unsent: 4, stuck: [.refused: 2, .heldBack: 1, .signIn: 1]))
        #expect(all.heldLines.count == 3)
    }

    /// A dead write isn't among the unsent, so the count comes from the store, which counts each write that can still go.
    @Test func aChangeThatCantBeSentIsNotCountedAsOneToSend() async throws {
        let accepted = MarfaFixture.item("Accepted\n")
        let (store, fake, cache) = try await MarfaFixture.store(items: [accepted])
        defer { try? FileManager.default.removeItem(at: cache) }
        let id = try #require(UUID(uuidString: accepted.id))
        _ = try await store.get(id)
        fake.verdict = { $0.kind == .createItem ? .dead : nil }
        _ = try await store.create(markdown: "Given up\n")
        await store.drained()
        fake.sendUpdate(CopyUpdate(reread: .everything, connection: .offline(MarfaFixture.offline)))
        fake.verdict = { _ in nil }
        _ = try await store.update(id, markdown: "Edited offline\n")
        await store.drained()
        try await waitUntil { await store.status().connection == .offline }
        let content = Self.content(await store.status())
        #expect(content.status == StorageContent.Status(text: "Offline, 1 change to send", light: .orange))
        #expect(content.heldLines == ["1 change couldn't be sent to Marfa. Memos keeps its text on this Mac."])
    }

    /// A spent key holds an answer that applied none of the change, so Memos sends it again under a fresh key at once,
    /// with no sign-in, and Settings never asks for one for it.
    @Test func aChangeOnASpentKeyIsSentAgainWithoutASignIn() async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: "storage-spent-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let noteType = try await MarfaFixture.noteType()
        let keys = Mutex<[String]>([])
        let fakes = Mutex<[FakeCopy]>([])
        let library = LibraryStore(fileURL: root.appending(path: "store.json"), fill: { _ in }, remove: { _, _ in }, open: { place, _, cache in
            let fake = WorkingCopy.fake(items: [], itemTypes: [noteType])
            fake.verdict = { write in
                keys.withLock { keys in
                    keys.append(write.idempotencyKey)
                    return keys.count == 1 ? .blocked(reason: .keySpent) : .accepted
                }
            }
            fakes.withLock { $0.append(fake) }
            return try MarfaMemoStore(copy: fake.copy, place: place, cache: cache, hasServer: true)
        })
        _ = try await library.convertToMarfa(server: "https://marfa.invalid")
        let store = try #require(try await library.marfaStore())
        _ = try await library.create(markdown: "On a spent key\n")
        await store.drained()

        #expect(keys.withLock { $0.count == 2 && Set($0).count == 2 })
        let fake = try #require(fakes.withLock { $0.first })
        #expect(fake.writes.first { $0.body["properties"]?.object?["body"]?.string == "On a spent key\n" }?.verdict == .accepted)
        let status = try #require(await library.marfaStatus())
        #expect(status.stuck.isEmpty)
        let content = Self.content(status)
        #expect(content.heldLines.isEmpty)
        #expect(content.status?.needsSignIn != true)
        #expect(fakes.withLock { $0.count } == 1)
    }

    @Test func signingInAgainAlwaysStartsANewSignIn() {
        #expect(MarfaSignInSheet.step(withCode: false, purpose: .again) { true } == .browser)
        #expect(MarfaSignInSheet.step(withCode: true, purpose: .again) { true } == .code)
        #expect(MarfaSignInSheet.step(withCode: false, purpose: .move) { true } == .kept)
        #expect(MarfaSignInSheet.step(withCode: false, purpose: .move) { false } == .browser)
        #expect(MarfaSignInSheet.step(withCode: true, purpose: .move) { true } == .code)
    }

    @Test func aRefusedSignInWithNothingWaitingAsksOnlyToSignInAgain() {
        let content = Self.content(MarfaStatus(connection: .needsSignIn, unsent: 0))
        #expect(content.status == StorageContent.Status(text: "Sign in to Marfa again.", light: .orange, needsSignIn: true))
    }

    @Test func changesToTagsOrImagesMarfaRefusedGetTheirOwnLine() {
        let one = Self.content(MarfaStatus(connection: .following, unsent: 0, stuck: [.tagsOrImages: 1]))
        #expect(one.heldLines == ["Marfa doesn't have 1 change to a memo's tags or images."])
        #expect(one.status == StorageContent.Status(text: "1 change not sent", light: .orange))
        let two = Self.content(MarfaStatus(connection: .following, unsent: 0, stuck: [.tagsOrImages: 2]))
        #expect(two.heldLines == ["Marfa doesn't have 2 changes to memos' tags or images."])
    }

    @Test func aCopyBeingFilledAgainSaysSo() {
        let following = Self.content(MarfaStatus(connection: .following, unsent: 0, restoring: .library))
        #expect(following.status == StorageContent.Status(text: "Getting your library from Marfa…"))
        #expect(following.restoringLine == nil)
        let offline = Self.content(MarfaStatus(connection: .offline, unsent: 0, restoring: .feed))
        #expect(offline.status?.text == "Offline")
        #expect(offline.restoringLine == "Memos shows your feed again once it reaches Marfa.")
        let signIn = Self.content(MarfaStatus(connection: .needsSignIn, unsent: 0, restoring: .library))
        #expect(signIn.restoringLine == "Memos shows your library again after you sign in.")
    }

    @Test func changesThatCantBeSentAreTheStatusNotUpToDate() {
        let one = Self.content(MarfaStatus(connection: .following, unsent: 1, stuck: [.heldBack: 1]))
        #expect(one.status == StorageContent.Status(text: "1 change not sent", light: .orange))
        let refused = Self.content(MarfaStatus(connection: .following, unsent: 0, stuck: [.refused: 2]))
        #expect(refused.status == StorageContent.Status(text: "2 changes not sent", light: .orange))
        let all = Self.content(MarfaStatus(connection: .following, unsent: 2, stuck: [.refused: 2, .heldBack: 1, .signIn: 1]))
        // One of them waits for a sign-in, so Settings offers it.
        #expect(all.status == StorageContent.Status(text: "4 changes not sent", light: .orange, needsSignIn: true))
        #expect(all.heldLines.count == 3)
        // Up to date only when nothing is unsent or held.
        #expect(Self.content(MarfaStatus(connection: .following, unsent: 0)).status?.text == "Up to date")
    }

    @Test func aRefusedSignInAsksToSignInAgain() {
        let content = Self.content(MarfaStatus(connection: .needsSignIn, unsent: 1, stuck: [.signIn: 1]))
        #expect(content.status == StorageContent.Status(text: "Sign in to send your changes.", light: .orange, needsSignIn: true))
    }

    @Test func aProblemTheCopyReportsIsShown() {
        let content = Self.content(MarfaStatus(connection: .offline, unsent: 0, problem: "Memos couldn't read your sign-in."))
        #expect(content.problem == "Memos couldn't read your sign-in.")
    }

    @Test func aLibraryMovedOutOfMarfaKeepsTheAccountToSignOutOf() {
        let content = StorageContent(status: Self.storage(.inside, retired: Self.place), marfa: nil, ownerName: "Mira Castell",
                                     move: nil, converting: false)
        #expect(content.account == StorageContent.Account(name: "Mira Castell", address: "marfa.castell.example"))
        #expect(content.status == nil && content.place == nil)
    }

    @Test func aSignOutClaimsTheGrantEndedOnlyWhenMarfaProvedIt() {
        let proved = SettingsToast.signedOut(.endedAtServer)
        #expect(proved.kind == .success && proved.message == "Signed out of Marfa.")
        for outcome in [SignOutOutcome.notConfirmed, .nothingKept] {
            let toast = SettingsToast.signedOut(outcome)
            #expect(toast.kind == .warning && !toast.fades)
            #expect(toast.message.contains("may still list Little Memos"))
        }
    }

    @Test func aSignOutThatSavedTextAsideSaysSoAndWaitsToBeDismissed() {
        let file = "Text that couldn\u{2019}t be saved is in a file in Unsaved Text."
        let proved = SettingsToast.signedOut(.endedAtServer, savedAside: true)
        #expect(proved.kind == .warning && !proved.fades && proved.message == "Signed out of Marfa. \(file)")
        let unproved = SettingsToast.signedOut(.notConfirmed, savedAside: true)
        #expect(unproved.kind == .warning && unproved.message.contains("may still list") && unproved.message.hasSuffix(file))
        #expect(!SettingsToast.signedOut(.notConfirmed).message.contains("Unsaved Text"))
    }

    // MARK: Moving

    @Test func movingShowsHowManyMemosAreIn() throws {
        let move = MarfaMoveProgress(done: 120, total: 342)
        let content = Self.content(nil, move: move)
        #expect(content.moving == move)
        #expect(move.words == "120 of 342")
        #expect(abs(move.fraction - 120.0 / 342.0) < 0.0001)
        #expect(content.choice == .marfa)
        #expect(!content.choosable)
        #expect(content.storageFooter == "Each memo is checked after it arrives.")
        #expect(content.status == nil && content.place == nil)
    }

    @Test func movingFromOutsideMarfaShowsInMarfaAlready() {
        let content = StorageContent(status: Self.storage(.inside), marfa: nil, ownerName: nil,
                                     move: MarfaMoveProgress(done: 0, total: 5), converting: true)
        #expect(content.choice == .marfa)
        #expect(MarfaMoveProgress(done: 0, total: 0).fraction == 0)
    }

    @Test func theMoveAlertSaysHowManyMemosGo() {
        let many = MovePrompt(memos: 342)
        #expect(many.title == "Move your memos to Marfa?")
        #expect(many.message == "All 342 memos go to your Marfa library. Notes already there appear in Memos too. Your current storage is kept for recovery.")
        #expect(many.move == "Move to Marfa")
        #expect(MovePrompt(memos: 1).message.hasPrefix("Your memo goes to your Marfa library."))
        #expect(MovePrompt(memos: 0).message.hasPrefix("Memos has none to move."))
    }

    @Test func movingReportsEachMemoThatIsBrought() async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: "storage-progress-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let memos = (0..<3).map { Memo(id: UUID(), markdown: "Memo \($0)\n", favorite: false, createdAt: Date(timeIntervalSince1970: 1_790_000_000 + Double($0)),
                                       updatedAt: Date(timeIntervalSince1970: 1_790_000_000 + Double($0))) }
        try MemoFile.encode(memos).write(to: root.appending(path: "store.json"))
        let store = LibraryStore(fileURL: root.appending(path: "store.json"), fill: { _ in })
        let seen = Mutex<[[Int]]>([])
        let move = try await store.convertToMarfa(server: "https://marfa.invalid") { done, total in
            seen.withLock { $0.append([done, total]) }
        }
        #expect(seen.withLock { $0 } == [[0, 3], [1, 3], [2, 3], [3, 3]])
        #expect(move.status.mode == .marfa)
    }

    // MARK: Signing out

    @Test func signingOutWithNothingUnsentOffersACopy() {
        let prompt = SignOutPrompt(memos: 342, unsent: 0, copies: true)
        #expect(prompt.title == "Sign out of Marfa?")
        #expect(prompt.message == "Memos can keep a copy of your 342 memos on this Mac, so you can keep writing. Your notes in Marfa don't change.")
        #expect(prompt.copyTitle == "Copy and Sign Out")
        #expect(prompt.leaveTitle == "Sign Out Without Copying")
        #expect(!prompt.leaveIsDestructive)
    }

    @Test func signingOutWithUnsentChangesAddsHowManyAndThatLeavingDeletesThem() {
        let prompt = SignOutPrompt(memos: 342, unsent: 3, copies: true)
        #expect(prompt.message == "Memos can keep a copy of your 342 memos on this Mac, so you can keep writing. 3 changes haven't reached Marfa, and Sign Out Without Copying deletes them. Your notes in Marfa don't change.")
        #expect(prompt.copyTitle == "Copy and Sign Out")
        #expect(prompt.leaveTitle == "Sign Out Without Copying")
        #expect(prompt.leaveIsDestructive)
        let one = SignOutPrompt(memos: 1, unsent: 1, copies: true)
        #expect(one.message == "Memos can keep a copy of your memo on this Mac, so you can keep writing. 1 change hasn't reached Marfa, and Sign Out Without Copying deletes it. Your notes in Marfa don't change.")
    }

    // MARK: Results

    @Test func aMoveIntoMarfaThatKeptTextApartWaitsToBeRead() {
        let clean = SettingsToast.movedToMarfa(keptApart: 0)
        #expect(clean.kind == .success && clean.fades)
        #expect(clean.message == "Your memos are in Marfa. Changes are sent whenever Marfa can be reached.")
        let one = SettingsToast.movedToMarfa(keptApart: 1)
        #expect(one.kind == .warning && !one.fades)
        #expect(one.message == "Your memos are in Marfa. Changes are sent whenever Marfa can be reached. 1 memo was different in Marfa, so Marfa's version stays and your text is in a separate memo.")
        #expect(SettingsToast.movedToMarfa(keptApart: 3).message.contains(" 3 memos were different in Marfa"))
        #expect(!SettingsToast(kind: .failure, message: "No").fades)
    }

    @Test func signingOutAfterTheMemosAreCopiedOffersNoCopy() {
        let clean = SignOutPrompt(memos: 0, unsent: 0, copies: false)
        #expect(clean.copyTitle == nil)
        #expect(clean.leaveTitle == "Sign Out")
        #expect(!clean.leaveIsDestructive)
        #expect(clean.message == "Your memos are already on this Mac. Your notes in Marfa don't change.")
        let unsent = SignOutPrompt(memos: 0, unsent: 2, copies: false)
        #expect(unsent.copyTitle == nil)
        #expect(unsent.leaveIsDestructive)
        #expect(unsent.message == "Your memos are already on this Mac. 2 changes haven't reached Marfa, and Sign Out deletes them. Your notes in Marfa don't change.")
    }
}
