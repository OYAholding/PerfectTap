// Central provider-JWT cache client (R15, D0 §9): APNs rejects tokens that
// are refreshed too often (TooManyProviderTokenUpdates), and every isolate is
// short-lived, so the JWT lives in private.apns_provider_token. One worker at
// a time refreshes (a 30 s lease under the SQL row lock) at ~40 min; nobody
// uses a token older than 60 min. The JWT is a bearer credential: it is never
// logged, returned to a client, or put into an error.

import type { ProviderTokenSource } from "./dispatcher.ts";
import type { PushStore } from "./store.ts";

export type Signer = () => Promise<string>;

export class CentralTokenSource implements ProviderTokenSource {
  constructor(
    private readonly store: PushStore,
    private readonly worker: string,
    private readonly sign: Signer,
  ) {}

  async get(): Promise<string | null> {
    const a = await this.store.tokenAcquire(this.worker);
    if ("jwt" in a) return a.jwt;
    if ("wait" in a) return null;
    const jwt = await this.sign();
    const stored = await this.store.tokenStore(this.worker, jwt);
    // Lost the lease meanwhile: do not use a token the cache did not accept.
    return stored ? jwt : null;
  }
}
