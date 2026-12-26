import { expect, spyOn, test } from "bun:test";
import { notification, sign, transaction } from "./appstore-fixture";
import { startService } from "./service-fixture";

test("idle fence revokes unused grants without waiting or charging", async () => {
  const { call, session, config, store } = await startService(
    async () => new Response(),
  );
  const reservation = await call("/v1/dictations", "POST", session.token, {
    maximum_audio_seconds: 10,
  });
  expect(reservation.status).toBe(201);
  const grant = await reservation.json();
  expect(grant.token).toBeString();
  expect(
    (await (await call("/internal/status", "GET", config.operatorToken)).json())
      .active,
  ).toBe(0);
  expect(
    (await call("/internal/fence", "POST", config.operatorToken)).status,
  ).toBe(200);
  expect(() => store.claim(grant.token, Date.now())).toThrow("invalid_grant");
  expect(
    store.access(store.authenticate(session.token, Date.now()), Date.now()),
  ).toMatchObject({
    used_seconds: 0,
    in_flight_seconds: 0,
  });
});

test("one account cannot hold the data pool and its grant bodies time out promptly", async () => {
  const { service, session, config, store } = await startService(
    async () => new Response(),
  );
  let read = false;
  const unread = () =>
    new ReadableStream<Uint8Array>(
      {
        pull() {
          read = true;
        },
      },
      { highWaterMark: 0 },
    );
  const unauthenticated = await Promise.all(
    Array.from({ length: 65 }, () =>
      service.handle(
        new Request("http://localhost/v1/dictations", {
          method: "POST",
          headers: { "Content-Type": "application/json" },
          body: unread(),
        }),
        null,
      ),
    ),
  );
  for (const response of unauthenticated) {
    expect(response.status).toBe(401);
    expect(await response.json()).toEqual({
      error: { code: "invalid_credential" },
    });
  }
  expect(read).toBe(false);
  const abort = new AbortController();
  const pending = Array.from({ length: 4 }, () =>
    service.handle(
      new Request("http://localhost/v1/dictations", {
        method: "POST",
        headers: {
          "Content-Type": "application/json",
          Authorization: `Bearer ${session.token}`,
        },
        body: unread(),
        signal: abort.signal,
      }),
      null,
    ),
  );
  try {
    const otherDevice = store.enroll(
      "verified-apple-identity",
      Date.now(),
      "ios",
    );
    const busy = await service.handle(
      new Request("http://localhost/v1/access", {
        headers: { Authorization: `Bearer ${otherDevice.token}` },
      }),
      null,
    );
    expect(busy.status).toBe(503);
    expect(await busy.json()).toEqual({ error: { code: "service_busy" } });
    const otherAccount = store.enroll(
      "another-apple-account",
      Date.now(),
      "ios",
    );
    const served = await service.handle(
      new Request("http://localhost/v1/dictations", {
        method: "POST",
        headers: {
          "Content-Type": "application/json",
          Authorization: `Bearer ${otherAccount.token}`,
        },
        body: '{"maximum_audio_seconds":1}',
      }),
      null,
    );
    expect(served.status).toBe(201);
    expect((await served.json()).allowance).toMatchObject({
      used_seconds: 0,
      in_flight_seconds: 1,
    });
    expect(
      store.access(store.authenticate(session.token, Date.now()), Date.now()),
    ).toMatchObject({
      used_seconds: 0,
      in_flight_seconds: 0,
    });
    expect(
      (await service.handle(new Request("http://localhost/healthz"), null))
        .status,
    ).toBe(200);
    expect(
      (
        await service.handle(
          new Request("http://localhost/internal/status", {
            headers: { Authorization: `Bearer ${config.operatorToken}` },
          }),
          null,
        )
      ).status,
    ).toBe(200);
    for (const response of await Promise.all(pending)) {
      expect(response.status).toBe(408);
      expect(await response.json()).toEqual({
        error: { code: "request_timeout" },
      });
    }
    expect(
      (
        await service.handle(
          new Request("http://localhost/v1/access", {
            headers: { Authorization: `Bearer ${session.token}` },
          }),
          null,
        )
      ).status,
    ).toBe(200);
  } finally {
    abort.abort();
    await Promise.all(pending);
  }
});

