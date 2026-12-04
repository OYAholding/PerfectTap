-- pgTAP: StoreKit server sales gate + containment scripts. Run: supabase test db --local
begin;
create extension if not exists pgtap with schema extensions;
do $$
declare s text;
begin
  select n.nspname into s from pg_extension e join pg_namespace n on n.oid = e.extnamespace where e.extname = 'pgtap';
  perform set_config('search_path', 'public, ' || quote_ident(coalesce(s, 'extensions')), false);
end $$;
select plan(32);

insert into auth.users (id, email, aud, role) values
  ('dddddddd-0000-0000-0000-000000000001', 'gate@test.local', 'authenticated', 'authenticated');

create function pg_temp.as_user(uid uuid) returns void language sql as $$
  select set_config('request.jwt.claims', json_build_object('sub', uid, 'role', 'authenticated')::text, true);
  select set_config('role', 'authenticated', true);
$$;
create function pg_temp.as_anon() returns void language sql as $$
  select set_config('request.jwt.claims', '{"role":"anon"}', true);
  select set_config('role', 'anon', true);
$$;
create function pg_temp.as_admin() returns void language sql as $$
  select set_config('role', 'postgres', true);
  select set_config('request.jwt.claims', '', true);
$$;
create function pg_temp.sv() returns bigint language sql security definer as $$
  select state_version from private.economy_runtime where environment = 'Production'
$$;
create function pg_temp.activate(v text) returns void language plpgsql as $$
declare run uuid; n int;
begin
  update private.economy_configs set approved_by = coalesce(approved_by, 'pgtap'), approved_at = coalesce(approved_at, now())
  where version = v;
  perform private.economy_transition('activating', pg_temp.sv(), 'pgtap activation', v);
  select reconcile_run_id into run from private.economy_runtime where environment = 'Production';
  loop
    select count(*) into n from private.economy_reconcile_batch(run, 1000);
    exit when n = 0;
  end loop;
  perform private.economy_transition('authoritative', pg_temp.sv(), 'pgtap cutover');
end $$;

-- ---------- defaults ----------
select pg_temp.as_admin();
select ok((select rowsecurity from pg_tables where schemaname = 'private' and tablename = 'iap_sales_control'),
  'RLS on iap_sales_control');
select is((select array_agg(environment order by environment) from private.iap_sales_control),
  array['Production','Sandbox'], 'one row per environment');
select ok((select bool_and(not sales_enabled) from private.iap_sales_control), 'both environments start closed');
select throws_ok($$ insert into private.iap_sales_control (environment) values ('Xcode') $$, '23514', null,
  'only Sandbox / Production rows');

-- ---------- grants ----------
select ok(not has_function_privilege('anon', 'public.get_iap_sales_status()', 'EXECUTE'), 'anon cannot execute');
select ok(has_function_privilege('authenticated', 'public.get_iap_sales_status()', 'EXECUTE'), 'authenticated can execute');
select ok(not has_table_privilege('authenticated', 'private.iap_sales_control', 'SELECT')
  and not has_table_privilege('authenticated', 'private.iap_sales_control', 'UPDATE')
  and not has_table_privilege('anon', 'private.iap_sales_control', 'SELECT'), 'no client table grants');
select is((select count(*)::int from pg_proc p join pg_namespace n on n.oid = p.pronamespace
  where n.nspname = 'public' and p.prosecdef and has_function_privilege('authenticated', p.oid, 'EXECUTE')), 0,
  'no client-callable SECURITY DEFINER function in public');

select pg_temp.as_anon();
select throws_ok($$ select public.get_iap_sales_status() $$, '42501', null, 'anon call refused');
select pg_temp.as_user('dddddddd-0000-0000-0000-000000000001');
select throws_ok($$ update private.iap_sales_control set sales_enabled = true $$, '42501', null,
  'a player cannot open sales');

