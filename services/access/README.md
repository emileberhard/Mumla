# Mumla access

A single Bun service verifies iCloud identity, issues device sessions and enforces
one shared monthly transcription allowance. The approved boundary is recorded in
[the access design](../../docs/design/mumla-access-service.md).

```sh
bun install --frozen-lockfile
bun run check
bun test --timeout 5000
MUMLA_LONG_STREAM=1 bun test tests/process.test.ts -t seven-minute
bun build.ts 1.2.3 <full-source-commit> <output-file>
```

The `MUMLA_LONG_STREAM` run is opt-in: it paces seven minutes of audio against a
local router stand-in that refuses requests longer than five minutes, as the
provider does.

Use the exact Bun version in `.bun-version`; the build refuses another runtime.
When updating Bun, copy the `bun-linux-x64.zip` digest from that release’s `SHASUMS256.txt` into `.bun-linux-x64.sha256`.
The build produces one Linux x64 executable with its version and commit embedded.
The private tag poller builds only admitted annotated releases from main; CI uses
0.0.0 to check the build. A release uses the app's same plain version tag. The
public release must wait for this version's open, ready health before app uploads.

## CLI and private configuration

`mumla-access version` prints `{version,commit}` without loading configuration.
`mumla-access init --config <absolute-private-json>` explicitly creates the
initial ledger and refuses an existing path. The deploy poller never initializes
state. `mumla-access serve --config <absolute-private-json>` requires the
existing ledger and starts fenced on loopback. `mumla-access check --config
<absolute-private-json>` validates the configured **offline snapshot** read-only
and checks the live router's `/health` response and checks the configured
CloudKit API token with `users/caller` without a user proof (421
`AUTHENTICATION_REQUIRED`). Definite denial, 400/404, 401 authentication failure
or an unexpected 200 fails with exit 1. Transient CloudKit network, timeout and
server failures leave identity unproven: `check` prints
`{version,commit,ready:false,identity:"unproven"}` and exits 75 (retryable).
Only a proven API token prints `{version,commit,ready:true,identity:"proven"}`
and exits 0, so an outage cannot admit an unproven candidate. A running service
keeps existing sessions and transcription available during those transient
failures and gates enrollment only. Neither check dispatches provider work. The
offline check must not be pointed at the live exclusive database. Run both the candidate and
previous executable against the snapshot before fencing production.

Configuration is a required JSON object; no operator defaults are committed:

| Field                      | Contract                                                           |
| -------------------------- | ------------------------------------------------------------------ |
| `listenPort`               | Unprivileged loopback port                                         |
| `database`                 | Absolute private SQLite path; parent directory already exists      |
| `cloudKitContainer`        | Existing containing-app container, Production                      |
| `cloudKitAPIToken`         | Container API token; also an app release input                     |
| `routerOrigin`             | HTTP loopback origin with no path or credentials                   |
| `routerKey`                | Server-only restricted transcription key                           |
| `operatorToken`            | At least 32 random characters; operator endpoints only             |
| `freeMonthlySeconds`       | Initially 3600; service-owned policy                               |
| `proMonthlySeconds`        | Pro's monthly limit for Production purchases (30 hours)            |
| `sandboxProMonthlySeconds` | Pro's monthly limit for Sandbox purchases (App Review, TestFlight) |
| `subjectOverrides`         | Object from verified subject UUIDs to monthly seconds              |
| `appStoreBundleId`         | The iOS app's bundle ID that signed transactions must carry        |
| `appStoreAppId`            | The app's App Store Apple ID, checked on Production payloads       |
| `subscriptionGroupId`      | The Mumla Pro subscription group                                   |

The apps take the origin from `MumlaAccessOrigin` in their Info.plists and the
CloudKit API token from the release environment's `MUMLA_CLOUDKIT_API_TOKEN`.
Neither is an inference credential. No router key is included in any app.

