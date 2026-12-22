// Integration: the real dispatcher + SupabasePushStore against the ISOLATED
// local stack (project perfecttap-121), with a fake APNs transport. Runs only
// when PUSH_IT_API, PUSH_IT_SERVICE_KEY and PUSH_IT_DB are set (d2-stack run
// script); otherwise every test is ignored. Never contacts Apple.
//
// Covers what one pgTAP session cannot: two dispatchers running concurrently
// (FOR UPDATE SKIP LOCKED + lease) and the service_role RPC wrappers over
// PostgREST, the provider-token cache included.
import { assert, assertEquals, assertFalse } from "@std/assert";
import { createClient } from "@supabase/supabase-js";
import type { ApnsRequest, ApnsResult, ApnsTransport } from "./apns.ts";
import { buildProviderJwt } from "./apns_jwt.ts";
import { runDispatch } from "./dispatcher.ts";
import { type RpcClient, SupabasePushStore } from "./store.ts";
import { CentralTokenSource } from "./token_cache.ts";

const API = Deno.env.get("PUSH_IT_API");
const KEY = Deno.env.get("PUSH_IT_SERVICE_KEY");
const DB = Deno.env.get("PUSH_IT_DB");
const enabled = Boolean(API && KEY && DB);
const TOKEN = "e7".repeat(32);
const RECIPIENT = "d3000000-0000-0000-0000-00000000000a";

async function psql(sql: string): Promise<string> {
  const out = await new Deno.Command("psql", {
    args: [DB!, "-v", "ON_ERROR_STOP=1", "-qtAX", "-c", sql],
    stdout: "piped",
    stderr: "piped",
  }).output();
  if (!out.success) {
    throw new Error(
      "psql failed: " + new TextDecoder().decode(out.stderr).slice(0, 400),
    );
  }
  return new TextDecoder().decode(out.stdout).trim();
}

function store() {
  const c = createClient(API!, KEY!, {
    auth: { persistSession: false, autoRefreshToken: false },
  });
  return new SupabasePushStore(c as unknown as RpcClient);
}

async function signer() {
  const kp = await crypto.subtle.generateKey(
    { name: "ECDSA", namedCurve: "P-256" },
    false,
    ["sign", "verify"],
  );
  return () => buildProviderJwt(kp.privateKey, "TESTKEY001", "TESTTEAM01");
}

class RecordingTransport implements ApnsTransport {
  constructor(
    private readonly seen: string[],
    private readonly reply?: () => ApnsResult,
  ) {}
  async send(req: ApnsRequest): Promise<ApnsResult> {
    this.seen.push(req.headers["apns-collapse-id"] ?? "challenge");
    await new Promise((r) => setTimeout(r, 15)); // overlap the two workers
    return this.reply?.() ??
      {
        status: 200,
        reason: "",
        apnsId: crypto.randomUUID(),
        timestampMs: null,
      };
  }
}

async function seed(n: number, offset: number) {
  await psql(`
    insert into auth.users (id, email, aud, role)
    select ('d3000000-0000-0000-0001-' || lpad(g::text, 12, '0'))::uuid, 'it-sender-' || g || '@push.local', 'authenticated', 'authenticated'
    from generate_series(${offset + 1}, ${offset + n}) g;
    do $$ begin
      for g in ${offset + 1}..${offset + n} loop
        -- Spread over time: the flood guard allows 10 friend-request alerts an hour.
        update private.push_outbox set created_at = created_at - interval '1 hour' where recipient = '${RECIPIENT}';
        insert into public.friend_requests (from_uid, to_uid, from_username)
        values (('d3000000-0000-0000-0001-' || lpad(g::text, 12, '0'))::uuid, '${RECIPIENT}', 'it' || g);
      end loop;
    end $$;`);
}

Deno.test({
  name: "setup: recipient with one active binding, preferences on",
  ignore: !enabled,
  fn: async () => {
    await psql(`
    insert into auth.users (id, email, aud, role) values ('${RECIPIENT}', 'it-recipient@push.local', 'authenticated', 'authenticated');
    insert into private.push_preferences (user_id, friend_requests, duel_invites, invite_accepted, rematch)
    values ('${RECIPIENT}', true, true, true, true);
    insert into private.push_installations (installation_id, secret_hash, created_by)
    values ('d3e00000-0000-0000-0000-000000000001', extensions.digest('it', 'sha256'), '${RECIPIENT}');
    insert into private.push_bindings (binding_id, installation_id, user_id, token, apns_env, state, activated_at)
    values ('d3b00000-0000-0000-0000-000000000001', 'd3e00000-0000-0000-0000-000000000001', '${RECIPIENT}', '${TOKEN}',
            'production', 'active', now());`);
    assertEquals(
      await psql(
        "select state from private.push_bindings where binding_id = 'd3b00000-0000-0000-0000-000000000001'",
      ),
      "active",
    );
  },
});

