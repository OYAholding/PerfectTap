-- pgTAP: adversarial client calls against the 1.2.0 economy in every mode
-- (legacy, activating, authoritative, contained): direct purchase RPCs, forged
-- Studio ownership (save_profile, legacy claim / link), inflated coins, 1.1.x and
-- fake-build payloads, anon access, QA-01 replay, bundle proration, loadout.
-- Run: supabase test db --local
begin;
create extension if not exists pgtap with schema extensions;
do $$
declare s text;
begin
  select n.nspname into s from pg_extension e join pg_namespace n on n.oid = e.extnamespace where e.extname = 'pgtap';
  perform set_config('search_path', 'public, ' || quote_ident(coalesce(s, 'extensions')), false);
end $$;
select plan(73);

insert into auth.users (id, email, aud, role) values
  ('adadadad-0000-0000-0000-000000000001', 'adv1@test.local', 'authenticated', 'authenticated'),
  ('adadadad-0000-0000-0000-000000000002', 'adv2@test.local', 'authenticated', 'authenticated'),
  ('adadadad-0000-0000-0000-000000000003', 'adv3@test.local', 'authenticated', 'authenticated'),
  ('adadadad-0000-0000-0000-000000000004', 'adv4@test.local', 'authenticated', 'authenticated'),
  ('adadadad-0000-0000-0000-000000000005', 'adv5@test.local', 'authenticated', 'authenticated'),
  ('adadadad-0000-0000-0000-000000000006', 'adv6@test.local', 'authenticated', 'authenticated'),
  ('adadadad-0000-0000-0000-000000000007', 'adv7@test.local', 'authenticated', 'authenticated');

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
create function pg_temp.data(uid uuid) returns jsonb language sql security definer as $$
  select data from private.profile_data where id = uid
$$;
create function pg_temp.owned(uid uuid) returns jsonb language sql security definer as $$
  select coalesce(data->'owned_items', '[]'::jsonb) from private.profile_data where id = uid
$$;
create function pg_temp.bal(uid uuid) returns bigint language sql security definer as $$
  select confirmed_balance from private.economy where user_id = uid
$$;
create function pg_temp.coins(uid uuid) returns bigint language sql security definer as $$
  select (data->>'coins')::bigint from private.profile_data where id = uid
$$;
create function pg_temp.studio(uid uuid) returns int language sql security definer as $$
  select count(*)::int from private.profile_data pd, jsonb_array_elements_text(pd.data->'owned_items') x
  where pd.id = uid and private.is_protected_item_id(x)
$$;
create function pg_temp.status(uid uuid) returns text language sql security definer as $$
  select legacy_status from private.economy where user_id = uid
$$;
create function pg_temp.debits(uid uuid) returns int language sql security definer as $$
  select count(*)::int from private.economy_events where user_id = uid and source = 'shop_purchase'
$$;
-- A 1.1.x-shaped payload and the same payload claiming a fake, newer client.
create function pg_temp.payload_11(extra jsonb default '{}'::jsonb) returns jsonb language sql as $$
  select jsonb_build_object('coins', 99999999, 'level', 3, 'xp', 10,
    'owned_items', jsonb_build_array('theme_neon', 'quack_attack.tapButton', 'boom_mode.haptics', 'bundle.quack_attack'),
    'equipped_theme', 'neon', 'equipped_cosmetics', jsonb_build_object('tapButton', 'quack_attack.tapButton')) || extra
$$;
create function pg_temp.payload_fake_build(extra jsonb default '{}'::jsonb) returns jsonb language sql as $$
  select pg_temp.payload_11(extra) || jsonb_build_object('app_build', 999999, 'client_version', '9.9.9',
    'economy_mode', 'authoritative', 'cosmetic_purchases_enabled', true, 'is_test_account', false,
    'legacy_status', 'accepted')
