# Xcode and App Store release runbook

The first public release is one App Store Connect app record for iPhone, iPad, and native Mac. It ships without Sign in with Apple or private iCloud sync. Study works offline; optional GitHub course downloads require a connection. Release through both App Stores first; prepare the matching account-free standalone Mac DMG last. Local QA builds and the isolated Cloud DEV app are not distribution builds. This runbook does not authorize provisioning, production CloudKit changes, creating a listing, upload, submission, or release.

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

## Handoff for both App Stores

**Verified offline packaging:** With Xcode 27.2, the reviewed [#33](https://github.com/franklixuefei/atelier-francais-native/pull/33) archives (`4926385bc8f48bfaae17b5e9ead3d91f29648c17`) contain typed orientation arrays (three on iPhone, all four on iPad), preserve launch and scene metadata without requiring full screen, and include a universal Mac dSYM matching the arm64 and x86_64 executable UUIDs. [#34](https://github.com/franklixuefei/atelier-francais-native/pull/34) (`debfa50c3ed9434194cca0d41c0ab7d0a25df405`, landed on `main` at `4dffa54ae0168a71d1c76f8db2dc4de4868b23c0`) preserved those checks and put `AtelierCloudEnabled = NO` and the existing example container into the processed default Release plists on both platforms. Default Debug plists also stayed cloud-off. The no-signing archives verify packaging, not signed behavior; the synthetic `YES` overrides produced standalone plists only, not runnable apps or CloudKit evidence.

1. **Confirm distribution identity.** Under the owner's Individual team, confirm the explicit App ID and shared bundle ID are eligible for [one record with iOS and macOS platforms](https://developer.apple.com/help/app-store-connect/create-an-app-record/add-platforms/). The iOS build must support iPhone and iPad; the Mac build must be native. Keep the DEV bundle, credentials, entitlements and data out of v1.

   **Confirm native-only Mac availability for v1.** In App Store Connect → Pricing and Availability → [Apple Silicon Mac Availability](https://developer.apple.com/help/app-store-connect/manage-your-apps-availability/manage-availability-of-iphone-and-ipad-apps-on-macs-with-apple-silicon), confirm **Make this app available** is off for the iPhone/iPad app. Separately, in [TestFlight → internal tester group → Settings](https://developer.apple.com/help/app-store-connect/test-a-beta-version/test-iphone-and-ipad-apps-on-macs-with-apple-silicon), confirm **Test iPhone and iPad apps on Apple silicon Macs** is off. QA is still required on iPhone, iPad, and native macOS; defer the iPad-on-Mac prototypes without marking their issues fixed. Neither setting submits a build for review or releases it.

2. **Validate both signed products.** Use the authorized distribution configuration to prepare separate iOS device and native macOS `.xcarchive` products. Follow the [Mac installer staging and permission check](#mac-app-store-installer-private-staging-and-permission-check) below. Record the approved bundle ID, version/build, signing team, and platform profiles. In each packaged plist verify `AtelierCloudEnabled = NO`. Mac Release selects [`macOS-Local.entitlements`](AtelierFrancais.xcodeproj/macOS-Local.entitlements) for [App Sandbox](https://developer.apple.com/documentation/security/app-sandbox), [user-selected import and export](https://developer.apple.com/documentation/security/accessing-files-from-the-macos-app-sandbox), and outbound GitHub requests. Use `codesign --verify --strict "$app"` and `codesign --display --entitlements - --xml "$app"` to confirm those grants on the signed Mac product and no Sign in with Apple or iCloud entitlements on either platform. An unsigned archive does not apply these grants. Check the icon, privacy manifest, symbols and platform support. [Organizer → Validate App](https://developer.apple.com/documentation/xcode/distributing-your-app-for-beta-testing-and-releases) is an initial check, not App Review.

3. **Verify release behavior with synthetic data.** On signed iPhone/iPad and Mac, verify offline study and resume, language and appearance, and no sign-in or sync UI. Check import, export and reset on disposable data, including native Mac file access under App Sandbox. Check the optional GitHub route with no account and its offline fallback. Reset is not erasure. Do not use DEV profiles or real learner data.

4. **Review privacy and accessibility on the stabilized candidate.** Verify the archive privacy report, policy URL, App Privacy answers and export compliance against actual v1 behavior. Run one integrated live common-task audit on iPhone, compact and wide iPad, and Mac, covering both interface languages where affected, as well as relevant Duo poses and older OS risks. Record expected versus observed results for VoiceOver and meaningful speech, keyboard access, large text, contrast and non-color cues, Reduce Motion, touch targets, and non-audio study. Claim an [Accessibility Nutrition Label](https://developer.apple.com/help/app-store-connect/manage-app-accessibility/overview-of-accessibility-nutrition-labels/) only on a device where its common tasks actually meet Apple’s criteria.

5. **Prepare the owner’s release decision.** Confirm ownership and agreements, platform descriptions, screenshots and selected builds, privacy and support URLs, review contact and instructions for offline study and optional course downloads. Confirm each platform’s App Review and release status separately. Select **All Countries or Regions** including future eligible storefronts only when authorized. A customer’s storefront, device compatibility and local laws still govern access; check per-country status using [Apple’s availability guidance](https://developer.apple.com/help/app-store-connect/manage-your-apps-availability/manage-availability-for-your-app-on-the-app-store/) and applicable requirements such as [China mainland compliance](https://developer.apple.com/help/app-store-connect/manage-compliance-information/view-china-mainland-compliance-information/). Stop before any upload, submission, or release unless the owner approves that action.

6. **Prepare the standalone Mac DMG last.** After the App Store releases, separately authorize signing the matching account-free app with Developer ID Application and notarizing and stapling the DMG. Verify install and first launch through Gatekeeper. Do not advertise future account or sync parity outside the Mac App Store.

### Mac App Store installer: private staging and permission check

**ITMS-90255:** The first Mac Store installer was rejected because its BOM and raw payload both listed `Contents/_CodeSignature/CodeResources` and its `._CodeResources` sidecar as root-owned `0600`. The archive already had a `0600` seal after inheriting `umask 077`. The replacement archived under `umask 022` in a private `0700` directory; its exported package listed both files as `0644`. An extracted app that verifies for the extracting user is not proof that other users can read the installed seal.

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

3. **Verify the same package's signed identity and seal.** Run `pkgutil --check-signature "$pkg"` and confirm the Mac App Store installer certificate (the verified export used **3rd Party Mac Developer Installer**), Apple chain, and approved team. Expand with `pkgutil --expand-full` into a new path in private scratch for signature inspection only; do not install or use the expanded app's modes as evidence. On that app, run `codesign --verify --strict --deep --all-architectures -R='anchor apple generic' "$exported_app"`. Inspect signer and effective entitlements on both slices: expect Apple Distribution, the approved team and bundle, the three Mac sandbox grants above, and no Apple sign-in, iCloud, or debugger grant. Verify any embedded Store profile against the team and bundle; its allowlist is not the app's effective entitlements. Confirm the native platform, approved version/build, `AtelierCloudEnabled = NO`, and executable UUIDs matching the archive dSYM. Record package and exported executable SHA-256 hashes, seal modes and check results. Failure means stop and preserve the artifacts, not `chmod`, re-sign, or repack a sealed product. A fresh archive/export requires approval; a local pass is not proof of Apple acceptance.

## Future account-enabled release

Keep account-enabled distribution and production sync on hold pending verified [marker-free deletion](https://developer.apple.com/help/app-review/guideline-reference/5-1-1-account-deletion): remove targeted cloud data and scoped local state without retaining an account-linked cloud deletion record. Observe pending and retry behavior through interruption, restart, unavailable iCloud and Apple revocation. Require evidence that already submitted work settles or cannot commit, stale clients cannot recreate the deleted profile or write to a fresh one, and an old delete cannot affect fresh enrollment. A missing record, app-side cancellation, or a clean Development run is not proof. Verify guest transfer separately; do not assume a DEV or draft schema is the final wire contract, and separately authorize schema deployment and signed Production checks.

[Draft #18](https://github.com/franklixuefei/atelier-francais-native/pull/18) is the superseded retained-marker design. Do not merge it. Keep it open as a reference until a replacement has been merged and verified to satisfy the marker-free contract; then link the replacement and close #18 as superseded.