test("rate limit counts each origin alone, with no shared budget, and limits IPv6 per /64 and /48", async () => {
  const { service } = await startService(async () => new Response());
  const enroll = (ip: string | null) =>
    service.handle(
      new Request("http://localhost/v1/sessions", {
        method: "POST",
        headers: { "Content-Type": "application/json" },
        body: '{"web_auth_token":"apple-proof"}',
      }),
      ip,
    );
  for (let count = 0; count < 9; count++)
    expect((await enroll("192.0.2.1")).status).toBe(201);
  for (let count = 0; count < 3; count++) {
    const response = await enroll("192.0.2.1");
    expect(response.status).toBe(429);
    expect(await response.json()).toEqual({
      error: { code: "enrollment_rate_limited" },
    });
  }
  expect((await enroll("::ffff:192.0.2.1")).status).toBe(429);
  expect((await enroll("0:0:0:0:0:ffff:c000:201")).status).toBe(429);
  for (let origin = 2; origin < 15; origin++)
    for (let count = 0; count < 10; count++)
      expect((await enroll(`::ffff:192.0.2.${origin}`)).status).toBe(201);
  for (let count = 0; count < 10; count++)
    expect((await enroll(`2001:db8:1234:5678::${count + 1}`)).status).toBe(201);
  expect((await enroll("2001:0db8:1234:5678:ffff:ffff:ffff:ffff")).status).toBe(
    429,
  );
  for (let count = 0; count < 90; count++)
    expect((await enroll(`2001:db8:1234:${count + 1}::1`)).status).toBe(201);
  expect((await enroll("2001:db8:1234:ffff::1")).status).toBe(429);
  expect((await enroll("2001:db8:1235::1")).status).toBe(201);
});

test("a full origin table forgets its oldest origin instead of refusing new ones", async () => {
  const { service } = await startService(async () => new Response());
  const junk = (ip: string) =>
    service.handle(
      new Request("http://localhost/v1/sessions", {
        method: "POST",
        headers: { "Content-Type": "application/json" },
        body: "{}",
      }),
      ip,
    );
  const exhaust = async (ip: string) => {
    for (let count = 0; count < 10; count++)
      expect((await junk(ip)).status).toBe(400);
    expect((await junk(ip)).status).toBe(429);
  };
  await exhaust("198.51.100.1");
  for (let origin = 0; origin < 9_998; origin++)
    expect(
      (await junk(`10.${origin >> 16}.${(origin >> 8) & 255}.${origin & 255}`))
        .status,
    ).toBe(400);
  await exhaust("198.51.100.2");
  const response = await service.handle(
    new Request("http://localhost/v1/sessions", {
      method: "POST",
      headers: { "Content-Type": "application/json" },
      body: '{"web_auth_token":"apple-proof"}',
    }),
    "198.51.100.7",
  );
  expect(response.status).toBe(201);
  expect((await junk("198.51.100.1")).status).toBe(400);
  expect((await junk("198.51.100.2")).status).toBe(429);
});

test("missing or invalid enrollment IP refuses only that request and rate-limits diagnostics", async () => {
  let fatal = false;
  const { service, session } = await startService(
    async () => new Response(),
    () => {
      fatal = true;
    },
  );
  const log = spyOn(console, "error").mockImplementation(() => {});
  try {
    for (const ip of [null, "invalid", "::1%lo0"]) {
      const response = await service.handle(
        new Request("http://localhost/v1/sessions", {
          method: "POST",
          headers: { "Content-Type": "application/json" },
          body: '{"web_auth_token":"apple-proof"}',
        }),
        ip,
      );
      expect(response.status).toBe(503);
      expect(await response.json()).toEqual({
        error: { code: "service_unavailable" },
      });
    }
    expect(log).toHaveBeenCalledTimes(1);
    expect(log.mock.calls[0]?.[0]).toBe(
      JSON.stringify({
        event: "access_service_incident",
        code: "client_ip_unavailable",
      }),
    );
    expect(fatal).toBe(false);
    expect(
      (await service.handle(new Request("http://localhost/healthz"), null))
        .status,
    ).toBe(200);
    expect(
      (
        await service.handle(
          new Request("http://localhost/v1/access", {
            headers: { Authorization: `Bearer ${session.token}` },
          }),
          null,
        )
      ).status,
    ).toBe(200);
  } finally {
    log.mockRestore();
  }
});

