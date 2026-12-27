# Unified dictation

SpeechKit owns the optional `DictationLibrary` product. Mumla edits the
shared personal profile and dictionary and lists recordings made by itself
and by other speech apps that use the same library, such as RemoteCoder and
AgenTTY, in its one Transcripts list. Each producer publishes directly; opening Mumla on the recording
device is not required for publication. Mumla continues finishing and publication
through the iOS app's available background time.

Each producer owns a private, account-bound capture store and durable outbox.
The capture ID and recoverable PCM journal exist before recording starts.
Originals are immutable, and provider output and cleanup are separate result
versions with their effective plan. Host insertion and delivery receipts never
authorize deleting an archival original. Shared settings remain effective when
original archiving is disabled. Terminal context disables prose cleanup.

The existing private CloudKit zone remains canonical. Producers read only their
profile and dictionary and publish captures; explicit archive readers fetch
projected metadata and retrieve audio on demand. The legacy sync engine keeps
send scheduling but delegates reads to the projected receiver. This avoids
duplicating every audio asset into every speech app. The alternatives were an
App Group inbox, which waits for Mumla on that same device, and full per-app
replicas, which cost storage, downloads and authority for nothing. Shared
CloudKit entitlements do not provide server-enforced per-app append-only
access; the narrow publisher API is an application boundary.

Account changes invalidate leases and isolate cached state and pending writes.
Mumla binds each attempt to its partition, plan or verified access session
at capture time. Until the first account check after launch, a cached session
can still reserve a grant. Its account is only a pending hint in the app inbox.
A matching partition confirms it automatically. A mismatch clears the hint
and requires explicit recovery. Older entries keep their recorded ownership.
Sign-in alone never claims an unowned attempt. Transcripts
offers those recordings by date. Selecting one binds it to the displayed
account before the ordinary recovery pass runs. A change of partition
invalidates the choice. Recovery uses Mumla's own history and iCloud sync because
there was no confirmed account for cross-app sharing when recording began.
Older local history stays separate until inspected and explicitly reconciled.

Producer storage is capped at 512 MiB. Each publication pass releases the
oldest fully uploaded originals whose capture and chunks still exist in CloudKit
until the store is at most half full; unacknowledged and missing-cloud
originals stay local, and there is no manual release.
The macOS archive role, a maintainer setting with no UI, retains a full
replica and composes unified and confirmed legacy exports within a 64 GiB
budget. `CombinedArchiveExporter` seals them under
`CombinedDictationExports/<account-hash>/<timestamp-UUID>`. An exhausted budget
stops catch-up and never prunes originals. Derived export snapshots keep the latest two. Sealed manifests use Unix-epoch
seconds and checksummed file lists. The
[backup CLI](dictation-library-backup.md) retains verified recovery points
within its own 96 GiB budget. Cloud acknowledgment, a retained replica and an
independently verified backup are separate states. Intentional cloud deletion
pauses recovery for a decision; recognized encryption-key loss can reseed
retained data for the same account.

## Validation

- SpeechKit 0.1.1 was published at revision
  `4a7d06482656e925d2c2e7c17d8b281c2a2d2c69` before consumers upgraded.
- Production gained four additive record types and the vocabulary record-ID
  query index; no existing type, field or grant was removed.
- A signed Development integration exercises real publication, projected
  catch-up, restart, on-demand original verification, Mumla's archive reader,
  shared settings with archiving off, the unattended native search and audio
  commands, and a real library export through backup and byte-identical
  restore.
- The legacy transport proof delivered zero asset fields and bytes during
  initial, replay and restart metadata fetching while the real sync engine
  scheduled sends. This measures API-delivered assets, not network traffic
  below CloudKit's XPC API.
- Consumer release, installation, Production capture and readback, archival
  catch-up and a first backup are separate delivery gates.

## Preferences and latency

