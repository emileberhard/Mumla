# Privacy

Last updated: 2026-12-26

Mumla turns your speech into text on Mac and iPhone. It has no sign-up or
advertising, does not track you across other apps or websites, and sells no
data. This policy describes
the official builds: the App Store, TestFlight and Developer ID download. Their
controller is Emil Eberhard, Sweden; send privacy questions and requests to
[eberhard.emil@gmail.com](mailto:eberhard.emil@gmail.com). A build you make
yourself uses the access service, iCloud container and crash-reporting
project its builder configures, and that builder is responsible for them.

## Recording

Mumla uses the microphone only while you dictate: while you hold the
dictation key on Mac, or from one press to the next, and on iPhone between your
start and stop taps. On iPhone, the Mumla keyboard records the dictation
itself through the built-in microphone, using an embedded web view that loads
no remote content. When it cannot, it opens the app, which starts a session
that keeps the microphone open in the background so the keyboard can start
dictating at once; iOS shows its microphone indicator for as long as the
session runs. Mumla keeps no audio from outside a dictation.

Before transcribing, Mumla saves the original audio of every dictation on your
device, including dictations that fail, are very short or are canceled, so a
failed transcription can be retried. While a dictation is unfinished, Mumla also
keeps its time, state, account reference and any text until saved in history.
If ownership is unknown, the recording stays separate on this device.
The keyboard writes its recordings into the
container it shares with the app, which moves them into your history the next
time it runs.

## Transcription

Mumla sends each dictation to Microsoft's MAI-Transcribe-2.5 speech model on
Azure. Microsoft receives the audio while you speak, together with your
dictation languages, dictionary terms, which help it recognize names and
words, and whether you chose word-for-word transcripts. If no text comes back,
Mumla sends the saved recording again by itself, also after it has been
restarted, and it does so when you use Transcribe Again. Canceled or
incomplete recordings are never resent automatically. Mumla never captures your screen.

The official builds send each recording to Mumla's access service, which the
maintainer operates, over an encrypted connection through Cloudflare's network. The service
checks your free minutes and forwards the recording through a router that
holds Microsoft's credential. For each request the router records metadata
under the service's own key: path, response status, byte counts, timing and
model. For each dictation the service logs a random identifier, the result,
the length of the audio and how long each step took, without your account or
network address. Neither stores audio, transcripts or dictionary terms. Microsoft handles
what it receives under its own terms and retention policies, which this policy
cannot change.

## Your voice

With **Voices** set to **Only Mine**, the default, Mumla learns your voice so it
can leave other people's words out of your dictations. On devices signed in
to iCloud, a speaker model built into the app turns your speech from dictations
in which it hears only one voice, including earlier recordings in your Mumla
library, into a voice profile. To learn from an earlier recording that is only
in iCloud, it downloads that recording. It keeps numbers describing how voices sound
from up to 24 recent qualifying recordings. Those samples can include other
people. Mumla uses the voice that clearly predominates. The profile is not
included in device backups.

While **Sync Dictations Between Apps** is on, your devices share your voice
through the private database of your iCloud account, so a new device knows it at
once and other apps from the same developer that use this library can recognize
you too. Only samples that match the predominant voice are shared, at most 24,
each with the ID and time of its recording, in a field your device encrypts with
keys from your iCloud Keychain. The predominant voice is normally yours; if
someone else dictates more than you do, it can be theirs. With the setting off,
Mumla shares no samples and each device learns your voice on its own. Nobody else
receives them.

While you dictate, Mumla compares the voices it hears with each other and,
once learned, with your voice profile on the device. Once Mumla has learned
your voice, the access service keeps each dictation's audio in memory until a
few seconds after its transcript. When Mumla detects possible other voices,
it asks the service to have Microsoft also tell the speakers apart, with the
timing of each word; when you transcribe a
saved recording again, it asks for the speakers in the same request. Mumla then
compares each speaker with your profile on the device and leaves out the words
of voices that are not yours. The full transcript, with everyone's words, stays
in History on that device, where **Show Everyone** shows it; it is not synced to
iCloud.