$$;
create function pg_temp.legacy_doc() returns jsonb language sql as $$
  select '{"username":"forged_link","coins":300,"owned_items":["theme_fire","quack_attack.tapButton","purrfect_tap.haptics","bundle.boom_mode"],"equipped_cosmetics":{"tapButton":"quack_attack.tapButton"}}'::jsonb
$$;

-- =========================== anon ===========================
select pg_temp.as_admin();
select ok(not has_function_privilege('anon', 'public.get_client_policy()', 'EXECUTE')
  and not has_function_privilege('anon', 'public.purchase_economy_item(uuid,text)', 'EXECUTE')
  and not has_function_privilege('anon', 'public.purchase_economy_bundle(uuid,text)', 'EXECUTE')
  and not has_function_privilege('anon', 'public.submit_economy_event(uuid,text,jsonb)', 'EXECUTE')
  and not has_function_privilege('anon', 'public.claim_daily_economy_reward(uuid)', 'EXECUTE')
  and not has_function_privilege('anon', 'public.get_my_economy_state()', 'EXECUTE')
  and not has_function_privilege('anon', 'public.save_profile(jsonb)', 'EXECUTE'),
  'anon has no EXECUTE on the policy or any economy RPC');
select pg_temp.as_anon();
select throws_ok($$ select public.purchase_economy_item(gen_random_uuid(), 'quack_attack.tapButton') $$, '42501', null,
  'anon purchase call refused');
select throws_ok($$ select public.purchase_economy_bundle(gen_random_uuid(), 'bundle.quack_attack') $$, '42501', null,
  'anon bundle call refused');

-- =========================== LEGACY ===========================
select pg_temp.as_admin();
update private.iap_products set enabled = true;
select pg_temp.as_user('adadadad-0000-0000-0000-000000000001');
select save_profile('{"username":"adv_one","coins":0}'::jsonb);
select pg_temp.as_user('adadadad-0000-0000-0000-000000000002');
select save_profile('{"username":"adv_two","coins":10000}'::jsonb);
select pg_temp.as_user('adadadad-0000-0000-0000-000000000004');
select save_profile('{"username":"adv_four","coins":100,"owned_items":["theme_neon","avatar_cool"]}'::jsonb);
select pg_temp.as_admin();
select public.record_verified_purchase('adadadad-0000-0000-0000-000000000004', 'adv-skin', 'adv-skin',
  'com.perfecttap.skin.glitchmode', 'Production', now());

select pg_temp.as_user('adadadad-0000-0000-0000-000000000001');
select throws_ok($$ select purchase_economy_item(gen_random_uuid(), 'quack_attack.tapButton') $$, 'P0001', 'economy_disabled',
  'legacy: direct item purchase refused (economy_disabled)');
select throws_ok($$ select purchase_economy_bundle(gen_random_uuid(), 'bundle.quack_attack') $$, 'P0001', 'economy_disabled',
  'legacy: direct bundle purchase refused (economy_disabled)');
select throws_ok($$ select purchase_economy_item(gen_random_uuid(), 'theme_neon') $$, 'P0001', 'economy_disabled',
  'legacy: no coin purchase of any kind, never a legacy fallback');
select is(pg_temp.coins('adadadad-0000-0000-0000-000000000001')::text || ':' || pg_temp.studio('adadadad-0000-0000-0000-000000000001'),
  '0:0', 'legacy: refused calls debit nothing and grant nothing');

-- forged Studio ownership through save_profile (1.1.x payload and fake build)
select pg_temp.as_user('adadadad-0000-0000-0000-000000000003');
select save_profile(pg_temp.payload_11('{"username":"adv_three"}'::jsonb) || '{"coins":50}'::jsonb);
select is(pg_temp.owned('adadadad-0000-0000-0000-000000000003'), '["theme_neon"]'::jsonb,
  'legacy: forged Studio + bundle ids stripped, the 1.1 coin-shop item kept');