Deno.test({
  name:
    "R15 over PostgREST: one refresh is stored centrally and reused by another worker",
  ignore: !enabled,
  fn: async () => {
    const s = store();
    const sign = await signer();
    const a = new CentralTokenSource(s, "it-A", sign);
    const jwt = await a.get();
    assert(jwt && jwt.split(".").length === 3);
    let signedByB = 0;
    const b = new CentralTokenSource(s, "it-B", () => {
      signedByB++;
      return sign();
    });
    assertEquals(await b.get(), jwt);
    assertEquals(signedByB, 0);
    assertEquals(
      await psql("select generation from private.apns_provider_token"),
      "1",
    );
  },
});

Deno.test({
  name:
    "two concurrent dispatchers: 40 deliveries, each sent exactly once to the fake APNs (no crash, within lease)",
  ignore: !enabled,
  fn: async () => {
    await seed(40, 0);
    assertEquals(
      await psql(
        `select count(*) from private.push_deliveries d join private.push_outbox o on o.id = d.outbox_id
                           where o.recipient = '${RECIPIENT}' and d.status = 'queued'`,
      ),
      "40",
    );
    const seen: string[] = [];
    const sign = await signer();
    const worker = async (name: string) => {
      const s = store();
      let total = 0;
      for (let i = 0; i < 10; i++) {
        const out = await runDispatch({
          store: s,
          transport: new RecordingTransport(seen),
          tokens: new CentralTokenSource(s, name, sign),
          topic: "com.perfecttap.app",
          worker: name,
          limit: 7,
          log: () => {},
        });
        total += out.sent;
        if (out.claimed === 0) break;
      }
      return total;
    };
    const [x, y] = await Promise.all([worker("it-W1"), worker("it-W2")]);
    assertEquals(x + y, 40);
    assert(x > 0 && y > 0, `both workers took part (${x}/${y})`);
    assertEquals(new Set(seen).size, 40);
    assertEquals(seen.length, 40, "no delivery was sent twice");
    assertEquals(
      await psql(
        `select count(*) from private.push_deliveries where status = 'sent' and lease_gen = 1 and attempts = 1`,
      ),
      "40",
    );
  },
});

Deno.test({
  name:
    "stale worker: its completion after a re-claim changes nothing (fence), binding untouched",
  ignore: !enabled,
  fn: async () => {
    await seed(1, 40);
    const s = store();
    const [a] = await s.claim("it-stale", 5);
    assert(a);
    await psql(
      `update private.push_deliveries set lease_until = now() - interval '1 second' where id = ${a.id}`,
    );
    const seen: string[] = [];
    const out = await runDispatch({
      store: s,
      transport: new RecordingTransport(seen),
      tokens: new CentralTokenSource(s, "it-fresh", await signer()),
      topic: "com.perfecttap.app",
      worker: "it-fresh",
      log: () => {},
    });
    assertEquals(out.sent, 1);
    const late = await s.complete(
      a.id,
      a.lease_gen,
      400,
      "BadDeviceToken",
      null,
      null,
    );
    assertFalse(late.applied);
    assertEquals(
      await psql(
        `select status || ':' || lease_gen from private.push_deliveries where id = ${a.id}`,
      ),
      "sent:2",
    );
    assertEquals(
      await psql(
        "select state from private.push_bindings where binding_id = 'd3b00000-0000-0000-0000-000000000001'",
      ),
      "active",
    );
  },
});

