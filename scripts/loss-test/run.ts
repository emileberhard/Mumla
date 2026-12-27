import { Bench, isolatedCopy, type Line, type State } from "./bench";
import { spoken } from "./tones";

const parallel = 4;
const retrySeconds = 45;
const recoverySeconds = 10;
const outage = 3000;
const second = spoken.toReversed();

interface Scenario {
  name: string;
  expected?: string[][];
  pasted?: number;
  run(bench: Bench): Promise<Line | undefined>;
}

type Launch = ReturnType<Bench["recover"]>;

async function outcome(
  launch: Launch,
  seconds: number,
  { transcripts = 1, settle = 1.5 } = {},
) {
  await launch.until(["recorded"], seconds, transcripts);
  await Bun.sleep(settle * 1000);
  return launch.quit();
}

async function stopped(launch: Launch, times = 1) {
  await launch.until(["stopped"], 20, times);
}

function killedAt(state: State): Scenario["run"] {
  return async (bench) => {
    const launch = await bench.record(state);
    launch.start();
    await launch.until([state], 20);
    await launch.died();
    if (state === "half") return recoverRecording(bench);
    return outcome(bench.recover(), recoverySeconds);
  };
}

async function recoverRecording(bench: Bench) {
  const requests = bench.provider.requests;
  const launch = bench.recover();
  await launch.until(["sealed"], recoverySeconds);
  const end = await launch.quit();
  if (bench.provider.requests !== requests)
    throw new Error("Unrequested transcription during recovery");
  return end;
}

