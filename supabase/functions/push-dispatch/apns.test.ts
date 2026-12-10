// Payload/header rules (R4, R16, V3 §11.4) and the fetch transport against a
// LOCAL mock APNs server on 127.0.0.1 (R21). Apple is never contacted: a
// fetch guard fails the test if anything targets *.push.apple.com.
import { assert, assertEquals, assertFalse, assertThrows } from "@std/assert";
import {
  alertBody,
  type AlertSendable,
  buildAlertRequest,
  buildChallengeRequest,
  type ChallengeSendable,
  FetchApnsTransport,
  sanitizeName,
} from "./apns.ts";

const realFetch = globalThis.fetch;
globalThis.fetch = ((input: RequestInfo | URL, init?: RequestInit) => {
  const url = String(input instanceof Request ? input.url : input);
  if (/push\.apple\.com/.test(url)) {
    throw new Error(`test tried to reach Apple: ${url}`);
  }
  return realFetch(input, init);
}) as typeof fetch;

const TOKEN = "ab".repeat(32);
const alert = (o: Partial<AlertSendable> = {}): AlertSendable => ({
  send: true,
  purpose: "alert",
  token: TOKEN,
  apns_env: "production",
  kind: "invite",
  source_id: "11111111-2222-3333-4444-555555555555",
  binding_id: "99999999-8888-7777-6666-555555555555",
  expires_at: "2026-12-09T10:10:00Z",
  ...o,
});

Deno.test("alert: generic text by default; userInfo is route, source_id, kind, recipient_hint=binding_id only", () => {
  const r = buildAlertRequest(alert(), "com.perfecttap.app");
  const body = JSON.parse(r.body);
  assertEquals(body.aps.alert.body, "You have a new duel invitation");
  assertEquals(Object.keys(body).sort(), [
    "aps",
    "kind",
    "recipient_hint",
    "route",
    "source_id",
  ]);
  assertEquals(body.recipient_hint, "99999999-8888-7777-6666-555555555555");
  assertEquals(body.route, "duel_invite");
  assertEquals(body.aps["thread-id"], "invite");
  assertFalse(/user|uid|email|score/i.test(JSON.stringify(Object.keys(body))));
});

Deno.test("alert headers: push-type alert, priority 10, collapse-id <kind>:<source_id>, expiration from expires_at", () => {
  const r = buildAlertRequest(
    alert({ kind: "friend_request", expires_at: "2026-12-10T10:00:00Z" }),
    "com.perfecttap.app",
  );
  assertEquals(r.headers["apns-push-type"], "alert");
  assertEquals(r.headers["apns-priority"], "10");
  assertEquals(r.headers["apns-topic"], "com.perfecttap.app");
  assertEquals(
    r.headers["apns-collapse-id"],
    "friend_request:11111111-2222-3333-4444-555555555555",
  );
  assert(new TextEncoder().encode(r.headers["apns-collapse-id"]).length <= 64);
  assertEquals(
    r.headers["apns-expiration"],
    String(Date.parse("2026-12-10T10:00:00Z") / 1000),
  );
  assertEquals(JSON.parse(r.body).aps.alert.body, "New friend request");
});

Deno.test("generic copy for all four kinds", () => {
  assertEquals(alertBody("invite"), "You have a new duel invitation");
  assertEquals(alertBody("friend_request"), "New friend request");
  assertEquals(
    alertBody("invite_accepted"),
    "Your duel invitation was accepted",
  );
  assertEquals(alertBody("rematch"), "Rematch request");
});

Deno.test("R16: username only when SQL returned sender_name (binding lock_screen_names); sanitized and capped", () => {
  assertEquals(
    JSON.parse(buildAlertRequest(alert({ sender_name: "Ohav" }), "t").body).aps
      .alert.body,
    "Ohav invited you to a duel",
  );
  assertEquals(sanitizeName("‮evil\u0007 name\n"), "evil name");
  assertEquals(sanitizeName("x".repeat(40)), "x".repeat(24) + "…");
  assertEquals(sanitizeName("​‎"), null);
  assertEquals(
    JSON.parse(buildAlertRequest(alert({ sender_name: "‪" }), "t").body).aps
      .alert.body,
    "You have a new duel invitation",
  );
});

Deno.test("R4: challenge is background, priority 5, content-available only, carries challenge_id + nonce and nothing else", () => {
  const c: ChallengeSendable = {
    send: true,
    purpose: "challenge",
    token: TOKEN,
    apns_env: "development",
    challenge_id: "c0000000-0000-0000-0000-000000000001",
    nonce: "0f".repeat(16),
    expires_at: "2026-12-09T10:10:00Z",
  };
  const r = buildChallengeRequest(c, "com.perfecttap.app");
  assertEquals(r.headers["apns-push-type"], "background");
  assertEquals(r.headers["apns-priority"], "5");
  assertEquals(r.headers["apns-collapse-id"], undefined);
  assertEquals(JSON.parse(r.body), {
    aps: { "content-available": 1 },
    challenge_id: c.challenge_id,
    nonce: c.nonce,
  });
  assertEquals(r.env, "development");
});

Deno.test("R21: transport refuses origins other than Apple's two hosts or loopback", () => {
  assertThrows(() =>
    new FetchApnsTransport({
      development: "https://evil.example",
      production: "https://api.push.apple.com",
    })
  );
  assertThrows(() =>
    new FetchApnsTransport({
      development: "http://api.sandbox.push.apple.com",
      production: "https://api.push.apple.com",
    })
  );
  new FetchApnsTransport(); // defaults are Apple's hosts (not called here)
});