select is(pg_temp.data('adadadad-0000-0000-0000-000000000003')->'equipped_cosmetics', '{}'::jsonb,
  'legacy: a loadout pointing at an unowned Studio id is dropped');
select save_profile(pg_temp.payload_11());
select ok(pg_temp.coins('adadadad-0000-0000-0000-000000000003') <= 50 + 30000 + 1000,
  'legacy: inflated coins stay inside the hourly budget (1.1 rule)');
create temp table legacy_11b on commit drop as select pg_temp.data('adadadad-0000-0000-0000-000000000003') as d;
select save_profile(pg_temp.payload_fake_build());
select is(pg_temp.data('adadadad-0000-0000-0000-000000000003') - array['app_build','client_version','economy_mode',
  'cosmetic_purchases_enabled','is_test_account','legacy_status'],
  (select d from legacy_11b), 'legacy: a payload claiming a fake high build gets exactly the 1.1.x result');
select is(pg_temp.studio('adadadad-0000-0000-0000-000000000003'), 0, 'legacy: still no Studio id');

-- a non-array owned_items is never stored (it would hide ids from the guard)
select pg_temp.as_user('adadadad-0000-0000-0000-000000000007');
select save_profile('{"username":"adv_seven","owned_items":{"x":"quack_attack.tapButton"}}'::jsonb);
select is(pg_temp.owned('adadadad-0000-0000-0000-000000000007'), '[]'::jsonb, 'non-array owned_items stored as []');
select pg_temp.as_admin();
update private.profile_data set data = data || '{"owned_items":"quack_attack.tapButton"}'::jsonb
where id = 'adadadad-0000-0000-0000-000000000007';
select is(pg_temp.data('adadadad-0000-0000-0000-000000000007')->'owned_items', '[]'::jsonb,
  'non-array owned_items written by direct SQL becomes []');

-- forged Studio ownership through a legacy claim / account link (JIT document)
select pg_temp.as_admin();
select is(public.claim_legacy_profile_fresh('adadadad-0000-0000-0000-000000000005', 'fb_adv_forge_1', pg_temp.legacy_doc())->>'status',
  'claimed', 'legacy: JIT claim proceeds');
select ok(pg_temp.studio('adadadad-0000-0000-0000-000000000005') = 0
  and pg_temp.owned('adadadad-0000-0000-0000-000000000005') ? 'theme_fire'
  and pg_temp.data('adadadad-0000-0000-0000-000000000005')->'equipped_cosmetics' = '{}'::jsonb,
  'legacy: a claimed document cannot carry Studio ownership or a Studio loadout');

-- =========================== ACTIVATING ===========================
update private.economy_configs set approved_by = 'pgtap', approved_at = now() where version = 'cosmetic-studio-rc1';
select private.economy_transition('activating', pg_temp.sv(), 'pgtap activation on cosmetics', 'cosmetic-studio-rc1');
select pg_temp.as_user('adadadad-0000-0000-0000-000000000001');
select throws_ok($$ select purchase_economy_item(gen_random_uuid(), 'quack_attack.tapButton') $$, 'P0001', 'economy_transition',
  'activating: item purchase refused (economy_transition)');
select throws_ok($$ select purchase_economy_bundle(gen_random_uuid(), 'bundle.quack_attack') $$, 'P0001', 'economy_transition',
  'activating: bundle purchase refused (economy_transition)');
select throws_ok($$ select save_profile(pg_temp.payload_fake_build()) $$, 'P0001', 'economy_transition',
  'activating: forged save refused as a whole');
select is(pg_temp.coins('adadadad-0000-0000-0000-000000000001')::text || ':' || pg_temp.studio('adadadad-0000-0000-0000-000000000001'),
  '0:0', 'activating: nothing applied (coins, Studio ids)');
select throws_ok($$ select submit_economy_event(gen_random_uuid(), 'wheel', '{}'::jsonb) $$, 'P0001', 'economy_transition',
  'activating: grants refused');
