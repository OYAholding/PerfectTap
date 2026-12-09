// POST /functions/v1/push-dispatch      { "task": "dispatch" | "sweep" }
//
// LOCAL ONLY in 1.2.1: NOT deployed. Deployment, the secrets below, the pg_net
// wake-up and a pg_cron backup schedule are owner gate O7 (docs/push/PUSH_1.2.1.md).
//
// Caller: the database wake-up (pg_net) or a scheduler, never the app. Besides
// the gateway JWT check, the request must carry x-push-dispatch-secret equal to
// the PUSH_DISPATCH_SECRET function secret (constant-time compare).
//
// Secrets (function secrets only, never in the repo): APNS_KEY_P8 (the .p8
// contents), APNS_KEY_ID, APNS_TEAM_ID, APNS_TOPIC (bundle id),
// PUSH_DISPATCH_SECRET; SUPABASE_URL + service key are provided by the platform.
import { serviceClient } from "../_shared/auth.ts";
import { fail, json, readJson } from "../_shared/http.ts";
import { FetchApnsTransport } from "./apns.ts";
import { buildProviderJwt, importP8 } from "./apns_jwt.ts";
import { runDispatch } from "./dispatcher.ts";
import { type RpcClient, SupabasePushStore } from "./store.ts";
import { CentralTokenSource } from "./token_cache.ts";

const enc = new TextEncoder();

function constantTimeEqual(a: string, b: string): boolean {
  const x = enc.encode(a);
  const y = enc.encode(b);
  let diff = x.length ^ y.length;
  for (let i = 0; i < Math.max(x.length, y.length); i++) {
    diff |= (x[i] ?? 0) ^ (y[i] ?? 0);
  }
  return diff === 0;
}

// Module-level: one transport (default fetch, pooled h2 connection) per isolate.
const transport = new FetchApnsTransport();
let signingKey: Promise<CryptoKey> | null = null;

Deno.serve(async (req) => {
  if (req.method !== "POST") return fail(405, "method_not_allowed");
  const expected = Deno.env.get("PUSH_DISPATCH_SECRET") ?? "";
  if (expected.length < 32) return fail(503, "server_not_configured");
  if (
    !constantTimeEqual(
      req.headers.get("x-push-dispatch-secret") ?? "",
      expected,
    )
  ) {
    return fail(401, "not_authorized");
  }
  const p8 = Deno.env.get("APNS_KEY_P8");
  const keyId = Deno.env.get("APNS_KEY_ID") ?? "";
  const teamId = Deno.env.get("APNS_TEAM_ID") ?? "";
  const topic = Deno.env.get("APNS_TOPIC") ?? "";
  if (!p8 || !keyId || !teamId || !topic) {
    return fail(503, "apns_not_configured");
  }

  const admin = serviceClient();
  if (admin instanceof Response) return admin;
  const store = new SupabasePushStore(admin as unknown as RpcClient);
  const body = await readJson(req);
  const worker = `edge-${crypto.randomUUID()}`;
  try {
    if (body?.task === "sweep") return json(200, await store.sweep());
    signingKey ??= importP8(p8);
    const key = await signingKey;
    const tokens = new CentralTokenSource(
      store,
      worker,
      () => buildProviderJwt(key, keyId, teamId),
    );
    const summary = await runDispatch({
      store,
      transport,
      tokens,
      topic,
      worker,
    });
    return json(200, summary);
  } catch (e) {
    signingKey = null;
    // Error class only: messages could carry data.
    console.error(
      JSON.stringify({
        fn: "push-dispatch",
        event: "run_failed",
        error: (e as Error)?.name ?? "Error",
      }),
    );
    return fail(500, "dispatch_failed");
  }
});