Use one unprivileged systemd service, private state directory, `UMask=0077`,
`Restart=on-failure`, `TimeoutStopSec=10` and `SendSIGKILL=no`. Start command is
the `serve` command above. Configure an explicit `RestartSec` and start-limit
policy in the private unit; do not rely on systemd's rapid-restart defaults. The
private poller sends SIGTERM only after a successful idle fence; the process
refuses an active shutdown and reports an incident. Private ingress is the
Cloudflare tunnel: it provides TLS, supplies `CF-Connecting-IP`, rejects
`/internal/*` from public traffic and caps headers/bodies. The listener is
loopback only; Cloudflare overwrites the client IP header. No generic forwarding
headers are trusted. Enrollment requires that IP; missing/invalid IP refuses
only that request with 503 and an incident log limited to once per minute.
Acceptance must verify the real IP and a paced 150-second stream, a stream that
stops at a short grant's bound and a canceled stream through the real tunnel. Enrollment permits 10/origin/minute (IPv4-mapped IPv6 normalizes to
IPv4; other IPv6 allows 10 per /64 and 100 per /48) with no shared minute budget,
so junk from a few origins cannot lock out everyone's sign-in; a full 10,000-entry
origin table forgets its oldest entry. At 32 sessions, enrollment
evicts the earliest-expiring (least recently renewed) session and revokes its
unused grants. At most two attempts and four data requests per account run
concurrently; the per-account request cap is checked before the 64-request
global pool. Health and operator routes remain available outside that cap.
Enrollment has eight separate slots and never blocks the idle fence. Both
enrollment and grant bodies have two-second deadlines; grant requests
authenticate before body reads. Claimed attempts must provide their definition
(the stream's `start` message) and first complete
PCM sample within three seconds. Dispatch starts when Bun fetch pulls the
rebuilt request body's first bytes. A claimed attempt the client fails, dispatched or not,
including a header-only stall or invalid upload, costs at least one second; a
fence or closed admission before dispatch returns retryable 503 for free.

## Operator HTTP contract

All operator calls use `Authorization: Bearer <operatorToken>` on loopback;
there are no caller-selected files, commands or credentials in request bodies.
Responses use `Cache-Control: no-store`.

| Request                 | Response                                                                                                   |
| ----------------------- | ---------------------------------------------------------------------------------------------------------- |
| `GET /healthz`          | Public; 200 `{version,commit,ready:true}` only when initialized, checked and admission open; otherwise 503 |
| `GET /internal/status`  | 200 `{version,commit,ready,admission_open,active}`; usable while fenced                                    |
| `POST /internal/backup` | 200 `{sha256,bytes}` after atomically publishing `${database}.backup`; 409 if another backup runs          |
| `POST /internal/fence`  | 200 `{admission_open:false,active:0}` if idle; 409 with current state/count otherwise, admission unchanged |
| `POST /internal/reopen` | 200 `{admission_open:true,active}` only when ready                                                         |

`active` is dispatched uploads plus a backup in flight. Enrollment is nondurable:
an idle replacement can interrupt it, and the client retries. Enrollment checks
admission again before committing, so it cannot persist after a fence. Closing
admission cancels pending enrollment bodies, CloudKit proof exchanges and
undispatched claimed uploads. Those uploads return 503 and release the grant
without charge; the client requests a new grant. Unused grants do not block
idle: the synchronous idle fence revokes them before closing admission. A client
automatically retries a retryable 503 grant refusal. A fence-revoked grant
returns 401 `invalid_grant`: request a new grant without
re-enrolling. Never retry an uncertain inference upload.

The router readiness probe requires its documented `/health` response with
`service: "llm-router"` and `status: "ok"`. It proves router health; the live
app integration gate separately proves the server key, transcription permission
and provider behavior. This readiness gap is accepted for launch: a wrong router
key fails closed through the fatal 401/403 incident on inference. CloudKit API
probes have a three-second deadline. `ACCESS_DENIED`, 400/404, 401
`AUTHENTICATION_FAILED` or an unexpected 200 fails startup. Transient probe
failures keep the process up but return `503 identity_unavailable` to
enrollment. Enrollment retries the probe on demand with a shared, jittered
exponential backoff from one second to about a minute; no user proof is sent
before it succeeds. Runtime 401 `AUTHENTICATION_FAILED` reports the
`cloudkit_configuration_invalid` incident; 403/`ACCESS_DENIED` reports
`cloudkit_access_denied`. Both refuse only that request with 503 and a bounded
incident log. A runtime 421 authentication error returns 401 `invalid_identity`.

The live owner makes a consistent `VACUUM INTO` snapshot with integrity validation
and SHA-256. The temporary snapshot is chmod 0640 before atomic publication in
the service-owned, backup-group-readable setgid directory (mode 2750). The live
ledger and private configuration remain private to their owners. The poller
copies the published snapshot plus private configuration, verifies the hash
and SQLite integrity, and retains the latest two recovery points. It never copies
a live WAL database or restores old usage during executable rollback. No identity
secret exists. The initial schema is version 1 and rollback-readable; future
schema changes need an explicit compatibility transition. Pro is a
forward-only boundary: the pre-Pro executable rejects Pro's configuration and
ignores purchases, so it is never a rollback target once Pro ships. The first
Pro deploy's fallback restores the previous executable together with its
previous configuration, and its pre-fence check runs the previous executable
with that configuration too.

The private poller prepares/checks while open, waits at most 900 seconds for idle,
fences atomically, replaces, validates status, then reopens. Failure before fencing
leaves admission open; failure after fencing restores the compatible previous
executable and reopens. An ambiguous state is inspected before any shutdown.
No active capture/upload is killed to complete a normal deployment. If sustained
traffic measurably prevents idle deployments, a reviewed drain step or overlapping
slots will be needed; neither is launch scope.

The private poller is the single admission owner after restart as well as during
deploy. Outside a deploy, it reopens a ready but fenced unplanned restart and
sends a Lykta alert. After three such restarts within an hour it stops reopening
and alerts that the service needs the operator. Every service boot stays fenced.

## Data and limits

Only identity hashes, stable random subject UUIDs, hashed sessions/grants,
monthly sample aggregates and daily activity counts persist. No audio,
dictionary, transcript or CloudKit token is stored. Keep the current and
previous two months of aggregates and 13 calendar months of daily activity;
expired sessions and unused grants are pruned. Subject mappings remain for account and
purchase ownership. One row per App Store subscription keeps its latest signed
state and owner, bounded by the number of subscriptions. SQLite pages are capped at 192 MiB; WAL checkpoints
and bounded pruning keep transient state small. The private supervisor caps
logs, the poller retains two executable artifacts and recovery points. The
one-MiB page reserve raises a fatal capacity incident before the page cap.
Startup checks the same reserve, so the service stays unavailable until space is
freed. Automatic restarts follow the private unit's delay and start-limit
policy; the operator may need to reset and restart a limited unit. The private
poller alerts the operator and never reopens a failed check. Unexpected
ledger/operator failures log a content-free error class/SQLite code, close
admission and exit nonzero after current requests finish or fail. Startup
recovery releases dangling holds; a failed settlement cannot block process exit.
The private poller applies the reopening policy above once readiness succeeds.

A transcription may use at most 1,800 seconds or the
account's remaining minutes, shared with its other running attempt, expires
unclaimed after 30 seconds and must finish within its audio length plus 70
seconds of the grant. A live dictation past four minutes continues in a new
provider request, described under [the
design](../../docs/design/mumla-access-service.md#provider-request-limit); Bun's
own five-minute idle timeout is off for those requests, because the provider
answers only after a request's last audio. Meter actual 16 kHz samples. Charge a
produced transcript or a client-caused failure of a claimed attempt, rounded up
to whole seconds with a one-second minimum; a provider 400 or 422 input refusal
costs exactly one second. Connection failures, router refusals, other provider
4xx and 5xx, invalid 200 responses, pre-dispatch fences and service crashes
release the attempt without charge. Never forward or meter
beyond the grant limit. Incomplete uploads have
a cumulative floor of 8,000 parser-received PCM samples per second of
client-input waiting, after a ten-second grace. Waiting on upstream consumption
pauses this clock and is never classified as a client timeout. The periodic
check defeats silence and trickling, aborts as a client failure and settles
measured input, with the one-second minimum. Normal real-time capture
supplies 16,000 samples/second; recovery streams are faster. A completed upload
waiting for its result has no progress timer. Response-read cancellation retains
client-failure charging. Recovery transcription is a new admitted attempt.
Periods are UTC calendar months; clients render the returned reset instant
locally. Pro raises the same month's limit; it never resets used samples.

## Diagnostics and usage analytics

Each transcription logs one JSON line to the journal: `event` `dictation`, a
random `id` that the client also receives in its `result`, `voices` or `error` reply, the
`route` (`stream`), `status` and `code` (the operator's code, which
can be more specific than the client's, or `499` `client_closed` when the client
left first, such as a canceled dictation), `audio_ms`, and milliseconds from the
stream opening for `dispatch` (the router pulled the first
body bytes), `audio_end` (the client's last audio), `upstream` (the router
answered) and `settled`. `upstream - audio_end` is the provider's finalization
plus the router hop. The router's vendor rows add `request_body_ms` and
`response_headers_ms`; they carry no dictation ID, so match them by time. The
line carries no subject, session or address. A requested speaker pass adds one
`voices` line with the same `id`, its `code`, its `ms` and its `audio_ms`. The service unit's journal rate
limit and the poller's batch bound both count these lines; raise them with the
dictation rate.

`activity` holds one row per subject, UTC day and platform, written in the same
transaction as the event it counts. Apps send `Mumla-Platform: ios` or `macos`;
anything else is `unknown`, as from installs before this header. `enrollments`
counts issued sessions, `dictations` charged attempts, `charged_samples` their
charged audio at 16,000 per second, matching `usage`, and `free_exhaustions` the
settlement that used up a free month; apps stop asking once it is gone, so the
service never sees later refusals, and a subscriber can never run out of free
minutes, and a refunded purchase is no conversion. Rows older than 13 calendar
months prune 100 at a time, and while the ledger uses more than half its page
cap the oldest days prune too, so analytics never crowd out billing; that
reports `analytics_capacity` once per process and UTC day.

`subject_starts` keeps each subject's enrollment day and first charged
dictation and is never pruned. Subjects created before it have no row: their
start is unknown, not their first later activity.

Analyse the sealed daily backup snapshot, never the live ledger:

```sql
-- Active accounts and minutes per day and platform
SELECT day, platform, COUNT(*) AS accounts, SUM(dictations) AS dictations,
       ROUND(SUM(charged_samples) / 960000.0, 1) AS minutes
FROM activity WHERE dictations > 0 GROUP BY day, platform ORDER BY day;

-- One account, day by day
SELECT day, platform, dictations, ROUND(charged_samples / 960000.0, 1) AS minutes, free_exhaustions
FROM activity WHERE subject = :subject ORDER BY day;

-- Weekly retention by the week an account first dictated
SELECT strftime('%Y-%W', s.first_dictation) AS cohort,
       CAST((julianday(a.day) - julianday(s.first_dictation)) / 7 AS INTEGER) AS week,
       COUNT(DISTINCT a.subject) AS accounts
FROM activity a JOIN subject_starts s USING (subject)
WHERE a.dictations > 0 AND s.first_dictation IS NOT NULL
GROUP BY cohort, week ORDER BY cohort, week;

-- Accounts that ran out of free minutes, and how many have bought or renewed Pro since
WITH ran_out AS (SELECT subject, MIN(day) AS day FROM activity WHERE free_exhaustions > 0 GROUP BY subject)
SELECT COUNT(*) AS ran_out,
       SUM(EXISTS (SELECT 1 FROM subscriptions s WHERE s.owner = r.subject
         AND s.environment = 'Production' AND s.revoked IS NULL
         AND s.purchased >= unixepoch(r.day) * 1000)) AS subscribed
FROM ran_out r;
```

## Purchases

[Mumla Pro](../../docs/design/mumla-pro.md) owns the ownership policy. Apps
submit signed transactions to `POST /v1/purchases` with their session; Apple
posts App Store Server Notifications V2 to the public
`POST /v1/app-store/notifications`. Both verify offline against the committed
Apple Root CA - G3 and apply one idempotent store operation. Allow only Apple's
`17.0.0.0/8` on the notification path at the Cloudflare edge.

After any period the notification endpoint was unreachable or answered 5xx, or
on a report of a missing renewal or refund, replay Apple's notification history
from a checkout into the loopback listener, on the host or through an SSH port
forward. The public origin answers 403, because its edge admits only Apple:

```sh
MUMLA_IAP_KEY_PATH=<private .p8> MUMLA_IAP_KEY_ID=<id> MUMLA_IAP_ISSUER_ID=<id> \
  bun scripts/replay-notifications.ts <Production|Sandbox> <since ISO 8601> http://127.0.0.1:<listenPort>
```

History covers 180 days in Production and 30 in the Sandbox. Replays are safe:
older signed state never replaces newer.