-- ---------- exact shape ----------
select is(public.get_iap_sales_status(),
  '{"schemaVersion":1,"sandbox":{"salesEnabled":false},"production":{"salesEnabled":false},"enabledProducts":[]}'::jsonb,
  'default response: closed, no products');
select is((select array_agg(k order by k) from jsonb_object_keys(public.get_iap_sales_status()) k),
  array['enabledProducts','production','sandbox','schemaVersion'], 'exactly four top-level keys');

select pg_temp.as_admin();
update private.iap_sales_control set sales_enabled = true, updated_by = 'pgtap' where environment = 'Sandbox';
update private.iap_products set enabled = true
where product_id in ('com.perfecttap.removeads', 'com.perfecttap.coins.500');
select pg_temp.as_user('dddddddd-0000-0000-0000-000000000001');
select is(public.get_iap_sales_status(),
  '{"schemaVersion":1,"sandbox":{"salesEnabled":true},"production":{"salesEnabled":false},"enabledProducts":["com.perfecttap.coins.500","com.perfecttap.removeads"]}'::jsonb,
  'Sandbox open, sorted enabled products');
select is(jsonb_typeof(public.get_iap_sales_status()->'sandbox'->'salesEnabled'), 'boolean', 'salesEnabled is a JSON boolean');
select is(jsonb_typeof(public.get_iap_sales_status()->'schemaVersion'), 'number', 'schemaVersion is a JSON number');

select pg_temp.as_admin();
update private.iap_products set enabled = false where product_id = 'com.perfecttap.coins.500';
select is(public.get_iap_sales_status()->'enabledProducts', '["com.perfecttap.removeads"]'::jsonb,
  'disabling a product removes it from enabledProducts');
select ok((select updated_by = 'pgtap' from private.iap_sales_control where environment = 'Sandbox'), 'updated_by recorded');

delete from private.iap_sales_control where environment = 'Production';
select is(public.get_iap_sales_status()->'production', '{"salesEnabled":false}'::jsonb, 'missing row reads as closed');
insert into private.iap_sales_control (environment) values ('Production');

-- ---------- closed sales never refuse paid transactions ----------
update private.iap_sales_control set sales_enabled = false;
select ok((select bool_and(not sales_enabled) from private.iap_sales_control), 'kill switch closes both environments');
select pg_temp.as_user('dddddddd-0000-0000-0000-000000000001');
select save_profile('{"username":"gate_one"}'::jsonb);
select pg_temp.as_admin();
select is(public.record_verified_purchase('dddddddd-0000-0000-0000-000000000001', 'tg-1', 'tg-1',
  'com.perfecttap.removeads', 'Production', now()), 'granted', 'paid transaction granted while sales are closed');
update private.iap_products set enabled = false;
select is(public.record_verified_purchase('dddddddd-0000-0000-0000-000000000001', 'tg-1', 'tg-1',
  'com.perfecttap.removeads', 'Production', now()), 'already_granted',
  'redelivery still answers while sales and the product are closed');

-- ---------- purchase containment (rollback/20261122120000) effects ----------
update private.iap_sales_control set sales_enabled = true;
update private.iap_products set enabled = true;
-- body of supabase/rollback/20261122120000_purchase_containment.sql (psql variables inlined, no begin/commit)
select set_config('pt.operator', 'pgtap', true), set_config('pt.ticket', 'INC-1', true),
       set_config('pt.reason', 'pgtap purchase containment drill', true);
do $$
declare sv bigint; env text;
begin
  -- One runtime row per environment (20261204100000): each sales switch is
  -- closed through its own environment's runtime.
  foreach env in array array['Production', 'Sandbox'] loop
    select state_version into sv from private.economy_runtime where environment = env for update;
    perform private.set_economy_control('sales_enabled', 'false'::jsonb, sv, current_setting('pt.reason'),
                                        current_setting('pt.operator'), current_setting('pt.ticket') || ':sales-' || lower(env),
                                        env);
  end loop;
end $$;

select is(public.get_iap_sales_status()->'sandbox' || public.get_iap_sales_status()->'production',
  '{"salesEnabled":false}'::jsonb, 'purchase containment closes both sales switches');
