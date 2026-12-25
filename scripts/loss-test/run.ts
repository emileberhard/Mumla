import { Bench, isolatedCopy, type Line, type State } from "./bench";
import { spoken } from "./tones";

const parallel = 4;
const retrySeconds = 45;
const recoverySeconds = 10;
const outage = 3000;

interface Scenario {
  name: string;
  spokenUntilKill?: number;
  transcripts?: number;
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
  if (!(await launch.until(["stopped", "gaveUp"], 20, times)))
    throw new Error("The recording never ended");
}

async function dies(launch: Launch) {
  await launch.died();
}

function killedAt(state: State): Scenario["run"] {
  return async (bench) => {
    const launch = await bench.record(state);
    launch.start();
    await dies(launch);
    return outcome(bench.recover(), recoverySeconds);
  };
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
    transcripts: 2,
    async run(bench) {
      const launch = await bench.record();
      launch.start();
      await launch.until(["half"], 20);
      bench.network.cut();
      await stopped(launch);
      await Bun.sleep(outage);
      launch.start();
      await launch.until(["half"], 20, 2);
      await bench.network.restore();
      await stopped(launch, 2);
      return outcome(launch, retrySeconds, { transcripts: 2 });
    },
  },
  {
    name: "Canceled while waiting for the text",
    transcripts: 0,
    async run(bench) {
      const launch = await bench.record();
      bench.provider.hold();
      launch.start();
      await bench.provider.heardEverything();
      await stopped(launch);
      launch.cancel();
      await Bun.sleep(500);
      bench.provider.release();
      await Bun.sleep(12_000);
      return launch.quit();
    },
  },
  {
    name: "Canceled while the recording is sent again",
    transcripts: 0,
    pasted: 0,
    async run(bench) {
      const launch = await bench.record();
      bench.provider.failures = 1;
      launch.start();
      await bench.provider.heardEverything();
      bench.provider.hold();
      await stopped(launch);
      await bench.provider.heardEverything();
      launch.cancel();
      await Bun.sleep(500);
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
      launch.switchApp();
      await Bun.sleep(500);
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
    spokenUntilKill: spoken.length / 2,
    run: killedAt("half"),
  },
  { name: "Killed while sealing", run: killedAt("stopped") },
  {
    name: "Killed after the stop, before the network took it",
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
    async run(bench) {
      const launch = await bench.record();
      bench.network.cut();
      launch.start();
      await stopped(launch);
      await Bun.sleep(1500);
      await launch.quit();
      await bench.network.restore();
      return outcome(bench.recover(), recoverySeconds);
    },
  },
  {
    name: "Offline all along, quit, back online after the next launch",
    async run(bench) {
      const launch = await bench.record();
      bench.network.cut();
      launch.start();
      await stopped(launch);
      await Bun.sleep(1500);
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
    spokenUntilKill: spoken.length / 2,
    async run(bench) {
      const launch = await bench.record("half");
      launch.start();
      await dies(launch);
      bench.provider.hold();
      const second = bench.recover();
      await Promise.race([
        bench.provider.heardEverything(),
        Bun.sleep(recoverySeconds * 1000),
      ]);
      await second.kill();
      bench.provider.release();
      return outcome(bench.recover(), recoverySeconds);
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
  timesPasted: number,
  { spokenUntilKill, transcripts = 1, pasted }: Scenario,
) {
  const history = end?.history;
  if (!history) return { passed: false, finding: "the app did not answer" };
  const count = `${history.length || "no"} transcript${history.length === 1 ? "" : "s"}`;
  if (history.length !== transcripts) return { passed: false, finding: count };
  if (end.recordings !== Math.max(1, transcripts))
    return { passed: false, finding: `${end.recordings ?? 0} recordings` };
  if (timesPasted > transcripts || (pasted ?? timesPasted) !== timesPasted)
    return { passed: false, finding: `pasted ${timesPasted} times` };
  const needed = spokenUntilKill ? spokenUntilKill - 1 : spoken.length;
  for (const text of history) {
    const heard = text.match(/[a-z]+/g) ?? [];
    if (
      heard.length < needed ||
      heard.some((word, index) => word !== spoken[index])
    )
      return {
        passed: false,
        finding: `${heard.length} of ${spokenUntilKill ?? spoken.length} words: ${heard.join(" ")}`,
      };
  }
  return { passed: true, finding: count };
}

function timesPasted(bench: Bench) {
  const lines = bench.launches.flatMap((launch) => launch.lines);
  return lines.filter(({ state }) => state === "text").length;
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
  try {
    verdict = judge(await scenario.run(bench), timesPasted(bench), scenario);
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
    pasted: timesPasted(bench),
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
