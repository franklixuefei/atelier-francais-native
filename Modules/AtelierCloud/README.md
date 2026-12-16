# AtelierCloud

Independent Swift 6 library for device iCloud identity and update-only private CloudKit record transport on iOS and macOS. No UI, separate app account, hosted backend, learner-domain models, automatic merge, or local persistence. Sync devices must use the same device iCloud account, explicit container and store ID.

## Public integration surface

`CloudKitRecordStore` checks `CKContainer.accountStatus()` and derives a container-scoped fingerprint from `userRecordID()` only when available. It does not expose the raw account record name. Scope verification is not user consent; the app must gate learner-record operations on the current session’s explicit opt-in.

```swift
import AtelierCloud

let store = CloudKitRecordStore(containerIdentifier: configuredContainerID)
let cloud = AtelierCloudClient(store: store)

let account = try await cloud.refreshAccount(storeID: "atelier-device-icloud-v1")
guard let scope = account.scope, hasExplicitSessionConsent(for: scope) else {
    return
}
guard let remote = try await cloud.load(key: "learner", scope: scope) else {
    // Not set up or removed. Keep local work; do not create a record in normal sync.
    return
}
let result = try await cloud.save(
    payload: encodedLearnerState, schemaVersion: 1, key: "learner",
    scope: scope, revision: remote.revision
)
switch result {
case .saved(let saved):
    // Persist saved payload/revision as the acknowledged merge base.
    break
case .conflict(let server):
    // If present, merge server with local work and the durable old base; retry with its revision.
    // A nil server means the record is gone. Stop rather than recreating.
    break
}
```

`CloudScope` is a versioned digest of the container-specific device iCloud fingerprint and store ID. It is disjoint from the previous paired-identity namespace and guest profiles. Partition local cache, outbox and merge base by `scope.id`; no old profile is implicitly moved. `CloudRevision` contains opaque CloudKit system fields bound to the exact scope and record key, and the verified server version they were read at (see **Revision identity** below). Keep it with the acknowledged payload across launches and offline use. Store IDs are stable logical namespace IDs shared between iOS and macOS. Schema evolution belongs in `schemaVersion`.

The client rechecks iCloud before and after operations, checks cancellation before dispatch and rejects obsolete in-flight results. The app observes `CloudKitRecordStore.accountChangedNotification`, invalidates and verifies again, and also refreshes on foreground. The app owns notification lifetime and consent. Already dispatched CloudKit requests cannot be rolled back; a failed acknowledgment is not proof that a write never committed.

## Record and conflict contract

The private default zone contains deterministic, hashed record IDs, one per scope/key, with record type `AtelierLearnerRecord` and fields `payload` (Bytes) and `schemaVersion` (Int64). Payloads are opaque `Data`, limited to 512 KiB to leave room below CloudKit's record-size limit; schema versions must be positive. Unreadable/malformed records throw instead of returning empty progress. Unknown positive schema versions are returned unchanged: the app must reject unsupported schemas without overwriting them.

