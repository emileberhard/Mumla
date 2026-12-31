# Keyboard dictation

The Mumla keyboard dictates without opening the app first. It records the
built-in microphone itself, transcribes through the access service with its own
grant, inserts the text, and leaves the recording in an App Group inbox that
the app adopts into history. Opening the app is the fallback, not the path.

## Goals and constraints

- A tap in the keyboard starts recording at once, in any app, with no visible
  app switch and no always-on background session.
- Every recording reaches history and the dictation library, with the same
  retry rules as the app's own captures.
- The app stays the only writer of SwiftData, CloudKit and the library;
  the keyboard never links `Shared/Core`.
- A keyboard's memory limit and abrupt termination are normal events, not
  errors.

## Routes

`DictationRoute.resolve` picks one route per tap:

| Route | When | What happens |
| --- | --- | --- |
| keyboard | access session, snapshot, account, storage and microphone are all usable | `KeyboardRuntime` records and transcribes in the extension |
| app | the app's session is live and either something blocks the keyboard or the app is in the foreground | the existing App Group command starts the app's capture |
| launch | something blocks the keyboard and the app is not live | the keyboard writes `Attempts/pending/<id>` and opens `mumla://dictation/start?attempt=<id>` |

The link's activation handler writes a fresh pending request for both touch
and accessibility activations. The app requires that request before starting
a session and claims it once by creating `claimed/<id>` exclusively. It starts
only its session, resuming it after a microphone prompt, and once the session
is active in the foreground returns to the host: system back, then the host's
URL scheme, then the manual hint. The visible keyboard then moves the newest
claimed attempt to `started/<id>` and starts it with the original document on
whichever route now resolves. Starting it supersedes older claims. The
automatic-start haptic fires when that attempt records. Opening
the app normally starts no session.

### What blocks the keyboard, and what clears it

The keyboard checks every reason except `microphone` from scratch each time the
keyboard appears, the app reports a change or a dictation ends. The keyboard
logs the reason whenever it offers Start Session, and the launch attempt
carries it.

| Reason | Set when | Cleared by |
| --- | --- | --- |
| `no_session` | the shared keychain has no access session | the app enrolling one |
| `session_expired` | the access session has expired | the app enrolling a new one |
| `session_unreadable` | the keychain item could not be read or decoded | a readable session |
| `session_rejected` | the service answered 401 to this session | a different session in the keychain |
| `no_snapshot` | the app never published for this account, or the account signed out | the next publication |
| `account_changed` | snapshot and session belong to different accounts | the publication after the new account is confirmed |
| `storage` | neither free nor reclaimable space covers one capture | space being available; unknown space never blocks |
| `microphone` | the page could not open the built-in microphone | the keyboard appearing again |

A launch made for the microphone records in the app when the keyboard returns,
instead of trying the same microphone first. A spent allowance is not a launch
reason: the app cannot help, so the keyboard shows No Minutes Left. When the
service refuses a grant for it, the keyboard writes the same shared access
state as the app, with the service's reset at the end of the UTC month, and it
ends when the app reports minutes or that time passes. Of the iCloud states
only signed out and restricted block; the app needs to run once after signing
back in, because only it can enroll.

## Capture in the keyboard

`PageMicrophone` loads a local page into a hidden `WKWebView` that captures with
`getUserMedia` and an AudioWorklet, posting 16-bit PCM at the context rate.
The page routes into a `MediaStreamDestination`, because WebKit pauses
speaker-bound contexts in an extension. WebKit's capture session allows
Bluetooth input, so `KeyboardMediaHold` names the built-in microphone from
`availableInputs` under `playAndRecord`, the page opens only the input with
that label, and anything else fails closed to the app. The hold then takes a
non-mixable playback session so other audio pauses, and releases it with
`notifyOthersOnDeactivation`. Each page open has a generation: audio that
arrives while opening is buffered and kept only for the generation that
opened. Verified input goes straight to the journal while Only Mine loads.
Stop flushes the opening audio. Cancel abandons the open or cancels pending
delivery and resends. A device change or ended track stops recording.

An untouched phone locks itself, which hides the keyboard, and a keyboard hidden
for 2 seconds stops recording. While recording, `KeyboardScreenAwake` feeds a
single small image twice a second to an `AVSampleBufferDisplayLayer` in the
visible keyboard. The display layer keeps the screen awake without an audio
player. On a device, even a muted `AVQueuePlayer` with a video-only asset
stalled WebKit capture after about 0.75 seconds. A page wake lock reported
success but the phone still locked. Stop and Cancel release the layer.
A manual lock still hides the keyboard.

iOS can replace the keyboard's controller during a recording. The page then
moves to the new view, where its `AudioContext` still reports `running` but no
longer renders. Opening only the microphone again changes nothing, so the page
rebuilds the whole audio graph on the same input and continues the same attempt.
Another input or a failure ends it.

After 60 seconds of finishing the keyboard is free again and late text goes to
Transcripts only.

