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
opened, and an input-device change or ended track stops the recording. Stop
or cancel while opening abandons the open; cancel while finishing only
suppresses insertion.

`KeyboardRuntime` writes the PCM into a detached SpeechKit capture
(`DictationCaptureWriter.detached`) inside `KeyboardCaptures/<id>/`, beside
`<id>.attempt.json`, and streams 16 kHz PCM to `GrantedDictation`. The attempt
record holds its partition owner, state (`writing`, `ready`), a lease of boot
session, launch ID and uptime beat that continues through finishing, the
disposition and the result. A grant refused for a rejected session or a spent
allowance stops the recording and routes later taps to the app; an offline
grant keeps recording for the app to transcribe.

## Shared dictation core

`Shared/Dictation` holds what the keyboard shares with both apps: access wire
types, `AccessStream`, the keychain store, original-audio decoding and
`GrantedDictation`. `GrantedDictation` runs realtime first and falls back to a
chunked batch upload decoded from the sealed original, never from a buffer in
memory. Its outcome is `complete`, `canceled`, `neverDispatched` or
`uncertainDispatch`; only an undispatched failure retries at once, as the
access rules require.

On iOS the access session lives in keychain service
`emileberhard.WisprClone.access.shared` in access group
`group.emileberhard.wisprclone`. The app enrolls and renews it; the keyboard
only reads it and requests grants. The pre-group item is deleted at launch,
which costs one re-enrollment.

## Snapshot

The app publishes `KeyboardDictation/snapshot.json`: the access account, the
request (languages, dictionary, style), the capture plan with its expected
account, the hashed partition owner, the archive (`library` when the plan
archives, otherwise `local`) and the voice selection. It is published only for
a confirmed partition, and a failed refresh keeps the previous one. With Only
Mine on, it copies `VoiceProfile.json` beside it; the keyboard copies that into
a per-attempt temporary directory before each recording and filters with the same
`VoiceCheck`. The app republishes on activation, backgrounding, settings
changes, voice learning or forgetting, and account invalidation. A snapshot for
another account routes to launch.

## Adoption

The app adopts attempts of its current partition that are `ready`, or still
`writing` from an earlier boot, on activation, on the `captureReady` Darwin
event (coalesced into one follow-up pass) and from a background refresh task
that reschedules itself. An unsealed capture is first sealed from its journal
(`DictationCaptureWriter.sealedOriginal`). Library captures go through
`DictationLibraryStore.adopt(folder:)` and are then resolved by ID, so a pass
interrupted after the move resumes; local ones go through the audio archive.
The attempt record is removed only after its recording, and a `complete`
result, are saved. Undispatched captures join `TranscriptionRetries`, or are
transcribed at once during a background refresh; uncertain ones wait for
Transcribe Again; canceled ones keep their audio only; captures without audio
are dropped. The keyboard recovers its own orphans as `uncertainDispatch`: a
capture from another launch whose beat is older than 15 seconds, or from
another known boot.

## Delivery

Every dictation carries an attempt ID and the `documentIdentifier` it started
in. The producer, the app or `KeyboardRuntime`, writes one `DeliveryResult`;
the delivery owner inserts it only into that document within 30 seconds and
writes a receipt. Within the same 30 seconds anything else waits behind the
keyboard's Insert last dictation control. App liveness is a boot-session,
uptime and foreground lease refreshed every second, so a suspended app is
never mistaken for a live one.

## Known gaps

- Keyboard recordings do not teach the voice profile; only the app learns.
- Transcribe Again still uses `AccessTranscriber`'s own batch path; moving it
  to `GrantedDictation.transcribe(original:)` deletes `AccessTranscriber`.
- Retries of undispatched captures live only as long as the app process.
- Whether the keyboard can pick the built-in microphone on every route, and
  whether `documentIdentifier` survives the launch round trip, need device
  acceptance.
