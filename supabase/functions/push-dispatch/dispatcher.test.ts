// Dispatcher control flow with a scripted store and a fake APNs transport
// (R13 timeout/lease rule, R14 breaker, R15 token cache, logging hygiene).
// SQL semantics (fencing, classification, revocation) are covered by pgTAP and
// by integration.test.ts against the isolated local stack.
import { assert, assertEquals, assertFalse } from "@std/assert";
import type {
  ApnsRequest,
  ApnsResult,
  ApnsTransport,
  Sendable,
} from "./apns.ts";
import { MIN_LEASE_LEFT_MS, runDispatch } from "./dispatcher.ts";
import type {
  Claimed,
  Completion,
  PushStore,
  Revalidation,
  TokenAcquire,
} from "./store.ts";
import { CentralTokenSource } from "./token_cache.ts";

const TOKEN = "cd".repeat(32);
const NONCE = "5a".repeat(16);
const JWT = "eyJhbGciOiJFUzI1NiJ9.eyJpc3MiOiJUIn0.c2ln";

function alert(id: number): Sendable {
  return {
    send: true,
    purpose: "alert",
    token: TOKEN,
    apns_env: "production",
    kind: "invite",
    source_id: `00000000-0000-0000-0000-${String(id).padStart(12, "0")}`,
    binding_id: "b1",
    expires_at: "2026-12-09T10:10:00Z",
  };
}

class FakeStore implements PushStore {
  calls: string[] = [];
  completions: {
    id: number;
    gen: number;
    http: number;
    reason: string;
    ts: number | null;
  }[] = [];
  releases: { id: number; reason: string }[] = [];
  trips: string[] = [];
  breaker = false;
  batch: Claimed[] = [];
  reval = new Map<number, Revalidation>();
  completion: (http: number, reason: string) => Completion = (http) => ({
    applied: true,
    status: http === 200 ? "sent" : "failed_retry",
    class: http === 200 ? "sent" : "retry",
    revoked: false,
    breaker: false,
  });
  token: TokenAcquire = { jwt: JWT, generation: 1 };
  stored: string[] = [];
  storeAccepts = true;
  invalidations: { generation: number; reason: string }[] = [];

  claim(): Promise<Claimed[]> {
    this.calls.push("claim");
    return Promise.resolve(this.batch);
  }
  revalidate(id: number): Promise<Revalidation> {
    this.calls.push(`reval:${id}`);
    return Promise.resolve(this.reval.get(id) ?? alert(id));
  }
  complete(
    id: number,
    gen: number,
    http: number,
    reason: string,
    _a: string | null,
    ts: number | null,
  ): Promise<Completion> {
    this.calls.push(`complete:${id}`);
    this.completions.push({ id, gen, http, reason, ts });
    return Promise.resolve(this.completion(http, reason));
  }
  release(id: number, _g: number, reason: string): Promise<boolean> {
    this.releases.push({ id, reason });
    return Promise.resolve(true);
  }
  finalize(): Promise<number> {
    this.calls.push("finalize");
    return Promise.resolve(0);
  }
  sweep(): Promise<Record<string, number>> {
    return Promise.resolve({});
  }
  tokenAcquire(): Promise<TokenAcquire> {
    this.calls.push("token");
    return Promise.resolve(this.token);
  }
  tokenStore(_w: string, jwt: string): Promise<boolean> {
    this.stored.push(jwt);
    return Promise.resolve(this.storeAccepts);
  }
  tokenInvalidate(generation: number, reason: string): Promise<boolean> {
    this.invalidations.push({ generation, reason });
    return Promise.resolve(true);
  }
  breakerTrip(reason: string): Promise<void> {
    this.trips.push(reason);
    this.breaker = true;
    return Promise.resolve();
  }
  breakerOpen(): Promise<boolean> {
    return Promise.resolve(this.breaker);
  }
}

class FakeTransport implements ApnsTransport {
  sent: { req: ApnsRequest; jwt: string }[] = [];
  constructor(
    private reply: (
      req: ApnsRequest,
      signal: AbortSignal,
    ) => Promise<ApnsResult> | ApnsResult = () => ({
      status: 200,
      reason: "",
      apnsId: "id-1",
      timestampMs: null,
    }),
  ) {}
  async send(
    req: ApnsRequest,
    jwt: string,
    signal: AbortSignal,
  ): Promise<ApnsResult> {
    this.sent.push({ req, jwt });
    return await this.reply(req, signal);
  }
}

