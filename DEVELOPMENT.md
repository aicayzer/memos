# Development

## Requirements

Xcode 27 or later, XcodeGen, Node.js and pnpm.

## Build and run

- `scripts/build_and_run.sh` builds and opens the isolated Debug app (Memos Dev). `--build-only` skips opening it, and `--verify` also checks that it stays running.
- `xcodegen generate` regenerates `Memos.xcodeproj` from `project.yml`. Commit both.
- In `editor/`: `pnpm install --frozen-lockfile`, `pnpm typecheck`, `pnpm test`, `pnpm build`.

The app build bundles the editor offline. The pre-build script rebuilds it only when a file in `editor/` is newer than `editor/dist/index.html`, so several `xcodebuild` calls in one run build it once.

## Test plans

The `Memos` scheme has two test plans and the `Memos UI Tests` scheme has one. Each sets a time allowance per test, so a hung test fails instead of holding the run.

| Plan | Runs | Per-test allowance |
| --- | --- | --- |
| `Unit` (default) | Every `MemosTests` suite. The suites that open windows skip themselves, so a local run puts nothing on screen. | 60 s (maximum 120 s) |
| `Full` | The same suites with `MEMOS_WINDOW_TESTS=1`, so the window suites run. CI runs this plan. | 120 s (maximum 240 s) |
| `UI` | `MemosUITests` | 180 s (maximum 300 s) |

```sh
xcodebuild -project Memos.xcodeproj -scheme Memos -configuration Debug -destination 'platform=macOS' \
  -testPlan Unit CODE_SIGNING_ALLOWED=YES CODE_SIGN_STYLE=Manual CODE_SIGN_IDENTITY=- DEVELOPMENT_TEAM= test
```

Use `-testPlan Full` to include the window suites, which open windows on the screen.

`TextInterleavingTests` replays seeded random sequences of edits, drains, refusals (of edits and of new memos), edits Marfa holds back until a release, the working copy draining by itself between two edits, deletions, archiving and changes in Marfa, moves and sign-outs against a stand-in server, and checks that every text typed on this Mac or in Marfa ends in a memo, in Marfa, or among the writes a sign-out showed and gave up. Each run prints its seed with the number of texts and how many were lost; the drain suite also prints how many writes Marfa held back, new memos it still holds back, memos another app archived and move outs that stopped. A failure names its seed and lists the steps; add the seed to the test's arguments to replay it. Background drains run between the steps, so a seed's steps can meet a different timing from run to run.

`MarfaLiveTests` has six tests. The first moves 20 memos and 2 images to a Marfa server and back. The second moves memos in again after changes on the Mac and in Marfa, with no copy of what Marfa held, and checks that each memo that differs is kept twice rather than written over. The third moves memos in again while the old copy still holds the text both last had, after another app touched every Markdown file, and checks that text, not file times, decides. The fourth moves memos to the feed, back, then into the library, where every memo takes a new ID. The fifth and sixth change the place with a write still queued, and check that the write is kept by the copy's hydration and reaches Marfa where it was written. Notes of the type already on the server show up as memos, so the tests check only their own memos and never change those notes. Each test deletes what it made. The suite runs only when the test runner passes a server address and key for a throwaway test instance, and skips otherwise:

```sh
TEST_RUNNER_MARFA_API_URL=SERVER_URL TEST_RUNNER_MARFA_API_KEY=API_KEY xcodebuild ... -testPlan Unit test
```

`MarfaLiveSignInTests` signs in through the device flow with exactly the scopes Memos asks for, then makes every kind of write Memos makes under that grant. It prints a code for the server's owner to approve in a browser, so it runs only when the runner also passes `TEST_RUNNER_MEMOS_LIVE_SIGN_IN=1`. The `Unit` plan stops a test after 120 seconds, so approve the code within about a minute and a half. Add `-only-testing:MemosTests/MarfaLiveSignInTests` to run it alone.

### UI tests

UI tests take over the screen, the keyboard and the clipboard. Run them only in an isolated session, never on a workstation in use. They fail at once unless `TEST_RUNNER_MEMOS_UI_TESTS=1` is set. They also check that the app under test is the Debug build (`com.withmarfa.memos.dev`) and that its store folder is new.

```sh
TEST_RUNNER_MEMOS_UI_TESTS=1 xcodebuild -project Memos.xcodeproj -scheme 'Memos UI Tests' -configuration Debug \
  -destination 'platform=macOS' CODE_SIGNING_ALLOWED=YES CODE_SIGN_STYLE=Manual CODE_SIGN_IDENTITY=- DEVELOPMENT_TEAM= test
```

The Storage settings screenshot tests (`StorageSettingsUITests`) run in no CI run. Run them by hand when the Storage tab changes, in the same isolated session and with the same warning: they take over the screen, keyboard and clipboard. This command runs only them and keeps the screenshots in a result bundle, which CI would discard on success:

