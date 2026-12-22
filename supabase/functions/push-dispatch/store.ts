// Database side of the dispatcher: service_role RPCs from migration
// 20261212100000 (public wrappers → private SECURITY DEFINER bodies).
// The provider JWT and challenge nonces pass through here; they are never
// logged and never put into an error message.

import type { Sendable } from "./apns.ts";

export type Claimed = {
  id: number;
  lease_gen: number;
  purpose: "alert" | "challenge";
  attempts: number;
  lease_remaining_ms: number;
};

export type Revalidation = Sendable | {
  send: false;
  reason: string;
  applied?: boolean;
};

export type Completion = {
  applied: boolean;
  status: string | null;
  class: string;
  revoked: boolean;
  breaker: boolean;
  /** F-D2-5: provider-token error: the attempt was given back (row queued again). */
  released?: boolean;
  /** F-D2-5: APNs rejected the JWT itself: the cached token must be invalidated. */
  token_invalid?: boolean;
};

export type TokenAcquire =
  | { jwt: string; generation: number }
  | { refresh: true; generation: number }
  | { wait: true };

export interface PushStore {
  claim(worker: string, limit: number): Promise<Claimed[]>;
  revalidate(id: number, leaseGen: number): Promise<Revalidation>;
  complete(
    id: number,
    leaseGen: number,
    httpStatus: number,
    reason: string,
    apnsId: string | null,
    apnsTimestampMs: number | null,
  ): Promise<Completion>;
  release(id: number, leaseGen: number, reason: string): Promise<boolean>;
  finalize(): Promise<number>;
  sweep(): Promise<Record<string, number>>;
  tokenAcquire(worker: string): Promise<TokenAcquire>;
  tokenStore(worker: string, jwt: string): Promise<boolean>;
  tokenInvalidate(generation: number, reason: string): Promise<boolean>;
  breakerTrip(reason: string, seconds: number): Promise<void>;
  breakerOpen(): Promise<boolean>;
}

/** Minimal shape of the supabase-js client used here (keeps tests dependency-free). */
export interface RpcClient {
  rpc(
    fn: string,
    args?: Record<string, unknown>,
  ): PromiseLike<
    { data: unknown; error: { message?: string; code?: string } | null }
  >;
}

export class StoreError extends Error {
  constructor(public readonly fn: string, public readonly code: string) {
    // Function name and SQLSTATE/code only: never arguments or returned data.
    super(`push_store_${fn}_failed:${code}`);
  }
}

export class SupabasePushStore implements PushStore {
  constructor(private readonly db: RpcClient) {}

  private async call<T>(
    fn: string,
    args?: Record<string, unknown>,
  ): Promise<T> {
    const { data, error } = await this.db.rpc(fn, args);
    if (error) {
      throw new StoreError(fn, String(error.code ?? "error").slice(0, 16));
    }
    return data as T;
  }

  async claim(worker: string, limit: number): Promise<Claimed[]> {
    const rows = await this.call<Claimed[]>("push_claim_deliveries", {
      p_worker: worker,
      p_limit: limit,
    });
    return (rows ?? []).map((r) => ({
      id: Number(r.id),
      lease_gen: Number(r.lease_gen),
      purpose: r.purpose,
      attempts: Number(r.attempts),
      lease_remaining_ms: Number(r.lease_remaining_ms),
    }));
  }
  revalidate(id: number, leaseGen: number): Promise<Revalidation> {
    return this.call("push_revalidate_delivery", {
      p_id: id,
      p_lease_gen: leaseGen,
    });
  }
  complete(
    id: number,
    leaseGen: number,
    httpStatus: number,
    reason: string,
    apnsId: string | null,
    apnsTimestampMs: number | null,
  ): Promise<Completion> {
    return this.call("push_complete_delivery", {
      p_id: id,
      p_lease_gen: leaseGen,
      p_http_status: httpStatus,
      p_reason: reason,
      p_apns_id: apnsId,
      p_apns_timestamp_ms: apnsTimestampMs,
    });
  }
  release(id: number, leaseGen: number, reason: string): Promise<boolean> {
    return this.call("push_release_delivery", {
      p_id: id,
      p_lease_gen: leaseGen,
      p_reason: reason,
    });
  }
  finalize(): Promise<number> {
    return this.call("push_finalize_deliveries");
  }
  sweep(): Promise<Record<string, number>> {
    return this.call("push_sweep");
  }
  tokenAcquire(worker: string): Promise<TokenAcquire> {
    return this.call("apns_token_acquire", { p_worker: worker });
  }
  tokenStore(worker: string, jwt: string): Promise<boolean> {
    return this.call("apns_token_store", { p_worker: worker, p_jwt: jwt });
  }
  tokenInvalidate(generation: number, reason: string): Promise<boolean> {
    return this.call("apns_token_invalidate", {
      p_generation: generation,
      p_reason: reason,
    });
  }
  async breakerTrip(reason: string, seconds: number): Promise<void> {
    await this.call("push_breaker_trip", {
      p_reason: reason,
      p_seconds: seconds,
    });
  }
  async breakerOpen(): Promise<boolean> {
    const s = await this.call<{ open?: boolean }>("push_breaker_state");
    return s?.open === true;
  }
}
