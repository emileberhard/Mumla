# Data sync

`MumlaDataStore` owns the SwiftData store, `AudioRecordingPersistence` the audio
files and `AppCloudSyncCoordinator` the `CKSyncEngine` transport. The rules an
agent must never break are in [AGENTS.md](../../AGENTS.md#data-sync); this
records how original audio and identities work.

- Both platforms archive original audio before transcription, including
  failed, short and canceled captures. Capture encodes a 48 kHz mono Opus
  original in CAF (SpeechKit's journaled `DictationCaptureWriter`) beside the
  PCM16 stream; every resend decodes that original. Metadata without `fileType` is a legacy
  16 kHz WAV, except that older clients drop the field from received Opus
  originals and name them `.wav`; startup relabels those once by their CAF
  header. Never expire recordings or delete their CloudKit records.
- `Application Support/WisprClone/AudioArchive` holds immutable JSON sidecars,
  chunk parts and audio not yet fully acknowledged; acknowledged and downloaded
  audio lives in the purgeable `Caches/WisprClone/AudioArchive`, and Listen,
  Export and Transcribe Again re-download purged audio from its chunk records.
  Startup reindexes sidecars after interrupted commits (a sidecar without
  durable audio is already in CloudKit) and offloads uploaded audio left in
  Application Support.
- `HistoryEntry.audioRecordingID` optionally links to an immutable recording,
  which several transcript versions may share. Deleting or clearing text history
  keeps audio; `AudioRecording.isHidden` hides its untranscribed row.
  Text-only legacy entries are valid.
- `DictationAudioChunk` records carry encrypted metadata and `CKAsset` fields.
  Lossless 8 MiB chunks bound transfers, not recording length or retention; at
  most four chunks go in one send batch. Copy downloaded staging files before
  advancing the polling token, publish audio only after all chunks and its full
  SHA-256 verify, and keep the durable chunk outbox until acknowledgement.
- `LegacyRecordingImport` imports the Mac's old five-recording store once with
  stable IDs and keeps those files for rollback. Audio sync errors show on its
  row; failed uploads keep local originals and pending work.
- History uses deterministic UUID record IDs. Dictionary terms use normalized
  deterministic IDs, encrypted values, durable tombstones and last-writer-wins
  with the remote record winning ties. Never physically delete tombstones or
  change normalization without a migration design.
- Builds without the iCloud entitlement (unsigned `just build-mac`) and users
  signed out of iCloud keep the same local store, unsynced.