const claimed = (id: number, ms = 60_000): Claimed => ({
  id,
  lease_gen: 1,
  purpose: "alert",
  attempts: 1,
  lease_remaining_ms: ms,
});
const tokens = (s: FakeStore) =>
  new CentralTokenSource(s, "w", () => Promise.resolve(JWT));

Deno.test("happy path: finalize, token, claim, revalidate, send, fenced completion", async () => {
  const store = new FakeStore();
  store.batch = [claimed(1), claimed(2)];
  const tr = new FakeTransport();
  const out = await runDispatch({
    store,
    transport: tr,
    tokens: tokens(store),
    topic: "com.perfecttap.app",
    worker: "w",
    log: () => {},
  });
  assertEquals(out.sent, 2);
  assertEquals(store.calls, [
    "finalize",
    "token",
    "claim",
    "reval:1",
    "complete:1",
    "reval:2",
    "complete:2",
  ]);
  assertEquals(tr.sent[0].jwt, JWT);
  assertEquals(
    tr.sent[0].req.headers["apns-collapse-id"],
    "invite:00000000-0000-0000-0000-000000000001",
  );
});

Deno.test("revalidation false → no send, counted skipped; stale lease → stale", async () => {
  const store = new FakeStore();
  store.batch = [claimed(1), claimed(2)];
  store.reval.set(1, { send: false, reason: "expired", applied: true });
  store.reval.set(2, { send: false, reason: "stale_lease", applied: false });
  const tr = new FakeTransport();
  const out = await runDispatch({
    store,
    transport: tr,
    tokens: tokens(store),
    topic: "t",
    worker: "w",
    log: () => {},
  });
  assertEquals([out.skipped, out.stale, tr.sent.length], [1, 1, 0]);
});

Deno.test("R13: never start a send with < 15 s of lease left: the row is released unsent", async () => {
  const store = new FakeStore();
  store.batch = [claimed(1, MIN_LEASE_LEFT_MS - 1), claimed(2)];
  const tr = new FakeTransport();
  const out = await runDispatch({
    store,
    transport: tr,
    tokens: tokens(store),
    topic: "t",
    worker: "w",
    log: () => {},
  });
  assertEquals(out.released, 1);
  assertEquals(store.releases, [{ id: 1, reason: "lease_short" }]);
  assertEquals(tr.sent.length, 1);
});

Deno.test("R13: lease time consumed by earlier sends counts (clock advances)", async () => {
  const store = new FakeStore();
  store.batch = [claimed(1, 30_000), claimed(2, 30_000)];
  let t = 0;
  const tr = new FakeTransport(() => {
    t += 20_000;
    return { status: 200, reason: "", apnsId: "x", timestampMs: null };
  });
  const out = await runDispatch({
    store,
    transport: tr,
    tokens: tokens(store),
    topic: "t",
    worker: "w",
    now: () => t,
    log: () => {},
  });
  assertEquals([out.sent, out.released], [1, 1]);
});

Deno.test("R13: AbortSignal.timeout aborts a hung send; outcome reported as status 0 'timeout'", async () => {
  const store = new FakeStore();
  store.batch = [claimed(1)];
  const tr = new FakeTransport((_r, signal) =>
    new Promise((res) => {
      signal.addEventListener("abort", () =>
        res({ status: 0, reason: "timeout", apnsId: null, timestampMs: null }));
    })
  );
  const started = Date.now();
  await runDispatch({
    store,
    transport: tr,
    tokens: tokens(store),
    topic: "t",
    worker: "w",
    sendTimeoutMs: 50,
    log: () => {},
  });
  assert(Date.now() - started < 2000);
  assertEquals(store.completions[0], {
    id: 1,
    gen: 1,
    http: 0,
    reason: "timeout",
    ts: null,
  });
});

Deno.test("R14: 410 timestamp is passed through in ms; SQL decides the revocation", async () => {
  const store = new FakeStore();
  store.batch = [claimed(7)];
  const tr = new FakeTransport(() => ({
    status: 410,
    reason: "Unregistered",
    apnsId: null,
    timestampMs: 1796748055123,
  }));
  await runDispatch({
    store,
    transport: tr,
    tokens: tokens(store),
    topic: "t",
    worker: "w",
    log: () => {},
  });
  assertEquals(store.completions[0], {
    id: 7,
    gen: 1,
    http: 410,
    reason: "Unregistered",
    ts: 1796748055123,
  });
});