test("stalled enrollments have separate bounded slots and cannot starve data or the idle fence", async () => {
  const { service, session, call, config } = await startService(
    async () => new Response(),
  );
  const abort = new AbortController();
  const pending = Array.from({ length: 64 }, (_, index) =>
    service.handle(
      new Request("http://localhost/v1/sessions", {
        method: "POST",
        headers: { "Content-Type": "application/json" },
        signal: abort.signal,
        body: new ReadableStream(),
      }),
      `192.0.2.${index + 1}`,
    ),
  );
  try {
    expect((await call("/v1/access", "GET", session.token)).status).toBe(200);
    const status = await (
      await call("/internal/status", "GET", config.operatorToken)
    ).json();
    expect(status.active).toBe(0);
    expect(
      (await call("/internal/fence", "POST", config.operatorToken)).status,
    ).toBe(200);
    const responses = await Promise.all(pending);
    for (const [index, response] of responses.entries()) {
      expect(response.status).toBe(503);
      expect(await response.json()).toEqual({
        error: {
          code: index < 8 ? "service_unavailable" : "service_busy",
        },
      });
    }
    expect(
      (await call("/internal/reopen", "POST", config.operatorToken)).status,
    ).toBe(200);
    const expired = await service.handle(
      new Request("http://localhost/v1/sessions", {
        method: "POST",
        headers: { "Content-Type": "application/json" },
        body: new ReadableStream(),
      }),
      "192.0.2.100",
    );
    expect(expired.status).toBe(408);
    expect(await expired.json()).toEqual({
      error: { code: "request_timeout" },
    });
    expect(
      (
        await call("/v1/sessions", "POST", undefined, {
          web_auth_token: "apple-proof",
        })
      ).status,
    ).toBe(201);
  } finally {
    abort.abort();
    await Promise.all(pending);
  }
});

test("purchases and App Store notifications raise the account's plan over HTTP", async () => {
  const { call, session, config, store } = await startService(
    async () => new Response(),
  );
  const free = await (await call("/v1/access", "GET", session.token)).json();
  expect(free.allowance).toMatchObject({
    plan: "free",
    limit_seconds: 600,
    pro_limit_seconds: 108_000,
  });
  const invalid = await call("/v1/purchases", "POST", session.token, {
    signed_transaction: "a.b.c",
  });
  expect(invalid.status).toBe(400);
  expect(await invalid.json()).toEqual({ error: { code: "invalid_purchase" } });
  expect(
    (
      await call("/v1/purchases", "POST", session.token, {
        signed_transaction: sign(transaction()),
        extra: true,
      })
    ).status,
  ).toBe(400);
  const owned = await call("/v1/purchases", "POST", session.token, {
    signed_transaction: sign(
      transaction({ appAccountToken: "00000000-0000-4000-8000-000000000000" }),
    ),
  });
  expect(owned.status).toBe(409);
  expect(await owned.json()).toEqual({
    error: { code: "purchase_owned_elsewhere" },
  });
  const notify = (signedPayload: string) =>
    call("/v1/app-store/notifications", "POST", undefined, { signedPayload });
  expect((await notify(notification(undefined))).status).toBe(200);
  expect((await notify("a.b.c")).status).toBe(400);
  const renewal = sign(
    transaction({
      transactionId: "2000000000000002",
      purchaseDate: Date.now(),
      appAccountToken: session.subject,
    }),
  );
  expect(
    (
      await call("/v1/app-store/notifications", "POST", undefined, {
        signedPayload: notification(renewal),
        unknownField: true,
      })
    ).status,
  ).toBe(200);
  const pro = await (await call("/v1/access", "GET", session.token)).json();
  expect(pro.allowance).toMatchObject({
    plan: "pro",
    limit_seconds: 7200,
    pro_limit_seconds: 108_000,
  });
  const buyer = store.enroll("another-account", Date.now(), "ios");
  const submitted = await call("/v1/purchases", "POST", buyer.token, {
    signed_transaction: sign(
      transaction({
        transactionId: "2000000000000003",
        originalTransactionId: "2000000000000003",
        appAccountToken: buyer.subject,
      }),
    ),
  });
  expect(submitted.status).toBe(200);
  expect((await submitted.json()).allowance.plan).toBe("pro");
  expect(
    (await call("/internal/fence", "POST", config.operatorToken)).status,
  ).toBe(200);
  expect((await notify(notification(renewal))).status).toBe(503);
});