select pg_temp.as_admin();
select throws_ok($$ select public.claim_legacy_profile_fresh('adadadad-0000-0000-0000-000000000006', 'fb_adv_forge_2', pg_temp.legacy_doc()) $$,
  'P0001', 'economy_transition', 'activating: legacy claims / links are frozen');
do $$
declare run uuid := (select reconcile_run_id from private.economy_runtime where environment = 'Production'); n int;
begin
  loop
    select count(*) into n from private.economy_reconcile_batch(run, 1000);
    exit when n = 0;
  end loop;
end $$;
select private.economy_transition('authoritative', pg_temp.sv(), 'pgtap cutover on cosmetics');

-- =========================== AUTHORITATIVE ===========================
update private.economy_shop_items set enabled = true where config_version = 'cosmetic-studio-rc1';
update private.economy_shop_items set enabled = false
where config_version = 'cosmetic-studio-rc1' and item_id = 'boom_mode.haptics';
update private.economy_bundles set enabled = true
where config_version = 'cosmetic-studio-rc1' and bundle_id in ('bundle.quack_attack', 'bundle.purrfect_tap');
select is(private.support_adjust_balance('adadadad-0000-0000-0000-000000000001', 20000, 'pgtap', 'ADV-1',
  'test balance for adversarial purchases')->>'status', 'applied', 'buyer funded through the audited ledger');
select is((select legacy_status from private.economy where user_id = 'adadadad-0000-0000-0000-000000000002'), 'review',
  'a 10,000-coin legacy balance is classified review');
select ok(pg_temp.owned('adadadad-0000-0000-0000-000000000004') ?& array['theme_neon', 'avatar_cool', 'theme_glitch'],
  'existing legitimate ownership (coin-shop items, IAP skin) survives the activation');

-- switch off
select pg_temp.as_user('adadadad-0000-0000-0000-000000000001');
select throws_ok($$ select purchase_economy_item('a0000000-0000-0000-0000-000000000001', 'quack_attack.tapButton') $$,
  'P0001', 'cosmetic_purchases_disabled', 'switch off: Studio item refused');
select throws_ok($$ select purchase_economy_bundle('a0000000-0000-0000-0000-000000000002', 'bundle.quack_attack') $$,
  'P0001', 'cosmetic_purchases_disabled', 'switch off: bundle refused');
select is(pg_temp.bal('adadadad-0000-0000-0000-000000000001')::text || ':' || pg_temp.studio('adadadad-0000-0000-0000-000000000001')
  || ':' || pg_temp.debits('adadadad-0000-0000-0000-000000000001'), '20000:0:0', 'switch off: no debit, no grant');
select pg_temp.as_admin();
select private.set_economy_control('cosmetic_purchases_enabled', 'true'::jsonb, pg_temp.sv(), 'pgtap open cosmetic sales');

select pg_temp.as_user('adadadad-0000-0000-0000-000000000001');
select is(public.get_client_policy()->>'cosmeticPurchasesEnabled', 'true', 'policy reports the open switch');
select throws_ok($$ select public.purchase_economy_item(gen_random_uuid(), 'quack_attack.tapButton', 1) $$, '42883', null,
  'forged price: there is no price argument to forge');
select throws_ok($$ select private.purchase_economy_item('adadadad-0000-0000-0000-000000000001', gen_random_uuid(), 'quack_attack.tapButton') $$,
  '42501', null, 'the core purchase function is not client callable');
select is(purchase_economy_item('a0000000-0000-0000-0000-000000000003', 'quack_attack.tapButton')->>'status', 'applied',
  'a real Studio purchase works');
select is(pg_temp.bal('adadadad-0000-0000-0000-000000000001'), 19000::bigint, 'charged the server catalog price (1000)');
select throws_ok($$ select purchase_economy_item(gen_random_uuid(), 'boom_mode.haptics') $$, 'P0001', 'item_unavailable',
  'a disabled item is refused');
