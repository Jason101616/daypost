# CloudKit schema

## Current managed schema manifest

> Status: **development manifest for the managed replica; not deployed to
> Production and not the active store.** Reviewing this schema is not
> permission to create zones or upload data. Container names below are the
> placeholders from `Config/Identity.xcconfig`.

```text
Container: iCloud.com.example.daypost
Database:  Private Database
Zone:      LocalJournalManagedV1
```

The fixed zone name is `LocalJournalManagedV1`. A Development audit may instead
use `LocalJournalAuditV1-<run UUID>`, owned by that exact run. The fixed managed
zone is never deleted. Only exact run-owned records may be cleaned from it.

### Record types

| Record type | Purpose |
|---|---|
| `LJNamespaceV1` | Fixed compare-and-create namespace, migration handoff, closure root, protocol floors, and record-addressing key |
| `LJOperationV1` | Immutable bounded operation root |
| `LJOperationPageV1` | Deterministic bounded operation membership page |
| `LJEventEnvelopeV1` | Canonical managed-event envelope or chunk manifest |
| `LJEventChunkV1` | Bounded immutable event chunk |
| `LJRedactedEventStubV1` | Content-free replacement for one purged historical event |
| `LJPurgeFenceV1` | Permanent-deletion authority root |
| `LJPurgeFencePageV1` | Bounded purge reachability page |
| `LJRedactionManifestV1` | Original-slot to fence/stub replacement evidence |
| `LJMediaManifestV1` | Media identity, byte count, type, and blob closure |
| `LJMediaBlobV1` | Bounded media bytes or measured CKAsset binding |

All records are application-immutable. Stable record names are
`lj1_` plus lowercase base32 of HMAC-SHA256 over a versioned domain, component
kind, and logical digest using the confirmed namespace addressing key. A same-
name record with a different type, logical digest, or payload digest is
quarantined and never overwritten.

Clear fields are restricted to `schemaVersion`, `payloadByteCount`, and future
content-free routing/bounds proven necessary in Development. Logical digests,
canonical payload bytes, payload digests, EntryID, operation membership,
namespace handoff, purge/redaction evidence, and media metadata use encrypted
values. Titles, bodies, dates, paths, filenames, PhotoKit identifiers, Apple
Account identifiers, and journal-derived identifiers must not appear in record
names, zone names, clear fields, query fields, subscriptions, or logs.

Unknown required schema versions remain quarantined for a newer reader. Payload
and fan-out bounds are checked before allocation. Root/page counts and digests
must validate before an operation, purge, restore, ACK closure, or cleanup is
complete. No Production indexes or field types are asserted until the
Development measurement and Dashboard review gate records them here.

## Media placeholder zone (shipping, separate from the managed replica)

> Used by the official iCloud targets. Create the record type explicitly in
> CloudKit Console or with `cktool import-schema`, then deploy it to
> Production; creating it from the app on first save may fail.

```text
Container: iCloud.com.example.daypost
Database:  Private Database
Zone:      LocalJournalManagedV1
```

The fixed zone name is `LocalJournalManagedV1`. A Development audit may instead
use `LocalJournalAuditV1-<run UUID>`, owned by that exact run. The fixed managed
zone is never deleted. Only exact run-owned records may be cleaned from it.

### Record types

| Record type | Purpose |
|---|---|
| `LJNamespaceV1` | Fixed compare-and-create namespace, migration handoff, closure root, protocol floors, and record-addressing key |
| `LJOperationV1` | Immutable bounded operation root |
| `LJOperationPageV1` | Deterministic bounded operation membership page |
| `LJEventEnvelopeV1` | Canonical managed-event envelope or chunk manifest |
| `LJEventChunkV1` | Bounded immutable event chunk |
| `LJRedactedEventStubV1` | Content-free replacement for one purged historical event |
| `LJPurgeFenceV1` | Permanent-deletion authority root |
| `LJPurgeFencePageV1` | Bounded purge reachability page |
| `LJRedactionManifestV1` | Original-slot to fence/stub replacement evidence |
| `LJMediaManifestV1` | Media identity, byte count, type, and blob closure |
| `LJMediaBlobV1` | Bounded media bytes or measured CKAsset binding |

All records are application-immutable. Stable record names are
`lj1_` plus lowercase base32 of HMAC-SHA256 over a versioned domain, component
kind, and logical digest using the confirmed namespace addressing key. A same-
name record with a different type, logical digest, or payload digest is
quarantined and never overwritten.

Clear fields are restricted to `schemaVersion`, `payloadByteCount`, and future
content-free routing/bounds proven necessary in Development. Logical digests,
canonical payload bytes, payload digests, EntryID, operation membership,
namespace handoff, purge/redaction evidence, and media metadata use encrypted
values. Titles, bodies, dates, paths, filenames, PhotoKit identifiers, Apple
Account identifiers, and journal-derived identifiers must not appear in record
names, zone names, clear fields, query fields, subscriptions, or logs.

Unknown required schema versions remain quarantined for a newer reader. Payload
and fan-out bounds are checked before allocation. Root/page counts and digests
must validate before an operation, purge, restore, ACK closure, or cleanup is
complete. No Production indexes or field types are asserted until the
Development measurement and Dashboard review gate records them here.

## Media placeholder zone (shipping, separate from the managed replica)

> Status (2026-12-02): **deployed to Production.** `LJMediaPlaceholderV1`
> was created by hand in the Development schema (Console) and deployed. The
> Development round-trip self-test passed (save, fetch, conflict re-save,
> missing key). Note: just-in-time creation of this type from the app failed
> with HTTP 500 (CKError 15/2000), so future record types should be created
> explicitly in Console or with `cktool import-schema`.

```text
Container: iCloud.com.example.daypost
Database:  Private Database
Zone:      LocalJournalMediaPlaceholdersV1
```

| Record type | Purpose |
|---|---|
| `LJMediaPlaceholderV1` | ThumbHash blur (≤64 bytes) for one journal photo |

- Record name: `ljph1_` + lowercase hex SHA-256 of
  `"LocalJournal.MediaPlaceholder.v1\0" + PHCloudIdentifier`. The cloud
  identifier itself is never stored.
- Fields: `schemaVersion` (Int64, clear) and `thumbHash` (Bytes, **encrypted**).
  No queryable or sortable indexes are needed: lookups are by record ID only.
- Writers use `ifServerRecordUnchanged`; a `serverRecordChanged` result means
  another device already published the same photo and is treated as success.
- Disposable derived data. Deleting the zone only removes blurs; it cannot
  affect journal Markdown, sidecars, drafts or Photos.
- Code: `Sources/LocalJournalCloudKit/CloudKitMediaPlaceholderStore.swift`,
  installed only through `Sources/LocalJournalOfficial`; Free, Local and
  UI-test hosts never construct CloudKit objects.
