# Releasing

Little Memos ships as a Mac app through TestFlight and the App Store. Its App Store Connect record is **Little Memos** (Apple ID 6840661806), the bundle identifier is `com.withmarfa.memos`, and the installed app is named Memos. A public App Store release is planned; TestFlight is the channel today.

## What the repository holds

The repository holds everything that decides what a build contains: the version in `project.yml`, the post-clone hook in `ci_scripts/`, the validation and signing scripts in `scripts/`, and `.github/workflows/release.yml`. The Xcode Cloud product and workflow, the tester group, the build numbering and the App Store listing live in App Store Connect and Xcode, outside the repository. This page states what they must be. A checkout cannot show whether they are set up that way.

## App preparation

Use Xcode 27 and macOS 27. `project.yml` is authoritative; check in the generated project, shared schemes, plist files, entitlements, and package lockfile. Regenerate with `xcodegen generate`, as [DEVELOPMENT.md](DEVELOPMENT.md) describes; CI rejects differences. The `Memos` scheme archives the app.

Development builds have their own bundle identifier, icon, preferences, library, and shortcuts. For signing, see [Signing](#signing).

Before shipping, run native and editor tests, then exercise memo editing, search and focus, storage conversion, shortcuts, Settings, and App Intents on an isolated test machine. Keep GUI suites serial and use disposable libraries.

## Xcode Cloud

Configure one Xcode Cloud product for the **Little Memos** App Store Connect record, with a **Release** workflow:

- Start conditions: tag changes and manual starts for tags beginning with `v`. No branch, pull request, or scheduled starts.
- **Latest Release** for both Xcode and macOS, and clean builds. A pinned version stops working when Apple retires its image.
- The environment variable `APPLE_DEVELOPMENT_TEAM`, set to the signing team's identifier. The post-clone hook fails without it.
- One **Archive macOS** action using the `Memos` scheme, **Any Mac**, and **App Store Connect** distribution.
- One **TestFlight Internal Testing** post-action for **Internal Testers**.

If a run fails within seconds and shows no actions, open the run in App Store Connect. The run page names the cause, such as a retired Xcode and macOS combination, which the API doesn't report.

`ci_scripts/ci_post_clone.sh` runs on the worker before the build. It:

- Validates the tag against `MARKETING_VERSION` with `scripts/validate-release.sh`.
- Sets the build number from `CI_BUILD_NUMBER`.
- Writes the ignored `Config/Cloud.xcconfig`, which turns on automatic signing for the team.
- Installs Node.js and pnpm with Homebrew when the worker lacks them, for the bundled editor.

Cloud's build number is the only distribution counter, and the build number in `project.yml` does not decide it. Before each release, check the latest uploaded build in App Store Connect and Cloud's next build number, and keep Cloud's next build number above every uploaded build.

## Release steps

1. Bump `MARKETING_VERSION` in `project.yml`, run `xcodegen generate`, and commit the generated files. Run `scripts/validate-release.sh vX.Y.Z` with the matching version.
2. Merge the pull request after CI passes. Create the matching `vX.Y.Z` tag on `main` and push the tag.
3. The **Release** GitHub Actions workflow publishes the GitHub Release for the tag with generated notes. It fails if the tag doesn't match `MARKETING_VERSION` or isn't on `main`. Xcode Cloud starts from the same tag, archives the app, uploads it, and distributes it to internal testers. Confirm that the Cloud run used the tagged commit, then check App Store Connect for successful processing and availability to **Internal Testers**.
4. Install the build through TestFlight on the isolated test machine, and verify the version, app behavior, and library. A release is complete only after this check.
5. To publish on the App Store, submit the processed build for review in App Store Connect. The repository holds no listing text or screenshots; `scripts/screenshots.sh` prepares sample content for taking them.

Apple references: [project requirements](https://developer.apple.com/documentation/xcode/setting-up-your-project-to-use-xcode-cloud), [distribution workflow](https://developer.apple.com/documentation/xcode/creating-a-workflow-that-builds-your-app-for-distribution), [build numbering](https://developer.apple.com/documentation/xcode/setting-the-next-build-number-for-xcode-cloud-builds), and [internal testing](https://developer.apple.com/help/app-store-connect/test-a-beta-version/add-internal-testers).

## Signing

Xcode Cloud manages its own signing, as the post-clone hook sets it up. The rest of this section is for local and manual builds.

`scripts/render-local-signing.sh` writes the ignored `Config/Local.xcconfig` from variables that your credential manager supplies. Never edit or commit that file, and never commit signing identifiers.

| Variable | Use |
| --- | --- |
| `APPLE_DEVELOPMENT_TEAM` | Required. The signing team. |
| `ASC_KEY_ID`, `ASC_ISSUER_ID`, `ASC_PRIVATE_KEY` | The App Store Connect team API key, for provisioning and upload. |
| `MEMOS_SIGNING_KEYCHAIN`, `MEMOS_KEYCHAIN_PASSWORD` | Optional. A dedicated keychain for signing over SSH. |
| `APPLE_PROVISIONING_PROFILE`, `APPLE_DISTRIBUTION_IDENTITY`, `APPLE_INSTALLER_IDENTITY` | Manual archives only. The installed App Store profile, and certificate names if they differ from Apple Distribution and 3rd Party Mac Developer Installer. |

- **On a Mac that you're signed in to,** builds sign from the login keychain.
- **Over SSH,** the login keychain is locked, so name a dedicated keychain. The script unlocks the keychain and selects it with `OTHER_CODE_SIGN_FLAGS`. The keychain locks again in each new session, so build in the same credential-manager session. If the named keychain doesn't exist on the Mac, builds use the login keychain.

With the API key set, archive and export provision through the key instead of an Xcode account.

## Manual TestFlight fallback

Archive manually only when Xcode Cloud is unavailable, from a clean checkout that has no `Config/Cloud.xcconfig`:

```sh
scripts/archive-testflight.sh BUILD_NUMBER
scripts/upload-testflight.py build/TestFlight-BUILD_NUMBER/Export/Memos.pkg --wait
```

The archive script refuses an existing output directory and checks that every file in the app is readable by all users before export. The upload script writes the key to a private temporary file, removes it, and keeps logs private. If an upload's result is unclear, check App Store Connect before you retry. After a manual upload, raise Xcode Cloud's next build number above the uploaded one before the next Cloud release.