select throws_ok($$ select purchase_economy_bundle(gen_random_uuid(), 'bundle.boom_mode') $$, 'P0001', 'item_unavailable',
  'a disabled bundle is refused');
select throws_ok($$ select purchase_economy_item(gen_random_uuid(), 'nope.tapButton') $$, 'P0001', 'item_unavailable',
  'an unknown id is refused');
select is(pg_temp.bal('adadadad-0000-0000-0000-000000000001'), 19000::bigint, 'refused purchases debit nothing');

-- QA-01: same key, cheaper item first, then a pricier one
select is(purchase_economy_item('a0000000-0000-0000-0000-000000000004', 'purrfect_tap.missEffect')->>'status', 'applied',
  'QA-01: cheap item bought under key K');
select throws_ok($$ select purchase_economy_item('a0000000-0000-0000-0000-000000000004', 'purrfect_tap.tapButton') $$,
  'P0001', 'invalid_payload', 'QA-01: key K replayed for a pricier item is refused');
select ok(pg_temp.bal('adadadad-0000-0000-0000-000000000001') = 18600
  and not (pg_temp.owned('adadadad-0000-0000-0000-000000000001') ? 'purrfect_tap.tapButton'),
  'QA-01: the replay charges nothing and grants nothing');

-- bundles: proration, replay, key reuse
select is((purchase_economy_bundle('a0000000-0000-0000-0000-000000000005', 'bundle.quack_attack')->>'charged')::bigint,
  3068::bigint, 'bundle prorated by missing list value: 3750 x 4500 / 5500');
select is((purchase_economy_bundle('a0000000-0000-0000-0000-000000000006', 'bundle.purrfect_tap')->>'charged')::bigint,
  3477::bigint, 'second bundle prorated: 3750 x 5100 / 5500');
select is(pg_temp.bal('adadadad-0000-0000-0000-000000000001'), (18600 - 3068 - 3477)::bigint, 'each bundle charged once');
select is(purchase_economy_bundle('a0000000-0000-0000-0000-000000000005', 'bundle.quack_attack')->>'status', 'duplicate',
  'bundle replay with the same key is a duplicate');
select throws_ok($$ select purchase_economy_bundle('a0000000-0000-0000-0000-000000000005', 'bundle.purrfect_tap') $$,
  'P0001', 'invalid_payload', 'a bundle key reused for another bundle is refused');
select is(purchase_economy_bundle('a0000000-0000-0000-0000-000000000007', 'bundle.quack_attack')->>'status', 'already_owned',
  'a second purchase of a complete bundle is already_owned');
select is(pg_temp.debits('adadadad-0000-0000-0000-000000000001'), 4, 'exactly four debits (2 items + 2 bundles)');
select is(pg_temp.studio('adadadad-0000-0000-0000-000000000001'), 18, 'eighteen paid Studio items owned');
-- A Sandbox coin purchase flags the buyer as a test account (App Review / TestFlight
-- shape); a test account can still buy Studio items, it is only kept off competitive surfaces.
select pg_temp.as_admin();
select is(public.record_verified_purchase('adadadad-0000-0000-0000-000000000001', 'adv-sbx-1', 'adv-sbx-1',
  'com.perfecttap.coins.500', 'Sandbox', now()), 'environment_mismatch',
  'a Sandbox coin pack on a Production account is a mismatch (owner policy 2026-12-03)');
select ok(private.env_of('adadadad-0000-0000-0000-000000000001') = 'Production'
  and not exists (select 1 from private.economy_events where event_key = private.iap_event_key('iap_coins', 'Sandbox', 'adv-sbx-1')),
  'the buyer is not converted and nothing is credited');
select pg_temp.as_user('adadadad-0000-0000-0000-000000000001');
select is(purchase_economy_item(gen_random_uuid(), 'boom_mode.tapButton')->>'status', 'applied',
  'the Production account can still buy Studio items');

