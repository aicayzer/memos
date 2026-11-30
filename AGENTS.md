# Memos

Little Memos is a native macOS memo app with a bundled InkKit editor and App Intents.

This file governs every session in this repository. Commands, test plans and CI are in [DEVELOPMENT.md](DEVELOPMENT.md); distribution is in [RELEASING.md](RELEASING.md). Do not repeat them here.

## Conventions

- American English in code, comments, commits and repository files.
- Scoped Conventional Commits, such as `feat(app):`, `fix(editor):` or `chore(ci):`. Present tense, lowercase, short.
- Work on a feature branch and open a pull request. Never push to `main`. Merge only when CI is green, as a squash merge, and delete the branch.
- A comment survives only if it carries a reason the code cannot show.
- No absolute paths, machine names, account names or credentials in any file here.
- No legacy: no compatibility shims, deprecation aliases or historical schema migrations. Explicit conversion between the supported storage modes is a product feature. Removed means gone.
- Releases are patch releases, features included. Propose a minor bump and agree it first, only for something that demands it: a change to the store format or to how the app is installed.
- `project.yml` is the only place for the product name, display name and bundle identifier.
- Keep the README short and user-facing. Development procedures belong in DEVELOPMENT.md or RELEASING.md.

## Layout

- `project.yml` is the XcodeGen source. `Memos.xcodeproj` and the shared schemes are generated and committed for Xcode Cloud; regenerate and commit them together, because CI rejects differences.
- `Core/` holds the memo model and the store. `App/` holds the rest of the app, with the icon under `App/Resources/`.
- `Tests/` is the Swift Testing target and `UITests/` the XCTest UI target. `TestPlans/` holds the test plans, which `project.yml` wires into the schemes.
- `scripts/` holds the build, CI-scope and release scripts. `ci_scripts/` holds the Xcode Cloud hook. `Config/Signing.xcconfig` is committed; `Config/Local.xcconfig` is ignored local signing.
- `editor/` is the Vite host bootstrap for `@withmarfa/inkkit`, built into one offline HTML file during the app build. [editor/BRIDGE.md](editor/BRIDGE.md) defines the message protocol.

## Development builds

- Debug builds are **Memos Dev**, with a visible DEV label, `App/Resources/AppIconDEV.icon` and their own bundle identity, URL scheme, preferences and store. Release builds keep the standard name and icon. Keep this configuration in `project.yml`.
- Debug builds start with Always on top off; Release starts with it on. Debug global shortcuts are Control-Option-Command-B (toggle) and Control-Option-Command-M (new memo), so they do not collide with an installed copy.
- Build and open the Debug app with `scripts/build_and_run.sh`. It refuses to rebuild a running preview, which may be in use, so check before quitting it.
- Never replace or quit the installed app to test. `scripts/screenshots.sh` prepares sample content for screenshots; it is not the isolated launcher.
- Use disposable memos for UI checks.
- The checkout builds without a signing team. Local signing is rendered into the ignored `Config/Local.xcconfig` by `scripts/render-local-signing.sh`, as [RELEASING.md](RELEASING.md) describes. Never commit signing identifiers or hand-edit generated configuration.

## Testing

- A suite that opens a window carries the `.opensWindows` trait (`Tests/OpensWindows.swift`). It skips unless `MEMOS_WINDOW_TESTS=1`, so a local run of the `Unit` plan puts nothing on screen.
- UI tests and window suites take over the screen, keyboard and clipboard. Run them only in an isolated GUI session on a machine nobody is using, never on an occupied workstation. UI tests fail at once unless `TEST_RUNNER_MEMOS_UI_TESTS=1` is set.
- Unit tests do not prove window behavior; exercise changed focus, windows and shortcuts in a real session.
- Public pull requests use hosted CI only; never attach a persistent personal runner.

## Store

