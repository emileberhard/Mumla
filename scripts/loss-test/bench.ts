import { cpSync, mkdirSync, mkdtempSync, rmSync } from "node:fs";
import net from "node:net";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { createInterface } from "node:readline";
import { Readable } from "node:stream";
import type { AccessConfig } from "../../services/access/src/config";
import { AccessService } from "../../services/access/src/server";
import { AccessStore } from "../../services/access/src/store";
import {
  syntheticPolicy,
  syntheticVerifier,
} from "../../services/access/tests/appstore-fixture";
import { speech, transcribe } from "./tones";

const operatorToken = "synthetic-operator-token-with-32-characters";

class Network {
  private readonly pairs = new Set<[net.Socket, net.Socket]>();
  private held: (() => void)[] | undefined;
  private server: net.Server | undefined;
  refusesStreams = false;
  port = 0;

  constructor(private readonly upstreamPort: number) {}

  async restore() {
    if (!this.server) {
      const server = net.createServer((client) => this.connect(client));
      await new Promise<void>((resolve, reject) => {
        server.once("error", reject);
        server.listen(this.port, "127.0.0.1", resolve);
      });
      this.server = server;
      this.port = (server.address() as net.AddressInfo).port;
    }
    this.refusesStreams = false;
    const held = this.held ?? [];
    this.held = undefined;
    for (const send of held) send();
  }

  cut() {
    this.server?.close();
    this.server = undefined;
    this.held = undefined;
    for (const pair of this.pairs) for (const end of pair) end.destroy();
  }

  stall() {
    this.held ??= [];
  }

  private connect(client: net.Socket) {
    const service = net.connect(this.upstreamPort, "127.0.0.1");
    const pair: [net.Socket, net.Socket] = [client, service];
    this.pairs.add(pair);
    const relay = (from: net.Socket, to: net.Socket) => {
      from.on("data", (bytes) => {
        if (this.refusesStreams && bytes.includes("GET /v1/dictations/stream"))
          return client.destroy();
        const send = () => to.writable && to.write(bytes);
        if (this.held) this.held.push(send);
        else send();
      });
      from.on("error", () => {});
      from.on("close", () => {
        to.destroy();
        this.pairs.delete(pair);
      });
    };
    relay(client, service);
    relay(service, client);
  }
}

class Provider {
  requests = 0;
  failures = 0;
  private gate: PromiseWithResolvers<void> | undefined;
  private heard = Promise.withResolvers<void>();

  hold() {
    this.gate = Promise.withResolvers();
  }

  release() {
    this.gate?.resolve();
    this.gate = undefined;
  }

  releaseNext() {
    this.gate = undefined;
  }

  async heardEverything(request = 1) {
    if (this.requests < request)
      await Promise.race([this.heard.promise, Bun.sleep(20_000)]);
    if (this.requests < request)
      throw new Error("The provider never received the recording");
  }

  async answer(request: Request) {
    let body: Buffer;
    try {
      body = Buffer.from(await request.arrayBuffer());
    } catch {
      return new Response(null, { status: 499 });
    }
    this.requests++;
    this.heard.resolve();
    this.heard = Promise.withResolvers();
    const { gate } = this;
    if (gate) {
      const abandoned = Promise.withResolvers<void>();
      request.signal.addEventListener("abort", () => abandoned.resolve());
      await Promise.race([gate.promise, abandoned.promise]);
    }
    if (this.failures-- > 0) return new Response(null, { status: 500 });
    const audio = body.subarray(body.indexOf("RIFF") + 44);
    const text = `${transcribe(audio.subarray(0, audio.lastIndexOf("\r\n--") - 2)).join(" ")}.`;
    return Response.json({ combinedPhrases: [{ text }] });
  }
}

export type State =
  | "ready"
  | "recording"
  | "half"
  | "stopped"
  | "gaveUp"
  | "canceled"
  | "switched"
  | "sealed"
  | "text"
  | "recorded"
  | "history";

