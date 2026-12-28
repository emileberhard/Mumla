# iOS audio session

`SessionAudioEngine` and `AudioRouteValidationPolicy` own the iOS app's audio
session and microphone routing.

- Keep `allowHapticsAndSystemSoundsDuringRecording` on so the keyboard keeps
  haptics while the app is recording-ready in the background.
- Prefer the built-in microphone. Never enable Bluetooth HFP input or silently
  fall back to AirPods or another microphone; Bluetooth A2DP is fine for output.
- Never use `defaultToSpeaker`: it can force media to the phone speaker with
  headphones connected, and the built-in mic then captures that media.
- The session is a mixable `playAndRecord` session from the moment the app
  starts it, with `mixWithOthers` and `allowBluetoothA2DP`, never
  `interruptSpokenAudioAndMixWithOthers` or `duckOthers`. The keyboard's tap
  only toggles whether the running engine's tap buffers samples; it never
  starts input or changes categories, which iOS can reject with
  `cannotInterruptOthers` (`!int`, `560557684`). The one exception is a session
  that already lost its input (engine stopped, an interruption without
  `.ended`, or the built-in mic missing from the route): dictation start
  restarts the engine once and ends the session if that fails.
- `currentRoute.inputs` can be briefly empty while the built-in mic is still
  available, as right after `setPreferredInput`. Defer and retry validation
  while the route has no inputs, then end the session and transcribe the captured audio
  if the built-in route cannot be restored.
- `SessionAudioEngine` creates a fresh `AVAudioEngine` on every start and drops
  it after a media-services reset; a recording in flight is finalized with the
  PCM captured so far. An idle session whose restart fails after an
  interruption, a media-services reset or a failed idle restore retries on the
  `DictationInterruptionPolicy` probe schedule before ending.
- Dictation survives Siri-class announcements: on `.began` it pauses in place
  and force-resumes on the probe schedule, never gated on `.ended` or
  `.shouldResume`. No supported API prevents these interruptions (CallKit and
  capture-session tricks were rejected in July 2026).