Sync Dictations Between Apps (the iOS Account list, the Mac's General
settings) is the one sharing control. It writes the shared profile's
`archiveEnabled` through `DictationProfileWriter`, defaults on and is disabled
without a confirmed account. A confirmed account without a shared profile gets
one created automatically with sharing on, seeded from the current languages
and dictionary; creation never overwrites an existing profile, so an earlier
choice to turn sharing off stays. The restoration decision after an intentional
iCloud deletion appears directly under the toggle.

Connected apps display and edit the shared model preference. Mumla shows no
model or cleanup controls and always dictates with MAI-Transcribe-2.5 without
separate cleanup; Transcribe Word for Word, a synced setting, picks the model's
clean or verbatim style and each plan records it. Spoken Languages in Settings is the one place for languages, and it
edits exactly what dictation reads: `UnifiedDictationLibrary.dictationProfileSource`
is the one decision behind both `capturePlan` and the section's owner.
Settings applies it to the library's cached profile state and capture to the
store's live state, so the two can disagree briefly during a refresh. A
ready shared profile owns languages (an empty list means Automatic). Without
one, the local list owns them until archival consent is known; after that,
dictation uses an unverified plan with Automatic and the section is read-only
with its reason. Profile saves show their progress and failures in place, and
a failed language save retries on SpeechKit's `DictationRetrySchedule`.
`DictationProfileWriter` runs one profile write at a time: each fetches the
latest profile when its turn comes, changes only its own field (languages or
recording storage), saves with the change tag and retries once on a conflict.
A write fails rather than build on a cached profile served after a failed
cloud read, and encryption-reset restoration runs on the same chain. An
account change drops pending edits and their retry. A write from another
device between that fetch and SpeechKit's internal save can still be
overwritten until SpeechKit offers a payload-only update. `MumlaDataStore` owns
the dictionary: capture plans take its terms at capture time, because the
shared profile's dictionary is the uploaded vocabulary and lags pending edits. Local microphone permissions, app shortcuts
and delivery behavior remain host-owned.

No screen shows archival status, ownership or storage. Original sealing runs
independently of text delivery. Mumla ends microphone buffering before
overlapping original sealing and provider finalization. On Mac, both await
the serial microphone queue after detaching its delegate. Cancel records
its disposition immediately and sealing still waits for the last buffer.
PCM journals remain
recoverable throughout sealing.

## No dictation is lost

`UnfinishedDictations` owns every dictation from start to History on both apps,
with the library on or off. The order is what makes it safe:

1. Save the ID, owner and launch in `DictationInbox` before input.
2. Journal audio with a detached `DictationCaptureWriter`.
3. Count the send synchronously at Stop, before draining input. Persist the answer before
   pasting. A failed stream reserves its retry before resending a complete
   original, reusing an unopened grant.
4. Save the recording and any text to persistent history. Read failures
   and a memory-only store leave the entry pending.

Recovery waits for a matching owner and an expired capture lease. A raw
recording interrupted before Stop stays in Transcripts at its original date
until the user chooses Transcribe Again. Persist this disposition before
sealing, so another interruption cannot turn it into a send. A recorded
Stop reservation or recoverable outcome keeps its bounded retry policy.
Only sending requires available minutes. Launch, a
confirmed account, new minutes, a regained network, wake and activation start a
pass at once; otherwise `TranscriptionRetries` follows `DictationRetrySchedule`
and then every ten minutes, and on iOS the background refresh task runs one pass.

A resend after an unanswered send can charge the same speech twice, so an entry
counts each send before it leaves, takes the count back when the service never
dispatched it, and stops at three. The recording then keeps its Transcribe Again
button, as does one the service cannot take. The third send waits until ten
minutes after the second, so one bad connection cannot use them all; Transcribe
Again never waits. Cancellation keeps the recording, including when Escape is
pressed while waiting for text on Mac. If replacing the entry
fails, renaming it with a `.canceled` suffix records that decision. A tap
shorter than half a second without text leaves no row. Text that arrives after a
minute, with another app in front (Mac) or in another document (keyboard), goes
to Transcripts without being pasted.