export interface Line {
  at: number;
  state: State;
  text?: string;
  history?: string[];
  recordings?: number;
  linkedRecordings?: number;
}

class Launch {
  readonly lines: Line[] = [];
  private readonly child;
  private wake = Promise.withResolvers<void>();
  private readonly output: Promise<void>;
  private ended = false;

  constructor(
    binary: string,
    directory: string,
    arguments_: string[],
    log: (line: string) => void,
  ) {
    this.child = Bun.spawn([binary, ...arguments_], {
      stdin: "pipe",
      stdout: "pipe",
      stderr: Bun.file(join(directory, `stderr-${Date.now()}.log`)),
      env: {
        PATH: "/usr/bin:/bin",
        HOME: join(directory, "home"),
        CFFIXED_USER_HOME: join(directory, "home"),
        TMPDIR: `${join(directory, "tmp")}/`,
      },
    });
    this.output = this.read(log);
  }

  private async read(log: (line: string) => void) {
    const input = Readable.fromWeb(this.child.stdout as never);
    for await (const text of createInterface({ input })) {
      if (!text.startsWith('{"')) continue;
      log(text);
      this.lines.push({ ...JSON.parse(text), at: Date.now() });
      this.wake.resolve();
      this.wake = Promise.withResolvers();
    }
    this.ended = true;
    this.wake.resolve();
  }

  start() {
    this.command("start");
  }

  cancel() {
    this.command("cancel");
    return this.until(["canceled"], 5);
  }

  switchApp() {
    this.command("switch");
    return this.until(["switched"], 5);
  }

  private command(name: string) {
    this.child.stdin.write(`${name}\n`);
    this.child.stdin.flush();
  }

  async until(states: State[], seconds: number, times = 1) {
    const deadline = Date.now() + seconds * 1000;
    while (
      this.lines.filter((line) => states.includes(line.state)).length < times
    ) {
      const left = deadline - Date.now();
      if (left <= 0 || this.ended)
        throw new Error(`Missing ${states.join(" or ")} event ${times}`);
      await Promise.race([this.wake.promise, Bun.sleep(left)]);
    }
  }

  async kill() {
    this.child.kill("SIGKILL");
    await this.died();
  }

  async died() {
    await this.child.exited;
    await this.output;
  }

  async quit() {
    this.child.stdin.end();
    const timer = setTimeout(() => this.child.kill("SIGKILL"), 5000);
    await this.died();
    clearTimeout(timer);
    return this.lines.find((line) => line.state === "history");
  }
}

export class Bench {
  readonly provider = new Provider();
  readonly launches: Launch[] = [];
  readonly events: string[] = [];
  private readonly startedAt = Date.now();

  private constructor(
    private readonly binary: string,
    private readonly directory: string,
    private readonly library: boolean,
    readonly network: Network,
    private readonly operator: (action: string) => Promise<void>,
    private readonly stop: () => Promise<void>,
  ) {}

  static async open(binary: string, library: boolean) {
    const directory = mkdtempSync(join(tmpdir(), "mumla-loss-"));
    for (const name of ["home", "tmp"]) mkdirSync(join(directory, name));
    await Bun.write(join(directory, "speech.wav"), speech());
    let provider: Provider | undefined;
    const router = Bun.serve({
      hostname: "127.0.0.1",
      port: 0,
      idleTimeout: 255,
      fetch: (request) =>
        new URL(request.url).pathname === "/health"
          ? Response.json({ service: "llm-router", status: "ok" })
          : (provider?.answer(request) ?? new Response(null, { status: 503 })),
    });
    const config: AccessConfig = {
      listenPort: 10240,
      database: join(directory, "access.sqlite"),
      cloudKitContainer: "iCloud.example.synthetic",
      cloudKitAPIToken: "synthetic-api-token",
      routerOrigin: router.url.origin,
      routerKey: "synthetic-router-key",
      operatorToken,
      freeMonthlySeconds: 36_000,
      subjectOverrides: {},
      ...syntheticPolicy,
    };
    const store = new AccessStore(config.database, config, "initialize");
    const service = new AccessService(
      config,
      { check: async () => true, verify: async () => "synthetic-account" },
      syntheticVerifier(),
      store,
      { version: "0.0.0", commit: "synthetic" },
      () => {},
    );
    await service.check();
    const server = Bun.serve({
      hostname: "127.0.0.1",
      port: 0,
      idleTimeout: 255,
      fetch: (request, server) => service.handle(request, "192.0.2.1", server),
      websocket: service.websocket,
    });
    const network = new Network(server.port ?? 0);
    await network.restore();
    const operator = async (action: string) => {
      await fetch(new URL(`/internal/${action}`, server.url), {
        method: "POST",
        headers: { Authorization: `Bearer ${operatorToken}` },
      });
    };
    await operator("reopen");
    const bench = new Bench(
      binary,
      directory,
      library,
      network,
      operator,
      async () => {
        network.cut();
        await server.stop(true);
        await router.stop(true);
        store.close();
        rmSync(directory, { recursive: true, force: true });
      },
    );
    provider = bench.provider;
    return bench;
  }