const scenarios: Scenario[] = [
  {
    name: "The provider never answers",
    async run(bench) {
      const launch = await bench.record();
      bench.provider.hold();
      launch.start();
      await bench.provider.heardEverything();
      await stopped(launch);
      bench.provider.releaseNext();
      return outcome(launch, 80);
    },
  },
  {
    name: "Nothing goes wrong",
    pasted: 1,
    async run(bench) {
      const launch = await bench.record();
      launch.start();
      return outcome(launch, retrySeconds);
    },
  },
  {
    name: "Offline from the start, back after the stop",
    async run(bench) {
      const launch = await bench.record();
      bench.network.cut();
      launch.start();
      await stopped(launch);
      await Bun.sleep(outage);
      await bench.network.restore();
      return outcome(launch, retrySeconds);
    },
  },
  {
    name: "Grant request hangs until after the stop",
    async run(bench) {
      const launch = await bench.record();
      bench.network.stall();
      launch.start();
      await stopped(launch);
      await Bun.sleep(outage);
      await bench.network.restore();
      return outcome(launch, retrySeconds);
    },
  },
  {
    name: "Cut between grant and socket",
    async run(bench) {
      const launch = await bench.record();
      bench.network.refusesStreams = true;
      launch.start();
      await stopped(launch);
      await Bun.sleep(outage);
      await bench.network.restore();
      return outcome(launch, retrySeconds);
    },
  },
  {
    name: "Cut mid-speech, back while still speaking",
    async run(bench) {
      const launch = await bench.record();
      launch.start();
      await launch.until(["half"], 20);
      bench.network.cut();
      await Bun.sleep(300);
      await bench.network.restore();
      return outcome(launch, retrySeconds);
    },
  },
  {
    name: "Cut mid-speech, back after the stop",
    async run(bench) {
      const launch = await bench.record();
      launch.start();
      await launch.until(["half"], 20);
      bench.network.cut();
      await stopped(launch);
      await Bun.sleep(outage);
      await bench.network.restore();
      return outcome(launch, retrySeconds);
    },
  },
  {
    name: "Stalled mid-speech, flows again after the stop",
    async run(bench) {
      const launch = await bench.record();
      launch.start();
      await launch.until(["half"], 20);
      bench.network.stall();
      await stopped(launch);
      await Bun.sleep(outage);
      await bench.network.restore();
      return outcome(launch, retrySeconds);
    },
  },
  {
    name: "Cut after finish, before the result",
    async run(bench) {
      const launch = await bench.record();
      bench.provider.hold();
      launch.start();
      await bench.provider.heardEverything();
      bench.network.cut();
      bench.provider.release();
      await Bun.sleep(1000);
      await bench.network.restore();
      return outcome(launch, retrySeconds, { settle: 3 });
    },
  },
  {
    name: "Second dictation while the first waits for the network",
    expected: [spoken, second],
    pasted: 1,
    async run(bench) {
      const launch = await bench.record();
      launch.start();
      await launch.until(["half"], 20);
      bench.network.cut();
      await stopped(launch);
      await Bun.sleep(outage);
      await bench.speakNext(second);
      launch.start();
      await launch.until(["half"], 20, 2);
      await bench.network.restore();
      await stopped(launch, 2);
      return outcome(launch, retrySeconds, { transcripts: 2 });
    },
  },
  {
    name: "Canceled while waiting for the text",
    expected: [],
    async run(bench) {
      const launch = await bench.record();
      bench.provider.hold();
      launch.start();
      await bench.provider.heardEverything();
      await stopped(launch);
      await launch.cancel();
      bench.provider.release();
      await Bun.sleep(12_000);
      return launch.quit();
    },
  },
  {
    name: "Canceled while the recording is sent again",
    expected: [],
    pasted: 0,
    async run(bench) {
      const launch = await bench.record();
      bench.provider.failures = 1;
      launch.start();
      await bench.provider.heardEverything();
      bench.provider.hold();
      await stopped(launch);
      await bench.provider.heardEverything(2);
      await launch.cancel();
      bench.provider.release();
      await Bun.sleep(12_000);
      return launch.quit();
    },
  },
  {
    name: "Another app is in front when the text arrives",
    pasted: 0,
    async run(bench) {
      const launch = await bench.record();
      bench.provider.hold();
      launch.start();
      await bench.provider.heardEverything();
      await stopped(launch);
      await launch.switchApp();
      bench.provider.release();
      return outcome(launch, retrySeconds);
    },
  },
  {
    name: "The text arrives after more than a minute",
    pasted: 0,
    async run(bench) {
      const launch = await bench.record();
      bench.provider.hold();
      launch.start();
      await bench.provider.heardEverything();
      await stopped(launch);
      await Bun.sleep(62_000);
      bench.provider.release();
      return outcome(launch, retrySeconds);
    },
  },
  {
    name: "Provider fails once",
    async run(bench) {
      const launch = await bench.record();
      bench.provider.failures = 1;
      launch.start();
      return outcome(launch, retrySeconds);
    },
  },
  {
    name: "Service answers 503 until after the stop",
    async run(bench) {
      const launch = await bench.record();
      await bench.closeService();
      launch.start();
      await stopped(launch);
      await Bun.sleep(outage);
      await bench.openService();
      return outcome(launch, retrySeconds);
    },
  },
  {
    name: "iCloud status unknown until after the stop",
    async run(bench) {
      const enrolled = await bench.record();
      await enrolled.kill();
      await bench.iCloud("unknown");
      const launch = await bench.record();
      launch.start();
      await stopped(launch);
      await Bun.sleep(outage);
      await bench.iCloud("available");
      return outcome(launch, retrySeconds);
    },
  },
  {
    name: "Killed mid-speech",
    pasted: 0,
    expected: [],
    run: killedAt("half"),
  },
  { name: "Killed while sealing", pasted: 0, run: killedAt("stopped") },
  {
    name: "Killed after the stop, before the network took it",
    pasted: 0,
    async run(bench) {
      const launch = await bench.record();
      launch.start();
      await launch.until(["half"], 20);
      bench.network.stall();
      await stopped(launch);
      await Bun.sleep(1500);
      await launch.kill();
      bench.network.cut();
      await bench.network.restore();
      return outcome(bench.recover(), recoverySeconds);
    },
  },
  {
    name: "Killed after finish, before the result",
    pasted: 0,
    async run(bench) {
      const launch = await bench.record();
      bench.provider.hold();
      launch.start();
      await bench.provider.heardEverything();
      await launch.kill();
      bench.provider.release();
      return outcome(bench.recover(), recoverySeconds);
    },
  },
  { name: "Killed between text and history", run: killedAt("text") },
  { name: "Killed right after history", run: killedAt("recorded") },
  {
    name: "Offline all along, quit, next launch online",
    pasted: 0,
    async run(bench) {
      const launch = await bench.record();
      bench.network.cut();
      launch.start();
      await stopped(launch);
      await launch.until(["sealed"], 20);
      await launch.quit();
      await bench.network.restore();
      return outcome(bench.recover(), recoverySeconds);
    },
  },
  {
    name: "Offline all along, quit, back online after the next launch",
    pasted: 0,
    async run(bench) {
      const launch = await bench.record();
      bench.network.cut();
      launch.start();
      await stopped(launch);
      await launch.until(["sealed"], 20);
      await launch.quit();
      const next = bench.recover();
      await next.until(["ready"], 10);
      await Bun.sleep(2000);
      await bench.network.restore();
      return outcome(next, retrySeconds);
    },
  },
  {
    name: "Killed mid-speech, killed again while recovering",
    pasted: 0,
    expected: [],
    async run(bench) {
      const launch = await bench.record("half");
      launch.start();
      await launch.until(["half"], 20);
      await launch.died();
      const second = bench.recover();
      await second.until(["ready"], recoverySeconds);
      await second.kill();
      return recoverRecording(bench);
    },
  },
];