The implementation follows Apple's [Task lifetime contract](https://developer.apple.com/documentation/swift/task)
and [structured-concurrency guidance](https://developer.apple.com/videos/play/wwdc2023/10170/).
Only work that must outlive a lexical call uses a retained task; consequential
account leases are revalidated after suspension.

Shared-settings edits retain the account lease of the displayed controls. A
late profile refresh cannot undo a completed local preference write. Producer
publication retries after sealing, and workspace termination drains pending
original finalizations even when no gateway targets remain.

Normal History includes shared captures from other producers through
account-bound SwiftData read models, with audio fetched only on request. See
[agent library access](library-agent-tools.md) for the command contract.

## Receiving

`SharedHistoryProjection` is the only writer of shared rows. Adopting a
recording can immediately put it in the receiver’s unpublished batch.
Inbox recovery and the receiver check the capture ID and save on the same
actor without suspending, so either can arrive first.

Before exposing an account store to History, reconciliation or sync,
`activatePartition` repairs duplicate recording rows in a private context.
It reads IDs first and decodes metadata only for repeated IDs. Two
`unified/` rows must agree on capture ID, SHA-256 and byte count. The
surviving row keeps the duration when available and either row's hidden
and uploaded flags. Audio, transcripts and cloud records stay untouched.

The repair writes its marker beside the store after saving. On failure,
the store still opens, reports the error and retries on the next open.
Both legacy inspection and import use that same account store. If duplicate
IDs remain, reconciliation reports a conflict before copying anything.

The projection takes `SharedCaptureUpdate` values built by `SharedDictation`
from archive entries, unpaired results, this device's unpublished entries or
recent App Group copies, and upserts them in keyed batches of 200 captures: chunked ID
predicates, every update validated before any change, and a conflicting capture
isolated from the rest of its batch. Rows it owns carry `HistoryEntry.isShared`;
that flag, or a link to a `unified/` recording, is the one classification the
legacy outboxes, seeding, export and reconciliation skip. It never creates a
recording without the capture's original metadata, and a recording becomes
`uploaded` only from a published entry.

Selection is explicit: a result's `delivery` is `selected`, `unfiltered` or
`retranscription`. An `unfiltered` parent folds into its child's
`unfilteredText`, in either arrival order; results with the same text stay
separate rows. Unmarked results show as before, except that an unmarked pair
from RemoteCoder is read as a voice pair and unmarked results whose capture
source is still unknown wait for the capture. A capture is hidden when its
recording is, or when all its rows are; later results inherit that, except
Transcribe Again.

`DictationLibraryReceiver` runs one pass at a time per account partition, and
requests during a pass share one follow-up. A local pass projects the archive
catalog's changes since the cursor plus, after a local change signal, the
producer's unpublished entries. A full pass adds `DictationArchive.refresh`,
projecting each fetched page as it lands, then publishes archive-side results.
The cursor is a `LibraryProjectionCursor` row inside the partition's own
store, so a recreated store rebuilds everything and a launch costs only what
changed. Nothing is mirrored in memory and no pass scans the whole catalog;
agent requests and exports read the catalog on demand.

CloudKit announces changes with silent pushes, which Apple rations: its
guidance is two or three an hour, and every dictation sends three. Within that
ration a Mac hears of a dictation in a second; past it, pushes came exactly
every 30 minutes, for as long as two days in December 2026. So on the Mac,
`MumlaDataStore.followCloud` also checks both zones every minute for as long as
the account's lease lasts, and a push only makes it faster. Waking from sleep
checks at once if a minute has passed. iOS suspends the app instead, and
Transcripts there fetches as it appears.

While Transcripts is visible the receiver polls on `VisibleRefreshSchedule`,
1 s after a change and backing off to 60 s, beside the legacy zone fetch every
60 s. `LibraryActivity` turns receiver events into the navigation subtitle only
when someone is waiting for at least a second or captures are arriving:
progress with a running capture count, a localized failure notice with the
last success and automatic retry, then "Up to date" for two seconds.

## Recent dictations on iPhone

SpeechKit's recent cache in App Group `group.emileberhard.dictations` lets
RemoteCoder hand its latest dictations to Mumla on the same iPhone before
CloudKit has them. `RecentDictationFeed` reads it on each `recentEvents()`
signal for the confirmed account and applies it through the projection, so the
text appears at once and its row gains audio when the capture's copy lands. Listen
and Export copy an original into a private temporary folder that keeps at most
eight copies and removes those older than an hour at the next access. The cache is empty while dictation sharing is off,
and `setSharesDictations(false)` purges it. The App Group and its environment
come from the Info.plist (`DictationRecentAppGroup`, `MumlaCloudKitEnvironment`);
`sign-bundles check` verifies the signed app holds that group.

`scripts/iphone-iteration --isolated` (`just install-iphone-isolated`) builds a
Debug app pinned to Development CloudKit. That build keeps its data in
`WisprClone-IsolatedDevelopment` folders and a separate defaults suite, uses no
iCloud key-value store or access service, skips onboarding and ignores keyboard
IPC, so it never reads, migrates or uploads the installed app's data. Its
`mumla://debug/recent-handoff?capture=<id>` hook waits for that capture's row,
records when it was projected and shown (from the hook and from process
launch), copies it, saves a screenshot, verifies the audio's digest and writes
a receipt under `Documents/RecentHandoff`. Replace the build with an ordinary
one afterwards.

## Publication lifetime and diagnostics

The library owns one coalesced producer task. `UnfinishedDictations` holds
background time from the stop through sealing, resending and saving, and
adoption admits publication before that hold ends. Result writes follow the same pattern, so overlapping operations
share one UIKit background assertion until idle. Expiration cancels the pass
and ends the assertion. Adopting a recording after expiration cannot start another
pass in that expired work interval; durable originals and receipts let later
admitted work resume.
The Mac implementation needs no UIKit assertion.

SpeechKit owns recovery before account verification, publication, retries and
receipts. For a fresh original of at most 1 MiB, it waits up to 10 seconds for
the first result so it can save the audio, capture and text in one iCloud
write. If sealing or upload takes too long, it sends the selected text ahead
of the audio. The host needs no retry timer or refresh control. The library
reads `publicationOutcomes()` and logs only a failed pass or a changed held
count: trigger, duration, next attempt, pending and held counts, and at most
three capture failures with only UUID, typed case, domain and numeric code via
`DiagnosticError`. No descriptions, account identifiers or dictation content
enter these records. Each outcome also refreshes the profile state.

The Development-only synthetic CloudKit probe observes publication from a
second reader and immediately verifies any visible capture's original. It
resets local receipts and proves replay acknowledges every record without
changing its server change tag. A different-hash capture conflict leaves only
that capture pending while a healthy capture publishes. These checks run inside
the probe's existing signature, absent-profile and temporary-directory isolation;
cleanup targets only its synthetic Development records. The probe also
receives through a fresh partition, deletes the projected recording and proves
a second receiver resumes from the persisted cursor without re-projecting it,
and publishes a result before its capture is sealed to prove it shows as text
first and pairs with its audio once the capture arrives.
Signed `--dictation-library list|search|audio` commands run before normal app
initialization and return JSON with account, freshness and errors. They read
through a separate temporary archive reader and never open a producer spool.
`MUMLA_LIBRARY_PROBE=1` refuses a non-Development signature.
The keyboard writes detached captures that the app adopts ([keyboard dictation](keyboard-dictation.md)); it has no CloudKit store.

Apple references: [CloudKit request configuration](https://developer.apple.com/documentation/cloudkit/ckdatabase/configuredwith(configuration:group:body:)-637p1)
and [extending background execution](https://developer.apple.com/documentation/uikit/extending-your-app-s-background-execution-time).