-- review account
select pg_temp.as_user('adadadad-0000-0000-0000-000000000002');
select is(public.get_client_policy()->>'accountStatus', 'review', 'policy: review account');
select throws_ok($$ select purchase_economy_item(gen_random_uuid(), 'quack_attack.lifeIcon') $$, 'P0001', 'account_under_review',
  'review account: item purchase refused');
select throws_ok($$ select purchase_economy_bundle(gen_random_uuid(), 'bundle.quack_attack') $$, 'P0001', 'account_under_review',
  'review account: bundle purchase refused');
select is(pg_temp.debits('adadadad-0000-0000-0000-000000000002')::text || ':' || pg_temp.studio('adadadad-0000-0000-0000-000000000002'),
  '0:0', 'review account: no debit, no grant');

-- forged ownership, inflated coins, payload shapes after activation
create temp table a3_before on commit drop as select pg_temp.coins('adadadad-0000-0000-0000-000000000003') as c;
select pg_temp.as_user('adadadad-0000-0000-0000-000000000003');
select save_profile(pg_temp.payload_11());
select is(pg_temp.studio('adadadad-0000-0000-0000-000000000003'), 0, 'authoritative: forged Studio ids stripped');
select is(pg_temp.coins('adadadad-0000-0000-0000-000000000003') || ':' ||
          pg_temp.status('adadadad-0000-0000-0000-000000000003'),
  (select c from a3_before) || ':rejected',
  'authoritative: inflated coins on a rejected legacy account stay frozen (never raised)');
create temp table auth_11 on commit drop as select pg_temp.data('adadadad-0000-0000-0000-000000000003') as d;
select save_profile(pg_temp.payload_fake_build());
select is(pg_temp.data('adadadad-0000-0000-0000-000000000003') - array['app_build','client_version','economy_mode',
  'cosmetic_purchases_enabled','is_test_account','legacy_status'],
  (select d from auth_11), 'authoritative: a fake high build gets exactly the 1.1.x result');
select pg_temp.as_user('adadadad-0000-0000-0000-000000000001');
select save_profile('{"coins":99999999,"owned_items":["badge_custom"]}'::jsonb);
select ok(pg_temp.coins('adadadad-0000-0000-0000-000000000001') = pg_temp.bal('adadadad-0000-0000-0000-000000000001')
  and pg_temp.studio('adadadad-0000-0000-0000-000000000001') = 19,
  'authoritative: coins pinned and paid Studio items survive a stale client list');
select pg_temp.as_admin();
select is(public.claim_legacy_profile_fresh('adadadad-0000-0000-0000-000000000006', 'fb_adv_forge_2', pg_temp.legacy_doc())->>'status',
  'claimed', 'authoritative: JIT claim proceeds');
select ok(pg_temp.studio('adadadad-0000-0000-0000-000000000006') = 0
  and (select legacy_status from private.economy where user_id = 'adadadad-0000-0000-0000-000000000006') = 'review',
  'authoritative: a linked document carries no Studio id and goes to review');

-- loadout (contract §6)
select pg_temp.as_user('adadadad-0000-0000-0000-000000000001');
select save_profile(jsonb_build_object('owned_items', pg_temp.owned('adadadad-0000-0000-0000-000000000001'),
  'equipped_cosmetics', jsonb_build_object('tapButton', 'quack_attack.tapButton', 'tapSound', 'boom_mode.tapSound',
    'lifeIcon', 'quack_attack.tapButton', 'bogusSlot', 'quack_attack.bogusSlot', 'haptics', 'default.haptics',
    'missEffect', 7)));
select is(pg_temp.data('adadadad-0000-0000-0000-000000000001')->'equipped_cosmetics',
  '{"tapButton":"quack_attack.tapButton","haptics":"default.haptics"}'::jsonb,
  'loadout: unknown slot, wrong-slot id, unowned id and non-string dropped; owned id and Classic default kept');