Every save uses CloudKit `.ifServerRecordUnchanged` and requires the exact loaded revision with a change tag. No create or upsert is available in this API. The client accepts `.saved` only for the requested scope, key, schema and exact payload. Stale updates return the current server record; a remotely removed record yields `.conflict(server: nil)`. The app owns bounded merge/retry. Explicit first-time setup and version-bound cloud removal are separate lifecycle actions; see [Learner record lifecycle](#learner-record-lifecycle). **Lifecycle records in ordinary sync:**
- **Exact pair.** `load` and `save` need an adopted `LearnerSyncMembership` whose exact (generation, version) pair the record or revision carries; otherwise `.revisionMismatch`.
- **Unversioned records.** While a membership is adopted for the scope and key, a record without that pair (including an unversioned legacy record) is refused. With no membership, only records outside the lifecycle pass, which is the unchanged path for other callers.
- **Conflicts.** A conflict whose server record has any other pair is `.conflict(server: nil)`, never a merge base: another generation, the same generation under another version, a cleared record, or a replacement.
- **Saved replies.** A saved reply whose pair differs from the revision's is `.malformedRecord`. So is a reply at the submitted version itself, because CloudKit gives every save a new change tag.
- **Ending or re-adopting a membership.** `endMembership`, or a new `adopt` even of the same membership, gives a new adoption token.
  - An operation admitted under the earlier adoption fails with `.revisionMismatch` if the change lands during its account check, and is then never dispatched.
  - If the change lands while the operation is in flight, the operation can't be retracted, but it never returns `.saved` or a record.

**Revision identity.** Apple documents the change tag as the token that distinguishes versions of one record ([`recordChangeTag`](https://developer.apple.com/documentation/cloudkit/ckrecord/recordchangetag)). [`encodeSystemFields(with:)`](https://developer.apple.com/documentation/cloudkit/ckrecord/encodesystemfields(with:)) says which metadata it archives, not that separate reads archive to the same bytes. So whether two reads are the same version is never decided by `==` or by a digest of a revision's encoding:
- **`CloudRevision.isSameVersion(as:)`** is true only when both revisions have an `identity` and the identities are equal. An identity covers the scope (device iCloud account and store), record key, record type, record ID (name, zone and zone owner) and change tag verified at decode, and the lifecycle (generation, version) pair.
- **`VersionedRecord.isSameRecord(as:)`** additionally requires byte-identical `schemaVersion` and `payload`. Use it wherever content matters, for example an approved Share or Reset predecessor.
- **`CloudRevision.identity`** is an opaque, Codable digest without raw identifiers. Use it for persisted predecessor digests, and treat a nil identity as no match.
- **Representation.** `==` and `Codable` still compare and keep the stored representation. Updates send the original archived system fields unchanged as their condition; when the revision recorded a server version, the restored fields must carry exactly that version or nothing is sent.
- **Legacy and malformed values.** A revision persisted before identities were recorded decodes with a nil identity. It still updates under its own tag and keeps its lifecycle pair checks, but it matches nothing, including itself, and grants no new authority. A record with an absent or malformed change tag (empty, over 1,024 bytes or containing control characters) is `.malformedRecord`. A corrupted persisted identity doesn't decode.
- **Consent.** Activation consent binds the blank's verified server version, so a re-read of the same blank still matches. A blank saved again, even unchanged, is another version and needs fresh consent.

The boundary matches the web study state in `src/lib/model.ts` and `src/app/store.ts`: preferences (language/theme/path/goals/playback rate), identity-based path/companion positions, frozen dated plans with reviewed items/verb answers/text and reading completion, favorites/mistakes and reset generation. The app owns which of these are in its native Codable envelope, how imported content is identified and whether imported content itself syncs. Do not turn the current day into a newly generated plan on another device or replace a reset token with an old device's progress. Course/audio assets, UI, device voice selection and transient errors are not transport-owned.

## Learner record lifecycle

The owner chose `minimal_version_record`: "Allow one disclosed version record, with no study data, settings or bookmarks" for in-app removal. `LearnerRecordLifecycle` manages that one ordinary private learner record. It uses the same container, private default zone, record type and record ID as normal sync, and never the Users record. It writes no second record or tombstone.

**Record shapes.** The fields are `lifecycleFormat` (Int64, 1), `recordVersion` (String, 128 random bits), `generation` (String, 128 random bits), `schemaVersion` and `payload`.
- **Blank:** exactly `lifecycleFormat` and `recordVersion`.
- **Active:** exactly all five fields. The payload stays opaque, for example the app's schema-4 envelope. The generation is 128 random bits plus a 128-bit digest binding it to the version it was activated on. So a record whose version changed under an old generation (an incomplete removal) is not active.
- **Unrecognized:** any other shape, such as a legacy record or an unexpected key. It can only be removed.

```swift
let lifecycle = LearnerRecordLifecycle(store: store, scopeVerifier: cloud)   // cloud: AtelierCloudClient
// 1. An explicit "Set up iCloud sync" action: create-only, data-free.
let prepared = await lifecycle.prepare(key: "learner", scope: scope)
// 2. Show the observed blank; only after the person agrees:
let observed = try await lifecycle.observe(key: "learner", scope: scope)
let consent = try await lifecycle.grantConsent(to: observed, scope: scope)  // bound to account, record, version; 300 s
// 3. Activate a blank with the app's EMPTY initial state, or join an existing active generation.
if case .blank(let blank) = observed,
   case .activated(let record, let membership) = await lifecycle.activate(
       blank, consent: consent, initialPayload: emptyState, schemaVersion: 4, scope: scope) {
    await cloud.adopt(membership)            // normal update-only sync now starts from record.versionedRecord
}
// In-app removal (sync not needed): clear the observed record, then endMembership.
let removal = await lifecycle.clear(try await lifecycle.observe(key: "learner", scope: scope), scope: scope)
```

**Contract:**
- **Only `prepare` creates.** Activation, joining, removal, the `resolve` calls and normal saves never create; a missing record is `.recordMissing` or `.conflict(server: nil)`.
- **Consent** is checked twice: after the account check, and by the store immediately before dispatch. Expired, misdirected or wrong-purpose consent sends nothing.
- **Activation and removal** are single conditional saves on the exact observed revision. Removal sets every present key except the two blank fields to nil and writes a fresh version.
- **Acknowledgment.** A write is acknowledged only when the saved reply is exactly the intended shape; otherwise `.notConfirmed`. Lost replies are `.outcomeUnknown` and settle only on positive evidence:
  - the attempt's own random generation, for an activation;
  - its own fresh version on a blank, or a different generation activated on it, for a removal.
- **A stale removal never erases a replacement.** Any change since the observation is `.recordChanged`.
- **Peers.** A peer's `membership.status(in:)` is `.ended` only on a witnessed blank of another version or another generation. Absence, unrecognized records and a blank with the generation's own version (a rollback) are `.notProven`.

**App-call requirements:**
- Call `adopt(membership)` after each `activate` or `join`.
- Call `endMembership` at Turn Off, removal, `.ended`, or whenever consent is withdrawn.
- Call `adopt` again only after fresh consent.
- Treat `.revisionMismatch` from `load` or `save` as "this sync run belongs to an earlier decision": stop that run without merging, and start a new run under the current membership.
- Never merge or save a `VersionedRecord` that `membership.covers(_:)` rejects.

**Apple contract assumptions** (modelled by the in-memory test server, not established):
1. A save without a change tag creates only when no record exists, otherwise `serverRecordChanged`. Apple documents only the "newer change tag" case.
2. A tagged save to a deleted record fails with `unknownItem` and never creates. This is shown in Apple's sample code, not in the API contract.
3. `.ifServerRecordUnchanged` sends only locally edited keys, and a key edited to nil is removed on the server. Locally, a nil edit on a record restored from system fields is listed in `changedKeys()` (tested); the server side is unobserved.
4. The change-tag comparison is atomic when a delayed admitted request commits, and tags are never reused. Apple documents only that each save sets "a new value".
5. CloudKit's Apple-generated metadata on the retained record cannot be cleared: creation and modification dates, the creating and modifying user record, and the change tag. The record name is a fixed digest of the scope and key.
6. A fetched private record's ID, including its zone owner, is reported consistently across reads. The decoders already require it to equal the locally built default-zone ID; a different owner name on some read would make that read `.malformedRecord` (fail-closed), not a false match.

These are disclosed with the version record, not removed. External deletion of the app's iCloud data, through Settings or account deletion, can't be told apart from absence. An in-flight `prepare` can recreate a blank afterwards; it carries no learner data and can't be activated without fresh consent.

## App capabilities and deployment prerequisites

Separately authorized app targets, not this package, use the same explicit CloudKit container and correctly signed provisioning. Relevant entitlements are `com.apple.developer.icloud-services = ["CloudKit"]`, `com.apple.developer.icloud-container-identifiers = [configuredContainerID]`, and the matching environment. Sandboxed macOS also needs the app's normal networking permission. Only instantiate `CloudKitRecordStore` in a properly configured app: `CKContainer` can terminate an unentitled process before it can throw a Swift error.

The production schema must also include `lifecycleFormat` (Int64), `recordVersion` (String) and `generation` (String) on `AtelierLearnerRecord`. This package makes no Developer Portal changes. Production schema and provisioning need separate approval. Reported missing container/schema/entitlement errors are `.notProvisioned`; access denial is `.permissionDenied`. Missing, restricted and temporarily unavailable device iCloud states are distinct. Recoverable errors expose a typed reason and optional server retry delay without underlying messages or raw identifiers. Do not log revisions, payloads or scope fingerprints.

## Validation

```sh
swift test --package-path native/Modules/AtelierCloud
xcodebuild -scheme AtelierCloud -destination 'generic/platform=iOS' \
  -derivedDataPath .build/ios CODE_SIGNING_ALLOWED=NO build
```

Run the `xcodebuild` command from this package directory only when authorized. Unit tests use injected store actors and pure CloudKit codec/error adapters, not a live account. They cover container and scope separation, stale or removed-record updates, invalidated in-flight reads, payload validation and retry errors. Unsigned compilation does not validate live delivery.

Before release, verify iCloud changes and unavailability, restore/reinstall, real two-device conflicts and synchronization, exact setup/removal and signed Development versus production behavior. This package alone is not the integrated learner-sync deliverable.
