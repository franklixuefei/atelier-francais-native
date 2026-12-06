# Atelier français · native iOS and Mac

Open **AtelierFrancais.xcodeproj**, choose **AtelierFrancais**, select **My Mac** or an iPhone/iPad simulator, and Run. Xcode 16+ is needed for synchronized project groups; this source was built with Xcode 27.2 / Swift 6.4.2. Minimum runtime: iOS 17, macOS 14. No npm, network dependency, web server or separately downloaded course files are required.

The default Debug and Release configurations are **local-only** (`ATELIER_CLOUD_ENABLED = NO`, no CloudKit entitlements). They intentionally do not construct `CKContainer` or offer a nonfunctional Apple sign-in button. Study works offline without a development team. This is a source app, not an App Store release, signed installer or production deployment.

## Enable Apple sign-in and private iCloud

These steps require the owner's Apple Developer Program team. No team, credentials, certificates, portal changes or production schema changes are included.

1. In Signing & Capabilities select your team and an available bundle ID. Enable **Sign in with Apple** and **iCloud → CloudKit** for this multiplatform app. Associate the same explicit container on iOS and Mac. The example container is `iCloud.com.franklixuefei.AtelierFrancais`; replace it with one your team owns. Keep the entitlement container and `AtelierCloudContainer` Info.plist build setting identical.
2. Duplicate Debug into a **CloudDebug** configuration so the launchable local-only configuration remains available. Set `ATELIER_CLOUD_ENABLED = YES`. Set `ATELIER_ENTITLEMENTS = App/iOS.entitlements`, and add a macOS SDK condition with value `App/macOS.entitlements`. Enable automatic signing and select CloudDebug in a duplicate run scheme. Confirm the generated app actually has the Apple sign-in and CloudKit entitlements before running. Do not turn on the flag in an unsigned or unentitled process: Apple's container initialization can terminate it before an error is recoverable.
3. Build on a signed iPhone and signed Mac. On each, Settings → Apple account: **Sign in with Apple**, then enable private iCloud sync. This app sign-in is separate from the device's iCloud account. The two devices need both the same app Apple identity and the same device iCloud account. No name/email/token is stored; the opaque app user ID is in the local Keychain.
4. CloudKit uses the **private database**, default zone, record type `AtelierLearnerRecord`, with `payload` (Bytes) and `schemaVersion` (Int64). First verify development schema and writes. Before distribution, the owner must deploy that schema to production in CloudKit Console and use matching production entitlements/profiles. The provided entitlements explicitly use **Development** and must not be shipped as a production setup.
5. Record a word review on iPhone, Sync now, then Sync now on Mac: the exact reviewed word and next resume item must appear. Change a language/theme/goal and verify it on the other device. Turn off network on both, make independent word/verb/reading changes, reconnect and sync both twice; verify both edits survive. Test reset then reconnect an old offline device, local sign-out, credential revocation, iCloud-account change and quota/network errors. Passing local tests is not proof of these signed-device checks.

Sign-in opens an isolated profile keyed by **app identity + container-specific iCloud identity + store ID**. Guest work is never uploaded automatically. Sign-out/account notifications isolate the prior profile and return to guest study. An offline account-check failure keeps the previously cached profile usable but does not claim sync success. Identity verification must succeed before transport writes.

The **schema-2 cloud record is an explicit preferences/progress allowlist**, not a backup of the local profile. It contains the saved interface-language choice (`system`/`en`/`zh`), appearance choice, requested speech speed, goals, built-in path choice, reset epoch, stable built-in lesson/path/revision IDs, word/verb queue IDs, positions, checked correctness/completion and minimal resume/touched metadata, plus saved built-in word IDs. Send and receive both validate the allowlist. **No raw answers, drafts, generated passage bodies, lookup history, companion notes/references, imported courses or media are uploaded.** Device-local material is preserved when receiving progress. Imported/companion progress and personalized readings do not sync; a new device reconstructs bundled course content for shared built-in plans, not another device's personal passage.

Full local Codable replicas retain personal material for offline study and optional explicit backup export. Successful sync acknowledges exactly the written minimal revision. Per-field logical stamps and tombstones merge independent edits deterministically; reset epochs prevent old study work from becoming active again. Different offline daily plans are kept separately, with an explicit chooser, so positional outcomes never land on a different lesson. The transport uses conditional revision writes and the app retries at most three conflicts. Unsupported schema (including earlier experimental full-profile records), corrupt local/cloud state, a remotely deleted record and payloads over 512 KiB are explicit failures; earlier remote data is not silently overwritten or deleted. There is currently no repair/recreate UI for a remotely deleted/unsupported record and no automatic sharding for a profile over that limit.

## Study and speech

