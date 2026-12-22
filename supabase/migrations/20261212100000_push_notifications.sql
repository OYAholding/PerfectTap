-- ============================================================================
-- PerfectTap 1.2.1 — APNs push notifications (D2). LOCAL ONLY.
--
-- Deployment, pg_net wake-up, pg_cron schedule, the APNs key and the Supabase
-- function secrets are owner gate O7 / V3 §11.8. Nothing here schedules a job
-- or calls the network: the dispatcher (supabase/functions/push-dispatch) is
-- woken by private.push_wake(), which locally only emits pg_notify.
--
-- Design: docs/push/PUSH_1.2.1.md. Implements D0 report §10 (35789ba) in place
-- of addendum §1.2 steps 1–5 (orchestrator decision, ledger 2026-12-09):
--   * every new (installation, token) pair starts `pending`; alerts go to
--     `active` bindings only, re-checked at send time (R3);
--   * a binding becomes active only through a silent-push nonce (proof of
--     possession, PoP) reported by the installation that holds the token; the
--     proof accrues to the REPORTER, so an attacker's claim verifies the victim
--     (R4, R5); no contested suspension, no promotion on expiry (R8);
--   * account switch on the same device without a new challenge only while
--     this installation holds the current, unsuperseded proof of this exact
--     token (R7);
--   * delivery: lease_gen fencing, attempts < 3 on both claim branches, fenced
--     completion that revokes by binding_id in the SAME statement, 410
--     timestamp rule, provider errors never revoke (R11–R14);
--   * the provider JWT is a bearer credential cached centrally (R15).
-- Addendum §1.1 (offline logout, binding_id unregister, 30-day eligibility,
-- per-binding lock_screen_names default false) and V3 §11 are preserved.
--
-- Privileges (R18): every table lives in `private`, has RLS on and no policy,
-- and is revoked from PUBLIC, anon, authenticated and service_role. Bodies are
-- SECURITY DEFINER with search_path = ''. Client RPCs: SECURITY INVOKER
-- wrappers in public → private bodies, EXECUTE for authenticated only.
-- Dispatcher RPCs: same shape, EXECUTE for service_role only.
-- Never logged / returned: installation secrets (only once, to their own
-- installation, at creation), challenge nonces (only to the dispatcher, for
-- the one send), the provider JWT (only to the dispatcher). Tokens appear in
-- logs as a 12-hex SHA-256 prefix only.
--
-- QA hardening (F_QA_W3 F-D2-3..6), edited in place because this migration was
-- never shared or deployed (local stacks are reset): challenges are per
-- (token, apns_env) and die with their delivery; the per-installation confirm
-- limiter counts verified installations only; provider-token errors invalidate
-- the cached JWT (generation-fenced) and do not consume a delivery attempt;
-- plaintext nonces are cleared on every terminal path, enforced by a trigger
-- and a CHECK.
-- ============================================================================
-- Never queue players behind a long transaction (see 20261210100000).
set local lock_timeout = '5s';

-- ---------------------------------------------------------------------------
-- A. Tables
-- ---------------------------------------------------------------------------
create table private.push_installations (
  installation_id uuid primary key default gen_random_uuid(),   -- server-generated (R1)
  secret_hash     bytea not null check (octet_length(secret_hash) = 32),
  created_by      uuid references auth.users(id) on delete set null,
  created_at      timestamptz not null default now(),
  last_seen_at    timestamptz not null default now()
);
create index push_installations_created_by_idx on private.push_installations (created_by, created_at);

create table private.push_bindings (
  binding_id        uuid primary key default gen_random_uuid(),
  installation_id   uuid not null references private.push_installations(installation_id) on delete cascade,
  user_id           uuid not null references auth.users(id) on delete cascade,
  token             text not null check (token ~ '^[0-9a-f]{64,200}$' and char_length(token) % 2 = 0),
  apns_env          text not null check (apns_env in ('development', 'production')),
  state             text not null default 'pending' check (state in ('pending', 'active', 'revoked')),
  revoke_reason     text,
  lock_screen_names boolean not null default false,
  created_at        timestamptz not null default now(),
  activated_at      timestamptz,
  last_seen_at      timestamptz not null default now(),
  revoked_at        timestamptz,
  check ((state = 'revoked') = (revoked_at is not null)),
  check (state <> 'active' or activated_at is not null)
);
-- R1: one active owner per token, one active and one pending binding per installation.
create unique index push_bindings_active_token_key on private.push_bindings (token) where state = 'active';
create unique index push_bindings_active_installation_key on private.push_bindings (installation_id) where state = 'active';
create unique index push_bindings_pending_installation_key on private.push_bindings (installation_id) where state = 'pending';
create index push_bindings_user_idx on private.push_bindings (user_id, state);
create index push_bindings_token_idx on private.push_bindings (token, state);
create index push_bindings_revoked_idx on private.push_bindings (revoked_at) where state = 'revoked';

-- Current proof of possession per token: the installation that last echoed a
-- challenge nonce for it (R7). Activation only ever happens on this
-- installation, so an active binding's installation is always the prover.
create table private.push_token_proofs (
  token           text primary key,
  installation_id uuid not null references private.push_installations(installation_id) on delete cascade,
  proven_at       timestamptz not null default now()
);

create table private.push_challenges (
  challenge_id              uuid primary key default gen_random_uuid(),
  token                     text not null,
  -- F-D2-3: the challenge is addressed to one APNs environment; a claim in the
  -- other environment gets its own challenge (never a reused one it cannot get).
  apns_env                  text not null default 'production' check (apns_env in ('development', 'production')),
  nonce_hash                bytea not null check (octet_length(nonce_hash) = 32),
  -- R4: plaintext held for the dispatcher's single send only; cleared after
  -- the send or at expiry. Never readable by a client role, never logged.
  nonce_plain               text check (nonce_plain is null or nonce_plain ~ '^[0-9a-f]{32}$'),
  triggered_by_installation uuid references private.push_installations(installation_id) on delete set null,
  triggered_by_user         uuid references auth.users(id) on delete set null,
  created_at                timestamptz not null default now(),
  expires_at                timestamptz not null,
  consumed_at               timestamptz,
  consumed_by_installation  uuid,
  invalidated_at            timestamptz,
  invalidated_reason        text,
  failed_attempts           int not null default 0,
  -- R4 / F-D2-6: a consumed or invalidated challenge never keeps its plaintext
  -- (push_challenge_scrub_nonce clears it first; this is the backstop).
  constraint push_challenges_terminal_no_plain
    check (nonce_plain is null or (consumed_at is null and invalidated_at is null))
);
-- R9: one in-flight challenge per (token, environment) (expired and dead ones
-- are invalidated first).
create unique index push_challenges_live_token_key on private.push_challenges (token, apns_env)
  where consumed_at is null and invalidated_at is null;
create index push_challenges_plain_expiry_idx on private.push_challenges (expires_at) where nonce_plain is not null;
create index push_challenges_token_created_idx on private.push_challenges (token, created_at);
create index push_challenges_installation_idx on private.push_challenges (triggered_by_installation, token, created_at);
create index push_challenges_user_idx on private.push_challenges (triggered_by_user, created_at);

create table private.push_preferences (
  user_id         uuid primary key references auth.users(id) on delete cascade,
  friend_requests boolean not null default false,
  duel_invites    boolean not null default false,
  invite_accepted boolean not null default false,
  rematch         boolean not null default false,
  updated_at      timestamptz not null default now()
);

create table private.push_outbox (
  id          bigint generated always as identity primary key,
  kind        text not null check (kind in ('invite', 'rematch', 'invite_accepted', 'friend_request')),
  source_id   uuid not null,
  recipient   uuid not null references auth.users(id) on delete cascade,
  sender      uuid references auth.users(id) on delete set null,
  created_at  timestamptz not null default now(),
  expires_at  timestamptz not null,
  unique (kind, source_id, recipient)
);
create index push_outbox_created_idx on private.push_outbox (created_at);
create index push_outbox_recipient_idx on private.push_outbox (recipient, kind, created_at);

create table private.push_deliveries (
  id              bigint generated always as identity primary key,
  purpose         text not null check (purpose in ('alert', 'challenge')),
  outbox_id       bigint references private.push_outbox(id) on delete cascade,
  challenge_id    uuid references private.push_challenges(challenge_id) on delete cascade,
  binding_id      uuid not null references private.push_bindings(binding_id) on delete cascade,
  status          text not null default 'queued'
                  check (status in ('queued', 'claimed', 'sent', 'failed_retry', 'failed_final', 'skipped')),
  attempts        int not null default 0 check (attempts >= 0),
  lease_gen       bigint not null default 0,
  next_attempt_at timestamptz not null default now(),
  claimed_by      text,
  lease_until     timestamptz,
  apns_id         text,
  last_reason     text,
  created_at      timestamptz not null default now(),
  updated_at      timestamptz not null default now(),
  check ((purpose = 'alert' and outbox_id is not null and challenge_id is null)
      or (purpose = 'challenge' and challenge_id is not null and outbox_id is null)),
  unique (outbox_id, binding_id),
  unique (challenge_id, binding_id)
);
create index push_deliveries_ready_idx on private.push_deliveries (next_attempt_at, id)
  where status in ('queued', 'failed_retry');
