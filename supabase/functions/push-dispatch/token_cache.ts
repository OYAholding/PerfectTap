// Central provider-JWT cache client (R15, D0 §9): APNs rejects tokens that
// are refreshed too often (TooManyProviderTokenUpdates), and every isolate is
// short-lived, so the JWT lives in private.apns_provider_token. One worker at
// a time refreshes (a 30 s lease under the SQL row lock) at ~40 min; nobody
// uses a token older than 60 min. The JWT is a bearer credential: it is never
// logged, returned to a client, or put into an error.
//
// F-D2-5: the source remembers the cache generation of the JWT it handed out,
// so a rejection by APNs invalidates exactly that token (a token refreshed
// meanwhile by another worker is kept; SQL fences on the generation).

import type { ProviderTokenSource } from "./dispatcher.ts";
import type { PushStore } from "./store.ts";

export type Signer = () => Promise<string>;

export class CentralTokenSource implements ProviderTokenSource {
  constructor(
    private readonly store: PushStore,
    private readonly worker: string,
    private readonly sign: Signer,
  ) {}

  private generation: number | null = null;

  async get(): Promise<string | null> {
    this.generation = null;
    const a = await this.store.tokenAcquire(this.worker);
    if ("jwt" in a) {
      this.generation = a.generation;
      return a.jwt;
    }
    if ("wait" in a) return null;
    const jwt = await this.sign();
    const stored = await this.store.tokenStore(this.worker, jwt);
    // Lost the lease meanwhile: do not use a token the cache did not accept.
    if (!stored) return null;
    // apns_token_store bumps the generation by one under the refresh lease,
    // which only this worker held, so the stored token is generation + 1.
    this.generation = a.generation + 1;
    return jwt;
  }

  /** Drops the cached JWT last returned by get(), if it is still the cached one. */
  async invalidate(reason: string): Promise<boolean> {
    if (this.generation === null) return false;
    return await this.store.tokenInvalidate(this.generation, reason);
  }
}