- Nine real authored A1–B1 lessons and all five source learning paths; full original vocabulary, lesson text, B1 self-checks, grammar notes, verb bank and reading scenes are bundled as `App/Core/Resources/course.json`. Content is AI-assisted, not textbook excerpts or a certified CEFR course.
- Today has one prominent exact resume action plus independently completable vocabulary, lesson text, daily reading and conjugation rows. Dates use the local calendar; skipped dates advance one lesson. Goals/path selection affect the next study date. First untouched day can explicitly switch starting paths.
- Interface language and appearance follow the device by default. English and Simplified Chinese use Apple's supported-language matching, including the per-app setting; unsupported languages fall back to English. Manual choices persist, and System returns to device matching without changing the lesson. French course material stays French. Sync transports the choices, not a device's resolved language/color scheme.
- Word cards, saved words, accent-insensitive bilingual lookup, accent/article-sensitive dictation and text recall, untimed word sprint/retry, repeated-mistake review and saved drill drafts/checks. Standalone browsing/drills do not complete today's cards.
- Native reader has optional translations, marked target-word meaning sheets, saved paragraph position and self-check drafts. Generated readings use the original grammatical scene slots and studied/saved/looked-up vocabulary; B1 uses labelled A2 scenes. Read/undo are independent. Switching requires a genuinely different unread passage.
- Exact matches use 47 offline **human word recordings**. Other words, examples, passages, self-check answers and verb forms use **AVSpeechSynthesizer** with installed French voices only. The app labels each source without giving away the source before a dictation answer is checked. Dictation can use a matching recording even without a device voice; otherwise it offers text recall when no voice is available. A known clip that fails does not silently change sources. No restricted XTTS/Piper clips, publisher recordings or microphone permission.
- Settings → Native French pronunciation shows installed French voices by name, locale and quality, plus Automatic (highest quality first, locale as tie-breaker) and a Device voice preview. Explicit choices stay device-local and affect synthesis only; they never substitute a different voice or speaker for a human clip. Download enhanced/premium French voices in device Accessibility → spoken-content/read-and-speak voice settings, then return to the app. Settings names vary by OS.
- Human recordings: Nicolas Vion (2006–2007), [Shtooka Project's Base Audio Libre de Mots Français](http://shtooka.net/audio-base/fra/), [CC BY 2.0 FR](https://creativecommons.org/licenses/by/2.0/fr/). Converted to 64 kb/s mono MP3, leading/trailing silence trimmed, and level normalized. No endorsement implied. See [AtelierSpeech](Modules/AtelierSpeech/README.md) and the bundled provenance for per-clip details. This attribution does not license the app code.
- One requested-speed picker in study toolbars and Settings controls the next Listen or Replay on either source: 0.5×, 0.75×, 1×, 1.25×, 1.5× and 2×. It persists through relaunch/reset and syncs as a numeric preference. It never retimes active audio. **Slower** plays once at the next lower preset without changing the preference and is disabled at 0.5×. Requested factors do not guarantee the same tempo across voices and recordings.
- iOS requests a playback/spoken-audio session only when playing. Headphone disconnection, interruption and backgrounding stop playback; speaker/headphone/silent-switch behavior and actual sound quality still need physical-device checks.

## Known differences from the web app

This is a substantial native port, **not full functional parity or a production-ready release**:

- Course import supports a validated preview and atomic install of **new text-only `.json` packs**. ZIP/audio packs, revision replacement, compatible path-update migration and their detailed web warnings are not implemented.
- Companion records can be edited, imported/exported and used as a daily path, but native companion JSON is its own schema; **web exports/browser IndexedDB are not migrated**. Native notes appear as learner notes, not textbook passages. Companion-entry deletion/reordering continuity is simpler than the web implementation.
- Mistake feedback is accent-sensitive but less granular than the web's multi-issue classification. Sprint uses typed recall rather than the web's word-game presentation.
- Reader position is paragraph-level, not character-level. Word meaning links cover authored marked targets, not arbitrary French selection.
- Reset hides the previous study epoch but retains tombstones/history for safe offline merges; it is **not data erasure**. Erase-all-data, cloud deletion, backup restore/import and account-profile migration UI are not implemented.
- Normal learner controls are EN/简体中文; system/cloud error messages and some diagnostic/import text remain English. App icon, App Store assets, privacy submission, production signing, VoiceOver audit, Dynamic Type matrix and older-OS testing are outstanding.
- Sync is foreground, debounced after edits and manually refreshable; no push subscription/background CloudKit refresh.

## Checks

`AtelierApp` composes the study store, account controller and pronunciation engine. SwiftUI presents their state and dispatches learner actions. The Foundation-only `App/Core` owns course data, planning, progression rules, reading generation, correctness and replica merge semantics. The main-actor `StudyStore` owns the current profile and atomically persists its replica before publishing edits. `AccountController` guards asynchronous work by account and profile generation; `CloudProjection` adapts only the schema-2 allowlist, and `AtelierCloud` supplies the Apple credential/private database adapters. `AtelierSpeech` owns both audio drivers and invalidates stale playback callbacks; the host owns audio-session lifecycle and local voice preference. Tests exercise domain rules, isolated profile files, injected cloud transport and injected audio drivers without the SwiftUI screens.

```sh
swift test --package-path .
swift test --package-path Modules/AtelierSpeech
swift test --package-path Modules/AtelierCloud
xcodebuild -project AtelierFrancais.xcodeproj -scheme AtelierFrancais \
  -destination 'generic/platform=iOS Simulator' -derivedDataPath DerivedData-iOS \
  CODE_SIGNING_ALLOWED=NO build
xcodebuild -project AtelierFrancais.xcodeproj -scheme AtelierFrancais \
  -destination 'platform=macOS' -derivedDataPath DerivedData-Mac \
  CODE_SIGNING_ALLOWED=NO build
```

Tests exercise actual course decoding, daily continuity and frozen goals, persisted resume, independent reading, logical-clock/tombstone/reset merges, separate offline plans, corrupt-file preservation, account partitions, bounded app/transport conflict round-trip, deleted-record protection, unsupported schema, private-material exclusion on both cloud directions, device-language matching and speed persistence/reset. Speech/CloudKit module tests use injected drivers/stores. They do not authenticate Apple accounts, hear audio, or prove live iCloud delivery.

Course export is an authoring tool in the original repository only: `node native/scripts/export-content.mjs` reads existing TypeScript/data and removes audio metadata. The ZIP is self-contained with its already-exported course; no export command is needed to launch it.