  note(event: string) {
    this.events.push(
      `${((Date.now() - this.startedAt) / 1000).toFixed(2)} ${event}`,
    );
  }

  async problems() {
    const log = Bun.file(
      join(this.directory, "home/Library/Logs/WisprClone/diagnostics.log"),
    );
    if (!(await log.exists())) return [];
    return (await log.text())
      .split("\n")
      .filter((line) => /\[(WARNING|ERROR)\]/.test(line))
      .map((line) => line.replace(/ network_path_\w+=\S*/g, ""));
  }

  iCloud(status: "available" | "unknown") {
    return Bun.write(join(this.directory, "icloud"), status);
  }

  closeService() {
    return this.operator("fence");
  }

  openService() {
    return this.operator("reopen");
  }

  private launch(arguments_: string[]) {
    this.note(`launch ${arguments_[0]}`);
    const launch = new Launch(
      this.binary,
      this.directory,
      [
        "--loss-test",
        ...arguments_,
        "--data",
        this.directory,
        "--origin",
        `http://127.0.0.1:${this.network.port}`,
        ...(this.library ? ["--library"] : []),
      ],
      (line) => this.note(line),
    );
    this.launches.push(launch);
    return launch;
  }

  async record(killAt?: State) {
    const launch = this.launch([
      "record",
      "--audio",
      join(this.directory, "speech.wav"),
      "--pace",
      "2",
      ...(killAt ? ["--kill-at", killAt] : []),
    ]);
    await launch.until(["ready"], 30);
    return launch;
  }

  speakNext(phrase: string[]) {
    return Bun.write(join(this.directory, "speech.wav"), speech(phrase));
  }

  recover() {
    return this.launch(["recover"]);
  }

  async close() {
    this.provider.release();
    for (const launch of this.launches) await launch.kill();
    await this.stop();
  }
}

export function isolatedCopy(app: string) {
  const directory = mkdtempSync(join(tmpdir(), "mumla-loss-app-"));
  const copy = join(directory, "Loss Test.app");
  cpSync(app, copy, { recursive: true, verbatimSymlinks: true });
  const plist = join(copy, "Contents/Info.plist");
  for (const [key, type, value] of [
    ["CFBundleIdentifier", "-string", "example.synthetic.loss-test"],
    ["MumlaCloudKitEnvironment", "-string", "Development"],
    ["NSAppTransportSecurity", "-json", '{"NSAllowsLocalNetworking":true}'],
  ] as const)
    Bun.spawnSync(["/usr/bin/plutil", "-replace", key, type, value, plist]);
  const name = Bun.spawnSync([
    "/usr/bin/plutil",
    "-extract",
    "CFBundleExecutable",
    "raw",
    plist,
  ])
    .stdout.toString()
    .trim();
  return {
    binary: join(copy, "Contents/MacOS", name),
    remove: () => rmSync(directory, { recursive: true, force: true }),
  };
}