select is(pg_temp.studio('adadadad-0000-0000-0000-000000000001'), 19, 'loadout never grants anything');
select pg_temp.as_admin();
select is((select count(*)::int from private.economy_events where user_id = 'adadadad-0000-0000-0000-000000000001'
           and kind = 'loadout_sanitized'), 1, 'dropped loadout entries are logged');
select pg_temp.as_user('adadadad-0000-0000-0000-000000000001');
select save_profile('{"equipped_cosmetics":{"tapButton":"quack_attack.tapButton","haptics":"default.haptics","tapSound":"boom_mode.tapSound"}}'::jsonb);
select pg_temp.as_admin();
select is((select count(*)::int from private.economy_events where user_id = 'adadadad-0000-0000-0000-000000000001'
           and kind = 'loadout_sanitized'), 1, 're-sending an already stripped entry logs nothing new (stored loadout unchanged)');
select pg_temp.as_user('adadadad-0000-0000-0000-000000000001');
select save_profile('{"username":"adv_one"}'::jsonb);
select is(pg_temp.data('adadadad-0000-0000-0000-000000000001')->'equipped_cosmetics',
  '{"tapButton":"quack_attack.tapButton","haptics":"default.haptics"}'::jsonb, 'loadout: an absent key keeps the stored loadout');
select save_profile('{"equipped_cosmetics":"quack_attack.tapButton"}'::jsonb);
select is(pg_temp.data('adadadad-0000-0000-0000-000000000001')->'equipped_cosmetics',
  '{"tapButton":"quack_attack.tapButton","haptics":"default.haptics"}'::jsonb, 'loadout: a non-object is ignored');
select save_profile(jsonb_build_object('equipped_cosmetics',
  (select jsonb_object_agg('k' || g, 'default.haptics') from generate_series(1, 33) g)));
select is(pg_temp.data('adadadad-0000-0000-0000-000000000001')->'equipped_cosmetics',
  '{"tapButton":"quack_attack.tapButton","haptics":"default.haptics"}'::jsonb, 'loadout: more than 32 keys is ignored');

-- =========================== CONTAINED ===========================
select pg_temp.as_admin();
select private.economy_transition('contained', pg_temp.sv(), 'pgtap contain cosmetics economy');
create temp table before_c on commit drop as select pg_temp.bal('adadadad-0000-0000-0000-000000000001') as b;
select pg_temp.as_user('adadadad-0000-0000-0000-000000000001');
select throws_ok($$ select purchase_economy_item(gen_random_uuid(), 'quack_attack.lifeIcon') $$, 'P0001', 'economy_contained',
  'contained: item purchase refused');
select throws_ok($$ select purchase_economy_bundle(gen_random_uuid(), 'bundle.quack_attack') $$, 'P0001', 'economy_contained',
  'contained: bundle purchase refused');
select throws_ok($$ select submit_economy_event(gen_random_uuid(), 'wheel', '{}'::jsonb) $$, 'P0001', 'economy_contained',
  'contained: gameplay grants refused');
select save_profile('{"coins":99999999,"owned_items":["boom_mode.tapSound"]}'::jsonb);
select pg_temp.as_admin();
select ok(pg_temp.coins('adadadad-0000-0000-0000-000000000001') = (select b from before_c)
  and pg_temp.bal('adadadad-0000-0000-0000-000000000001') = (select b from before_c)
  and not (pg_temp.owned('adadadad-0000-0000-0000-000000000001') ? 'boom_mode.tapSound')
  and pg_temp.owned('adadadad-0000-0000-0000-000000000001') ? 'boom_mode.tapButton',
  'contained: coins pinned, forged Studio id stripped, paid one kept, no debit');
select throws_ok($$ select public.record_verified_rewarded_claim('adadadad-0000-0000-0000-000000000001', gen_random_uuid(),
  'home_rewarded', 'adv-ad-1') $$, 'P0001', 'economy_contained', 'contained: SSV grants refused');

select * from finish();
rollback;