Deno.test({
  name:
    "R14: provider error → failed_retry, central breaker open, binding NOT revoked, nothing claimable",
  ignore: !enabled,
  fn: async () => {
    await seed(2, 41);
    const s = store();
    const seen: string[] = [];
    const out = await runDispatch({
      store: s,
      transport: new RecordingTransport(
        seen,
        () => ({
          status: 400,
          reason: "BadTopic",
          apnsId: null,
          timestampMs: null,
        }),
      ),
      tokens: new CentralTokenSource(s, "it-prov", await signer()),
      topic: "com.perfecttap.app",
      worker: "it-prov",
      log: () => {},
    });
    assert(out.breakerTripped);
    assertEquals([out.retry, out.released, seen.length], [1, 1, 1]);
    assert(await s.breakerOpen());
    assertEquals((await s.claim("it-other", 10)).length, 0);
    assertEquals(
      await psql(
        "select state from private.push_bindings where binding_id = 'd3b00000-0000-0000-0000-000000000001'",
      ),
      "active",
    );
    assertEquals(
      await psql(
        `select count(*) from private.push_deliveries where status = 'failed_retry' and last_reason like 'provider:%'`,
      ),
      "1",
    );
    await psql(
      "update private.push_dispatch_state set breaker_open_until = null",
    );
  },
});

Deno.test({
  name:
    "F-D2-5 over PostgREST: InvalidProviderToken → cache invalidated by generation, attempt not counted, no re-sign within 20 min",
  ignore: !enabled,
  fn: async () => {
    await psql(
      `update private.push_deliveries set status = 'skipped' where status in ('queued', 'failed_retry', 'claimed');
              update private.apns_provider_token set jwt = null, issued_at = null, refreshing_by = null, refresh_until = null;`,
    );
    await seed(2, 43);
    const s = store();
    const seen: string[] = [];
    const out = await runDispatch({
      store: s,
      transport: new RecordingTransport(
        seen,
        () => ({
          status: 403,
          reason: "InvalidProviderToken",
          apnsId: null,
          timestampMs: null,
        }),
      ),
      tokens: new CentralTokenSource(s, "it-tok", await signer()),
      topic: "com.perfecttap.app",
      worker: "it-tok",
      log: () => {},
    });
    assert(out.breakerTripped);
    assert(out.tokenInvalidated);
    assertEquals([out.retry, out.final, out.released, seen.length], [
      0,
      0,
      2,
      1,
    ]);
    assertEquals(
      await psql(
        "select (jwt is null)::text || ':' || (issued_at is not null)::text from private.apns_provider_token",
      ),
      "true:true",
    );
    assertEquals(
      await psql(
        `select count(*) from private.push_deliveries where status in ('queued', 'failed_retry') and attempts = 0
                            and outbox_id in (select id from private.push_outbox where created_at > now() - interval '1 minute')`,
      ),
      "2",
    );
    await psql(
      "update private.push_dispatch_state set breaker_open_until = null",
    );
    const again = await runDispatch({
      store: s,
      transport: new RecordingTransport(seen),
      tokens: new CentralTokenSource(s, "it-tok2", await signer()),
      topic: "com.perfecttap.app",
      worker: "it-tok2",
      log: () => {},
    });
    assert(
      again.noToken,
      "the 20-min APNs token-update floor: wait, nothing claimed",
    );
    assertEquals(seen.length, 1);
    // The breaker-released row waits for the breaker's open_until; time passes.
    await psql(
      `update private.apns_provider_token set issued_at = now() - interval '21 minutes';
              update private.push_dispatch_state set breaker_open_until = null;
              update private.push_deliveries set next_attempt_at = now() where status in ('queued', 'failed_retry');`,
    );
    const third = await runDispatch({
      store: s,
      transport: new RecordingTransport(seen),
      tokens: new CentralTokenSource(s, "it-tok3", await signer()),
      topic: "com.perfecttap.app",
      worker: "it-tok3",
      log: () => {},
    });
    assertEquals(
      third.sent,
      2,
      "after the floor a fresh JWT is signed and the released deliveries go out",
    );
  },
});

Deno.test({
  name: "R18 over PostgREST: anon/publishable key cannot call dispatcher RPCs",
  ignore: !enabled,
  fn: async () => {
    const pub = Deno.env.get("PUSH_IT_ANON_KEY");
    if (!pub) return;
    const c = createClient(API!, pub, {
      auth: { persistSession: false, autoRefreshToken: false },
    });
    const { error } = await c.rpc("apns_token_acquire", { p_worker: "x" });
    assert(error, "denied");
    const r2 = await c.rpc("push_claim_deliveries", {
      p_worker: "x",
      p_limit: 1,
    });
    assert(r2.error, "denied");
  },
});
