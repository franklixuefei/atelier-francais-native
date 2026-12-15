# AtelierCloud

Independent Swift 6 library for native iOS/macOS Apple identity and private CloudKit record transport. No UI, hosted backend, learner-domain models, automatic merge, or local persistence. Apple sign-in and iCloud are deliberately separate: Apple sign-in identifies the app learner, while CloudKit stores records in the device's current iCloud account. The same app identity **and** same iCloud account, container and store ID are needed to see the same records on another device.

## Public integration surface

`AppleIdentityProvider` is a main-actor AuthenticationServices adapter. Pass the `ASAuthorization` from the app's `SignInWithAppleButton` completion to `identity(from:)`. No name, email, identity token or authorization code is needed. Persist the returned `AppleIdentity.userID` in the app's Keychain. A successful sign-in is not an assertion that iCloud is available. `credentialState(for:)` distinguishes authorized, revoked, not-found and transferred credentials; transferred identities require app-level reauthorization/migration rather than silently treating them as the old account.

```swift
import AtelierCloud

let identityProvider = AppleIdentityProvider() // On the main actor.
let store = CloudKitRecordStore(containerIdentifier: configuredContainerID)
let cloud = AtelierCloudClient(identityProvider: identityProvider, store: store)

let account = try await cloud.refreshAccount(identity: restoredIdentity, storeID: "learner-v1")
guard let scope = account.scope else {
    // Show separate account.apple and account.iCloud states; continue local-only.
    return
}
let remote = try await cloud.load(key: "learner", scope: scope)
let result = try await cloud.save(
    payload: encodedLearnerState, schemaVersion: 1, key: "learner",
    scope: scope, revision: remote?.revision
)
switch result {
case .saved(let saved):
    // Persist saved payload/revision as the acknowledged merge base.
    break
case .conflict(let server):
    // Merge local work with server and the durable old base; retry with server?.revision.
    // A nil server means deletion. Do not recreate automatically without reset/deletion semantics.
    break
}
```

`CloudScope` is Codable and identifies the app account + container-specific iCloud account + store. Partition the app's local cache, outbox and merge base by `scope.id`; do not copy the previous account's local state into a newly signed-in account without an explicit learner decision. `CloudRevision` is Codable and contains opaque CloudKit system fields bound to that scope and record key. Keep it with the exact acknowledged payload, including across launches/offline use. Store IDs are stable logical namespace IDs shared between iOS and macOS; changing the ID starts a different store. Schema evolution belongs in `schemaVersion`, not in the store ID.

The client checks account state before and after each operation and rejects obsolete in-flight results following a refresh or invalidation. It returns a confirmed Apple `.revoked` state without querying iCloud. On Apple credential revocation, including `AppleIdentityProvider.credentialRevokedNotification`, sign out locally, withdraw the saved sync opt-in, invalidate the account, and preserve the former profile. Observe Apple revocation once per app sign-in, not once per window, and disregard callbacks queued by a previous sign-in. A new explicit Apple sign-in does not carry forward the previous sync opt-in. On `CloudKitRecordStore.accountChangedNotification`, invalidate and reverify the account without assuming Apple sign-in was revoked. Also refresh on foreground. Notifications are not installed by this library; the app owns their lifecycle. Reads and writes already dispatched to CloudKit cannot be rolled back by invalidation, so failure is not proof that a write never committed. Keep local work and reconcile by fetching again after authorized sign-in and opt-in.

## Record and conflict contract

The private default zone contains deterministic, hashed record IDs, one per scope/key, with record type `AtelierLearnerRecord` and fields `payload` (Bytes) and `schemaVersion` (Int64). Payloads are opaque `Data`, limited to 512 KiB to leave room below CloudKit's record-size limit; schema versions must be positive. Unreadable/malformed records throw instead of returning empty progress. Unknown positive schema versions are returned unchanged: the app must reject unsupported schemas without overwriting them.

Every save uses CloudKit `.ifServerRecordUnchanged`; nil revision is create-only, not last-write-wins upsert. Updates restore the system fields and change tag of the exact loaded revision. The client accepts `.saved` only for the requested scope and key, schema, and exact payload bytes. A rejected acknowledgment does not prove that the server failed to commit the write. Stale updates and concurrent first writes return `.conflict(server:)`; remotely deleted records return `.conflict(server: nil)` for an update. The package never overwrites a conflict, loops automatically, or chooses a merge winner. Persist pending edits locally and perform a bounded app-level three-way merge/retry. Resets, deletions, counters and same-day plan reconciliation require learner-domain semantics; a transport-level timestamp is not sufficient. Syncing via this API does not delete remote records; represent resets/deletions with domain tombstones/generations so offline work cannot resurrect erased progress.

The boundary matches the web study state in `src/lib/model.ts` and `src/app/store.ts`: preferences (language/theme/path/goals/playback rate), identity-based path/companion positions, frozen dated plans with reviewed items/verb answers/text and reading completion, favorites/mistakes and reset generation. The app owns which of these are in its native Codable envelope, how imported content is identified and whether imported content itself syncs. Do not turn the current day into a newly generated plan on another device or replace a reset token with an old device's progress. Course/audio assets, UI, device voice selection and transient errors are not transport-owned.

## App capabilities and deployment prerequisites

The app targets, not this package, must enable Sign in with Apple and iCloud with CloudKit, use the same explicit container and correctly signed provisioning on both platforms. Relevant entitlements are `com.apple.developer.applesignin = ["Default"]`, `com.apple.developer.icloud-services = ["CloudKit"]`, `com.apple.developer.icloud-container-identifiers = [configuredContainerID]`, and the matching CloudKit environment/provisioning. macOS also needs the app's normal networking permissions if sandboxed. The host must only instantiate `CloudKitRecordStore` in a properly configured app: Apple's `CKContainer` can terminate an unentitled process before a Swift error can be thrown.

No Developer Portal changes are performed by this package. The app owner must associate the app/container and deploy the `AtelierLearnerRecord` record type and its fields to the production CloudKit schema before distribution. Development schema creation and production schema deployment are distinct. Missing container/schema/entitlement errors that CloudKit reports as errors are surfaced as `.notProvisioned`; access denial is `.permissionDenied`. Absent/restricted/temporary iCloud account states remain distinct from revoked Apple sign-in. Recoverable errors expose a typed reason and optional server retry delay; errors do not include underlying messages or raw identifiers. Do not log the identity, revisions, payloads or scope fingerprints.

## Validation

```sh
swift test --package-path native/Modules/AtelierCloud
xcodebuild -scheme AtelierCloud -destination 'generic/platform=iOS' \
  -derivedDataPath .build/ios CODE_SIGNING_ALLOWED=NO build
```

Run the `xcodebuild` command from this package directory. Unit tests use injected identity/store actors and pure CloudKit record codec/error adapters, not an authenticated CloudKit account. They cover account separation and transitions, scope/key-bound revisions, create/stale/deleted conflicts, invalidated in-flight loads, invalid schemas/oversized payloads and explicit retry/configuration errors. Unsigned platform compilation does not validate Apple sign-in or private iCloud delivery.

Before release, a signed app must exercise sign-in/restore/revocation, absent/restricted iCloud, app-account and iCloud-account switches, two-device offline edits with conflicting revisions, reset/deletion behavior, network failure after a potentially committed write, relaunch/outbox recovery, development versus production provisioning, and actual same-account iOS/macOS synchronization. This package alone is not the integrated learner-sync deliverable.