- `MemoStore` is implemented by `LibraryStore`, which selects internal JSON, Markdown files or a Marfa working copy (`MarfaMemoStore`) through a committed storage manifest. Settings converts the whole library, verifies it, then switches the manifest atomically; the previous storage stays as the recovery copy.
- In Marfa, every active `core.note` of the chosen tier (the library by default) is a memo, whatever its tags; the type is fixed, so Settings offers only the place (Library or Feed) and the tags for new memos: its Markdown is `body`, the tag `favorite` marks a favorite, and `favorite` is never a listing filter. Memos writes `title` (`Memo.title(for:)`) and the creation date as `occurred_at` on create; an edit rewrites `title` only when the item has none or it still equals `Memo.title(for:)` of the previous body, so a title set in another app stays. An edit goes on the version read (`items.updateAsRead`), so Marfa merges it when the row has moved on. The tags for new memos (none by default) go only on memos Memos creates, and `LibraryStore.setNewMemoTags` changes them in the manifest and the open store together. `LibraryStore.setPlace` moves nothing in Marfa: it fills the copy again for the other tier with `WorkingCopy.hydrate`, which keeps every queued write, and only then swaps the manifest and the open store's place in one step, so a copy that can't be filled (offline, signed out, refused) leaves everything as it was. A fill that fails after it started has cleared the copy, so it says the place is being restored rather than that nothing changed. A copy left holding another tier than the manifest's, by that or by a crash between the fill and the manifest write (the copy's `status().sliceTier` says which), is filled again for the place when the store opens, when Marfa next answers and when the same place is chosen again; Settings says so, and moving out refuses until it is done. A memo with text still on its way when the place changes stays in Marfa and in the queue, and Memos no longer shows it; a memo Marfa refused stays shown whatever the place. Writes go to the working copy's queue and reach the server when it can be reached. Images are `core.file.image` items attached to the memo, found again through their `attached-to` edges. Tests never read the keychain: `MARFA_API_URL` and `MARFA_API_KEY` stand in for a sign-in. A keychain that can't be read never stops the library: the copy opens offline and Settings shows the problem. The Storage tab's words come from `StorageContent`, apart from any view, and a Debug build shows any of its states from fixed values under `MEMOS_STORAGE_PREVIEW`.
- One rule, `TextRule.decide`, decides every write over text another place may have changed, and no path decides on its own:
  - The texts match, or only the other side changed: nothing is sent.
  - Only this side changed: it is written.
  - Both changed, or the other side no longer holds the memo, refused the text or won't take it: the other side's text stays and this side's becomes a separate memo.
  - A side changed when its text differs from the text both last held. When that is unknown, a text that differs counts as changed on both sides, so neither is written over; file times and server clocks never decide. Text is given up only at a sign-out without copying that shows it.
  - It runs in the app's save and the conflict answer (`MarfaMemoStore.update` and the file store's `update`), on an edit Marfa refused or holds back, or whose memo was deleted elsewhere (`keepLostEdits`, before every move out), and on moving in (`bring`), and in the Append to Memo intent, which saves its text as a new memo when the memo changed or was deleted elsewhere. An accepted or merged edit needs nothing; a conflicted one is kept apart by Marfa's conflicted copy. `TextInterleavingTests` replays seeded random sequences of these events against the invariant that no typed text is lost.