interface Result {
  name: string;
  library: boolean;
  passed: boolean;
  finding: string;
  pasted: number;
  requests: number;
  waited: number | undefined;
  seconds: number;
  events: string[];
  problems: string[];
}

function judge(
  end: Line | undefined,
  pastes: (string | undefined)[],
  { expected = [spoken], pasted }: Scenario,
) {
  const history = end?.history;
  if (!history) return { passed: false, finding: "the app did not answer" };
  const count = `${history.length || "no"} transcript${history.length === 1 ? "" : "s"}`;
  if (history.length !== expected.length)
    return { passed: false, finding: count };
  if (end.recordings !== Math.max(1, expected.length))
    return { passed: false, finding: `${end.recordings ?? 0} recordings` };
  if (end.linkedRecordings !== history.length)
    return { passed: false, finding: "missing or shared recording link" };
  if (
    pastes.length > Math.min(1, expected.length) ||
    (pasted !== undefined && pasted !== pastes.length)
  )
    return { passed: false, finding: `pasted ${pastes.length} times` };

  const remaining = [...history];
  for (const phrase of expected) {
    const index = remaining.findIndex((text) => {
      const heard = text.match(/[a-z]+/gi) ?? [];
      return (
        heard.length === phrase.length &&
        heard.every((word, i) => word === phrase[i])
      );
    });
    if (index < 0) return { passed: false, finding: "missing or altered words" };
    const [saved] = remaining.splice(index, 1);
    if (!remaining.length && pastes.length && pastes[0] !== saved)
      return { passed: false, finding: "pasted the wrong text" };
  }
  return { passed: true, finding: count };
}

function secondsToText(bench: Bench) {
  const lines = bench.launches.flatMap((launch) => launch.lines);
  const stop = lines.find(({ state }) => ["stopped", "gaveUp"].includes(state));
  const text = lines.findLast(({ state }) => state === "recorded");
  return stop && text && (text.at - stop.at) / 1000;
}

async function measure(
  binary: string,
  scenario: Scenario,
  library: boolean,
): Promise<Result> {
  const startedAt = Date.now();
  const bench = await Bench.open(binary, library);
  let verdict: ReturnType<typeof judge>;
  let problems: string[] = [];
  let pastes: (string | undefined)[] = [];
  try {
    const end = await scenario.run(bench);
    pastes = bench.launches.flatMap((launch) =>
      launch.lines.filter(({ state }) => state === "text").map(({ text }) => text),
    );
    verdict = judge(end, pastes, scenario);
  } catch (error) {
    verdict = { passed: false, finding: `bench error: ${error}` };
  } finally {
    problems = await bench.problems();
    await bench.close();
  }
  return {
    name: scenario.name,
    library,
    ...verdict,
    pasted: pastes.length,
    requests: bench.provider.requests,
    waited: secondsToText(bench),
    seconds: (Date.now() - startedAt) / 1000,
    events: bench.events,
    problems,
  };
}

const [app, filter = "", report] = Bun.argv.slice(2);
if (!app) {
  console.error("Usage: run.ts APP [NAME-FILTER] [REPORT.json]");
  process.exit(2);
}
console.log = () => {};
const print = (line: string) => process.stdout.write(`${line}\n`);
const jobs = scenarios
  .filter((scenario) =>
    scenario.name.toLowerCase().includes(filter.toLowerCase()),
  )
  .flatMap((scenario) =>
    [false, true].map((library) => ({ scenario, library })),
  );
const results: Result[] = [];
const copy = isolatedCopy(app);
try {
  const queue = jobs.entries();
  await Promise.all(
    Array.from({ length: parallel }, async () => {
      for (const [index, { scenario, library }] of queue)
        results[index] = await measure(copy.binary, scenario, library);
    }),
  );
} finally {
  copy.remove();
}
for (const result of results)
  print(
    `${result.passed ? "kept" : "LOST"}  ${result.library ? "library   " : "no library"}  ${result.name}: ${result.finding} ${result.waited === undefined ? "" : ` after ${result.waited.toFixed(1)} s`} (${result.requests} sent, ${result.pasted ? "pasted" : "not pasted"})`,
  );
if (report) await Bun.write(report, JSON.stringify(results, null, 2));
const lost = results.filter((result) => !result.passed).length;
print(`${results.length - lost} of ${results.length} kept`);
process.exit(lost ? 1 : 0);
