import { Database } from "bun:sqlite";
import { expect, test } from "bun:test";
import { mkdtempSync, rmSync } from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";
import type { AccessConfig } from "../src/config";
import { AccessStore } from "../src/store";
import { syntheticPolicy } from "./appstore-fixture";
import { finish, pcm, start, streamDictation } from "./stream-client";

const main = new URL("../src/main.ts", import.meta.url).pathname;
const preload = new URL("fixtures/cloudkit-preload.ts", import.meta.url)
  .pathname;

async function fixture(
  upstream: (request: Request) => Promise<Response>,
  environment: Record<string, string> = {},
) {
  const directory = mkdtempSync(join(tmpdir(), "mumla-process-test-"));
  const router = Bun.serve({
    hostname: "127.0.0.1",
    port: 0,
    idleTimeout: 0,
    fetch(request) {
      if (new URL(request.url).pathname === "/health")
        return Response.json({ service: "llm-router", status: "ok" });
      return upstream(request);
    },
  });
  const listener = Bun.serve({
    hostname: "127.0.0.1",
    port: 0,
    fetch: () => new Response(),
  });
  const port = listener.port;
  await listener.stop(true);
  if (!port) throw new Error("Missing port");
  const config: AccessConfig = {
    listenPort: port,
    database: join(directory, "access.sqlite"),
    cloudKitContainer: "iCloud.example.synthetic",
    cloudKitAPIToken: "synthetic-api-token",
    routerOrigin: router.url.origin,
    routerKey: "synthetic-router-key",
    operatorToken: "synthetic-operator-token-with-32-characters",
    freeMonthlySeconds: 600,
    subjectOverrides: {},
    ...syntheticPolicy,
  };
  const store = new AccessStore(config.database, config, "initialize");
  const session = store.enroll("synthetic-account", Date.now(), "ios");
  store.close();
  const configPath = join(directory, "config.json");
  await Bun.write(configPath, JSON.stringify(config));
  const processes: ReturnType<typeof Bun.spawn>[] = [];
  const start = async () => {
    const child = Bun.spawn(
      [
        process.execPath,
        "--preload",
        preload,
        main,
        "serve",
        "--config",
        configPath,
      ],
      {
        env: { ...process.env, ...environment },
        stdout: "pipe",
        stderr: "pipe",
      },
    );
    processes.push(child);
    const stderr = new Response(child.stderr).text();
    const reader = child.stdout.getReader();
    const started = await reader.read();
    reader.releaseLock();
    expect(new TextDecoder().decode(started.value)).toContain(
      "access_service_started",
    );
    return { child, stderr };
  };
  const call = (
    path: string,
    method = "GET",
    body?: unknown,
    token = session.token,
  ) =>
    fetch(`http://127.0.0.1:${port}${path}`, {
      method,
      headers: {
        Authorization: `Bearer ${token}`,
        "CF-Connecting-IP": "192.0.2.1",
        ...(body ? { "Content-Type": "application/json" } : {}),
      },
      ...(body ? { body: JSON.stringify(body) } : {}),
    });
  const open = () =>
    call("/internal/reopen", "POST", undefined, config.operatorToken);
  return {
    config,
    session,
    start,
    call,
    open,
    async close() {
      for (const child of processes) {
        if (child.exitCode === null) child.kill("SIGKILL");
        await child.exited;
      }
      await router.stop(true);
      rmSync(directory, { recursive: true, force: true });
    },
  };
}

test("SIGKILL during a real stream releases its durable hold on process restart", async () => {
  const dispatched = Promise.withResolvers<void>();
  const state = await fixture(async (request) => {
    try {
      const reader = request.body?.getReader();
      if (!reader) throw new Error("Missing body");
      let wire = Buffer.alloc(0);
      while (true) {
        const next = await reader.read();
        if (next.done) break;
        wire = Buffer.concat([wire, next.value]);
        const audioAt = wire.indexOf(Buffer.from("RIFF"));
        if (audioAt >= 0 && wire.length >= audioAt + 46) dispatched.resolve();
      }
    } catch {}
    return new Response(null, { status: 500 });
  });
  try {
    const first = await state.start();
    expect((await state.open()).status).toBe(200);
    const grant = await (
      await state.call("/v1/dictations", "POST", { maximum_audio_seconds: 10 })
    ).json();
    const { closed } = streamDictation(
      `http://127.0.0.1:${state.config.listenPort}`,
      grant.token,
      [start, pcm(16_000)],
    );
    await dispatched.promise;
    first.child.kill("SIGKILL");
    expect(await first.child.exited).not.toBe(0);
    await closed;
    const restarted = await state.start();
    expect((await state.open()).status).toBe(200);
    expect(
      (await (await state.call("/v1/access")).json()).allowance,
    ).toMatchObject({ used_seconds: 0, in_flight_seconds: 0 });
    expect(
      (
        await state.call(
          "/internal/fence",
          "POST",
          undefined,
          state.config.operatorToken,
        )
      ).status,
    ).toBe(200);
    restarted.child.kill("SIGTERM");
    expect(await restarted.child.exited).toBe(0);
    expect(await restarted.stderr).toContain(
      '"code":"recovered_reservations","count":1',
    );
  } finally {
    await state.close();
  }
});