create index push_deliveries_claimed_idx on private.push_deliveries (lease_until, id) where status = 'claimed';
create index push_deliveries_binding_idx on private.push_deliveries (binding_id);
create index push_deliveries_created_idx on private.push_deliveries (created_at);

-- R15: the provider JWT is a bearer credential. One row. Only the dispatcher
-- (service_role, through the wrappers below) ever reads it.
create table private.apns_provider_token (
  id              int primary key default 1 check (id = 1),
  jwt             text,
  issued_at       timestamptz,
  generation      bigint not null default 0,
  refreshing_by   text,
  refresh_until   timestamptz
);
insert into private.apns_provider_token (id) values (1);

-- Central circuit breaker (isolates are short-lived, so state is in SQL).
create table private.push_dispatch_state (
  id                 int primary key default 1 check (id = 1),
  breaker_open_until timestamptz,
  breaker_reason     text,
  breaker_trips      bigint not null default 0
);
insert into private.push_dispatch_state (id) values (1);

-- Claim / challenge / ownership history (owner list: push_binding_claims).
-- Token hash prefix only (R6, R17). Retained 180 days.
create table private.push_binding_claims (
  id                bigint generated always as identity primary key,
  token_hash_prefix text,
  installation_id   uuid,
  user_id           uuid,
  binding_id        uuid,
  event             text not null,
  created_at        timestamptz not null default now()
);
create index push_binding_claims_created_idx on private.push_binding_claims (created_at);
create index push_binding_claims_event_idx on private.push_binding_claims (event, created_at);

-- Keyed fixed-window limiter for keys that are not a user (installations).
create table private.push_rate_limits (
  key          text primary key,
  window_start timestamptz not null,
  hits         int not null
);

do $priv$
declare t text;
begin
  foreach t in array array['push_installations', 'push_bindings', 'push_token_proofs', 'push_challenges',
                           'push_preferences', 'push_outbox', 'push_deliveries', 'apns_provider_token',
                           'push_dispatch_state', 'push_binding_claims', 'push_rate_limits'] loop
    execute format('alter table private.%I enable row level security', t);
    execute format('revoke all on table private.%I from public, anon, authenticated, service_role', t);
  end loop;
  revoke all on sequence private.push_outbox_id_seq, private.push_deliveries_id_seq,
                         private.push_binding_claims_id_seq from public, anon, authenticated, service_role;
end $priv$;

-- ---------------------------------------------------------------------------
-- B. Constants and helpers (all internal: no grant to any role)
-- ---------------------------------------------------------------------------
create or replace function private.push_max_attempts() returns int language sql immutable set search_path = '' as 'select 3';
create or replace function private.push_lease() returns interval language sql immutable set search_path = '' as $$ select interval '60 seconds' $$;
create or replace function private.push_eligible_window() returns interval language sql immutable set search_path = '' as $$ select interval '30 days' $$;
create or replace function private.push_challenge_ttl() returns interval language sql immutable set search_path = '' as $$ select interval '10 minutes' $$;
create or replace function private.push_retention() returns interval language sql immutable set search_path = '' as $$ select interval '180 days' $$;

create or replace function private.push_token_hash_prefix(p_token text)
returns text language sql immutable set search_path = '' as $$
  select left(encode(extensions.digest(coalesce(p_token, ''), 'sha256'), 'hex'), 12)
$$;