Deno.test("R21: production URL composition without any network (injected fetch)", async () => {
  const seen: string[] = [];
  const t = new FetchApnsTransport(
    undefined,
    ((u: string) => {
      seen.push(String(u));
      return Promise.resolve(
        new Response(null, { status: 200, headers: { "apns-id": "x" } }),
      );
    }) as unknown as typeof fetch,
  );
  await t.send(
    { ...buildAlertRequest(alert(), "t"), env: "production" },
    "j.w.t",
    AbortSignal.timeout(1000),
  );
  await t.send(
    { ...buildAlertRequest(alert(), "t"), env: "development" },
    "j.w.t",
    AbortSignal.timeout(1000),
  );
  assertEquals(seen, [
    `https://api.push.apple.com/3/device/${TOKEN}`,
    `https://api.sandbox.push.apple.com/3/device/${TOKEN}`,
  ]);
});

// ---------------------------------------------------------------- mock APNs
type Seen = { path: string; headers: Record<string, string>; body: string };
function mockApns(script: (path: string) => Response | Promise<Response>) {
  const seen: Seen[] = [];
  const ac = new AbortController();
  const server = Deno.serve({
    hostname: "127.0.0.1",
    port: 0,
    signal: ac.signal,
    onListen() {},
  }, async (req) => {
    const url = new URL(req.url);
    seen.push({
      path: url.pathname,
      headers: Object.fromEntries(req.headers),
      body: await req.text(),
    });
    return await script(url.pathname);
  });
  const origin = `http://127.0.0.1:${server.addr.port}`;
  return {
    seen,
    origin,
    close: async () => {
      ac.abort();
      await server.finished;
    },
  };
}

Deno.test("mock APNs: 200 / 410+timestamp / 400 BadDeviceToken / 403 provider / 429 / 500 are parsed", async () => {
  const replies = [
    () => new Response(null, { status: 200, headers: { "apns-id": "A1B2" } }),
    () =>
      Response.json({ reason: "Unregistered", timestamp: 1796748055123 }, {
        status: 410,
      }),
    () => Response.json({ reason: "BadDeviceToken" }, { status: 400 }),
    () => Response.json({ reason: "InvalidProviderToken" }, { status: 403 }),
    () => Response.json({ reason: "TooManyRequests" }, { status: 429 }),
    () => new Response("oops", { status: 500 }),
  ];
  let i = 0;
  const m = mockApns(() => replies[i++]());
  try {
    const t = new FetchApnsTransport({
      development: m.origin,
      production: m.origin,
    });
    const req = buildAlertRequest(alert(), "com.perfecttap.app");
    const out = [];
    for (let k = 0; k < replies.length; k++) {
      out.push(await t.send(req, "h.p.s", AbortSignal.timeout(2000)));
    }
    assertEquals(out, [
      { status: 200, reason: "", apnsId: "A1B2", timestampMs: null },
      {
        status: 410,
        reason: "Unregistered",
        apnsId: null,
        timestampMs: 1796748055123,
      },
      {
        status: 400,
        reason: "BadDeviceToken",
        apnsId: null,
        timestampMs: null,
      },
      {
        status: 403,
        reason: "InvalidProviderToken",
        apnsId: null,
        timestampMs: null,
      },
      {
        status: 429,
        reason: "TooManyRequests",
        apnsId: null,
        timestampMs: null,
      },
      { status: 500, reason: "", apnsId: null, timestampMs: null },
    ]);
    assertEquals(m.seen[0].path, `/3/device/${TOKEN}`);
    assertEquals(m.seen[0].headers["authorization"], "bearer h.p.s");
    assertEquals(m.seen[0].headers["apns-push-type"], "alert");
    assertEquals(
      m.seen[0].headers["apns-collapse-id"],
      "invite:11111111-2222-3333-4444-555555555555",
    );
    assertEquals(
      JSON.parse(m.seen[0].body).recipient_hint,
      "99999999-8888-7777-6666-555555555555",
    );
  } finally {
    await m.close();
  }
});

Deno.test("mock APNs: a hung request is aborted by its timeout signal → status 0 'timeout'", async () => {
  const m = mockApns(() =>
    new Promise((res) =>
      setTimeout(() => res(new Response(null, { status: 200 })), 1500)
    )
  );
  try {
    const t = new FetchApnsTransport({
      development: m.origin,
      production: m.origin,
    });
    const r = await t.send(
      buildAlertRequest(alert(), "t"),
      "h.p.s",
      AbortSignal.timeout(100),
    );
    assertEquals(r, {
      status: 0,
      reason: "timeout",
      apnsId: null,
      timestampMs: null,
    });
  } finally {
    await m.close();
  }
});

Deno.test("connection refused → status 0 'network' (retry class, never a token fault)", async () => {
  const m = mockApns(() => new Response(null));
  const origin = m.origin;
  await m.close();
  const t = new FetchApnsTransport({ development: origin, production: origin });
  const r = await t.send(
    buildAlertRequest(alert(), "t"),
    "h.p.s",
    AbortSignal.timeout(1000),
  );
  assertEquals(r.status, 0);
  assertEquals(r.reason, "network");
});

Deno.test("a malformed token never leaves the process", async () => {
  let called = false;
  const t = new FetchApnsTransport(
    undefined,
    (() => {
      called = true;
      return Promise.resolve(new Response());
    }) as unknown as typeof fetch,
  );
  const r = await t.send(
    { ...buildAlertRequest(alert(), "t"), token: "../../x" },
    "j",
    AbortSignal.timeout(100),
  );
  assertEquals(r.reason, "LocalInvalidToken");
  assertFalse(called);
});
