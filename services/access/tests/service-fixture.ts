import { expect, onTestFinished } from "bun:test";
import { mkdtempSync, rmSync } from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";
import type { AccessConfig } from "../src/config";
import { AccessService } from "../src/server";
import { AccessStore } from "../src/store";
import { syntheticPolicy, syntheticVerifier } from "./appstore-fixture";

export const operatorToken = "synthetic-operator-token-with-32-characters";

export function syntheticConfig(
  directory: string,
  routerOrigin: string,
  listenPort: number,
  freeMonthlySeconds: number,
): AccessConfig {
  return {
    listenPort,
    database: join(directory, "access.sqlite"),
    cloudKitContainer: "iCloud.example.synthetic",
    cloudKitAPIToken: "synthetic-api-token",
    routerOrigin,
    routerKey: "synthetic-router-key",
    operatorToken,
    freeMonthlySeconds,
    subjectOverrides: {},
    ...syntheticPolicy,
  };
}

export async function freePort() {
  const listener = Bun.serve({
    hostname: "127.0.0.1",
    port: 0,
    fetch: () => new Response(),
  });
  const port = listener.port;
  await listener.stop(true);
  if (!port) throw new Error("Missing port");
  return port;
}

export async function startService(
  upstream: (request: Request) => Promise<Response>,
  onFatal: () => void = () => {},
) {
  const resources: (() => void | Promise<void>)[] = [];
  onTestFinished(async () => {
    for (const cleanup of resources.reverse()) await cleanup();
  });
  const router = Bun.serve({
    port: 0,
    hostname: "127.0.0.1",
    async fetch(request) {
      if (new URL(request.url).pathname === "/health")
        return Response.json({ service: "llm-router", status: "ok" });
      return upstream(request);
    },
  });
  resources.push(() => router.stop(true));
  const directory = mkdtempSync(join(tmpdir(), "mumla-service-test-"));
  resources.push(() => rmSync(directory, { recursive: true, force: true }));
  const config = syntheticConfig(directory, router.url.origin, 10240, 600);
  const store = new AccessStore(config.database, config, "initialize");
  resources.push(() => store.close());
  const service = new AccessService(
    config,
    {
      async check() {
        return true;
      },
      async verify(token) {
        if (token !== "apple-proof") throw new Error("unexpected proof");
        return "verified-apple-identity";
      },
    },
    syntheticVerifier(),
    store,
    { version: "1.2.3", commit: "abc123" },
    onFatal,
  );
  await service.check();
  const server = Bun.serve({
    port: 0,
    hostname: "127.0.0.1",
    fetch(request, server) {
      return service.handle(
        request,
        request.headers.get("cf-connecting-ip"),
        server,
      );
    },
    websocket: service.websocket,
  });
  resources.push(() => server.stop(true));
  const call = (path: string, method = "GET", token?: string, body?: unknown) =>
    fetch(new URL(path, server.url), {
      method,
      headers: {
        "CF-Connecting-IP": "192.0.2.1",
        ...(token ? { Authorization: `Bearer ${token}` } : {}),
        ...(body ? { "Content-Type": "application/json" } : {}),
      },
      ...(body ? { body: JSON.stringify(body) } : {}),
    });
  expect((await call("/healthz")).status).toBe(503);
  expect((await call("/internal/reopen", "POST", operatorToken)).status).toBe(
    200,
  );
  const session = await (
    await call("/v1/sessions", "POST", undefined, {
      web_auth_token: "apple-proof",
    })
  ).json();
  return { call, service, store, server, router, session, config };
}
