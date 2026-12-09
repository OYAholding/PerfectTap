// One dispatcher run (V3 §11.4, D0 §10 d–e, R11–R15).
//
//  1. Provider JWT from the central cache (refresh under the SQL lease, never
//     older than 60 min); no token → nothing is claimed.
//  2. Claim a batch (SQL: SKIP LOCKED, attempts < 3, lease_gen fence).
//  3. Per delivery: never start a send with < 15 s of lease left; SQL
//     send-time revalidation; one APNs request with AbortSignal.timeout(10 s);
//     fenced completion (SQL derives the outcome and any revocation).
//  4. A provider-side error trips the central circuit breaker; the rest of the
//     batch is released unsent (attempt not counted). A provider-TOKEN error
//     (APNs rejected the JWT) also gives the failed row's attempt back (SQL)
//     and invalidates the cached JWT of that generation (F-D2-5), so the next
//     cycle signs a fresh one (respecting the 20-min APNs update floor).
//
// Delivery to APNs is at-least-once, bounded by 3 attempts. It is never
// exactly-once: a crash after APNs accepted a request and before completion
// re-sends after the lease expires (apns-collapse-id limits visible repeats).

import { type ApnsTransport, buildRequest } from "./apns.ts";
import type { Claimed, PushStore } from "./store.ts";

export const SEND_TIMEOUT_MS = 10_000;
export const MIN_LEASE_LEFT_MS = 15_000;
export const BREAKER_SECONDS = 300;

export interface ProviderTokenSource {
  /** A JWT to send with, or null when none may be used right now. */
  get(): Promise<string | null>;
  /** APNs rejected the JWT last returned by get(): drop it from the cache. */
  invalidate?(reason: string): Promise<boolean>;
}

export type DispatchSummary = {
  claimed: number;
  sent: number;
  skipped: number;
  retry: number;
  final: number;
  stale: number;
  released: number;
  revoked: number;
  breakerTripped: boolean;
  noToken: boolean;
  tokenInvalidated: boolean;
};

export type Logger = (
  event: string,
  fields: Record<string, string | number | boolean>,
) => void;

export type DispatchDeps = {
  store: PushStore;
  transport: ApnsTransport;
  tokens: ProviderTokenSource;
  topic: string;
  worker: string;
  limit?: number;
  now?: () => number;
  sendTimeoutMs?: number;
  log?: Logger;
};

/** Never logs tokens, nonces, the JWT or payload text: ids and outcome classes only. */
export const defaultLogger: Logger = (event, fields) => {
  console.log(JSON.stringify({ fn: "push-dispatch", event, ...fields }));
};

export async function runDispatch(d: DispatchDeps): Promise<DispatchSummary> {
  const now = d.now ?? Date.now;
  const log = d.log ?? defaultLogger;
  const timeoutMs = d.sendTimeoutMs ?? SEND_TIMEOUT_MS;
  const out: DispatchSummary = {
    claimed: 0,
    sent: 0,
    skipped: 0,
    retry: 0,
    final: 0,
    stale: 0,
    released: 0,
    revoked: 0,
    breakerTripped: false,
    noToken: false,
    tokenInvalidated: false,
  };

  await d.store.finalize();
  if (await d.store.breakerOpen()) return out;
  const jwt = await d.tokens.get();
  if (!jwt) {
    out.noToken = true;
    return out;
  }

  const batch = await d.store.claim(d.worker, d.limit ?? 20);
  out.claimed = batch.length;
  const claimedAt = now();
  let breakerOpen = false;

  for (const c of batch) {
    const leaseLeft = c.lease_remaining_ms - (now() - claimedAt);
    if (breakerOpen || leaseLeft < MIN_LEASE_LEFT_MS) {
      if (
        await d.store.release(
          c.id,
          c.lease_gen,
          breakerOpen ? "breaker_open" : "lease_short",
        )
      ) out.released++;
      continue;
    }
    const outcome = await processOne(d, c, jwt, timeoutMs, log);
    switch (outcome.kind) {
      case "skipped":
        out.skipped++;
        break;
      case "stale":
        out.stale++;
        break;
      case "done":
        if (outcome.released) out.released++;
        else if (outcome.status === "sent") out.sent++;
        else if (outcome.status === "failed_retry") out.retry++;
        else out.final++;
        if (outcome.revoked) out.revoked++;
        if (outcome.breaker) {
          breakerOpen = true;
          out.breakerTripped = true;
          await d.store.breakerTrip(outcome.reason, BREAKER_SECONDS);
          log("breaker_tripped", { reason: outcome.reason, delivery: c.id });
        }
        if (
          outcome.tokenInvalid && !out.tokenInvalidated && d.tokens.invalidate
        ) {
          out.tokenInvalidated = await d.tokens.invalidate(outcome.reason);
          log("provider_token_invalidated", {
            reason: outcome.reason,
            applied: out.tokenInvalidated,
          });
        }
        break;
    }
  }
  return out;
}

type Outcome =
  | { kind: "skipped" }
  | { kind: "stale" }
  | {
    kind: "done";
    status: string;
    revoked: boolean;
    breaker: boolean;
    reason: string;
    released: boolean;
    tokenInvalid: boolean;
  };

async function processOne(
  d: DispatchDeps,
  c: Claimed,
  jwt: string,
  timeoutMs: number,
  log: Logger,
): Promise<Outcome> {
  const r = await d.store.revalidate(c.id, c.lease_gen);
  if (!r.send) {
    if (r.reason === "stale_lease") {
      log("stale_lease", { delivery: c.id, stage: "revalidate" });
      return { kind: "stale" };
    }
    log("skipped", { delivery: c.id, reason: r.reason });
    return { kind: "skipped" };
  }
  const req = buildRequest(r, d.topic);
  const res = await d.transport.send(req, jwt, AbortSignal.timeout(timeoutMs));
  const done = await d.store.complete(
    c.id,
    c.lease_gen,
    res.status,
    res.reason,
    res.apnsId,
    res.timestampMs,
  );
  if (!done.applied) {
    // Fence did not match: another worker owns the row now. Logged, dropped.
    log("stale_completion_dropped", { delivery: c.id, http: res.status });
    return { kind: "stale" };
  }
  log("completed", {
    delivery: c.id,
    purpose: c.purpose,
    attempt: c.attempts,
    http: res.status,
    class: done.class,
    status: done.status ?? "",
    revoked: done.revoked,
  });
  return {
    kind: "done",
    status: done.status ?? "",
    revoked: done.revoked,
    breaker: done.breaker,
    reason: res.reason || String(res.status),
    released: done.released === true,
    tokenInvalid: done.token_invalid === true,
  };
}
