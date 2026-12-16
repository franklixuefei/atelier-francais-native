# Xcode, App Store and direct Mac release runbook

The Store release targets one App Store Connect app record for iPhone, iPad, and native Mac. The [standalone Mac DMG lane](#standalone-mac-dmg) can proceed in parallel; neither channel's verification or release authorizes the other. Guest study must work offline. Learners who opt in to private iCloud sync must be able to resume supported study across devices on the same iCloud account without a separate Atelier login. The v1 scope includes the five built-in Extended paths, not arbitrary imports or downloads. Use installed French Device Voice with fixed speed per utterance and the existing word highlighting. The approved recording catalog is empty; do not ship historical clips. Any future recording must be explicitly cleared for its distribution channel.

**Current status: cloud off.** Checked-in Debug and Release are runnable for offline guest study and optional online course downloads. Previous cloud-off archives and TestFlight builds verify only their recorded scope, not the intended release. Separately approved [CloudDebug](README.md#test-device-icloud-in-clouddebug) runs use an isolated Development bundle and container; they are not distribution builds. Keep the current defaults and capabilities unchanged until separately authorized, and hold the intended release for the [live playback](#close-the-live-gates-on-the-reviewed-candidate) and [account and sync gates](#future-account-enabled-release). This runbook does not authorize provisioning, production CloudKit changes, creating a listing, upload, App Review submission, or release.

## Verify the source and the app that actually ran

1. In the Git checkout Xcode is using, check the repository, commit, and local changes. Compare with live protected `main` or the full SHA of the specific QA candidate. A match to `main` proves the commit, not the absence of local changes.

   ```sh
   git remote get-url origin
   git rev-parse HEAD
   git status --short --untracked-files=all
   gh api repos/franklixuefei/atelier-francais-native/branches/main --jq .commit.sha
   ```

   Xcode Run builds the working tree; it does not fetch Git. If the checkout is behind, deliberately update only a clean `main` with the expected remote, using `git fetch origin refs/heads/main:refs/remotes/origin/main` followed by `git merge --ff-only origin/main`. Recheck the SHA after the update. If there are local signing, scheme, or source edits, stop and choose how to preserve them, or use a separate clean checkout of the verified revision. Do not reset, stash, switch the scheme or team, or overwrite a dirty checkout just to make it match. Record intentional overrides locally without sharing paths, credentials, or signing identifiers. For an exported source snapshot without Git, use the recorded source SHA and verify its contents against that tree; otherwise record the source as unverified.

2. Open `AtelierFrancais.xcodeproj` from that checkout. In **Edit Scheme → Build**, check that the app builds for Run, and confirm the Run configuration and intended destination. Use `AtelierFrancais` for the regular local app, not a preview or Cloud DEV scheme. After **Product → Run**, check the latest entry in **Report navigator** for the configuration and built product, and confirm the running app and destination in the debugger or on the intended device. A successful build alone does not prove the app launched.

3. Record the full source SHA, relevant local changes or overrides, Xcode version, build configuration, destination model and OS, bundle ID, `CFBundleShortVersionString`, and `CFBundleVersion` from the actual product’s `Info.plist` (`Contents/Info.plist` on Mac). The version and build numbers do not identify a commit. When checking a staged simulator install, compare its executable and relevant resources with the product from that build; include the app’s `.debug.dylib` if present. If a debugger is attached, `image list -u -f` in LLDB shows loaded paths and Mach-O UUIDs. Compare the matching architecture with `xcrun dwarfdump --uuid "$binary"` against the built executable and debug dylib. This ties the running code to a built product; the Git check ties the build input to source. Record hashes or UUIDs, not private paths.

Never launch a Mac packaging-only build. Use a `CompileOnly` bundle ID at build time. For an approved isolated Mac QA run, assign a distinct `SealedQA` ID only to the separate staged copy before sealing it. Before opening, verify the exact path, executable hash, strict seal, required sandbox entitlements and cloud-off configuration. Do not open by display name or a bundle ID shared with a build product. Confirm the process comes from the staged bundle before interacting; a post-launch check alone cannot prevent startup from opening a shared profile.

## Close the live gates on the reviewed candidate

Resolve substantive review findings and required checks before protected merges. Recheck only behavior affected by changed source. Keep scoped blockers open: verify **Save goals** with the actual number pad on current and older iOS; see the approved icon on Home Screen and Dock, not just in bundle metadata; exercise Library and Settings on compact and wide screens, including preserving an in-progress Duo route across folds; check fresh welcome, Skip and replay, and account lifecycle behavior in their intended builds. Don’t replace user data or count mock tests, archive inspection, or a different revision as a live pass.

The smallest first-party path is a hands-on Xcode/Device Hub run on the staged isolated candidates, with [Accessibility Inspector](https://developer.apple.com/documentation/accessibility/accessibility-inspector) available for screen audits. There is no app UI test target today. If a specific gate needs repeatable automation, use a small Xcode UI Testing Bundle in a disposable checkout with a synthetic simulator profile and `XCUIApplication`; an [accessibility audit](https://developer.apple.com/documentation/xcuiautomation/xcuiapplication/performaccessibilityaudit(for:_:)) can supplement that test. This cannot substitute for testing actual VoiceOver, hardware input, Duo poses, or signed CloudKit behavior. If no supported live path is available, record that gate as blocked rather than adding a general-purpose harness.

**Device Voice speed and word highlighting:** On signed iPhone, iPad, and native Mac, test a former recording match such as `le café`, a passage, and the Settings preview with an installed French voice. Check that both speed pickers remain visible but disabled after speech handoff and that a menu opened earlier cannot save a new speed. Verify restoration on Finish, Stop and interruption, Replay at a newly selected speed, and word highlights at a fixed speed. With no eligible French voice, check install/refresh guidance, offline text study and dictation's text-recall fallback; Automatic must not silently use an excluded voice. Record voice, OS, source revision and outcome. Injected tests and screenshots do not close this live gate. Keep the native Mac loudness check separate.

**Verified recording payload only:** Inspect the actual iPhone/iPad and Mac Release `.xcarchive` app bundles recursively, and check exported Store products before submission. With the current empty catalog, neither may include any historical MP3, the `Recordings` directory, its provenance or license resources, or the `AtelierSpeech` resource bundle. Confirm the bundled Automatic voice policy is still present. If a clip is later verified for both Stores and explicitly included, compare the exact shipped assets and required credits across both products; verify that its exact prompt plays offline without a voice and allows live speed changes, while an unlisted prompt still uses Device Voice with the speed lock. Local package checks do not prove archive contents.

## Handoff for both App Stores

**Verified offline packaging:** With Xcode 27.2, the reviewed [#33](https://github.com/franklixuefei/atelier-francais-native/pull/33) archives (`4926385bc8f48bfaae17b5e9ead3d91f29648c17`) contain typed orientation arrays (three on iPhone, all four on iPad), preserve launch and scene metadata without requiring full screen, and include a universal Mac dSYM matching the arm64 and x86_64 executable UUIDs. [#34](https://github.com/franklixuefei/atelier-francais-native/pull/34) (`debfa50c3ed9434194cca0d41c0ab7d0a25df405`, landed on `main` at `4dffa54ae0168a71d1c76f8db2dc4de4868b23c0`) preserved those checks and put `AtelierCloudEnabled = NO` and the existing example container into the processed default Release plists on both platforms. Default Debug plists also stayed cloud-off. The no-signing archives verify packaging, not signed behavior; the synthetic `YES` overrides produced standalone plists only, not runnable apps or CloudKit evidence.

**Paired compile-only check, after authorization:** Use one frozen source snapshot and the shared `AtelierFrancais` Release scheme. Run one unsigned archive for generic iOS (`iphoneos`, covers both iPhone and iPad) and one for generic native macOS (`macosx`, not Catalyst). Give each its own private DerivedData, local package directory, result bundle, archive path and distinct `CompileOnly` bundle ID. Keep `ATELIER_CLOUD_ENABLED=NO`, signing disabled, and the team, identity, profiles and entitlements unset. Use only bundled local packages, with automatic package resolution and updates disabled. Check cloud-off plists, iOS device families and orientations, both minimum OS values, native Mac slices, matching executable/dSYM UUIDs, and relevant packaged resources. Do not launch, sign or export these archives. The prior unsigned rehearsal is not verification of a new source snapshot, an effective sandbox, or live sync.

1. **Confirm distribution identity.** Under the owner's Individual team, confirm the explicit App ID and shared bundle ID are eligible for [one record with iOS and macOS platforms](https://developer.apple.com/help/app-store-connect/create-an-app-record/add-platforms/). The iOS build must support iPhone and iPad; the Mac build must be native. Keep the DEV bundle, credentials, entitlements and data out of v1.

   **Confirm native-only Mac availability for v1.** In App Store Connect → Pricing and Availability → [Apple Silicon Mac Availability](https://developer.apple.com/help/app-store-connect/manage-your-apps-availability/manage-availability-of-iphone-and-ipad-apps-on-macs-with-apple-silicon), confirm **Make this app available** is off for the iPhone/iPad app. Separately, in [TestFlight → internal tester group → Settings](https://developer.apple.com/help/app-store-connect/test-a-beta-version/test-iphone-and-ipad-apps-on-macs-with-apple-silicon), confirm **Test iPhone and iPad apps on Apple silicon Macs** is off. QA is still required on iPhone, iPad, and native macOS; defer the iPad-on-Mac prototypes without marking their issues fixed. Neither setting submits a build for review or releases it.

2. **Validate both signed products.** With separate authorization, prepare iOS device and native macOS `.xcarchive` products from the exact reviewed candidate. Follow the [Mac installer staging and permission check](#mac-app-store-installer-private-staging-and-permission-check) below. Record the approved bundle ID, version/build, signing team, and platform profiles. Use `codesign --verify --strict "$app"` and `codesign --display --entitlements - --xml "$app"` to inspect the effective grants. For the current cloud-off baseline, verify `AtelierCloudEnabled = NO`, no Sign in with Apple or iCloud entitlements on either platform, and the Mac Release grants from [`macOS-Local.entitlements`](AtelierFrancais.xcodeproj/macOS-Local.entitlements): [App Sandbox](https://developer.apple.com/documentation/security/app-sandbox), [user-selected import and export](https://developer.apple.com/documentation/security/accessing-files-from-the-macos-app-sandbox), and outbound GitHub requests. For a future authorized opt-in candidate, verify both packaged plists, effective entitlements and profiles against the approved production app identity, container and grants, including those Mac sandbox requirements. Do not copy Cloud DEV signing settings or treat unsigned inspection as signed behavior. Check the icon, privacy manifest, symbols and platform support. [Organizer → Validate App](https://developer.apple.com/documentation/xcode/distributing-your-app-for-beta-testing-and-releases) is an initial check, not App Review.

3. **Verify release behavior with synthetic data.** On signed iPhone/iPad and native Mac, verify offline guest study and resume, language and appearance, and that leaving sync off does not block study. Check import, export and reset on disposable data, including native Mac file access under App Sandbox. Check the optional GitHub route with no account and its offline fallback. For the opt-in candidate, also verify the account and sync gates below on both signed products. Reset is not erasure. Do not use DEV profiles or real learner data. Native Mac TestFlight download is a follow-up, not a release gate; signed native Mac core, accessibility and French playback loudness QA on its separately approved route still gates release.

4. **Review privacy and accessibility on the stabilized candidate.** Verify the archive privacy report, policy URL, App Privacy answers and export compliance against actual v1 behavior. Run one integrated live common-task audit on iPhone, compact and wide iPad, and Mac, covering both interface languages where affected, as well as relevant Duo poses and older OS risks. Record expected versus observed results for VoiceOver and meaningful speech, keyboard access, large text, contrast and non-color cues, Reduce Motion, touch targets, and non-audio study. Claim an [Accessibility Nutrition Label](https://developer.apple.com/help/app-store-connect/manage-app-accessibility/overview-of-accessibility-nutrition-labels/) only on a device where its common tasks actually meet Apple’s criteria.

5. **Prepare the owner’s release decision.** Confirm ownership and agreements, platform descriptions, screenshots and selected builds, privacy and support URLs, review contact and accurate instructions for offline study, optional sync and in-app removal of iCloud study data. Confirm each platform’s App Review and release status separately. Select **All Countries or Regions** including future eligible storefronts only when authorized. A customer’s storefront, device compatibility and local laws still govern access; check per-country status using [Apple’s availability guidance](https://developer.apple.com/help/app-store-connect/manage-your-apps-availability/manage-availability-for-your-app-on-the-app-store/) and applicable requirements such as [China mainland compliance](https://developer.apple.com/help/app-store-connect/manage-compliance-information/view-china-mainland-compliance-information/). Stop before any upload, App Review submission, or release unless the owner explicitly approves that action. TestFlight testing or approval is not authorization for final App Review submission.

### Mac App Store installer: private staging and permission check

**ITMS-90255:** The first Mac Store installer was rejected because its BOM and raw payload both listed `Contents/_CodeSignature/CodeResources` and its `._CodeResources` sidecar as root-owned `0600`. The archive already had a `0600` seal after inheriting `umask 077`. The replacement archived under `umask 022` in a private `0700` directory; its exported package listed both files as `0644`. An extracted app that verifies for the extracting user is not proof that other users can read the installed seal.

The archive command and cloud-off settings below are the verified baseline procedure, not authorization or a recipe for enabling sync. An approved opt-in candidate must use the same permission and signing checks with its separately verified production configuration.

1. **Archive privately without restricting installed files.** From the clean reviewed checkout, set `$stage` to a fresh absolute output path and the `APPROVED_*` variables to the separately authorized release values. Keep the enclosing directory private; set the mask only for the archive process. Use the existing approved signing assets, without provisioning updates.

   ```sh
   mkdir -m 700 "$stage" &&
   (
     umask 022
     xcodebuild -project AtelierFrancais.xcodeproj -scheme AtelierFrancais \
       -configuration Release -destination 'generic/platform=macOS' \
       -derivedDataPath "$stage/MacDerived" -archivePath "$stage/Atelier-Mac.xcarchive" \
       -disableAutomaticPackageResolution -skipPackageUpdates \
       MARKETING_VERSION="$APPROVED_VERSION" CURRENT_PROJECT_VERSION="$APPROVED_BUILD" \
       PRODUCT_BUNDLE_IDENTIFIER="$APPROVED_BUNDLE_ID" ATELIER_CLOUD_ENABLED=NO \
       DEVELOPMENT_TEAM="$APPROVED_TEAM_ID" archive
   )
   ```

   In the archived app, `find "$app" \( -type f ! -perm -004 -o -type d ! -perm -001 \) -print` must succeed with no output: every regular file needs other-read and every directory needs other-execute. Confirm `Contents/_CodeSignature/CodeResources` exists, check its mode and any sidecar, and verify the archive's seal and identity as above. With separate export approval, use Organizer's **Distribute App → Custom → App Store Connect → Export** into fresh output under `$stage`, not **Upload**. Retain the approved version/build.

2. **Check actual installer permissions before delivery.** Set `$pkg` to the absolute path of the exported `.pkg`. Use `xar -tf "$pkg"` to identify the app component containing `Bom` and `Payload`, then set `$component` to that internal directory name. List the modes and numeric owners recorded in both sources without unpacking the app:

   ```sh
   (
     set -eu
     umask 077
     scratch=$(mktemp -d "$stage/installer-check.XXXXXX")
     cd "$scratch"
     xar -xf "$pkg" "$component/Bom" "$component/Payload"
     lsbom -p Mfug "$component/Bom" > bom-modes.txt
     LC_ALL=C tar --numeric-owner -tvf "$component/Payload" > payload-modes.txt
     printf 'Permission listings: %s\n' "$scratch"
     failed=0
     for listing in bom-modes.txt payload-modes.txt; do
       test -s "$listing"
       awk '
         substr($0, 1, 1) == "-" && substr($0, 8, 1) != "r" { print; bad=1 }
         substr($0, 1, 1) == "d" && substr($0, 10, 1) !~ /[xt]/ { print; bad=1 }
         END { exit bad }
       ' "$listing" || failed=1
     done
     exit "$failed"
   )
   ```

   Confirm both listings cover the install paths, with zero regular files missing other-read and zero directories missing other-execute. Verify the seal and any `._CodeResources` entry explicitly in both listings. Check the payload root's actual mode in the payload listing; a `.` placeholder with no mode in the BOM is not an installed directory mode. If the export has additional app-installing components, inspect each; stop if you cannot read the actual modes or account for the installed paths. The outer package's mode, XAR container modes, and an owner-extracted app do not establish installed permissions.

3. **Verify the same package's signed identity and seal.** Run `pkgutil --check-signature "$pkg"` and confirm the Mac App Store installer certificate (the verified export used **3rd Party Mac Developer Installer**), Apple chain, and approved team. Expand with `pkgutil --expand-full` into a new path in private scratch for signature inspection only; do not install or use the expanded app's modes as evidence. On that app, run `codesign --verify --strict --deep --all-architectures -R='anchor apple generic' "$exported_app"`. Inspect signer and effective entitlements on both slices: expect Apple Distribution, the approved team and bundle, the three Mac sandbox grants above, and no debugger grant. For the cloud-off baseline verify no Apple sign-in or iCloud grants and `AtelierCloudEnabled = NO`; for an authorized opt-in candidate compare the packaged plist and effective grants with the approved production configuration. Verify any embedded Store profile against the team and bundle; its allowlist is not the app's effective entitlements. Confirm the native platform, approved version/build, and executable UUIDs matching the archive dSYM. Record package and exported executable SHA-256 hashes, seal modes and check results. Failure means stop and preserve the artifacts, not `chmod`, re-sign, or repack a sealed product. A fresh archive/export requires approval; a local pass is not proof of Apple acceptance.

## Standalone Mac DMG

The direct download is a native universal app and an **Applications** shortcut on a read-only disk image. Users drag the app into Applications; there is no installer package, privileged helper, or service. This lane needs its own Developer ID export, notarization, install and release approvals. A Store export, TestFlight build, or CloudDebug app is not an input.

1. **Approve the distribution identity and capability.** The owner supplies a valid **Developer ID Application** identity through Apple’s normal signing workflow, not a Mac Installer or Store identity. [Apple lists CloudKit as supported for Developer ID](https://developer.apple.com/help/account/reference/supported-capabilities-macos); this does not authorize a particular app or container. The direct app must retain App Sandbox and the same opt-in private CloudKit goal; do not ship a cloud-off substitute. Confirm the explicit Developer ID App ID, provisioning profile, **Production** CloudKit container and schema deployment, and which signed Store/test peer may use that same container. Review whether to use an existing bundle ID or a separate one, including install collisions, sandbox/data isolation, upgrades and cross-channel enrollment. Do not reuse DEV profiles or point the direct build at Development to make it pass. If Apple does not authorize the required entitlement on the selected Developer ID profile, hold the distribution lane rather than dropping sync or loosening protections. See [Apple’s Developer ID guidance](https://developer.apple.com/help/account/certificates/create-developer-id-certificates/) and [provisioning technote](https://developer.apple.com/documentation/technotes/tn3125-inside-code-signing-provisioning-profiles).

2. **Export an app, then package locally.** With separate approval, archive the reviewed native Release source for both Apple silicon and Intel. In Xcode Organizer use a Developer ID **export**, not an automatic upload; choose the approved explicit profile, bundle, version/build and Production CloudKit settings. The export must be signed with hardened runtime and a secure timestamp, and contain an unexpired, matching embedded profile. Keep the checkout and export private; readable app file modes belong inside a private staging directory, as with Store archives. Do not re-sign an invalid app in the packager.

   From the reviewed checkout, with Python 3.11+ and installed Xcode tools, use a new private output directory under an existing one:

   ```sh
   python3 scripts/package_standalone_mac.py "$EXPORTED_APP" "$PRIVATE_OUTPUT" \
     --team-id "$APPROVED_TEAM_ID" --bundle-id "$APPROVED_BUNDLE_ID" \
     --container "$APPROVED_PRODUCTION_CONTAINER" --version "$APPROVED_VERSION" --build "$APPROVED_BUILD"
   ```

   The tool checks both Mach-O slices, Developer ID signature, hardened runtime/timestamp, effective sandbox and CloudKit entitlements, embedded profile metadata, current app-only resources and exclusion of historical recordings. It copies the export with `ditto`, makes a compressed `UDZO` image, mounts it read-only without opening Finder, verifies the layout, compares file hashes/modes and checks the mounted app seal before detaching. It does not sign, upload, install or launch anything. It writes an **UNNOTARIZED** image and a private packaging receipt. A failed run can leave private diagnostic staging; do not distribute it or rerun into the same path. These checks do not establish that Apple will accept the app or that the production account route works.

3. **Sign the image, notarize and staple only with approval.** Work on the verified DMG, without changing the embedded app. Give the image a signing identifier distinct from the app (for example, the approved bundle ID plus `.dmg`). Once the owner has set up an authorized local `notarytool` Keychain profile, follow [Apple’s direct packaging workflow](https://developer.apple.com/documentation/xcode/packaging-mac-software-for-distribution) and sign the image with a secure timestamp:

   ```sh
   codesign --sign "$DEVELOPER_ID_IDENTITY" --timestamp --identifier "$DMG_SIGNING_ID" "$DMG"
   codesign --verify --strict "$DMG"
   xcrun notarytool submit "$DMG" --keychain-profile "$NOTARY_PROFILE" --wait
   ```

   Notarize only the outermost file (this DMG). Stop unless Apple reports **Accepted** for that exact image. Keep the submission ID and any diagnostic log private; don't blindly resubmit an uncertain request. With approval, staple and validate the ticket, verify the signature and the image checksum again, then record the **final** file hash (the packaging receipt's earlier hash is not the signed and stapled hash):

   ```sh
   xcrun stapler staple "$DMG"
   xcrun stapler validate "$DMG"
   codesign --verify --strict "$DMG"
   hdiutil verify "$DMG"
   shasum -a 256 "$DMG"
   ```

4. **Test the distributed artifact and release it separately.** On a clean authorized Mac or QA login, use the exact signed and stapled image as a quarantined download with Gatekeeper left on. Open the DMG normally, drag the app to Applications, eject, and launch the installed copy normally. For diagnostics use `syspolicy_check distribution "$INSTALLED_APP"` where available; an assessment alone is not an install test. Verify fresh install, offline guest study, Device Voice, upgrade/replacement and coexistence behavior for the approved bundle identity. Run the [account and sync gates](#future-account-enabled-release) with the standalone app and the approved peer before claiming cross-channel sync. Verify that an ordinary launch starts with sync off; do not use real learner data in QA. Only after approval publish the final notarized artifact and its SHA-256 with the release notes. Test retrieval of the published bytes separately. This lane neither submits a Store app nor changes its release schedule.

## Future account-enabled release

These are gates for the intended opt-in v1 release. The candidate uses device iCloud and writes directly to the app’s private CloudKit database; it has no separate Atelier sign-in or hosted backend. Checked-in Debug and Release remain cloud-off. Authorized CloudDebug uses an isolated Development bundle and container, not production signing or data. Keep production sync and distribution on hold until the signed gates are verified.

- **Cloud setup and removal:** Verify separate confirmation for blank preparation, empty activation or joining an existing record, and version-bound removal. A disclosed private CloudKit record remains after removal with a fresh random version, format and Apple metadata, but no learner values. Offline copies remain. Verify that only an exact receipt can confirm an interrupted action, that the app does not repeat the write, and that old clients can neither recreate a missing record nor write to a replacement. No guest, test, unversioned, removed or old Apple/iCloud-pair data may be adopted automatically. A missing record, app-side cancellation, or a clean Development run alone is not proof of production removal.
- **Payload and cross-device progress:** On the separately authorized signed release candidate, exercise Original A1, **A1 Extended**, **A2 Extended**, **B1 Extended**, **A2 → B1 Bridge** and **French for travel · Extended** on devices using the same iCloud account. Each device must opt in and confirm the same active study record. The candidate’s schema-4 payload includes eligible daily progress and next-lesson choices for all six paths. Verify that **Earlier progress** (word reviews, checked verb results, and lesson-text read marks and Undo) stays with its original assignment, **Today** resumes the exact active assignment, and independent offline edits merge without reviving reset work. Make conflicting next-lesson choices offline; both options should be visible for resolution, the exact chosen lesson should reach the peer, and a started Today must stay unchanged. Verify that typed answers, drafts, generated Daily Reading content and completion, notes, lookup history, and imported or downloaded course data and progress never enter the payload. Offline fixture results do not close this live gate.
- **Consent and account isolation:** Verify that only a fresh confirmation for the current device iCloud account and exact record version and generation grants sync. Explicit setup or removal review may read the record before confirmation, but cannot enable sync or merge progress. An account switch or a legacy stored choice must not grant access. Test temporary unavailability, same-session reconnect, offline withdrawal and device iCloud sign-out. Preserve guest and unrelated local progress. Cancellation is not proof that an already submitted write could not commit.
- **Restore, reinstall and ordinary restart:** With separately approved disposable data on iPhone, iPad and native Mac, check an older backup made before withdrawal, including a same-device restore into the same iCloud account. Verify sync starts off after a restore, reinstall and an ordinary cold launch; an available local profile and matching iCloud alone must not trigger a learner read or write. The app does not try to tell these cases apart. Synthetic replay of an old preference is not a test of real backup, reinstall or process restart.
- **Signed release QA:** On both signed platforms, verify guest and opted-in flows, reconnect, account isolation, removal and fresh enrollment with disposable data and the approved production configuration. Do not assume a Development schema or an unsigned Release archive is Production evidence. Schema deployment, signed Production checks and any App Review submission each require separate authorization.

[Draft #18](https://github.com/franklixuefei/atelier-francais-native/pull/18) is a historical separate-login design, not an integration input. Do not merge it. The private candidate implements the replacement device-iCloud setup, join and removal lifecycle; it has not shipped, and synthetic checks do not verify signed Development or Production behavior.