select ok(has_function_privilege('service_role',
  'public.record_verified_purchase(uuid,text,text,text,text,timestamptz,timestamptz)', 'EXECUTE')
  and has_function_privilege('service_role',
  'public.process_app_store_notification(text,text,text,timestamptz,text,text,text,text,uuid,timestamptz)', 'EXECUTE'),
  'C1: purchase containment never revokes purchase / refund recording');
select is(public.record_verified_purchase('dddddddd-0000-0000-0000-000000000001', 'tg-2', 'tg-2',
  'com.perfecttap.removeads', 'Production', now()), 'granted', 'C1: a paid transaction is still processed');

-- ---------- economy containment (rollback/20261125200000) effects ----------
select pg_temp.activate('balanced-premium-rc1');
update private.economy_shop_items set enabled = true where config_version = 'balanced-premium-rc1';
select set_config('pt.ticket', 'INC-2', true), set_config('pt.reason', 'pgtap economy containment drill', true);
-- body of supabase/rollback/20261125200000_economy_containment.sql (psql variables inlined, no begin/commit)
do $$
declare rt private.economy_runtime; ctl text; env text; n int := 0;
begin
  -- Every activated environment (20261204100000: one runtime row per environment).
  foreach env in array array['Production', 'Sandbox'] loop
    select * into rt from private.economy_runtime where environment = env for update;
    continue when rt.mode not in ('authoritative', 'contained');
    n := n + 1;
    if rt.mode = 'authoritative' then
      perform private.economy_transition('contained', rt.state_version, current_setting('pt.reason'), null, null,
                                         current_setting('pt.operator'),
                                         current_setting('pt.ticket') || ':contain-' || lower(env), env);
    end if;
    foreach ctl in array array['cosmetic_purchases_enabled', 'sales_enabled'] loop
      select * into rt from private.economy_runtime where environment = env for update;
      perform private.set_economy_control(ctl, 'false'::jsonb, rt.state_version, current_setting('pt.reason'),
                                          current_setting('pt.operator'),
                                          current_setting('pt.ticket') || ':' || ctl || '-' || lower(env), env);
    end loop;
  end loop;
  if n = 0 then
    raise exception 'economy containment applies to an activated economy (no environment is activated); use the purchase containment';
  end if;
end $$;

select is((select mode from private.economy_runtime where environment = 'Production'), 'contained', 'economy containment: mode contained');
select ok((select active from private.economy_configs where version = 'balanced-premium-rc1'),
  'economy containment keeps the approved config (coins stay pinned)');
select is((select count(*)::int from private.support_actions where ticket like 'INC-2:%'), 3,
  'containment transition and the activated environment''s switches are audited (Sandbox runtime still legacy)');
select throws_like($$ select private.economy_transition('legacy', pg_temp.sv(), 'never back to legacy') $$,
  '%illegal transition contained -> legacy%', 'containment can never fall back to legacy');
select pg_temp.as_user('dddddddd-0000-0000-0000-000000000001');
select throws_ok($$ select public.submit_economy_event(gen_random_uuid(), 'wheel', '{}'::jsonb) $$, 'P0001', 'economy_contained',
  'contained: submit_economy_event refused (retryable)');
select throws_ok($$ select public.claim_daily_economy_reward(gen_random_uuid()) $$, 'P0001', 'economy_contained',
  'contained: remaining economy RPCs fail economy_contained');
select throws_ok($$ select public.purchase_economy_item(gen_random_uuid(), 'theme_neon') $$, 'P0001', 'economy_contained',
  'contained: coin purchases refused');
select pg_temp.as_admin();
select is(public.record_verified_purchase('dddddddd-0000-0000-0000-000000000001', 'tg-3', 'tg-3',
  'com.perfecttap.removeads', 'Production', now()), 'granted', 'contained: StoreKit purchases are still processed (C1)');

select * from finish();
rollback;