## Your free minutes

Every iCloud account gets free transcription minutes each month, shared by its
devices. To count them, the app asks iCloud for a one-time proof of your
account, and the access service exchanges it with Apple for your account's
CloudKit user identifier for Mumla, ignoring names and contact details. The
service stores a hash of that identifier mapped to a random account number,
hashes of the sessions it issued to your devices, and the seconds of audio you
used each month, for the current and previous two months. To understand how
Mumla is used, it also keeps, for each day your account uses Mumla on iPhone or
Mac, how many times its devices signed in and dictated, the seconds of audio
and whether you used up your free minutes, for 13 months, and the day your
account first signed in and first dictated. It counts sign-ins
per network address in memory only, to limit abuse, and keeps no request log
with your address. Each device keeps its own session in its Keychain, where it
does not sync.

## Mumla Pro

Mumla Pro is an App Store subscription you buy on iPhone or iPad. Apple handles
the payment; Mumla never sees your payment details or Apple Account. The
purchase carries your random account number so the access service can credit
Pro to your iCloud account on all its devices. The app sends the service
Apple's signed record of each purchase, and Apple's servers tell it about
renewals, cancellations and refunds. For each subscription the service stores
its transaction identifiers, its purchase, expiry and refund dates, and the
account it belongs to, for as long as the service runs. TestFlight purchases,
which cost nothing, are stored the same way.

## Delivering text

On Mac, Mumla puts the transcript on the clipboard, replacing what was there,
and pastes it into the frontmost app by simulating Command-V; with Press Return
After Pasting on, it then presses Return. The transcript stays on the clipboard
afterwards, where other apps can read it and, with Handoff on, your other Apple
devices can paste it through Universal Clipboard. Mumla watches modifier keys
for the dictation key, Escape and Space while recording, and Escape while
waiting for text. It does not record or send what you type.

On iPhone, the app copies each transcript to the clipboard without an
expiration, where other apps can read it and Universal Clipboard can share it,
and hands it to the Mumla keyboard through a container the app and keyboard
share on the device. That container keeps the latest transcript and the five
most recent ones for the keyboard. The keyboard needs Full Access to reach that
container and the Mumla sign-in the app shares with it through the device's
keychain, which lets it transcribe its own recordings. For that the app also
copies your languages, dictionary, transcript style and, with Only Mine on,
a summary of your voice from the profile into the container. The keyboard does not read the text
around the cursor or what you type with other keyboards. It remembers which
app it is typing in, so that Mumla can return you there after starting a
session, and the identifier iOS gives the text field a dictation started in, so
it inserts the transcript only there. The shared container also keeps the
latest start, stop and cancel command, each with a random ID and timestamp,
and the ID the app last acted on, to authenticate the keyboard’s dictation
requests. It keeps the random ID of the last delivery you canceled so the
keyboard cannot insert it later. These records stay on the device.

## History, dictionary and recordings

To diagnose sync delays, each library and archive keeps delivery details
for up to 500 dictations on the device. These records contain dictation IDs,
timestamps and error codes. They contain no text or audio. Mumla does not
upload them. You can read delivery details for the current account with
the local command-line tool, including from a trusted connected device.

Mumla keeps your transcripts, with their time, provider and the name of the
device they were made on, your dictionary and your recordings on your device.
When you are signed in to iCloud, it syncs them to the private database of your
iCloud account, so your Mac and iPhone share them; nobody else, including the
maintainer, can read that database. Transcripts, dictionary terms and recording
details are stored in CloudKit's encrypted fields, which your device encrypts
with keys from your iCloud Keychain before uploading; recordings are stored as
CloudKit assets, which iCloud encrypts. With Advanced Data Protection on, only
your devices hold these keys. Settings such as your languages, and words
suggested for your dictionary with the spellings they were heard as, sync
through iCloud key-value storage. The suggestions key includes a hash of
your account identifier to keep accounts separate.