Deno.test("R14: a provider error trips the central breaker; the rest of the batch is released unsent", async () => {
  const store = new FakeStore();
  store.batch = [claimed(1), claimed(2), claimed(3)];
  store.completion = (_http, reason) => ({
    applied: true,
    status: "failed_retry",
    class: reason === "InvalidProviderToken" ? "provider" : "retry",
    revoked: false,
    breaker: reason === "InvalidProviderToken",
  });
  const tr = new FakeTransport(() => ({
    status: 403,
    reason: "InvalidProviderToken",
    apnsId: null,
    timestampMs: null,
  }));
  const out = await runDispatch({
    store,
    transport: tr,
    tokens: tokens(store),
    topic: "t",
    worker: "w",
    log: () => {},
  });
  assert(out.breakerTripped);
  assertEquals(store.trips, ["InvalidProviderToken"]);
  assertEquals(tr.sent.length, 1);
  assertEquals(store.releases.map((r) => r.reason), [
    "breaker_open",
    "breaker_open",
  ]);
  assertEquals(out.revoked, 0);
});

// F-D2-5: SQL classifies; these mirror complete_push_delivery's reply shape.
const TOKEN_ERRORS = [
  "InvalidProviderToken",
  "ExpiredProviderToken",
  "MissingProviderToken",
];
function providerCompletion(_http: number, reason: string): Completion {
  const tokenErr = TOKEN_ERRORS.includes(reason) ||
    reason === "TooManyProviderTokenUpdates";
  return {
    applied: true,
    status: tokenErr ? "queued" : "failed_retry",
    class: "provider",
    revoked: false,
    breaker: true,
    released: tokenErr,
    token_invalid: TOKEN_ERRORS.includes(reason),
  };
}

for (const reason of TOKEN_ERRORS) {
  Deno.test(`F-D2-5: ${reason} invalidates the cached JWT of the generation used, once; the attempt is released`, async () => {
    const store = new FakeStore();
    store.token = { jwt: JWT, generation: 7 };
    store.batch = [claimed(1), claimed(2)];
    store.completion = providerCompletion;
    const tr = new FakeTransport(() => ({
      status: 403,
      reason,
      apnsId: null,
      timestampMs: null,
    }));
    const out = await runDispatch({
      store,
      transport: tr,
      tokens: tokens(store),
      topic: "t",
      worker: "w",
      log: () => {},
    });
    assertEquals(store.invalidations, [{ generation: 7, reason }]);
    assert(out.tokenInvalidated);
    assert(out.breakerTripped);
    assertEquals(
      [out.retry, out.final, out.released, tr.sent.length],
      [0, 0, 2, 1],
      "the failed row is released by SQL, the rest by the breaker; nothing burns an attempt",
    );
  });
}

Deno.test("F-D2-5: a freshly refreshed JWT is invalidated by ITS generation (acquire generation + 1)", async () => {
  const store = new FakeStore();
  store.token = { refresh: true, generation: 4 };
  store.batch = [claimed(1)];
  store.completion = providerCompletion;
  const tr = new FakeTransport(() => ({
    status: 403,
    reason: "ExpiredProviderToken",
    apnsId: null,
    timestampMs: null,
  }));
  await runDispatch({
    store,
    transport: tr,
    tokens: tokens(store),
    topic: "t",
    worker: "w",
    log: () => {},
  });
  assertEquals(store.invalidations, [{
    generation: 5,
    reason: "ExpiredProviderToken",
  }]);
});

Deno.test("F-D2-5: TooManyProviderTokenUpdates and other provider errors never invalidate the cache", async () => {
  for (
    const reason of ["TooManyProviderTokenUpdates", "BadTopic", "Forbidden"]
  ) {
    const store = new FakeStore();
    store.batch = [claimed(1)];
    store.completion = providerCompletion;
    const status = reason === "TooManyProviderTokenUpdates" ? 429 : 403;
    const tr = new FakeTransport(() => ({
      status,
      reason,
      apnsId: null,
      timestampMs: null,
    }));
    const out = await runDispatch({
      store,
      transport: tr,
      tokens: tokens(store),
      topic: "t",
      worker: "w",
      log: () => {},
    });
    assertEquals(store.invalidations, [], reason);
    assertFalse(out.tokenInvalidated);
    assert(out.breakerTripped);
    if (reason === "TooManyProviderTokenUpdates") {
      assertEquals([
        out.released,
        out.retry,
      ], [1, 0]);
    } else {assertEquals(
        [out.released, out.retry],
        [0, 1],
        "a non-token provider error still counts the attempt (bounded)",
      );}
  }
});