`KeyboardRuntime` writes the PCM into a detached SpeechKit capture
(`DictationCaptureWriter.detached`) inside `KeyboardCaptures/<id>/`, beside
`<id>.attempt.json`, and streams 16 kHz PCM to `GrantedDictation`. The attempt
record holds its partition owner, state (`writing`, `ready`), a lease of boot
session, launch ID and uptime beat that continues through finishing, the
disposition and the result. A spent allowance stops recording. Other grant
failures allow recording up to the same 30-minute limit, even offline.

## Shared dictation core

`Shared/Dictation` holds what the keyboard shares with both apps: access wire
types, `AccessStream`, the keychain store, original-audio decoding and
`GrantedDictation`. A failed stream falls back to a chunked batch upload
from the sealed original. Only an undispatched upload repeats at once.
Incomplete audio stays available for manual recovery.

On iOS the access session lives in keychain service
`emileberhard.WisprClone.access.shared` in access group
`group.emileberhard.wisprclone`. The app enrolls and renews it; the keyboard
only reads it and requests grants. The pre-group item is deleted at launch,
which costs one re-enrollment.

## Snapshot

The app publishes `KeyboardDictation/snapshot.json`: the request (languages, dictionary, style), the capture plan with its expected
account, the hashed partition owner, which is also the access session's
account, the archive (`library` when the plan
archives, otherwise `local`), the voice selection and, with Only Mine on and
the voice learned, SpeechKit's `OwnVoiceReference`: 192 numbers and the model
they belong to. It is published only for
a confirmed partition, and a failed refresh keeps the previous one. The keyboard
filters with the same `VoiceCheck`. Without a reference, or with one from another
model, it loads no speaker model and delivers everyone. One file means the voice
can never outlive or contradict the settings it was published with. Every
settings change, Forget My Voice included, first withdraws the voice from the
stored snapshot and then prepares a new one, so a failed refresh leaves the
keyboard delivering everyone. A dictation already being recorded finishes with the
voice it started with. The folder is excluded from device
backups. `KeyboardSnapshotPublisher` owns the file. It publishes when iCloud confirms
the account, when the shared profile changes, and on activation, backgrounding,
settings changes, learning from history and forgetting; live learning reaches it
with the next activation or backgrounding. It deletes the snapshot
only on a confirmed sign-out, restriction or account change. A
background launch that has not confirmed the account yet leaves it alone, and
the access session survives the same uncertainty.

## Adoption

`UnfinishedDictations` in the app settles the keyboard's inbox together with its
own, in the [same order](unified-dictation.md#no-dictation-is-lost): seal an
unsealed capture from its journal, save the recording, save the text, remove the
entry. It takes entries of its current partition that are `ready`, or still
`writing` from an earlier boot or without a beat for a minute, so a keyboard that
is recording is left alone. Passes run on activation, on the `captureReady`
Darwin event, on the retry schedule and from a background refresh task that
reschedules itself and renews the access session. Library captures go through
`DictationLibraryStore.adopt(folder:)` and are then resolved by ID, so a pass
interrupted after the move resumes; local ones go through the audio archive.
Entries without text get at most three possible sends in all. New entries
start with an explicit zero. An older entry without a count or outcome may
have been interrupted during a send, so it gets at most two more. Canceled
entries keep their audio only. Captures without audio keep any text. The
keyboard recovers its own orphans from another launch whose beat is older
than 15 seconds or from another known boot.

## Delivery

Every dictation carries an attempt ID and the `documentIdentifier` it started
in. Stop in the keyboard's own recording moves it to the document in front of the
user, because a replaced controller reports a new identifier for the same field.
The producer, the app or `KeyboardRuntime`, writes one `DeliveryResult`. The
keyboard first saves the text in the attempt record, then delivers it, and only
then waits for the original to be sealed, so a kill in between leaves the text
for History. The delivery owner inserts it only into that document within 30
seconds and writes a receipt. Within the same 30 seconds anything else waits
behind the keyboard's Insert last dictation control. Cancel during sealing
withdraws that attempt's pending delivery. The text stays in History and no
insertion receipt is written. App liveness is a
boot-session, uptime and foreground lease refreshed every second, so a
suspended app is never mistaken for a live one.

## Known gaps

- Keyboard recordings do not teach the voice profile while they are made; the
  app learns from them through the library while the profile is untrusted.
- Whether the keyboard can pick the built-in microphone on every route, and
  whether `documentIdentifier` survives the launch round trip, need device
  acceptance.

## Capture regression checks

CI checks the built keyboard for media player imports. To test continuous
audio on a dedicated iPhone, build the Debug scheme `MumlaiOS` with
`SWIFT_ACTIVE_COMPILATION_CONDITIONS='$(inherited) MUMLA_KEYBOARD_CAPTURE_TEST'`.
This build replaces the keyboard with a test controller. Enable it with Full
Access, select it in an empty field and check the `capture_test` device log.
Only a pass counts. It opens WebKit's synthetic input, uses the real capture
page, media hold and screen layer, and expects at least 1.5 seconds of PCM
during seconds two and three. No recording is saved or sent. Restore the
ordinary build afterwards.

For changes to display sleep, also check a long capture past the test phone's
Auto-Lock interval. Disconnect screen sharing, which itself keeps the display
awake. Check the backlight with `xcrun devicectl device info displays`, confirm
continued audio and check that the phone can lock again after Stop.