While Mumla checks a saved account after launch, new recordings stay on
this device. They go into History automatically if the account matches.
If the account differs or Mumla could not identify one, you can select
a recording by date in Transcripts to
add it to your current iCloud account and resume transcription.

Mumla never deletes recordings on its own. Deleting or clearing transcripts in
Transcripts removes them from your devices and iCloud and keeps their recordings;
transcripts another app saved to the shared library are only hidden, on the
device you deleted them on.
Once iCloud holds a recording, its local copy moves to a cache folder the system
may clear, and Mumla downloads it again when you play, export or transcribe it.
Other apps from the same developer that use this
iCloud library, such as RemoteCoder and AgenTTY, can save their dictations to
it and use your shared dictation settings and dictionary; their own privacy
policies describe them. **Sync Dictations Between Apps**, on by default, also
saves Mumla's dictations and their recordings to that shared library, where
those apps can read them; turn it off to keep new dictations out of it.
On iPhone, while it is on, RemoteCoder also leaves the text and recordings of
its latest dictations in a container shared only with Mumla on that iPhone, so
they appear in Mumla before iCloud delivers them; turning it off empties that
container. When you play or export one of them, Mumla copies the recording to
a private temporary folder. Mumla keeps up to eight copies and removes copies older than an hour on the next access. To delete everything, delete Mumla's transcripts in
Transcripts, remove its data from iCloud in your device's iCloud storage settings
and delete the app.

On Mac, the `mumla` command-line tool reads your history and exports
recordings through the running app, on the Mac or on an iPhone connected to it.
These requests stay on your devices.

## Diagnostics

The official builds send crash and error reports to Sentry, in its European
Union data region, so that problems can be fixed. Reports cover crashes, app
hangs, errors and warnings, such as a dictation that took long to arrive, with
how long each step took; on Mac, timing for a sample of operations; and
on iPhone, a running log of the app's and keyboard's state changes, such as
sessions starting and transcripts being inserted. They include the app
version, the device model and system version, the app's state, the type of
microphone and audio route, the network connection type, the model, your
dictation languages, counts and durations, such as how many speakers a
dictation had and how many were left out, the address, status and size of the
app's recent requests to the access service, a random identifier of a
dictation that the access service's log also has, the random identifiers of up
to three recordings that could not be uploaded to your iCloud dictation library,
and on iPhone the identifier of the app the keyboard is typing in. An error is
reported as a fixed description of what failed plus the error's type, domain
and numeric code, such as an HTTP status; the text of error messages, including
any a provider returned, is left out.
From iOS 27 and macOS 27, the apps also forward the system's own reports of
crashes, hangs, slow launches and terminations for exceeding memory or time
limits, the keyboard's included: the system's termination reason, call stacks
of code addresses, and the type of an uncaught exception, without its message.
Diagnostics are built to leave out transcripts, dictionary terms and audio. Sentry, like any server, sees the network address a report comes
from.

The Mac app also keeps the same events in a log in your Library's Logs folder
for 48 hours, which **Copy Diagnostics** copies to the clipboard, and both
apps write them to the system log on the device.

## Your choices

You can revoke the microphone, Input Monitoring,
Accessibility or keyboard Full Access permissions, sign out of iCloud to keep
everything on one device, and build Mumla yourself with your own services.
Set **Voices** to **Everyone** to keep every voice and stop learning yours.
**Forget My Voice** deletes your voice from iCloud and from each of your devices
when it next connects, which learn it again from your next dictations. Deleting
the iPhone app deletes only that iPhone's profile; use Forget My Voice first to
delete it everywhere, also before deleting the app on a Mac. If you are offline,
Mumla tells you to keep the app until it has deleted your voice from iCloud.
Turning something off stops its future use; it does not delete what providers,
iCloud or Sentry already received. To have the access service forget your
account, its usage and its purchases, email the address above.