Deno.test("F-D2-5: no JWT handed out → nothing to invalidate", async () => {
  const store = new FakeStore();
  const src = tokens(store);
  assertFalse(await src.invalidate("InvalidProviderToken"));
  store.token = { wait: true };
  assertEquals(await src.get(), null);
  assertFalse(await src.invalidate("InvalidProviderToken"));
  store.token = { refresh: true, generation: 2 };
  store.storeAccepts = false;
  assertEquals(await src.get(), null);
  assertFalse(
    await src.invalidate("InvalidProviderToken"),
    "a token the cache refused is never invalidated by generation",
  );
  assertEquals(store.invalidations, []);
});

Deno.test("R14: breaker already open → nothing claimed", async () => {
  const store = new FakeStore();
  store.breaker = true;
  store.batch = [claimed(1)];
  const tr = new FakeTransport();
  const out = await runDispatch({
    store,
    transport: tr,
    tokens: tokens(store),
    topic: "t",
    worker: "w",
    log: () => {},
  });
  assertEquals(out.claimed, 0);
  assertFalse(store.calls.includes("claim"));
});

Deno.test("R15: no usable provider token (wait) → nothing claimed, nothing sent", async () => {
  const store = new FakeStore();
  store.token = { wait: true };
  store.batch = [claimed(1)];
  const out = await runDispatch({
    store,
    transport: new FakeTransport(),
    tokens: tokens(store),
    topic: "t",
    worker: "w",
    log: () => {},
  });
  assert(out.noToken);
  assertFalse(store.calls.includes("claim"));
});

Deno.test("R15: refresh lease → sign once, store, use; lost lease → do not use", async () => {
  const store = new FakeStore();
  let signs = 0;
  const src = new CentralTokenSource(store, "w", () => {
    signs++;
    return Promise.resolve("new.jwt.sig");
  });
  store.token = { refresh: true, generation: 3 };
  assertEquals(await src.get(), "new.jwt.sig");
  assertEquals([signs, store.stored.length], [1, 1]);
  store.storeAccepts = false;
  assertEquals(await src.get(), null);
  store.token = { jwt: "cached.jwt.sig", generation: 4 };
  assertEquals(await src.get(), "cached.jwt.sig");
  assertEquals(signs, 2, "a cached token is reused without signing");
});

Deno.test("stale completion (fence mismatch) is logged and dropped", async () => {
  const store = new FakeStore();
  store.batch = [claimed(1)];
  store.completion = () => ({
    applied: false,
    status: null,
    class: "sent",
    revoked: false,
    breaker: false,
  });
  const events: string[] = [];
  const out = await runDispatch({
    store,
    transport: new FakeTransport(),
    tokens: tokens(store),
    topic: "t",
    worker: "w",
    log: (e) => events.push(e),
  });
  assertEquals(out.stale, 1);
  assert(events.includes("stale_completion_dropped"));
});

Deno.test("logs never contain the device token, the nonce, the JWT or payload text", async () => {
  const store = new FakeStore();
  store.batch = [claimed(1), { ...claimed(2), purpose: "challenge" }];
  store.reval.set(2, {
    send: true,
    purpose: "challenge",
    token: TOKEN,
    apns_env: "production",
    challenge_id: "c1",
    nonce: NONCE,
    expires_at: "2026-12-09T10:10:00Z",
  });
  const lines: string[] = [];
  await runDispatch({
    store,
    transport: new FakeTransport(),
    tokens: tokens(store),
    topic: "t",
    worker: "w",
    log: (e, f) => lines.push(JSON.stringify({ e, ...f })),
  });
  const all = lines.join("\n");
  assert(lines.length >= 2);
  for (const secret of [TOKEN, NONCE, JWT, "duel invitation"]) {
    assertFalse(all.includes(secret), secret);
  }
});