test("failed settlement COMMIT fences, exits nonzero and recovers without a stuck active stream", async () => {
  const state = await fixture(async (request) => {
    await request.arrayBuffer();
    return Response.json({ combinedPhrases: [{ text: "Synthetic result." }] });
  });
  try {
    const db = new Database(state.config.database);
    db.exec(`
      CREATE TABLE settlement_fault (parent TEXT REFERENCES subjects(id) DEFERRABLE INITIALLY DEFERRED) STRICT;
      CREATE TRIGGER fail_settlement AFTER INSERT ON usage BEGIN
        INSERT INTO settlement_fault VALUES ('absent-subject');
      END;
    `);
    db.close();
    const running = await state.start();
    expect((await state.open()).status).toBe(200);
    const grant = await (
      await state.call("/v1/dictations", "POST", { maximum_audio_seconds: 10 })
    ).json();
    const { closed } = streamDictation(
      `http://127.0.0.1:${state.config.listenPort}`,
      grant.token,
      [start, pcm(16_000), finish],
    );
    expect(await closed).toEqual([
      {
        type: "error",
        status: 502,
        code: "transcription_failed",
        id: expect.any(String),
      },
    ]);
    expect(await running.child.exited).toBe(1);
    const log = await running.stderr;
    expect(log).toContain('"code":"unexpected_failure"');
    expect(log).toContain('"sqlite_code":"SQLITE_CONSTRAINT_FOREIGNKEY"');
    const repair = new Database(state.config.database);
    repair.exec("DROP TRIGGER fail_settlement");
    repair.close();
    const recovered = await state.start();
    expect((await state.open()).status).toBe(200);
    expect(
      (await (await state.call("/v1/access")).json()).allowance,
    ).toMatchObject({ used_seconds: 0, in_flight_seconds: 0 });
    expect(
      (
        await state.call(
          "/internal/fence",
          "POST",
          undefined,
          state.config.operatorToken,
        )
      ).status,
    ).toBe(200);
    recovered.child.kill("SIGTERM");
    expect(await recovered.child.exited).toBe(0);
    expect(await recovered.stderr).toContain(
      '"code":"recovered_reservations","count":1',
    );
  } finally {
    await state.close();
  }
});

async function streamPaced(seconds: number, environment = {}) {
  let received = 0;
  const state = await fixture(async (request) => {
    const requested = performance.now();
    const form = await request.formData();
    if (performance.now() - requested > 300_000)
      return new Response(null, { status: 408 });
    received += (form.get("audio") as File).size - 44;
    return Response.json({ combinedPhrases: [{ text: "Part." }] });
  }, environment);
  try {
    await state.start();
    expect((await state.open()).status).toBe(200);
    const grant = await (
      await state.call("/v1/dictations", "POST", {
        maximum_audio_seconds: seconds,
      })
    ).json();
    const { socket, closed } = streamDictation(
      `http://127.0.0.1:${state.config.listenPort}`,
      grant.token,
      [start],
    );
    await new Promise((resolve) => socket.addEventListener("open", resolve));
    const started = performance.now();
    for (let frame = 1; frame <= seconds * 10; frame++) {
      await Bun.sleep(started + frame * 100 - performance.now());
      if (socket.readyState !== WebSocket.OPEN) break;
      socket.send(pcm(1600));
    }
    if (socket.readyState === WebSocket.OPEN) socket.send(finish);
    expect(await closed).toEqual([
      {
        type: "result",
        text: seconds > 270 ? "Part. Part." : "Part.",
        id: expect.any(String),
      },
    ]);
    expect(received).toBe(seconds * 32_000);
  } finally {
    await state.close();
  }
}

test("a dictation outlasts Bun's idle timeout on the silent provider response", async () => {
  await streamPaced(10, { BUN_CONFIG_HTTP_IDLE_TIMEOUT: "4" });
}, 20_000);

test.if(process.env.MUMLA_LONG_STREAM === "1")(
  "a seven-minute dictation fits the provider's five-minute request limit",
  () => streamPaced(420),
  480_000,
);
