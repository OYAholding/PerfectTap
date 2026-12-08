// 1.2.1 avatar ownership (20261210100000) through the real PostgREST + Auth stack.
// LOCAL stack only. Standalone (no Edge Functions needed):
//   SB_URL=http://127.0.0.1:<api> SB_PUBLISHABLE_KEY=<key> SB_DB_URL=postgresql://postgres:postgres@127.0.0.1:<db>/postgres \
//     deno test -A --config supabase/tests/integration/deno.json supabase/tests/integration/avatar_ownership.test.ts
// Covers addendum §1.3: a real `select avatar` as anon and as authenticated is
// refused, and the 1.2.0 leaderboard decoder still decodes v1 (non-empty, exact values).
import { createClient, type SupabaseClient } from "npm:@supabase/supabase-js@2.118.0";
import { assert, assertEquals } from "jsr:@std/assert@1.0.13";

const URL = Deno.env.get("SB_URL") ?? "http://127.0.0.1:55621";
const KEY = Deno.env.get("SB_PUBLISHABLE_KEY")!;
const DB_URL = Deno.env.get("SB_DB_URL") ?? "postgresql://postgres:postgres@127.0.0.1:55622/postgres";
if (!/127\.0\.0\.1|localhost/.test(URL) || !/127\.0\.0\.1|localhost/.test(DB_URL)) {
  throw new Error("integration tests are local-only");
}
const opts = { sanitizeOps: false, sanitizeResources: false };

function psql(sql: string): string {
  const out = new Deno.Command("psql", { args: [DB_URL, "-v", "ON_ERROR_STOP=1", "-tAc", sql] }).outputSync();
  if (!out.success) throw new Error(new TextDecoder().decode(out.stderr));
  return new TextDecoder().decode(out.stdout).trim();
}
function client(): SupabaseClient {
  return createClient(URL, KEY, { auth: { persistSession: false, autoRefreshToken: false } });
}
const rid = () => crypto.randomUUID().replaceAll("-", "").slice(0, 8);
async function player(name: string) {
  const c = client();
  const { data, error } = await c.auth.signInAnonymously();
  if (error) throw error;
  const r = await c.rpc("save_profile", { p: { username: name } });
  if (r.error) throw r.error;
  return { c, id: data.user!.id };
}

// Exactly what 1.2.0 does (SupabaseService.swift loadLeaderboard): decode
// [{username: String, score: Int}] or fall back to [] silently. Strict here.
function decode120Leaderboard(json: unknown): { username: string; score: number }[] {
  assert(Array.isArray(json), "v1 payload is an array");
  return json.map((row: Record<string, unknown>) => {
    assert(typeof row.username === "string", "username is a String");
    assert(typeof row.score === "number" && Number.isInteger(row.score), "score is an Int");
    return { username: row.username as string, score: row.score as number };
  });
}

Deno.test({ name: "PostgREST: profiles.avatar is not readable by anon", ...opts, fn: async () => {
  const res = await fetch(`${URL}/rest/v1/profiles?select=avatar&limit=1`, {
    headers: { apikey: KEY, Authorization: `Bearer ${KEY}` },
  });
  const body = await res.json();
  assert(res.status === 401 || res.status === 403, `anon select avatar refused (got ${res.status} ${JSON.stringify(body)})`);
  assertEquals(body.code, "42501");
}});

Deno.test({ name: "PostgREST: profiles.avatar is not readable by authenticated", ...opts, fn: async () => {
  const p = await player("avq" + rid());
  const r = await p.c.from("profiles").select("avatar").limit(1);
  assert(r.error, "authenticated select avatar refused");
  assertEquals(r.error.code, "42501");
  const star = await p.c.from("profiles").select("*").limit(1);
  assert(star.error, "select=* (includes avatar) refused");
  const ok = await p.c.from("profiles").select("id,username,level").eq("id", p.id);
  assertEquals(ok.error, null, "other public columns stay readable");
  assertEquals(ok.data?.length, 1);
}});

Deno.test({ name: "unentitled avatar never reaches another player; 1.2.0 leaderboard decoder unchanged", ...opts, fn: async () => {
  const mode = "tiny_window";
  const attacker = await player("ava" + rid());
  const viewer = await player("avv" + rid());

  // Direct API manipulation. A local stack starts in `legacy` runtime, where a
  // legacy_priced id is allowed by design; a group-B (ledger_only, inactive) id
  // is refused in every runtime mode. Authoritative-mode cases: pgTAP
  // avatar_ownership.test.sql.
  const s = await attacker.c.rpc("save_profile", {
    p: { username: (await attacker.c.rpc("get_my_profile")).data.username, avatar: "avatar_ghost", equipped_avatar: "avatar_ghost" },
  });
  assertEquals(s.error, null);
  assertEquals(psql(`select avatar from public.profiles where id = '${attacker.id}'`), "avatar_default");

  // Pre-deploy exposure: stored value planted with the guard off, no new save.
  psql(`alter table public.profiles disable trigger profiles_avatar_guard;
        update public.profiles set avatar = 'avatar_knight',
               public_data = public_data || '{"equipped_avatar":"avatar_knight"}'::jsonb where id = '${attacker.id}';
        alter table public.profiles enable trigger profiles_avatar_guard;`);
  const uname = psql(`select username from public.profiles where id = '${attacker.id}'`);
  psql(`insert into public.leaderboard_scores (mode, user_id, username, score, max_combo, session_id)
        values ('${mode}', '${attacker.id}', '${uname}', 4242, 3, gen_random_uuid())
        on conflict (mode, user_id) do update set score = 4242`);

  const prof = await viewer.c.rpc("get_player_profiles", { p_ids: [attacker.id] });
  assertEquals(prof.error, null);
  assertEquals(prof.data[0].avatar, "avatar_default");
  assertEquals(prof.data[0].equipped_avatar, "avatar_default");

  // v1 with the exact 1.2.0 decoder: non-empty, exact values, exact keys.
  const v1 = await viewer.c.rpc("get_leaderboard", { p_mode: mode, p_limit: 20 });
  assertEquals(v1.error, null);
  const rows = decode120Leaderboard(v1.data);
  assert(rows.length > 0, "1.2.0 decode is non-empty");
  assertEquals(rows.find((r) => r.username === uname), { username: uname, score: 4242 });
  for (const raw of v1.data as Record<string, unknown>[]) {
    assertEquals(Object.keys(raw).sort(), ["score", "username", "verified"], "v1 row keys unchanged");
    assertEquals(raw.verified, true);
  }

  // v2: same rows plus the effective avatar.
  const v2 = await viewer.c.rpc("get_leaderboard_v2", { p_mode: mode, p_limit: 20 });
  assertEquals(v2.error, null);
  const mine = (v2.data as Record<string, unknown>[]).find((r) => r.username === uname);
  assertEquals(mine, { username: uname, score: 4242, verified: true, avatar: "avatar_default" });

  // anon cannot call either board.
  const anon = await client().rpc("get_leaderboard_v2", { p_mode: mode, p_limit: 20 });
  assert(anon.error, "anon cannot call get_leaderboard_v2");

  // Print the raw v1 payload for the Swift decoder check (decoder_compat_1_2_0.swift).
  await Deno.writeTextFile(Deno.env.get("V1_LEADERBOARD_OUT") ?? "/dev/null", JSON.stringify(v1.data));
}});
