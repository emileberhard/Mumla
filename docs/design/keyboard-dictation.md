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
| app | something blocks the keyboard and the app's session is live | the existing App Group command starts the app's capture |
| launch | something blocks the keyboard and the app is not live | the keyboard writes `Attempts/pending/<id>` and opens `mumla://dictation/start?attempt=<id>` |

The launched app claims the attempt once by renaming it to `claimed/<id>`,
starts its session and dictation, waits until it is recording in the
foreground, and returns to the host: system back, then the host's URL scheme,
then the manual hint. Opening the app normally starts no session.

## Capture in the keyboard

`PageMicrophone` loads a local page into a hidden `WKWebView` that captures with
`getUserMedia` and an AudioWorklet, posting 16-bit PCM at the context rate.
The page routes into a `MediaStreamDestination`, because WebKit pauses
speaker-bound contexts in an extension. WebKit's capture session allows
Bluetooth input, so the keyboard picks the built-in microphone by label and
fails closed to the launch route. `KeyboardMediaHold` takes a non-mixable
playback session first so other audio pauses, and releases it with
`notifyOthersOnDeactivation`.

`KeyboardRuntime` writes the PCM into a detached SpeechKit capture
(`DictationCaptureWriter.detached`) inside `KeyboardCaptures/<id>/`, beside
`<id>.attempt.json`, and streams 16 kHz PCM to `GrantedDictation`. The attempt
record holds its state (`writing`, `ready`), a lease of boot session, launch ID
and uptime beat, the disposition and the result.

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
account, the archive (`library` or `local`) and the voice selection. With Only
Mine on, it copies `VoiceProfile.json` beside it; the keyboard copies that into
its temporary directory before each recording and filters with the same
`VoiceCheck`. The app republishes on activation, backgrounding, settings
changes, voice learning or forgetting, and account invalidation. A snapshot for
another account routes to launch.

## Adoption

The app adopts attempts that are `ready`, or still `writing` from an earlier
boot, on activation, on the `captureReady` Darwin event and from a background
refresh task. Library captures go through `DictationLibraryStore.adopt(folder:)`,
local ones through the audio archive. A `complete` result is recorded with its
model; undispatched or uncertain ones join `TranscriptionRetries`; canceled
ones keep their audio only. The keyboard recovers its own orphans: a capture
from another launch whose beat is older than 15 seconds, or from another boot.

## Delivery

Every dictation carries an attempt ID and the `documentIdentifier` it started
in. The producer writes one `DeliveryResult`; the delivery owner inserts it
only into that document within 30 seconds and writes a receipt. Anything else
waits behind the keyboard's Insert last dictation control. App liveness is a
boot-session and uptime lease refreshed every second, so a suspended app is
never mistaken for a live one.

## Known gaps

- Keyboard recordings do not teach the voice profile; only the app learns.
- A local-archive capture killed before sealing cannot be adopted.
- Transcribe Again still uses `AccessTranscriber`'s own batch path.
- Whether the keyboard can pick the built-in microphone on every route needs
  device acceptance.