-- Constant-time comparison of two equal-length digests.
create or replace function private.push_ct_equal(a bytea, b bytea)
returns boolean language plpgsql immutable set search_path = '' as $$
declare acc int := 0; i int;
begin
  if a is null or b is null or octet_length(a) <> octet_length(b) then return false; end if;
  for i in 0 .. octet_length(a) - 1 loop
    acc := acc | (get_byte(a, i) # get_byte(b, i));
  end loop;
  return acc = 0;
end $$;

create or replace function private.push_log(p_token text, p_installation uuid, p_user uuid, p_binding uuid, p_event text)
returns void language sql set search_path = '' as $$
  insert into private.push_binding_claims (token_hash_prefix, installation_id, user_id, binding_id, event)
  values (case when p_token is null then null else private.push_token_hash_prefix(p_token) end,
          p_installation, p_user, p_binding, p_event)
$$;

-- Keyed limiter. Raises rate_limited when over (the raise rolls the hit back,
-- the window stays saturated from earlier committed hits).
create or replace function private.push_check_rate(p_key text, p_max int, p_window interval)
returns void language plpgsql set search_path = '' as $$
declare r private.push_rate_limits;
begin
  insert into private.push_rate_limits as rl (key, window_start, hits) values (p_key, now(), 1)
  on conflict (key) do update
    set hits         = case when rl.window_start > now() - p_window then rl.hits + 1 else 1 end,
        window_start = case when rl.window_start > now() - p_window then rl.window_start else now() end
  returning * into r;
  if r.hits > p_max then perform private.fail('rate_limited'); end if;
end $$;

-- Returns the installation when id + secret match, else null (never raises,
-- never echoes the secret). A malformed secret is treated as no secret (R2).
create or replace function private.push_verify_installation(p_installation_id uuid, p_secret text)
returns uuid language plpgsql set search_path = '' as $$
declare v_hash bytea;
begin
  if p_installation_id is null or p_secret is null or p_secret !~ '^[0-9a-f]{64}$' then return null; end if;
  select secret_hash into v_hash from private.push_installations where installation_id = p_installation_id for update;
  if v_hash is null then return null; end if;
  if not private.push_ct_equal(v_hash, extensions.digest(decode(p_secret, 'hex'), 'sha256')) then return null; end if;
  return p_installation_id;
end $$;

-- Serializes every ownership change of one token (register, confirm).
create or replace function private.push_lock_token(p_token text)
returns void language sql set search_path = '' as $$
  select pg_advisory_xact_lock(hashtextextended('perfecttap.push_token:' || p_token, 0))
$$;

-- Wake the dispatcher. LOCAL: pg_notify only. O7 replaces this body with a
-- pg_net call (V3 §11.4); pg_net is NOT enabled by this migration.
create or replace function private.push_wake()
returns void language sql set search_path = '' as $$
  select pg_notify('perfecttap_push', 'wake')
$$;

create or replace function private.push_kind_category(p_kind text)
returns text language sql immutable set search_path = '' as $$
  select case p_kind when 'invite' then 'duel_invites' when 'rematch' then 'rematch'
                     when 'invite_accepted' then 'invite_accepted' when 'friend_request' then 'friend_requests' end
$$;

create or replace function private.push_category_enabled(p_user uuid, p_kind text)
returns boolean language sql stable set search_path = '' as $$
  select coalesce((select case p_kind when 'invite' then p.duel_invites when 'rematch' then p.rematch
                                       when 'invite_accepted' then p.invite_accepted
                                       when 'friend_request' then p.friend_requests else false end
                   from private.push_preferences p where p.user_id = p_user), false)
$$;

-- Same environment, fail closed (an unassigned side is never "same").
create or replace function private.push_same_env(a uuid, b uuid)
returns boolean language sql stable set search_path = '' as $$
  select exists (select 1 from private.account_environment x join private.account_environment y on y.user_id = b
                 where x.user_id = a and x.environment = y.environment)
$$;

-- Binding eligible for an alert (R8, addendum §1.1): active, owned by the
-- recipient, re-registered within 30 days on the database clock.
create or replace function private.push_binding_eligible(p_binding uuid, p_recipient uuid)
returns boolean language sql stable set search_path = '' as $$
  select exists (select 1 from private.push_bindings b
                 where b.binding_id = p_binding and b.user_id = p_recipient and b.state = 'active'
                   and b.last_seen_at >= now() - private.push_eligible_window())
$$;

-- R10: at most 5 active bindings per user; the least recently seen goes.
create or replace function private.push_enforce_device_cap(p_user uuid, p_keep uuid)
returns void language plpgsql set search_path = '' as $$
declare r record;
begin
  for r in select binding_id, token, installation_id from private.push_bindings
            where user_id = p_user and state = 'active' and binding_id <> p_keep
            order by last_seen_at desc, created_at desc offset 4 loop
    update private.push_bindings set state = 'revoked', revoked_at = now(), revoke_reason = 'device_limit'
     where binding_id = r.binding_id and state = 'active';
    perform private.push_log(r.token, r.installation_id, p_user, r.binding_id, 'revoked_device_limit');
  end loop;
end $$;

-- R9: issue (or reuse) the one in-flight challenge for (token, environment),
-- within the per-token, per-(installation, token) and per-user 24 h budgets.
-- A challenge is reused only while it can still reach the device: unexpired,
-- unconsumed, not invalidated, and its delivery not ended without a send
-- (F-D2-3; push_on_challenge_delivery_end normally invalidates it already).
-- Returns 'issued' | 'reused' | 'throttled'. Caller holds the token lock.
create or replace function private.push_issue_challenge(
  p_token text, p_apns_env text, p_installation uuid, p_user uuid, p_binding uuid)
returns text language plpgsql set search_path = '' as $$
declare v_nonce text; v_id uuid;
begin
  update private.push_challenges
     set invalidated_at = now(), invalidated_reason = 'expired', nonce_plain = null
   where token = p_token and consumed_at is null and invalidated_at is null and expires_at <= now();
  update private.push_challenges ch
     set invalidated_at = now(), invalidated_reason = 'delivery_failed', nonce_plain = null
   where ch.token = p_token and ch.consumed_at is null and ch.invalidated_at is null
     and not exists (select 1 from private.push_deliveries d
                      where d.challenge_id = ch.challenge_id
                        and d.status in ('queued', 'claimed', 'failed_retry', 'sent'));
  if exists (select 1 from private.push_challenges
              where token = p_token and apns_env = p_apns_env and consumed_at is null and invalidated_at is null) then
    perform private.push_log(p_token, p_installation, p_user, p_binding, 'challenge_reused');
    return 'reused';
  end if;
  if (select count(*) from private.push_challenges
       where token = p_token and created_at > now() - interval '24 hours') >= 12
     or (select count(*) from private.push_challenges
          where triggered_by_installation = p_installation and token = p_token
            and created_at > now() - interval '24 hours') >= 3
     or (select count(*) from private.push_challenges
          where triggered_by_user = p_user and created_at > now() - interval '24 hours') >= 10 then
    perform private.push_log(p_token, p_installation, p_user, p_binding, 'challenge_throttled');
    return 'throttled';
  end if;
  v_nonce := encode(extensions.gen_random_bytes(16), 'hex');   -- 128-bit nonce (R4)
  insert into private.push_challenges (token, apns_env, nonce_hash, nonce_plain, triggered_by_installation,
                                       triggered_by_user, expires_at)
  values (p_token, p_apns_env, extensions.digest(decode(v_nonce, 'hex'), 'sha256'), v_nonce, p_installation, p_user,
          now() + private.push_challenge_ttl())
  returning challenge_id into v_id;
  insert into private.push_deliveries (purpose, challenge_id, binding_id) values ('challenge', v_id, p_binding);
  perform private.push_log(p_token, p_installation, p_user, p_binding, 'challenge_issued');
  perform private.push_wake();
  return 'issued';
end $$;

-- R4 / F-D2-6: whatever path consumes or invalidates a challenge, its
-- plaintext nonce goes in the same row update.
create or replace function private.push_challenge_scrub_nonce()
returns trigger language plpgsql set search_path = '' as $$
begin
  if new.consumed_at is not null or new.invalidated_at is not null then
    new.nonce_plain := null;
  end if;
  return new;
end $$;
create trigger push_challenges_scrub_nonce before insert or update on private.push_challenges
  for each row execute function private.push_challenge_scrub_nonce();

-- F-D2-3 / F-D2-6: a challenge delivery that reached a terminal state ends the
-- plaintext; one that ended WITHOUT a send (failed_final, skipped: wrong
-- environment, bad token, retries exhausted, finalizer) also kills the
-- challenge, so the next claim gets a fresh one instead of a dead reuse.
-- Covers complete, skip and finalize (every status writer).
create or replace function private.push_on_challenge_delivery_end()
returns trigger language plpgsql set search_path = '' as $$
begin
  if new.purpose <> 'challenge' or new.status is not distinct from old.status then return null; end if;
  if new.status = 'sent' then
    update private.push_challenges set nonce_plain = null
     where challenge_id = new.challenge_id and nonce_plain is not null;
  elsif new.status in ('failed_final', 'skipped') then
    update private.push_challenges
       set invalidated_at = now(), invalidated_reason = 'delivery_failed', nonce_plain = null
     where challenge_id = new.challenge_id and consumed_at is null and invalidated_at is null;
  end if;
  return null;
end $$;
create trigger push_deliveries_challenge_end after update of status on private.push_deliveries
  for each row execute function private.push_on_challenge_delivery_end();

-- ---------------------------------------------------------------------------
-- C. Client RPCs
-- ---------------------------------------------------------------------------

-- register_push_device: called at launch and on token change, only after the
-- player opted in. Returns {binding_id, state} plus, ONLY when a new
-- installation was created, {installation_id, installation_secret} (once).
create or replace function private.register_push_device(
  p_token text, p_apns_env text, p_installation_id uuid default null, p_secret text default null)
returns jsonb language plpgsql volatile security definer set search_path = '' as $$
declare
  uid uuid := private.require_uid();
  v_token text := lower(coalesce(p_token, ''));
  v_inst uuid;
  v_secret text;
  v_new boolean := false;
  b private.push_bindings;
  v_prover uuid;
  v_id uuid;
begin
  perform private.check_rate(uid, 'push_register', 10, interval '1 hour');   -- R10
  if v_token !~ '^[0-9a-f]{64,200}$' or char_length(v_token) % 2 <> 0 then perform private.fail('invalid_push_token'); end if;
  if p_apns_env is null or p_apns_env not in ('development', 'production') then perform private.fail('invalid_apns_env'); end if;
  perform private.env_of(uid);   -- fail closed: account without an environment

  -- R2: an installation id without its secret is never trusted.
  v_inst := private.push_verify_installation(p_installation_id, p_secret);
  if v_inst is null then
    if (select count(*) from private.push_installations
         where created_by = uid and created_at > now() - interval '1 hour') >= 3 then
      perform private.fail('rate_limited');
    end if;
    v_secret := encode(extensions.gen_random_bytes(32), 'hex');   -- 256-bit
    insert into private.push_installations (secret_hash, created_by)
    values (extensions.digest(decode(v_secret, 'hex'), 'sha256'), uid)
    returning installation_id into v_inst;
    v_new := true;
  else
    update private.push_installations set last_seen_at = now() where installation_id = v_inst;
  end if;

  perform private.push_lock_token(v_token);

  -- (1) Same installation, same verified token, same user: refresh (R8: this
  --     is what keeps a binding eligible; a dormant one becomes eligible again).
  select * into b from private.push_bindings
   where installation_id = v_inst and token = v_token and user_id = uid and state = 'active' for update;
  if found then
    update private.push_bindings set last_seen_at = now(), apns_env = p_apns_env where binding_id = b.binding_id;
    return jsonb_strip_nulls(jsonb_build_object(
      'binding_id', b.binding_id, 'state', 'active',
      'installation_id', case when v_new then v_inst end, 'installation_secret', v_secret));
  end if;

  -- (2) R7: account switch / re-login on the same device without a new
  --     challenge only while THIS installation holds the current proof of
  --     THIS token (a later proof by another installation supersedes it).
  select installation_id into v_prover from private.push_token_proofs where token = v_token for update;
  if v_prover = v_inst
     and not exists (select 1 from private.push_bindings
                      where token = v_token and state = 'active' and installation_id <> v_inst) then
    for b in select * from private.push_bindings
              where installation_id = v_inst and state in ('active', 'pending') for update loop
      update private.push_bindings
         set state = 'revoked', revoked_at = now(),
             revoke_reason = case when b.state = 'pending' then 'pending_replaced'
                                  when b.user_id <> uid then 'reassigned' else 'rotated' end
       where binding_id = b.binding_id;
      perform private.push_log(b.token, v_inst, b.user_id, b.binding_id,
                               case when b.state = 'pending' then 'pending_replaced'
                                    when b.user_id <> uid then 'reassigned' else 'rotated' end);
    end loop;
    insert into private.push_bindings (installation_id, user_id, token, apns_env, state, activated_at)
    values (v_inst, uid, v_token, p_apns_env, 'active', now())
    returning binding_id into v_id;
    perform private.push_log(v_token, v_inst, uid, v_id, 'activated_by_installation_proof');
    perform private.push_enforce_device_cap(uid, v_id);
    return jsonb_strip_nulls(jsonb_build_object(
      'binding_id', v_id, 'state', 'active',
      'installation_id', case when v_new then v_inst end, 'installation_secret', v_secret));
  end if;

  -- (3) Everything else is a pending claim (R3). An existing active binding of
  --     another installation is untouched and keeps receiving (no suspension).
  select * into b from private.push_bindings
   where installation_id = v_inst and state = 'pending' for update;
  if found and (b.token <> v_token or b.user_id <> uid) then
    update private.push_bindings set state = 'revoked', revoked_at = now(), revoke_reason = 'pending_replaced'
     where binding_id = b.binding_id;
    perform private.push_log(b.token, v_inst, b.user_id, b.binding_id, 'pending_replaced');
    b := null;
  end if;
  if b.binding_id is null then
    if (select count(*) from private.push_bindings where token = v_token and state = 'pending') >= 5
       or (select count(*) from private.push_bindings where user_id = uid and state = 'pending') >= 5 then
      perform private.push_log(v_token, v_inst, uid, null, 'claim_limited');
      perform private.fail('rate_limited');
    end if;
    insert into private.push_bindings (installation_id, user_id, token, apns_env, state)
    values (v_inst, uid, v_token, p_apns_env, 'pending')
    returning * into b;
    perform private.push_log(v_token, v_inst, uid, b.binding_id, 'claim_pending');
  else
    update private.push_bindings set last_seen_at = now(), apns_env = p_apns_env where binding_id = b.binding_id;
  end if;
  -- Re-issued on later launches while still pending (D0 §10 a); the result is
  -- not returned (it would tell a claimant that someone else claimed).
  perform private.push_issue_challenge(v_token, p_apns_env, v_inst, uid, b.binding_id);
  return jsonb_strip_nulls(jsonb_build_object(
    'binding_id', b.binding_id, 'state', 'pending',
    'installation_id', case when v_new then v_inst end, 'installation_secret', v_secret));
end $$;

-- confirm_push_challenge (R5, R6): called silently by the app that received
-- the background push. Verification failures are RESULTS (not exceptions) so
-- the failure counters commit. Returns {status, binding_id?, state?}.
create or replace function private.confirm_push_challenge(
  p_challenge_id uuid, p_nonce text, p_installation_id uuid, p_secret text, p_token text)
returns jsonb language plpgsql volatile security definer set search_path = '' as $$
declare
  uid uuid := private.require_uid();
  v_token text := lower(coalesce(p_token, ''));
  v_inst uuid;
  c private.push_challenges;
  b private.push_bindings;
  r record;
  v_activated uuid;
begin
  perform private.check_rate(uid, 'push_confirm', 30, interval '1 hour');           -- R6 per user
  -- F-D2-4: before verification the installation id is only a claim, so the
  -- pre-verification limiter is keyed on (caller, claimed id): junk confirms
  -- by someone who knows a victim's installation id exhaust only the caller's
  -- own key. The per-installation limiter counts verified calls only.
  if p_installation_id is not null then
    perform private.push_check_rate('confirm_claim:' || uid::text || ':' || p_installation_id::text, 30, interval '1 hour');
  end if;
  v_inst := private.push_verify_installation(p_installation_id, p_secret);
  if v_inst is null then
    perform private.push_log(null, null, uid, null, 'confirm_bad_installation');
    return jsonb_build_object('status', 'rejected');
  end if;
  perform private.push_check_rate('confirm:' || v_inst::text, 30, interval '1 hour');   -- R6 per (verified) installation
  if v_token !~ '^[0-9a-f]{64,200}$' then return jsonb_build_object('status', 'rejected'); end if;

  perform private.push_lock_token(v_token);
  select * into c from private.push_challenges where challenge_id = p_challenge_id for update;
  if not found or c.token <> v_token then
    perform private.push_log(v_token, v_inst, uid, null, 'confirm_unknown_challenge');
    return jsonb_build_object('status', 'rejected');
  end if;
  if c.consumed_at is not null or c.invalidated_at is not null then
    perform private.push_log(v_token, v_inst, uid, null, 'confirm_not_live');
    return jsonb_build_object('status', 'rejected');
  end if;
  if c.expires_at <= now() then
    update private.push_challenges set invalidated_at = now(), invalidated_reason = 'expired', nonce_plain = null
     where challenge_id = c.challenge_id;
    perform private.push_log(v_token, v_inst, uid, null, 'confirm_expired');
    return jsonb_build_object('status', 'expired');
  end if;
  if p_nonce is null or p_nonce !~ '^[0-9a-f]{32}$'
     or not private.push_ct_equal(c.nonce_hash, extensions.digest(decode(p_nonce, 'hex'), 'sha256')) then
    update private.push_challenges
       set failed_attempts = failed_attempts + 1,
           invalidated_at = case when failed_attempts + 1 >= 5 then now() end,
           invalidated_reason = case when failed_attempts + 1 >= 5 then 'too_many_failures' end,
           nonce_plain = case when failed_attempts + 1 >= 5 then null else nonce_plain end
     where challenge_id = c.challenge_id;
    perform private.push_log(v_token, v_inst, uid, null, 'confirm_bad_nonce');
    return jsonb_build_object('status', 'rejected');
  end if;

  -- Valid proof: installation v_inst holds the token now. It accrues to the
  -- REPORTER, not to whoever triggered the challenge.
  update private.push_challenges
     set consumed_at = now(), consumed_by_installation = v_inst, nonce_plain = null
   where challenge_id = c.challenge_id;
  insert into private.push_token_proofs (token, installation_id, proven_at) values (v_token, v_inst, now())
  on conflict (token) do update set installation_id = excluded.installation_id, proven_at = excluded.proven_at;
  perform private.push_log(v_token, v_inst, uid, null, 'confirm_ok');

  -- Every pending claim of the token by another installation is rejected.
  for r in select binding_id, installation_id, user_id from private.push_bindings
            where token = v_token and state = 'pending' and installation_id <> v_inst for update loop
    update private.push_bindings set state = 'revoked', revoked_at = now(), revoke_reason = 'rejected_pop'
     where binding_id = r.binding_id;
    perform private.push_log(v_token, r.installation_id, r.user_id, r.binding_id, 'rejected_pop');
  end loop;

  -- Current holder reporting: refresh only (its own user's binding).
  select * into b from private.push_bindings
   where token = v_token and state = 'active' and installation_id = v_inst for update;
  if found and b.user_id = uid then
    update private.push_bindings set last_seen_at = now() where binding_id = b.binding_id;
    return jsonb_build_object('status', 'active', 'binding_id', b.binding_id);
  end if;

  -- Activate the reporter's OWN pending binding for this token and this user.
  select * into b from private.push_bindings
   where installation_id = v_inst and token = v_token and state = 'pending' and user_id = uid for update;
  if not found then
    -- Proof recorded (a later registration of this installation may use it,
    -- R7); nothing to activate for the signed-in user.
    return jsonb_build_object('status', 'proven');
  end if;
  -- Any other active binding for the token, or this installation's previous
  -- active binding (other token or other user), steps aside in this transaction.
  for r in select binding_id, installation_id, user_id, token from private.push_bindings
            where state = 'active' and (token = v_token or installation_id = v_inst) for update loop
    update private.push_bindings
       set state = 'revoked', revoked_at = now(),
           revoke_reason = case when r.installation_id <> v_inst then 'superseded_pop'
                                when r.user_id <> uid then 'reassigned' else 'rotated' end
     where binding_id = r.binding_id;
    perform private.push_log(r.token, r.installation_id, r.user_id, r.binding_id,
                             case when r.installation_id <> v_inst then 'superseded_pop'
                                  when r.user_id <> uid then 'reassigned' else 'rotated' end);
  end loop;
  update private.push_bindings set state = 'active', activated_at = now(), last_seen_at = now()
   where binding_id = b.binding_id
  returning binding_id into v_activated;
  perform private.push_log(v_token, v_inst, uid, v_activated, 'activated_pop');
  perform private.push_enforce_device_cap(uid, v_activated);
  return jsonb_build_object('status', 'active', 'binding_id', v_activated);
end $$;

-- R19 / addendum §1.1: a (possibly deferred) unregister carries binding_id and
-- is a no-op unless that binding is active AND belongs to the caller.
create or replace function private.unregister_push_device(p_binding_id uuid)
returns boolean language plpgsql volatile security definer set search_path = '' as $$
declare uid uuid := private.require_uid(); b private.push_bindings;
begin
  perform private.check_rate(uid, 'push_unregister', 30, interval '1 hour');
  update private.push_bindings set state = 'revoked', revoked_at = now(), revoke_reason = 'unregistered'
   where binding_id = p_binding_id and state = 'active' and user_id = uid
  returning * into b;
  if b.binding_id is null then return false; end if;
  perform private.push_log(b.token, b.installation_id, uid, b.binding_id, 'unregistered');
  return true;
end $$;

create or replace function private.set_push_preferences(
  p_friend_requests boolean, p_duel_invites boolean, p_invite_accepted boolean, p_rematch boolean)
returns jsonb language plpgsql volatile security definer set search_path = '' as $$
declare uid uuid := private.require_uid(); p private.push_preferences;
begin
  perform private.check_rate(uid, 'push_preferences', 30, interval '1 minute');
  insert into private.push_preferences as x (user_id, friend_requests, duel_invites, invite_accepted, rematch)
  values (uid, coalesce(p_friend_requests, false), coalesce(p_duel_invites, false),
          coalesce(p_invite_accepted, false), coalesce(p_rematch, false))
  on conflict (user_id) do update
    set friend_requests = excluded.friend_requests, duel_invites = excluded.duel_invites,
        invite_accepted = excluded.invite_accepted, rematch = excluded.rematch, updated_at = now()
  returning * into p;
  return jsonb_build_object('friend_requests', p.friend_requests, 'duel_invites', p.duel_invites,
                            'invite_accepted', p.invite_accepted, 'rematch', p.rematch);
end $$;

-- Preferences of the caller (all false when never set) plus, for a binding the
-- caller owns, its lock_screen_names flag and state.
create or replace function private.get_push_preferences(p_binding_id uuid default null)
returns jsonb language plpgsql stable security definer set search_path = '' as $$
declare uid uuid := private.require_uid(); p private.push_preferences; b private.push_bindings;
begin
  select * into p from private.push_preferences where user_id = uid;
  if p_binding_id is not null then
    select * into b from private.push_bindings
     where binding_id = p_binding_id and user_id = uid and state in ('pending', 'active');
  end if;
  return jsonb_build_object(
    'friend_requests', coalesce(p.friend_requests, false), 'duel_invites', coalesce(p.duel_invites, false),
    'invite_accepted', coalesce(p.invite_accepted, false), 'rematch', coalesce(p.rematch, false),
    'lock_screen_names', coalesce(b.lock_screen_names, false),
    'binding_state', b.state);
end $$;

-- Per-binding (per-device) lock-screen names, default false (addendum §1.1).
create or replace function private.set_push_lock_screen_names(p_binding_id uuid, p_enabled boolean)
returns boolean language plpgsql volatile security definer set search_path = '' as $$
declare uid uuid := private.require_uid(); n int;
begin
  perform private.check_rate(uid, 'push_preferences', 30, interval '1 minute');
  update private.push_bindings set lock_screen_names = coalesce(p_enabled, false)
   where binding_id = p_binding_id and user_id = uid and state in ('pending', 'active');
  get diagnostics n = row_count;
  return n = 1;
end $$;

-- ---------------------------------------------------------------------------
-- D. Outbox triggers (V3 §11.4) and rematch marker
-- ---------------------------------------------------------------------------
-- Alert flood guard. A cancelled and re-sent request or invitation has a new id, so
-- neither the outbox key nor the APNs collapse id merges the alerts. Only alerts that
-- were really queued count. The social action itself always goes through and is shown
-- in the app; only the extra push is dropped.
--   friend_request: 1 an hour from one sender, 10 an hour for one recipient (strangers
--                   can send these, from many accounts);
--   invite/rematch: 5 in 10 minutes from one sender (friends only);
--   invite_accepted: not limited (answers the recipient's own invitation).
create or replace function private.push_flooded(p_id bigint, p_kind text, p_recipient uuid, p_sender uuid)
returns boolean language sql stable set search_path = '' as $$
  with recent as (
    select o.sender, o.created_at from private.push_outbox o
     where o.recipient = p_recipient and o.id <> p_id and o.created_at > now() - interval '1 hour'
       and case when p_kind = 'friend_request' then o.kind = 'friend_request' else o.kind in ('invite', 'rematch') end
       and exists (select 1 from private.push_deliveries d where d.outbox_id = o.id)
  )
  select case
    when p_kind = 'friend_request' then
      count(*) filter (where sender = p_sender) >= 1 or count(*) >= 10
    when p_kind in ('invite', 'rematch') then
      count(*) filter (where sender = p_sender and created_at > now() - interval '10 minutes') >= 5
    else false end
  from recent;
$$;

-- Inserts one outbox row (ON CONFLICT DO NOTHING) and fans it out to the
-- recipient's ACTIVE eligible bindings with the category on. Never sends.
create or replace function private.push_enqueue(p_kind text, p_source uuid, p_recipient uuid, p_sender uuid, p_expires timestamptz)
returns bigint language plpgsql set search_path = '' as $$
declare v_id bigint; n int;
begin
  insert into private.push_outbox (kind, source_id, recipient, sender, expires_at)
  values (p_kind, p_source, p_recipient, p_sender, p_expires)
  on conflict (kind, source_id, recipient) do nothing
  returning id into v_id;
  if v_id is null then return null; end if;
  if not private.push_category_enabled(p_recipient, p_kind) then return v_id; end if;
  if private.push_flooded(v_id, p_kind, p_recipient, p_sender) then return v_id; end if;
  insert into private.push_deliveries (purpose, outbox_id, binding_id)
  select 'alert', v_id, b.binding_id from private.push_bindings b
   where b.user_id = p_recipient and b.state = 'active'
     and b.last_seen_at >= now() - private.push_eligible_window()
  on conflict do nothing;
  get diagnostics n = row_count;
  if n > 0 then perform private.push_wake(); end if;
  return v_id;
end $$;

create or replace function private.push_on_duel_invitation()
returns trigger language plpgsql security definer set search_path = '' as $$
begin
  begin
    if tg_op = 'INSERT' and new.status = 'pending' then
      perform private.push_enqueue(
        case when coalesce(current_setting('perfecttap.push_invite_kind', true), '') = 'rematch' then 'rematch' else 'invite' end,
        new.id, new.to_uid, new.from_uid, new.expires_at);
    elsif tg_op = 'UPDATE' and old.status = 'pending' and new.status = 'accepted' then
      perform private.push_enqueue('invite_accepted', new.id, new.from_uid, new.to_uid, new.expires_at);
    end if;
  exception when others then
    -- A push problem must never block the social action itself.
    raise warning 'push_enqueue failed for duel invitation (%)', sqlstate;
  end;
  return null;
end $$;

create or replace function private.push_on_friend_request()
returns trigger language plpgsql security definer set search_path = '' as $$
begin
  begin
    if new.status = 'pending' then
      perform private.push_enqueue('friend_request', new.id, new.to_uid, new.from_uid, new.created_at + interval '24 hours');
    end if;
  exception when others then
    raise warning 'push_enqueue failed for friend request (%)', sqlstate;
  end;
  return null;
end $$;

create trigger duel_invitations_push after insert or update of status on public.duel_invitations
  for each row execute function private.push_on_duel_invitation();
create trigger friend_requests_push after insert on public.friend_requests
  for each row execute function private.push_on_friend_request();

-- Rematch: same body as 20261204120000 plus a transaction-local marker the
-- invitation trigger reads ('rematch' vs 'invite'). Clients cannot set it
-- (no SQL access); the marker only chooses the notification kind.
create or replace function private.send_rematch(p_duel_id uuid)
returns public.duel_invitations
language plpgsql security definer set search_path = '' as $$
declare uid uuid := private.require_uid(); d public.duels; opp uuid; inv public.duel_invitations;
begin
  perform private.check_rate(uid, 'duel_invite', 10, interval '1 minute');
  select * into d from public.duels where id = p_duel_id;
  if not found or d.status <> 'completed' or (d.host_id is distinct from uid and d.guest_id is distinct from uid) then
    perform private.fail('duel_not_found');
  end if;
  if d.completed_at < now() - interval '30 days' then perform private.fail('rematch_expired'); end if;
  opp := case when d.host_id = uid then d.guest_id else d.host_id end;
  if opp is null then perform private.fail('player_unavailable'); end if;
  perform set_config('perfecttap.push_invite_kind', 'rematch', true);
  inv := private.invite_to_duel(uid, opp, d.mode);
  perform set_config('perfecttap.push_invite_kind', '', true);
  return inv;
end $$;

-- ---------------------------------------------------------------------------
-- E. Dispatcher machinery (service_role only, through public wrappers)
-- ---------------------------------------------------------------------------
-- R11: claim, CTE form, attempts < 3 on BOTH branches, lease_gen + 1.
-- Nothing is claimed while the circuit breaker is open.
create or replace function private.claim_push_deliveries(p_worker text, p_limit int)
returns table (id bigint, lease_gen bigint, purpose text, binding_id uuid, outbox_id bigint,
               challenge_id uuid, attempts int, lease_remaining_ms bigint)
language plpgsql volatile security definer set search_path = '' as $$
#variable_conflict use_column
begin
  if exists (select 1 from private.push_dispatch_state s where s.breaker_open_until > now()) then return; end if;
  return query
  with c as (
    select d.id from private.push_deliveries d
     where d.attempts < private.push_max_attempts()
       and (   (d.status in ('queued', 'failed_retry') and d.next_attempt_at <= now())
            or (d.status = 'claimed' and d.lease_until < now()) )
     order by d.id
     for update skip locked
     limit greatest(1, least(coalesce(p_limit, 10), 100)))
  update private.push_deliveries d
     set status = 'claimed', claimed_by = left(coalesce(p_worker, ''), 64), lease_gen = d.lease_gen + 1,
         lease_until = now() + private.push_lease(), attempts = d.attempts + 1, updated_at = now()
    from c where d.id = c.id
  returning d.id, d.lease_gen, d.purpose, d.binding_id, d.outbox_id, d.challenge_id, d.attempts,
            (extract(epoch from (d.lease_until - now())) * 1000)::bigint;
end $$;

-- Fenced skip (revalidation failed). 0 rows for a stale worker.
create or replace function private.push_skip(p_id bigint, p_lease_gen bigint, p_reason text)
returns boolean language plpgsql set search_path = '' as $$
declare n int;
begin
  update private.push_deliveries
     set status = 'skipped', last_reason = 'skipped:' || p_reason, claimed_by = null, lease_until = null, updated_at = now()
   where id = p_id and lease_gen = p_lease_gen and status = 'claimed';
  get diagnostics n = row_count;
  return n = 1;
end $$;

-- Send-time revalidation (V3 §11.4, R3, R8). Returns {send:false, reason}
-- (and marks the delivery skipped) or {send:true, ...} with what the
-- dispatcher needs: token, env, kind, source_id, binding_id (recipient_hint),
-- expires_at; sender_name ONLY when that binding has lock_screen_names; for a
-- challenge, challenge_id + nonce (R4). Fenced on (id, lease_gen, claimed).
create or replace function private.revalidate_push_delivery(p_id bigint, p_lease_gen bigint)
returns jsonb language plpgsql volatile security definer set search_path = '' as $$
declare
  d private.push_deliveries;
  o private.push_outbox;
  b private.push_bindings;
  c private.push_challenges;
  inv public.duel_invitations;
  fr public.friend_requests;
  v_duel_status text;
  v_name text;
  v_reason text;
begin
  select * into d from private.push_deliveries where id = p_id for update;
  if not found or d.lease_gen <> p_lease_gen or d.status <> 'claimed' then
    return jsonb_build_object('send', false, 'reason', 'stale_lease', 'applied', false);
  end if;
  select * into b from private.push_bindings where binding_id = d.binding_id;

  if d.purpose = 'challenge' then
    select * into c from private.push_challenges where challenge_id = d.challenge_id for update;
    if c.consumed_at is null and c.invalidated_at is null and c.expires_at <= now() + interval '30 seconds' then
      update private.push_challenges set invalidated_at = now(), invalidated_reason = 'expired', nonce_plain = null
       where challenge_id = c.challenge_id;   -- F-D2-6: no plaintext past expiry
      v_reason := 'challenge_not_live';
    elsif c.consumed_at is not null or c.invalidated_at is not null or c.nonce_plain is null then
      v_reason := 'challenge_not_live';
    end if;
    if v_reason is not null then
      perform private.push_skip(p_id, p_lease_gen, v_reason);
      return jsonb_build_object('send', false, 'reason', v_reason, 'applied', true);
    end if;
    -- F-D2-3: the challenge's own environment (fixed at issue), not the binding's.
    return jsonb_build_object('send', true, 'purpose', 'challenge', 'token', c.token, 'apns_env', c.apns_env,
                              'challenge_id', c.challenge_id, 'nonce', c.nonce_plain, 'expires_at', c.expires_at);
  end if;

  select * into o from private.push_outbox where id = d.outbox_id;
  if not private.push_binding_eligible(d.binding_id, o.recipient) then
    v_reason := 'binding_not_eligible';
  elsif not private.push_category_enabled(o.recipient, o.kind) then
    v_reason := 'category_off';
  elsif o.expires_at <= now() then
    v_reason := 'expired';
  elsif o.sender is null or not private.push_same_env(o.sender, o.recipient) then
    v_reason := 'environment_mismatch';
  elsif private.is_blocked_pair(o.sender, o.recipient) then
    v_reason := 'blocked';
  elsif o.kind in ('invite', 'rematch', 'invite_accepted') then
    select * into inv from public.duel_invitations where id = o.source_id;
    if not found then
      v_reason := 'source_missing';
    elsif o.kind in ('invite', 'rematch') then
      if inv.status <> 'pending' or inv.to_uid <> o.recipient or inv.expires_at <= now() + interval '30 seconds' then
        v_reason := 'source_not_pending';
      end if;
      v_name := inv.from_username;
    else
      select status into v_duel_status from public.duels where id = inv.duel_id;
      if inv.status not in ('accepted', 'in_progress') or inv.from_uid <> o.recipient
         or inv.expires_at <= now() or coalesce(v_duel_status, '') not in ('waiting', 'in_progress') then
        v_reason := 'source_not_accepted';
      end if;
      v_name := inv.to_username;
    end if;
  else
    select * into fr from public.friend_requests where id = o.source_id;
    if not found or fr.status <> 'pending' or fr.to_uid <> o.recipient then
      v_reason := 'source_not_pending';
    end if;
    v_name := fr.from_username;
  end if;

  if v_reason is not null then
    perform private.push_skip(p_id, p_lease_gen, v_reason);
    return jsonb_build_object('send', false, 'reason', v_reason, 'applied', true);
  end if;
  return jsonb_strip_nulls(jsonb_build_object(
    'send', true, 'purpose', 'alert', 'token', b.token, 'apns_env', b.apns_env,
    'kind', o.kind, 'source_id', o.source_id, 'binding_id', b.binding_id, 'expires_at', o.expires_at,
    'sender_name', case when b.lock_screen_names then nullif(v_name, '') end));
end $$;

-- R12–R14: the ONLY completion path. The outcome class is derived here from
-- the HTTP status and the APNs reason (whitelists), never from a caller flag.
-- Fenced on (id, lease_gen, status='claimed'); a binding revocation happens in
-- the same statement, keyed by the delivery's binding_id, only while active.
create or replace function private.complete_push_delivery(
  p_id bigint, p_lease_gen bigint, p_http_status int, p_reason text, p_apns_id text, p_apns_timestamp_ms bigint)
returns jsonb language plpgsql volatile security definer set search_path = '' as $$
declare
  v_reason text := left(regexp_replace(coalesce(p_reason, ''), '[^A-Za-z0-9_]', '', 'g'), 48);
  v_class text;
  -- F-D2-5: the cached provider JWT is at fault, not the delivery: the attempt
  -- is given back (like release_push_delivery) and the dispatcher invalidates
  -- the cache (apns_token_invalidate, generation-fenced). The breaker still
  -- trips, so the row waits for it instead of burning an attempt per cycle.
  v_token_err boolean := v_reason in ('InvalidProviderToken', 'ExpiredProviderToken', 'MissingProviderToken',
                                      'TooManyProviderTokenUpdates');
  v_ts timestamptz;
  v_applied int;
  v_revoked int;
  v_status text;
begin
  v_class := case
    when p_http_status = 200 then 'sent'
    when v_reason in ('InvalidProviderToken', 'ExpiredProviderToken', 'MissingProviderToken',
                      'TooManyProviderTokenUpdates', 'BadTopic', 'TopicDisallowed', 'MissingTopic',
                      'BadCertificate', 'BadCertificateEnvironment', 'Forbidden') then 'provider'
    when p_http_status = 410 and v_reason in ('Unregistered', 'ExpiredToken', '') then 'unregistered'
    when p_http_status = 400 and v_reason in ('BadDeviceToken', 'DeviceTokenNotForTopic') then 'bad_token'
    when coalesce(p_http_status, 0) = 0 or p_http_status = 429 or p_http_status >= 500 then 'retry'
    else 'permanent' end;
  if p_apns_timestamp_ms is not null and p_apns_timestamp_ms > 0 then
    v_ts := to_timestamp(p_apns_timestamp_ms::double precision / 1000.0);   -- APNs timestamp is in ms
  end if;

  v_token_err := v_token_err and v_class = 'provider';
  with done as (
    update private.push_deliveries d
       set status = case
             when v_class = 'sent' then 'sent'
             when v_token_err then case when d.attempts - 1 > 0 then 'failed_retry' else 'queued' end
             when v_class in ('provider', 'retry') and d.attempts < private.push_max_attempts() then 'failed_retry'
             else 'failed_final' end,
           attempts = case when v_token_err then greatest(d.attempts - 1, 0) else d.attempts end,
           next_attempt_at = case
             when v_token_err then now()   -- gated by the breaker the dispatcher trips
             when v_class in ('provider', 'retry')
             then now() + (array[interval '1 minute', interval '5 minutes', interval '15 minutes'])[least(greatest(d.attempts, 1), 3)]
             else d.next_attempt_at end,
           apns_id = case when v_class = 'sent' then left(p_apns_id, 64) else d.apns_id end,
           last_reason = v_class || ':' || coalesce(nullif(v_reason, ''), coalesce(p_http_status, 0)::text)
                         || case when v_token_err then ' | released'
                                 when v_class in ('provider', 'retry') and d.attempts >= private.push_max_attempts()
                                 then ' | max_attempts' else '' end,
           claimed_by = null, lease_until = null, updated_at = now()
     where d.id = p_id and d.lease_gen = p_lease_gen and d.status = 'claimed'
    returning d.binding_id, d.purpose, d.status, d.challenge_id),
  rev as (
    update private.push_bindings b
       set state = 'revoked', revoked_at = now(), revoke_reason = 'apns_' || v_class
      from done
     where done.purpose = 'alert'
       and v_class in ('unregistered', 'bad_token')
       and b.binding_id = done.binding_id and b.state = 'active'
       and (v_class <> 'unregistered' or (v_ts is not null and b.last_seen_at < v_ts))
    returning b.binding_id)
  -- Challenge rows: nonce cleared / dead challenge invalidated by the
  -- push_deliveries_challenge_end trigger (same statement).
  select (select count(*) from done), (select count(*) from rev), (select status from done limit 1)
    into v_applied, v_revoked, v_status;

  if v_revoked > 0 then
    perform private.push_log(b.token, b.installation_id, b.user_id, b.binding_id, 'revoked_apns_' || v_class)
       from private.push_deliveries d join private.push_bindings b on b.binding_id = d.binding_id
      where d.id = p_id;
  end if;
  return jsonb_build_object('applied', v_applied = 1, 'status', v_status, 'class', v_class,
                            'revoked', v_revoked > 0, 'breaker', v_class = 'provider',
                            'released', v_applied = 1 and v_token_err,
                            'token_invalid', v_applied = 1 and v_token_err
                                             and v_reason in ('InvalidProviderToken', 'ExpiredProviderToken',
                                                              'MissingProviderToken'));
end $$;

-- Gives back an unsent claimed row (circuit breaker opened mid-batch, or too
-- little lease left to start a send). The attempt is not counted: nothing was
-- sent. Fenced like every completion.
create or replace function private.release_push_delivery(p_id bigint, p_lease_gen bigint, p_reason text)
returns boolean language plpgsql volatile security definer set search_path = '' as $$
declare n int;
begin
  update private.push_deliveries
     set status = case when attempts - 1 > 0 then 'failed_retry' else 'queued' end,
         attempts = greatest(attempts - 1, 0),
         next_attempt_at = greatest(now(), coalesce((select s.breaker_open_until from private.push_dispatch_state s), now())),
         last_reason = 'released:' || left(regexp_replace(coalesce(p_reason, ''), '[^A-Za-z0-9_]', '', 'g'), 32),
         claimed_by = null, lease_until = null, updated_at = now()
   where id = p_id and lease_gen = p_lease_gen and status = 'claimed';
  get diagnostics n = row_count;
  return n = 1;
end $$;

-- R13: finalizer, a safety net for rows the claim filter can no longer pick up.
create or replace function private.finalize_push_deliveries()
returns int language plpgsql volatile security definer set search_path = '' as $$
declare n int;
begin
  update private.push_deliveries
     set status = 'failed_final', last_reason = coalesce(last_reason, '') || ' | max_attempts',
         claimed_by = null, lease_until = null, updated_at = now()
   where attempts >= private.push_max_attempts()
     and (   status = 'failed_retry'
          or (status = 'claimed' and lease_until < now()) );
  get diagnostics n = row_count;
  -- (challenge rows finalized here are invalidated by push_deliveries_challenge_end)
  -- R4 / F-D2-6: runs at the start of every dispatcher run, so no plaintext
  -- nonce outlives its expiry by more than one run (sweep_push is only hygiene).
  update private.push_challenges set invalidated_at = now(), invalidated_reason = 'expired', nonce_plain = null
   where nonce_plain is not null and expires_at <= now() and consumed_at is null and invalidated_at is null;
  update private.push_challenges set nonce_plain = null
   where nonce_plain is not null and expires_at <= now();
  return n;
end $$;

-- Hygiene only (R8, R17): never needed for correctness.
create or replace function private.sweep_push()
returns jsonb language plpgsql volatile security definer set search_path = '' as $$
declare v_final int; v_pending int; v_dormant int; v_chal int; v_purged int := 0; n int;
begin
  v_final := private.finalize_push_deliveries();
  update private.push_bindings set state = 'revoked', revoked_at = now(), revoke_reason = 'pending_expired'
   where state = 'pending' and created_at < now() - interval '7 days';
  get diagnostics v_pending = row_count;
  update private.push_bindings set state = 'revoked', revoked_at = now(), revoke_reason = 'expired'
   where state = 'active' and last_seen_at < now() - interval '90 days';
  get diagnostics v_dormant = row_count;
  update private.push_challenges set invalidated_at = coalesce(invalidated_at, now()),
         invalidated_reason = coalesce(invalidated_reason, 'expired'), nonce_plain = null
   where (consumed_at is null and invalidated_at is null and expires_at <= now())
      or (nonce_plain is not null and expires_at <= now());
  get diagnostics v_chal = row_count;
  -- Retention: 180 days (R17).
  delete from private.push_deliveries where created_at < now() - private.push_retention()
    and status in ('sent', 'failed_final', 'skipped');
  get diagnostics n = row_count; v_purged := v_purged + n;
  delete from private.push_outbox o where o.created_at < now() - private.push_retention()
    and not exists (select 1 from private.push_deliveries d where d.outbox_id = o.id);
  get diagnostics n = row_count; v_purged := v_purged + n;
  delete from private.push_challenges ch where ch.created_at < now() - private.push_retention()
    and not exists (select 1 from private.push_deliveries d where d.challenge_id = ch.challenge_id
                     and d.status in ('queued', 'claimed', 'failed_retry'));
  get diagnostics n = row_count; v_purged := v_purged + n;
  delete from private.push_bindings b where b.state = 'revoked' and b.revoked_at < now() - private.push_retention()
    and not exists (select 1 from private.push_deliveries d where d.binding_id = b.binding_id
                     and d.status in ('queued', 'claimed', 'failed_retry'));
  get diagnostics n = row_count; v_purged := v_purged + n;
  delete from private.push_token_proofs p where p.proven_at < now() - private.push_retention()
    and not exists (select 1 from private.push_bindings b where b.token = p.token);
  delete from private.push_installations i where i.last_seen_at < now() - private.push_retention()
    and not exists (select 1 from private.push_bindings b where b.installation_id = i.installation_id)
    and not exists (select 1 from private.push_token_proofs p where p.installation_id = i.installation_id);
  delete from private.push_binding_claims where created_at < now() - private.push_retention();
  delete from private.push_rate_limits where window_start < now() - interval '1 day';
  return jsonb_build_object('finalized', v_final, 'pending_expired', v_pending, 'dormant_expired', v_dormant,
                            'challenges_expired', v_chal, 'purged', v_purged);
end $$;

-- R15: provider JWT cache. acquire → {jwt} when younger than 40 min; else ONE
-- worker gets {refresh:true} (a 30 s refresh lease taken under the row lock),
-- others keep using a token younger than 60 min or get {wait:true}.
create or replace function private.apns_token_acquire(p_worker text)
returns jsonb language plpgsql volatile security definer set search_path = '' as $$
declare t private.apns_provider_token; v_age double precision;
begin
  select * into t from private.apns_provider_token where id = 1 for update;
  v_age := case when t.issued_at is null then null else extract(epoch from now() - t.issued_at) end;
  if t.jwt is not null and v_age < 40 * 60 then
    return jsonb_build_object('jwt', t.jwt, 'generation', t.generation);
  end if;
  -- F-D2-5: after an invalidation APNs still allows one token update per
  -- 20 min (TooManyProviderTokenUpdates): wait instead of re-signing sooner.
  if t.jwt is null and v_age < 20 * 60 then
    return jsonb_build_object('wait', true);
  end if;
  if t.refreshing_by is null or t.refresh_until < now() or t.refreshing_by = p_worker then
    update private.apns_provider_token set refreshing_by = left(p_worker, 64), refresh_until = now() + interval '30 seconds'
     where id = 1;
    return jsonb_build_object('refresh', true, 'generation', t.generation);
  end if;
  if t.jwt is not null and v_age < 60 * 60 then
    return jsonb_build_object('jwt', t.jwt, 'generation', t.generation);
  end if;
  return jsonb_build_object('wait', true);
end $$;

create or replace function private.apns_token_store(p_worker text, p_jwt text)
returns boolean language plpgsql volatile security definer set search_path = '' as $$
declare t private.apns_provider_token;
begin
  if p_jwt is null or p_jwt !~ '^[A-Za-z0-9_-]+\.[A-Za-z0-9_-]+\.[A-Za-z0-9_-]+$' or char_length(p_jwt) > 1024 then
    return false;
  end if;
  select * into t from private.apns_provider_token where id = 1 for update;
  if t.refreshing_by is distinct from p_worker or t.refresh_until < now() then return false; end if;
  update private.apns_provider_token
     set jwt = p_jwt, issued_at = now(), generation = generation + 1, refreshing_by = null, refresh_until = null
   where id = 1;
  return true;
end $$;

-- F-D2-5: APNs rejected the cached JWT (InvalidProviderToken,
-- ExpiredProviderToken, MissingProviderToken). Drop it, fenced on the
-- generation the failed send used, so a token refreshed meanwhile by another
-- worker is kept. issued_at stays: the next refresh waits out the 20-min
-- APNs update floor (apns_token_acquire). TooManyProviderTokenUpdates never
-- invalidates (re-signing is exactly what APNs refused).
create or replace function private.apns_token_invalidate(p_generation bigint, p_reason text)
returns boolean language plpgsql volatile security definer set search_path = '' as $$
declare n int;
begin
  if p_reason is null or p_reason not in ('InvalidProviderToken', 'ExpiredProviderToken', 'MissingProviderToken') then
    return false;
  end if;
  update private.apns_provider_token set jwt = null
   where id = 1 and generation = p_generation and jwt is not null;
  get diagnostics n = row_count;
  return n = 1;
end $$;

-- Circuit breaker (R14): provider-side errors pause all sending centrally.
create or replace function private.push_breaker_trip(p_reason text, p_seconds int)
returns timestamptz language plpgsql volatile security definer set search_path = '' as $$
declare v timestamptz;
begin
  update private.push_dispatch_state
     set breaker_open_until = greatest(coalesce(breaker_open_until, now()),
                                       now() + make_interval(secs => least(greatest(coalesce(p_seconds, 300), 30), 3600))),
         breaker_reason = left(regexp_replace(coalesce(p_reason, ''), '[^A-Za-z0-9_]', '', 'g'), 48),
         breaker_trips = breaker_trips + 1
   where id = 1
  returning breaker_open_until into v;
  return v;
end $$;

create or replace function private.push_breaker_state()
returns jsonb language sql stable security definer set search_path = '' as $$
  select jsonb_build_object('open', coalesce(breaker_open_until > now(), false),
                            'open_until', breaker_open_until, 'reason', breaker_reason, 'trips', breaker_trips)
  from private.push_dispatch_state where id = 1
$$;

-- Aggregate PoP telemetry (D0 §10 a): counts only, no tokens.
create or replace function private.push_pop_stats()
returns jsonb language sql stable security definer set search_path = '' as $$
  select jsonb_build_object(
    'pending', (select count(*) from private.push_bindings where state = 'pending'),
    'active', (select count(*) from private.push_bindings where state = 'active'),
    'activated_pop_7d', (select count(*) from private.push_binding_claims
                          where event = 'activated_pop' and created_at > now() - interval '7 days'),
    'claims_7d', (select count(*) from private.push_binding_claims
                   where event = 'claim_pending' and created_at > now() - interval '7 days'),
    'pending_expired_7d', (select count(*) from private.push_bindings
                            where revoke_reason = 'pending_expired' and revoked_at > now() - interval '7 days'),
    'median_activation_seconds_7d', (select percentile_cont(0.5) within group (order by extract(epoch from activated_at - created_at))
                                       from private.push_bindings
                                      where activated_at > now() - interval '7 days' and activated_at > created_at))
$$;

-- ---------------------------------------------------------------------------
-- F. Public wrappers and privileges (R18)
-- ---------------------------------------------------------------------------
create or replace function public.register_push_device(
  p_token text, p_apns_env text, p_installation_id uuid default null, p_secret text default null)
returns jsonb language sql volatile security invoker set search_path = '' as $$
  select private.register_push_device(p_token, p_apns_env, p_installation_id, p_secret) $$;
create or replace function public.confirm_push_challenge(
  p_challenge_id uuid, p_nonce text, p_installation_id uuid, p_secret text, p_token text)
returns jsonb language sql volatile security invoker set search_path = '' as $$
  select private.confirm_push_challenge(p_challenge_id, p_nonce, p_installation_id, p_secret, p_token) $$;
create or replace function public.unregister_push_device(p_binding_id uuid)
returns boolean language sql volatile security invoker set search_path = '' as $$
  select private.unregister_push_device(p_binding_id) $$;
create or replace function public.set_push_preferences(
  p_friend_requests boolean, p_duel_invites boolean, p_invite_accepted boolean, p_rematch boolean)
returns jsonb language sql volatile security invoker set search_path = '' as $$
  select private.set_push_preferences(p_friend_requests, p_duel_invites, p_invite_accepted, p_rematch) $$;
create or replace function public.get_push_preferences(p_binding_id uuid default null)
returns jsonb language sql stable security invoker set search_path = '' as $$
  select private.get_push_preferences(p_binding_id) $$;
create or replace function public.set_push_lock_screen_names(p_binding_id uuid, p_enabled boolean)
returns boolean language sql volatile security invoker set search_path = '' as $$
  select private.set_push_lock_screen_names(p_binding_id, p_enabled) $$;

create or replace function public.push_claim_deliveries(p_worker text, p_limit int)
returns table (id bigint, lease_gen bigint, purpose text, binding_id uuid, outbox_id bigint,
               challenge_id uuid, attempts int, lease_remaining_ms bigint)
language sql volatile security invoker set search_path = '' as $$
  select * from private.claim_push_deliveries(p_worker, p_limit) $$;
create or replace function public.push_revalidate_delivery(p_id bigint, p_lease_gen bigint)
returns jsonb language sql volatile security invoker set search_path = '' as $$
  select private.revalidate_push_delivery(p_id, p_lease_gen) $$;
create or replace function public.push_complete_delivery(
  p_id bigint, p_lease_gen bigint, p_http_status int, p_reason text, p_apns_id text, p_apns_timestamp_ms bigint)
returns jsonb language sql volatile security invoker set search_path = '' as $$
  select private.complete_push_delivery(p_id, p_lease_gen, p_http_status, p_reason, p_apns_id, p_apns_timestamp_ms) $$;
create or replace function public.push_release_delivery(p_id bigint, p_lease_gen bigint, p_reason text)
returns boolean language sql volatile security invoker set search_path = '' as $$
  select private.release_push_delivery(p_id, p_lease_gen, p_reason) $$;
create or replace function public.push_finalize_deliveries()
returns int language sql volatile security invoker set search_path = '' as $$
  select private.finalize_push_deliveries() $$;
create or replace function public.push_sweep()
returns jsonb language sql volatile security invoker set search_path = '' as $$
  select private.sweep_push() $$;
create or replace function public.apns_token_acquire(p_worker text)
returns jsonb language sql volatile security invoker set search_path = '' as $$
  select private.apns_token_acquire(p_worker) $$;
create or replace function public.apns_token_store(p_worker text, p_jwt text)
returns boolean language sql volatile security invoker set search_path = '' as $$
  select private.apns_token_store(p_worker, p_jwt) $$;
create or replace function public.apns_token_invalidate(p_generation bigint, p_reason text)
returns boolean language sql volatile security invoker set search_path = '' as $$
  select private.apns_token_invalidate(p_generation, p_reason) $$;
create or replace function public.push_breaker_trip(p_reason text, p_seconds int)
returns timestamptz language sql volatile security invoker set search_path = '' as $$
  select private.push_breaker_trip(p_reason, p_seconds) $$;
create or replace function public.push_breaker_state()
returns jsonb language sql stable security invoker set search_path = '' as $$
  select private.push_breaker_state() $$;
create or replace function public.push_pop_stats()
returns jsonb language sql stable security invoker set search_path = '' as $$
  select private.push_pop_stats() $$;

do $grants$
declare f text;
begin
  -- Internal helpers: nobody but their definer callers.
  foreach f in array array[
    'push_max_attempts()', 'push_lease()', 'push_eligible_window()', 'push_challenge_ttl()', 'push_retention()',
    'push_token_hash_prefix(text)', 'push_ct_equal(bytea,bytea)', 'push_log(text,uuid,uuid,uuid,text)',
    'push_check_rate(text,integer,interval)', 'push_verify_installation(uuid,text)', 'push_lock_token(text)',
    'push_wake()', 'push_kind_category(text)', 'push_category_enabled(uuid,text)', 'push_same_env(uuid,uuid)',
    'push_binding_eligible(uuid,uuid)', 'push_enforce_device_cap(uuid,uuid)',
    'push_issue_challenge(text,text,uuid,uuid,uuid)', 'push_challenge_scrub_nonce()',
    'push_on_challenge_delivery_end()', 'push_enqueue(text,uuid,uuid,uuid,timestamp with time zone)', 'push_flooded(bigint,text,uuid,uuid)',
    'push_on_duel_invitation()', 'push_on_friend_request()', 'push_skip(bigint,bigint,text)'] loop
    execute format('revoke all on function private.%s from public, anon, authenticated, service_role', f);
  end loop;
  -- Client RPC bodies: authenticated only (through the public wrappers).
  foreach f in array array[
    'register_push_device(text,text,uuid,text)', 'confirm_push_challenge(uuid,text,uuid,text,text)',
    'unregister_push_device(uuid)', 'set_push_preferences(boolean,boolean,boolean,boolean)',
    'get_push_preferences(uuid)', 'set_push_lock_screen_names(uuid,boolean)'] loop
    execute format('revoke all on function private.%s from public, anon, authenticated, service_role', f);
    execute format('grant execute on function private.%s to authenticated', f);
    execute format('revoke all on function public.%s from public, anon, authenticated, service_role', f);
    execute format('grant execute on function public.%s to authenticated', f);
  end loop;
  -- Dispatcher bodies: service_role only.
  foreach f in array array[
    'claim_push_deliveries(text,integer)', 'revalidate_push_delivery(bigint,bigint)',
    'complete_push_delivery(bigint,bigint,integer,text,text,bigint)', 'release_push_delivery(bigint,bigint,text)',
    'finalize_push_deliveries()', 'sweep_push()', 'apns_token_acquire(text)', 'apns_token_store(text,text)',
    'apns_token_invalidate(bigint,text)', 'push_breaker_trip(text,integer)', 'push_breaker_state()', 'push_pop_stats()'] loop
    execute format('revoke all on function private.%s from public, anon, authenticated, service_role', f);
    execute format('grant execute on function private.%s to service_role', f);
  end loop;
  foreach f in array array[
    'push_claim_deliveries(text,integer)', 'push_revalidate_delivery(bigint,bigint)',
    'push_complete_delivery(bigint,bigint,integer,text,text,bigint)', 'push_release_delivery(bigint,bigint,text)',
    'push_finalize_deliveries()', 'push_sweep()', 'apns_token_acquire(text)', 'apns_token_store(text,text)',
    'apns_token_invalidate(bigint,text)', 'push_breaker_trip(text,integer)', 'push_breaker_state()', 'push_pop_stats()'] loop
    execute format('revoke all on function public.%s from public, anon, authenticated, service_role', f);
    execute format('grant execute on function public.%s to service_role', f);
  end loop;
end $grants$;

-- Guard: no new public SECURITY DEFINER function reachable by clients, and no
-- push table readable by a client role.
do $check$
begin
  if exists (
    select 1 from pg_proc p join pg_namespace n on n.oid = p.pronamespace
    where n.nspname = 'public' and p.prosecdef
      and (has_function_privilege('authenticated', p.oid, 'EXECUTE') or has_function_privilege('anon', p.oid, 'EXECUTE'))
  ) then
    raise exception 'public SECURITY DEFINER function executable by a client role';
  end if;
  if exists (select 1 from pg_class c join pg_namespace n on n.oid = c.relnamespace
              where n.nspname = 'private' and c.relname like any (array['push\_%', 'apns\_%'])
                and c.relkind = 'r'
                and (has_table_privilege('authenticated', c.oid, 'SELECT')
                     or has_table_privilege('anon', c.oid, 'SELECT')
                     or has_table_privilege('service_role', c.oid, 'SELECT'))) then
    raise exception 'push table readable by a client role';
  end if;
end $check$;
