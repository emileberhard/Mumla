# Mumla

Mumla is dictation for Mac and iPhone. On a Mac, hold the Globe key, speak,
and the text appears in the app you were typing in. On an iPhone, tap the
microphone on the Mumla keyboard to dictate directly into a text field.
Mumla transcribes with Microsoft's MAI-Transcribe-2.5 while you
speak, guided by your own dictionary of names and terms.
Your transcripts, dictionary and original recordings follow you between
devices through your private iCloud database.

## Get it

The Mac app is a notarized download at <https://mumla.esmadil.se/>, which also
links to [Mumla for iPhone and iPad](https://apps.apple.com/app/id6779234657)
and the TestFlight beta. There is no Mac App Store version because its
sandbox rules out the global key and automatic paste that Mumla relies on.

Every iCloud account gets 60 free minutes of transcription a month, shared by
its Macs and iPhones, with nothing to sign up for. The apps prove which iCloud
account they belong to through CloudKit; Mumla's access service, which the
maintainer operates, meters the minutes and forwards each recording to the
speech model. The apps contain no provider credentials.

## How it works

- **Mac.** A menu bar app. Hold the Globe or Fn key to talk, or press it once
  to start and again to stop. Escape cancels while recording or waiting for
  text and keeps the recording. Mumla puts the transcript on the clipboard and
  pastes it, and can press Return if the same app is still in front.
  A setup wizard walks through the
  Microphone, Input Monitoring and Accessibility permissions.
- **iPhone.** After setup, the keyboard records through the built-in
  microphone, sends the audio to Mumla's transcription service and inserts
  the result. The screen stays awake during keyboard recording.
  Full Access lets it use the network and share settings and
  recordings with the app. If the keyboard can't record directly, it uses
  the app's session, opening Mumla if needed. Switch to your usual keyboard
  for letters.
- **Offline recovery.** If Mumla couldn't identify your account, open
  Transcripts after signing in and choose Recover Offline Dictation. Select
  the recording by date to add it to your current iCloud account.
- **Library.** Every dictation keeps its original audio, so a failed or poor
  transcription can be transcribed again. History, the dictionary
  and recordings sync through CloudKit, and settings and suggested words
  through iCloud key-value storage.

[PRIVACY.md](PRIVACY.md) describes exactly what goes where.

## Build it yourself

You need a Mac with the Xcode version in `.xcode-version` and
[just](https://just.systems).

```bash
just                # list every recipe
just build-mac      # compile the Mac app without signing
just build-sim      # compile the iPhone app and keyboard for the simulator
just test-keyboard  # keyboard delivery tests
just loss-test      # cut the network and kill the app during dictations
```

`just loss-test` needs [Bun](https://bun.sh). It feeds a synthetic recording to
the Mac app's own recording, streaming, archive and retry code, against the
code in `services/access/` on localhost with a stand-in provider and iCloud.
Each scenario cuts or stalls the connection, breaks the service or kills the
app, with and without the shared library. After Stop, History must contain
the transcript exactly once and it may be pasted at most once. A kill during
recording must leave one original for explicit transcription. It uses no microphone, account or
provider, and pastes nothing. `just loss-test "mid-speech"` runs the scenarios
with that name; `.local/loss-test/report.json` holds each one's timeline.

`just packages`, which these run first, anonymously checks out public GrantKit
at the revision in `scripts/GrantKit.revision` into `.local/GrantKit`. Other packages
resolve only to the versions in the committed `Package.resolved`, and
`Packages/Sentry` pins the Sentry binary. CI compiles
both apps unsigned and runs the keyboard and shared tests.

To run Mumla on your own devices, replace the maintainer's values with yours.
Put `DEVELOPMENT_TEAM = <your team ID>` in `Apple/Config/Local.xcconfig`, which
git ignores and the shared build settings include last. Change the rest in the
files themselves: the bundle identifiers, App Group and iCloud container in
`Mumla.xcodeproj/project.xcproj` and the entitlement files; the Debug
configurations' manual signing with the provisioning profiles `Mumla Mac
Development`, `Mumla iOS Development` and `Mumla Keyboard Development`, also in
the project, which a local configuration file cannot override; the access
service origin, `MumlaAccessOrigin`, in `Apple/Config/MumlaMac-Info.plist` and
`Apple/Config/MumlaiOS-Info.plist`; and the Sentry DSN in
`Mumla/Services/AppDiagnostics.swift` and `ios/Shared/CrashReporting.swift`, or
your build's crash reports go to the maintainer's project. Transcription needs
your own access service from `services/access/`, whose README covers its
configuration, and a CloudKit API token for your container as
`MUMLA_CLOUDKIT_API_TOKEN` in `Local.xcconfig`.

[AGENTS.md](AGENTS.md) covers the code's ownership, invariants and commands,
and `docs/` holds the design records.

## License and security

Mumla is source-available under [PolyForm Shield 1.0.0](LICENSE): you may read,
run, change, self-host and share it for any purpose except providing a product
that competes with it. The license covers the code, not the Mumla name or
icon, which stay reserved: a fork you distribute needs its own.
[THIRD_PARTY_NOTICES.md](THIRD_PARTY_NOTICES.md) lists the components Mumla
includes and their licenses.

Report vulnerabilities privately through
[GitHub security advisories](https://github.com/emileberhard/Mumla/security/advisories/new),
not in a public issue.