- `TextRule.unsent` reads one memo's queued texts, answered or not, and is the only reader of text in the queue: the newest text not yet taken by Marfa, and the edits Marfa won't take: each edit it refused or holds back, unless a later edit from this Mac was typed over it. Each becomes a memo of its own. A write not yet answered, or blocked on the credential or a spent key, stays the memo's text, since Marfa may still take it; a dead write, or one blocked for any other reason, is held back, because only a release sends it and Memos releases only spent keys. The copy keeps showing a held edit until it is let go of, or, for a dead one, until Marfa takes a later edit, which was typed over it, so every later edit was typed over it or over that edit, and it isn't kept; the core sends that later edit as it stands, in the same drain. The copy shows a refused edit only until the refusal is recorded, so a later edit was typed over it only if it was queued before the refused write's `answeredAt`; when either time is missing, or the later edit's `queuedAt` is before the refused one's because the clock went back, both are kept, a duplicate rather than a loss. Everything that asks what the queue holds (the memos Marfa refused, `keepLostEdits`, `textLeftBehind`) reads it, so a move out carries every memo's newest typed text in whatever order drains, answers and the freeze come. A write returns the memo as queued, with the text saved, whatever the copy shows by then.
- A memo whose create Marfa refused stays a memo: it is read from every write the queue keeps for it, answered or not, the editor shows why Marfa refused it, a change sends it again under its ID, deleting it lets go of its writes, and a move out copies it. Letting go discards a refused write and withdraws a held one, which puts back the row Marfa holds, so a held edit is withdrawn only once its text, or a later one typed over it, is kept or taken by Marfa, never while a later text may still be sent. A write that can't be let go of yet, because it is unanswered, a write waits behind it or the server can't be reached, counts for nothing and is let go of later; a held one is told in Settings. Settings counts the changes that stay queued and can't be sent, by why: Marfa refused them, Marfa refused or holds back a change to an accepted memo's tags or images, Marfa holds them back, or they wait for a sign-in, with each write waiting behind one counted with it (`MarfaStatus.stuck`), and counts apart the writes that can still go (`MarfaStatus.waiting`). A write on a spent key waits for a sign-in like one on a refused credential, and the next sign-in releases it under a fresh key (`queue.release(reason: .keySpent)`). A refused or held change to tags or images is let go of once Settings has shown it, so the memo shows what Marfa holds; until then a favorite Marfa didn't take shows as not saved. A kept edit's memo takes an ID made from the write's ID and time, so a relaunch before the write is let go of finds that memo instead of keeping the edit twice.
- Moving into Marfa fills the copy first and refuses offline, and refuses when a retired library exists that can't be read. A memo the copy holds as this place's memo is judged by the rule against the body the retired copy held when the memos left; without one, a different text is kept as a separate memo. Every other memo gets a new ID, which the app follows; items only in Marfa stay. Moving out freezes the copy (no drain, no updates), keeps the edits Marfa refused or holds back as memos, copies every memo with the newest text queued for it, and refuses if text would still be left in the queue: an edit Marfa won't take that it couldn't keep, or a text Marfa may still take for a memo the copy no longer shows. One waiting for the credential or on a spent key asks for a sign-in, and goes at the first drain after it. Any other stop thaws and drains, so trying again works once Marfa has answered that text, which needs Marfa to be reachable. Signing out without copying (`leaveMarfa(confirming:)`) refuses while an earlier retired library exists, and unless the writes shown are still all that is unsent, lets no open or write land in the copy it removes, loses exactly those writes and starts an empty library inside Memos; a copy that can't be removed stays as the retired library.
- The app and App Intents share this store and its process-shared lock.
- Keep the protocol small so another store can stand behind it. Do not add fields for sync, tags or folders.

## Distribution

- The app ships through TestFlight and the App Store with the Xcode Cloud Release workflow, triggered by `vX.Y.Z` tags on `main`. Use a manual archive only as a fallback, and keep Cloud's next build number above every uploaded build.
- There is no command line tool. Do not add one.
- Do not restore a direct-app updater, TextPad code, document registration or transitional integration. Preserve existing library paths.
- A release is complete only after processing, internal tester availability and an installed smoke check.

## Shared editor integration

InkKit owns Markdown preservation, editable tables, clipboard conversion and optional managed images. Keep native storage and document lifecycle in this app. Await a fresh, scoped snapshot before any action that depends on current text; a script failure must retain the document and the clipboard. Consumer tests check the package facade, and engine regression tests belong in the InkKit repository.
