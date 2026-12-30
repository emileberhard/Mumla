# Only Mine

Mumla defaults to Only Mine, learns the voice on the device and shares it between
the user's devices through iCloud. The
engine, its model, rules, calibration and profile persistence are owned by
SpeechKit's optional `SpeakerRecognition` product; see the
[speaker recognition design](https://github.com/emileberhard/SpeechKit/blob/3.0.0/docs/speaker-recognition.md).
Mumla owns the setting, access protocol, account partition,
status wording, diagnostics and where everyone's text is retained.

`AccessStream` decodes the service's `[offsetMs, durationMs]` word pairs into
`SpeechKit.SpeakerPhrase` with typed ranges from audio start. The live session
feeds a `VoiceCheck`, sends `finish` to the service, then lets the check request
labels: at once when its watcher asks, otherwise after the plain result when
that transcript marks another speaker. Mumla ignores the audio the callback is
offered, because the access service already holds it. It resolves the plain result
with an added wait of 4 seconds plus 5 milliseconds per second of admitted audio,
capped at 6 seconds. Batch transcription uses the same package's one-shot filter and does not relearn replayed audio. Cancellation
before delivery prevents handoff; teardown after delivery allows learning.
Account changes retire the previous store before replacing it. After Forget My
Voice, earlier checks cannot filter or learn.

### Recognition and learning

With a trusted profile, the package watches voiced pieces and overlapping
2-second windows every second. It requests labels when a piece or window
matches the profile at 0.45 and either the piece detector fires or at least two
windows score below 0.35 against the profile. A coherent mismatch alone cannot
request a check with no recognizable owner. A watcher still checking when the
ordinary transcript arrives, as it can be for a saved recording, gets the same
delivery budget as a labelled reply; if it is still checking at the deadline,
everyone's text is delivered.

MAI-Transcribe-2.5 breaks the plain transcript's line where it hears another
speaker, so Mumla tells the package that its lines are speaker turns. A second
line with words requests labels even when the watcher heard nothing, which
catches a remark too short for the watcher.

A label's duration is the length of its merged word spans, including gaps of up
to 150 milliseconds. A label shorter than 1 second is never judged by its
audio: it is dropped only when the plain transcript marked another speaker and
the user is recognized in the same recording, and kept otherwise. A longer
label anchors at 0.45 against the profile and can be dropped only below
0.35 against both the profile and the recording's anchor, or below 0.30 when it
holds less than 2 seconds. Doubt, an empty labelled
reply or no dropped label keeps the caller's original transcript.

Learning requires a transcript with words that marks no other speaker and at
least 5 seconds of speech. The standalone coherence check rejects mixed voices.
A labelled reply with multiple speakers or a dropped label also prevents
learning. Each qualifying recording contributes one sample to the newest
24; once a voice is trusted, only samples that match it. SpeechKit requires at
least five supporting samples and a clear majority. A tie keeps everyone. Batch replay
does not learn the recording again.

The voice is shared through SpeechKit's `VoiceLibrary`, which owns the record,
merging and conflicts ([design](https://github.com/emileberhard/SpeechKit/blob/main/docs/speaker-recognition.md#sharing-the-voice)).
Mumla owns consent and timing: samples are shared only with Only Mine and a
confirmed Sync Dictations Between Apps, while a forget always travels.
`keepVoiceCurrent` syncs when the account opens, when a setting it depends on
changes, after learning from history, after Forget My Voice, and then along the
same growing pauses as the history search. It runs beside dictation; no capture,
transcript or upload waits for it.

A profile that is still not trusted after that is rebuilt from the library: the first time on an
account, after Forget My Voice, and after an update with a new speaker model,
which discards the old profile. The search starts when the library's index has
caught up with iCloud (`libraryCaughtUp`), because opening the library says
nothing about what is in it. While the app runs it asks again after 1, 2, 4
minutes and so on, at most an hour apart, and SpeechKit decides whether another
search is worthwhile. That covers history and keyboard dictations that arrive
later, a lost connection and Forget My Voice without a trigger for each; on a
suspended iPhone a due request runs when the app returns. It covers legacy and shared recordings, on the device or in iCloud, and
downloads the ones it needs through the same paths as playback. Recordings from
which a voice was removed are left out.

Recognition admits at most 600 seconds of audio. Beyond that bound it discards
its recognition audio, does not request labels, filter a prefix or learn; normal
capture and transcription continue. The service's separate retained-audio cap
also remains in force.

### Service

The `start` message has an optional `speakers` field with two explicit
modes:

- `"onRequest"`, for live capture. The request to Azure stays exactly as
  today, and the service also keeps the stream's audio in memory. After
  `finish`, a single `{"type": "voices"}` message starts a second Azure
  request on that audio, with `diarization: {enabled: true}` and
  `timestamps: "word"`. The service replies with today's `result`, then with
  `{"type": "voices", "text", "phrases"}`. The socket closes 5 s after `result`
  if no `voices` message arrives, which leaves room for the app to ask once it
  has read the result.
- `"diarize"`, for Transcribe Again and batch recovery. The one Azure request
  is diarized and the reply is the `voices` form. No audio is kept.

Each phrase carries its integer `speaker`, its `text`, and its words as
`[offsetMs, durationMs]` pairs without word text. The app translates these pairs to typed spans; the package owns evidence
grouping. Either reply can deliver the dictation
on its own. When Azure's phrases are unusable, `onRequest` answers
`voices_unavailable` and `diarize` answers the plain `result`, so the text
always arrives.

Rules for the kept audio and the second request:

- **Limits:** the kept audio is capped at 10 minutes per stream, and at a
  global byte budget across streams. Past either limit, the service answers
  `voices_unavailable` from the start, and the app delivers everyone.
- **Billing:** the second request is not charged to the user's allowance,
  because the grant already covers the audio. It doubles the Azure cost of the
  few dictations that use it. A failure answers `voices_unavailable`, also
  uncharged.
- **Deploys:** the deploy drain counts a pending second request as live work.
- **Compatibility:** without the field, every byte of request and reply stays
  as today. Transcript text and word timings stay out of service logs.

### Results and history

`text` stays the delivered transcript everywhere, so search, the `mumla`
CLI, agent tools, history matching and older app versions all read what the
user received, with no reader changes. When voices were dropped, the
complete transcript goes into a new optional `unfilteredText` on
`HistoryEntry`. In this first release it stays local: the shared-history
projection carries it across rebuilds, but it has no CloudKit field.

The next release syncs it:

- on `HistoryEntry`, as an additive CloudKit field deployed through the
  [schema procedure](../cloudkit-schema.md);
- on SpeechKit's `DictationResultVersion`, when recordings are saved to the
  library. Results travel as an encrypted JSON payload, which older clients store
  byte for byte and decode while ignoring unknown keys.

SpeechKit 0.2.3, pinned in the first release, publishes stored result bytes
instead of re-encoding them, so a downgraded install cannot strip the field and
then hit `contentConflict`. A new `DictationResultKind` was rejected, because
one unknown kind fails the whole archive listing on older clients.

Transcribe Again follows the current setting and profile, with one diarized
request, and writes its history row with everyone's words as it records the
result.

### Setting and history UI

- **Default:** Only Mine is the default for new and existing users, and the
  profile learns silently from ordinary one-voice dictations, earlier ones
  included; there is no
  consent step (maintainer decision, 2026-11-06). The voice syncs through the
  user's iCloud with their dictations (maintainer decision, 2026-12-30),
  `PRIVACY.md` describes it, and Forget My Voice deletes it everywhere. The
  choice syncs through KVS, so it applies on all of the user's devices.
- **Settings:** a Voices picker (Only Mine, Everyone), the profile's status
  (Learning or Learned, which means trusted) and Forget My Voice.
- **History:** an entry with `unfilteredText` shows that other voices were left
  out, with Show Everyone and Copy Everything.
- **Elsewhere:** the keyboard follows the setting and shows nothing about it.

### Privacy

`PRIVACY.md` describes the profile, what is shared through iCloud and how to
delete it; that the provider may be asked to separate speakers; and
that the service holds a stream's audio in memory until a few seconds after
its transcript. Both microphone purpose strings say that Mumla recognizes the
user's voice on the device. The App Store label counts only data that leaves
the device, so it is unchanged. Bundling the Apache-2.0 weights adds
their notice to `THIRD_PARTY_NOTICES.md` and `LICENSES/`.

### Account and history

The app supplies its verified account's isolated `Accounts/<SHA256>` directory
to `VoiceProfileStore`; unconfirmed accounts have no voice store. Profiles are
excluded from backup and never enter a sync outbox; `VoiceSync` belongs to the
same account and refuses another. Its record and the local profile carry the
forget date. Every sync also applies the date that Mumla 2.5 and older write to
iCloud's key-value store, for as long as a device may still run them. The app
offers every finished recording with its unfiltered transcripts, reads the archive
through the session it started with, and decodes with `OriginalAudio.pcm16`. The
package owns transcript, duration and date eligibility, ordering and trust;
the app cancels history work when its partition changes.

### Diagnostics

Mumla maps the original error through `DiagnosticError`, with a
public stage of `filter` or `learning`. The existing `voice_filter` values remain
`not_heard`, `too_long`, `undecided`, `kept_everyone`, `filtered` and `failed`,
with `voice_labels` and `voice_labels_dropped` counts. Every attempted live
check also records `voice_labels_reply_ms`, including failures and timeouts,
and `voice_labels_at_turn` when the transcript's line break, not the watcher,
requested the labels.
No diagnostic includes text, embeddings or similarity scores. A failure keeps
everyone's text and does not teach the profile.

The live gate (`just test-access-live`) streams a synthetic two-voice mix
through the real session, package watcher, service and filter with a trusted
synthetic profile, then diarizes the same mix in a batch request. Both must
drop the second voice and retain the first, and the first stream's labels must
be requested by the watcher. A third stream adds a 0.9-second remark by the
second voice that the watcher does not hear: the plain result's line break, not
the watcher, must request the labels and the remark must be dropped. The
provider's line break is observed behaviour, not a contract, and a synthetic
clip does not always get one (the probe's Opus round trip alone changed it for
one clip), so that stream repeats, at most three times, only while the plain
result has no line break; a result with one must pass. Wire decoding and lifecycle
regressions stay in Mumla; model and policy tests live in SpeechKit.

### Calibrated delivery budget

The budget `min(6 s, 4 s + 5 ms per second of audio)` is calibrated for the
access service's retained-audio transport. Across 67 fresh labelled requests,
the median reply was 1.589 seconds, p95 3.538 seconds and maximum 6.442 seconds.
The budget covered 65 of 67 replies; two tail replies intentionally time out
and deliver everyone. The package's design records the calibration's bounds
and remaining short-interjection misses. Numeric `voice_labels_reply_ms`
measurements accompany the existing decision metadata on every attempted
live check so this policy can be checked against real traffic.