```sh
TEST_RUNNER_MEMOS_UI_TESTS=1 xcodebuild -project Memos.xcodeproj -scheme 'Memos UI Tests' -configuration Debug \
  -destination 'platform=macOS' CODE_SIGNING_ALLOWED=YES CODE_SIGN_STYLE=Manual CODE_SIGN_IDENTITY=- DEVELOPMENT_TEAM= \
  -only-testing:MemosUITests/StorageSettingsUITests -resultBundlePath _tmp/StorageSettings.xcresult test
```

Open `_tmp/StorageSettings.xcresult` in Xcode to see the screenshots, one per scene in light and dark. Delete a result bundle you no longer need; xcodebuild refuses to write over an existing one.

A test that needs another app in front, such as the global shortcut test, activates Finder with AppKit and sends the key to it without querying Finder first. Every XCTest event costs about 10 seconds while the Memos editor runs, because the web view never goes idle, so keep the number of typed and keyed steps in a test small. A test that types waits first for the editor to be ready: the app sets the editor view's accessibility identifier to `editor.ready.<generation>` once the memo is loaded and the page holds keyboard focus, and to `editor.loading` while it is not. Posting a `CGEvent` would avoid the wait, but the test runner has no Accessibility grant to post one.

## Continuous integration

`.github/workflows/ci.yml` runs on GitHub-hosted workers on pull requests, on every push to `main` and by hand with `workflow_dispatch`. A public pull request never runs on a personal runner, and the macOS lanes fail at once on any runner that is not GitHub-hosted. `.github/workflows/codeql.yml` scans the workflows and `editor/` on pull requests, on `main` and weekly; the Swift sources are not scanned.

| Job | Runs on | What it checks |
| --- | --- | --- |
| `Changes` | Linux | `scripts/ci-scope.mjs` reads the diff of a pull request. A change to only prose, `design/`, `marfa/`, `.codex/` or `.gitignore` runs no lane below. A push or a manual run always runs every lane. |
| `Editor` | Linux | Format, typecheck, tests and build of `editor/` |
| `App` | macOS | Checks the generated project, builds the Debug app and runs the `Full` plan. Starts when `Editor` passes. |
| `UI` | macOS | Builds the Debug app and runs the `UI` plan in its own hosted session, without `StorageSettingsUITests`. Starts when `Editor` passes, beside `App`. |
| `Release build` | macOS | Builds the Release app. Runs only on a push to `main` or a manual run, never on a pull request. Starts when `Editor` passes, beside `App` and `UI`. |
| `CI result` | Linux | The one required check. It passes when every lane succeeded or was skipped by scope or by event. |

`App`, `UI` and `Release build` each build what they need, so none waits for another.

A new push cancels the running checks of its pull request. A run on `main` is never cancelled once it starts. A newer push to `main` waits behind it and may replace an older run that is still waiting, which loses nothing because every push runs every lane on the whole tree. A draft pull request runs only `Editor`, and its roll-up reports as `Draft CI`, so the required `CI result` stays pending until the pull request is ready. A failed `Editor` skips the macOS lanes and fails the roll-up. Test output shows in the job log as the tests run. Logs and result bundles upload only on failure, and expire after 7 days. Test screenshots and hierarchies are kept only for tests that fail.

The `main` run covers what a pull request leaves out: the Release build and the `UI` tests that cheaper tests cover. A pull request skips `testWrappedSelectionAndUnclosedWikiLinkSurviveRelaunch`, whose caret and selection checks `InkKitBridgeTests` repeats on the same text in the bundled editor and whose relaunch check two other UI tests make. The ruleset requires `CI result` but not an up-to-date branch, because `main` is tested after every merge. A red `main` is fixed forward at once.

CI never retries a test: a test that fails fails the run. A flaky test gets an issue and a fix at its cause, such as a wait for a readiness signal, never a retry or a longer timeout.

### Run times

- In runs from 31 October to 29 November 2026, prose changes took under 20 seconds and `Editor` under 30 seconds.
- Before this change, in runs sampled on 30 November 2026, `UI` took 17 to 20 minutes with a p90 of 18.4 minutes, and some runs stopped at the 20-minute limit. The Storage screenshots took about 5 to 7 minutes of that. A build plus the unit and window tests took about 7 to 15 minutes. The Release build took 11 to 22 minutes. These figures come from before the change; check them against the first `main` runs.
- The limits are 30 minutes for `UI` and `App` and 40 minutes for `Release build`.
- The global shortcut test still waits about 10 seconds for each key it sends to another app while Memos takes the key: XCTest waits for the targeted app to become idle, and no setting removes the wait. Keep such keys to a minimum in new tests.
