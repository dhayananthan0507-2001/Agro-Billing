-- Agro POS — Phase 7 Step 4 test: stock_alerts + dashboard_stats (low-stock rule, expired vs expiring soon, India date, batch-cost stock value,
-- roles, cashier cost privacy, shop isolation, limits, consistency with Reports).
-- Run in the Supabase SQL Editor AFTER running phase7_step4_alerts.sql.
--
-- BEFORE RUNNING: replace the two emails below with the logins of two DIFFERENT shops (Shop A and Shop B), then Run.
-- You get one table of PASS/FAIL rows. The test creates 'ZZ_TEST ...' products and batches, compares numbers BEFORE and AFTER (so your real data does not
-- disturb the result), temporarily sets Shop A's alert settings to 10 / 30 (and removes Shop B's settings row for one check), temporarily gives the Shop B
-- login a manager and a cashier role in Shop A, then puts the settings VALUES and the roles back and DELETES what it created. (The settings row has an automatic
-- 'last updated' time; it will show the time this test ran.) One transaction: an unexpected error rolls it all back.

create or replace function pg_temp.try(q text) returns text language plpgsql as $$
declare n bigint;
begin execute q; get diagnostics n = row_count; return 'OK rows=' || n;
exception when others then return 'ERR ' || sqlstate || ' ' || sqlerrm;
end $$;
create or replace function pg_temp.jx(q text) returns jsonb language plpgsql as $$
declare r jsonb;
begin execute q into r; return r;
exception when others then return jsonb_build_object('error', sqlstate || ' ' || sqlerrm);
end $$;
create or replace function pg_temp.nz(s text) returns text language sql immutable as
$$ select regexp_replace(regexp_replace(s, '(\.\d*[1-9])0+(?!\d)', '\1', 'g'), '\.0+(?!\d)', '', 'g') $$;
create or replace function pg_temp.c(t text, e text, g text) returns table(test text, expected text, got text, verdict text) language sql as
$$ select t, e, g, case when pg_temp.nz(g) is not distinct from pg_temp.nz(e) or g like e then 'PASS' else 'FAIL' end $$;
create or replace function pg_temp.login(u uuid) returns void language plpgsql as $$
begin
  perform set_config('request.jwt.claims', json_build_object('sub', u, 'role', 'authenticated')::text, true);
  perform set_config('request.jwt.claim.sub', u::text, true);
  execute 'set local role authenticated';
end $$;
create or replace function pg_temp.sa(c uuid, l int default 200) returns jsonb language sql as $$ select pg_temp.jx(format('select public.stock_alerts(%L, %s)', c, l)) $$;
create or replace function pg_temp.ds(c uuid) returns jsonb language sql as $$ select pg_temp.jx(format('select public.dashboard_stats(%L)', c)) $$;
create or replace function pg_temp.n(j jsonb, k text) returns numeric language sql as $$ select (j->'counts'->>k)::numeric $$;       -- a count from stock_alerts
create or replace function pg_temp.dn(j jsonb, k text) returns numeric language sql as $$ select (j->>k)::numeric $$;                -- a number from dashboard_stats
create or replace function pg_temp.names(j jsonb) returns text language sql as
$$ select coalesce(string_agg(e->>'product_name', ',' order by e->>'product_name'), '') from jsonb_array_elements(case when jsonb_typeof(j) = 'array' then j else '[]'::jsonb end) e where e->>'product_name' like 'ZZ\_TEST%' $$;
create or replace function pg_temp.bn(j jsonb) returns text language sql as
$$ select coalesce(string_agg((e->>'product_name') || ':' || (e->>'batch_number') || ':' || (e->>'days'), ',' order by e->>'batch_number'), '') from jsonb_array_elements(case when jsonb_typeof(j) = 'array' then j else '[]'::jsonb end) e where e->>'product_name' like 'ZZ\_TEST%' $$;
create or replace function pg_temp.lv(j jsonb) returns text language sql as
$$ select coalesce(string_agg((e->>'product_name') || ':' || (e->>'threshold') || ':' || (e->>'uses_default'), ',' order by e->>'product_name'), '') from jsonb_array_elements(case when jsonb_typeof(j) = 'array' then j else '[]'::jsonb end) e where e->>'product_name' like 'ZZ\_TEST%' $$;
create or replace function pg_temp.exp(v text[]) returns text language sql as $$ select string_agg(x, ',' order by x) from unnest(v) x $$;

create or replace function pg_temp.step4_test() returns table(test text, expected text, got text, verdict text)
language plpgsql as $$
declare
  email_a text := 'CHANGE_ME_shop_a@example.com';   -- <<< Shop A login email
  email_b text := 'CHANGE_ME_shop_b@example.com';   -- <<< Shop B login email
  ua uuid; ub uuid; ca uuid; cb uuid; today date := public.today_ist(); cat_a uuid; cat_b uuid; had_b_member boolean; b_role text;
  sa_rec public.company_settings%rowtype; sb_rec public.company_settings%rowtype; sa_had boolean; sb_had boolean;
  pid uuid; pe uuid; pv uuid; pm uuid; bex1 uuid;
  b0 jsonb; d0 jsonb; ov2 jsonb; r jsonb; d jsonb; o jsonb; m jsonb; cs jsonb; dsb jsonb; v0 numeric; sv0 numeric; ov jsonb; n bigint; tmp text; z0 jsonb; z1 jsonb; z2 jsonb; zd0 jsonb; zd1 jsonb; zd2 jsonb;
  mv0 bigint; au0 bigint;
begin
  select id into ua from auth.users where lower(email) = lower(email_a);
  select id into ub from auth.users where lower(email) = lower(email_b);
  if ua is null or ub is null then raise exception 'Could not find one of the two emails in auth.users. Edit email_a / email_b.'; end if;
  select company_id into ca from public.company_members where user_id = ua limit 1;
  select company_id into cb from public.company_members where user_id = ub and role = 'owner' limit 1;
  if ca is null or cb is null then raise exception 'One of the accounts has no shop yet (log in once first).'; end if;
  if ca = cb then raise exception 'Both emails belong to the same shop. Use two different shops.'; end if;
  select role into b_role from public.company_members where company_id = ca and user_id = ub; had_b_member := b_role is not null;
  delete from public.inventory_movements where product_id in (select id from public.products where product_name like 'ZZ\_TEST%');
  delete from public.products where product_name like 'ZZ\_TEST%';  delete from public.categories where name like 'ZZ\_TEST%';

  -- settings: remember, then make Shop A deterministic (default low level 10, expiry window 30 days)
  select * into sa_rec from public.company_settings where company_id = ca; sa_had := found;
  if sa_had then update public.company_settings set low_stock_threshold = 10, expiry_alert_days = 30 where company_id = ca;
  else insert into public.company_settings(company_id) values (ca); end if;
  select * into sb_rec from public.company_settings where company_id = cb; sb_had := found;

  perform pg_temp.login(ua);
  b0 := pg_temp.sa(ca); d0 := pg_temp.ds(ca); ov := pg_temp.jx(format('select public.report_overview(%L, %L, %L)', ca, today - 30, today));
  reset role;
  v0 := coalesce((d0->>'stock_value')::numeric, 0);

  -- seed (table owner). Shop A: thresholds, an archived product, a product with no inventory row, a product with three small batches, batches around the expiry boundary, batches with costs
  insert into public.categories(company_id, name) values (ca, 'ZZ_TEST Cat') returning id into cat_a;
  insert into public.categories(company_id, name) values (cb, 'ZZ_TEST Cat') returning id into cat_b;
  create temp table zp(name text, minimum numeric, qty numeric, active boolean, inv boolean) on commit drop;
  insert into zp values ('ZZ_TEST Own-min low', 20, 15, true, true), ('ZZ_TEST Own-min ok', 20, 25, true, true), ('ZZ_TEST Default low', 0, 8, true, true), ('ZZ_TEST Default ok', 0, 11, true, true),
    ('ZZ_TEST Default boundary', 0, 10, true, true), ('ZZ_TEST Out own-min', 5, 0, true, true), ('ZZ_TEST Out default', 0, 0, true, true), ('ZZ_TEST Archived low', 0, 1, false, true), ('ZZ_TEST No inventory row', 0, 0, true, false);
  insert into public.products(company_id, category_id, product_name, unit, selling_price, purchase_price, minimum_stock, is_active)
    select ca, cat_a, name, 'Kg', 50, 99, minimum, active from zp;
  insert into public.inventory(company_id, product_id, quantity) select ca, p.id, z.qty from zp z join public.products p on p.product_name = z.name and p.company_id = ca where z.inv;
  -- multi-batch product (three small batches, ONE product): must count once in "low"
  insert into public.products(company_id, category_id, product_name, unit, selling_price, purchase_price, minimum_stock) values (ca, cat_a, 'ZZ_TEST Multi-batch', 'Kg', 50, 99, 0) returning id into pm;
  insert into public.inventory(company_id, product_id, quantity) values (ca, pm, 5);
  insert into public.product_batches(company_id, product_id, batch_number, quantity) values (ca, pm, 'M1', 2), (ca, pm, 'M2', 2), (ca, pm, 'M3', 1);
  -- expiry product: boundaries around today (India date) and the 30-day window
  insert into public.products(company_id, category_id, product_name, unit, selling_price, purchase_price, minimum_stock) values (ca, cat_a, 'ZZ_TEST Batchy', 'Kg', 50, 99, 0) returning id into pe;
  insert into public.inventory(company_id, product_id, quantity) values (ca, pe, 29);
  insert into public.product_batches(company_id, product_id, batch_number, quantity, purchase_price, expiry_date) values
    (ca, pe, 'E1', 5, 7, today - 1), (ca, pe, 'E2', 3, null, today - 30), (ca, pe, 'E3', 4, null, today), (ca, pe, 'E4', 2, null, today + 30),
    (ca, pe, 'E5', 6, null, today + 31), (ca, pe, 'E6', 0, null, today - 1), (ca, pe, 'E7', 9, null, null);
  select id into bex1 from public.product_batches where product_id = pe and batch_number = 'E1';
  -- valuation product: batch costs 10 x 12.5 + 4 x 30 = 245; 5 units without a cost are not valued; the PRODUCT price (99) must not be used
  insert into public.products(company_id, category_id, product_name, unit, selling_price, purchase_price, minimum_stock) values (ca, cat_a, 'ZZ_TEST Valued', 'Kg', 120, 99, 0) returning id into pv;
  insert into public.inventory(company_id, product_id, quantity) values (ca, pv, 19);
  insert into public.product_batches(company_id, product_id, batch_number, quantity, purchase_price) values (ca, pv, 'V1', 10, 12.5), (ca, pv, 'V2', 4, 30), (ca, pv, 'V3', 5, 0);
  -- Shop B: one low product (must never appear for Shop A)
  insert into public.products(company_id, category_id, product_name, unit, selling_price, minimum_stock) values (cb, cat_b, 'ZZ_TEST B-low', 'Kg', 50, 0) returning id into pid;
  insert into public.inventory(company_id, product_id, quantity) values (cb, pid, 2);

  perform pg_temp.login(ua); o := pg_temp.sa(ca); d := pg_temp.ds(ca); ov2 := pg_temp.jx(format('select public.report_overview(%L, %L, %L)', ca, today - 30, today));
  ---------------- 1. low stock: own minimum, else the shop default; products counted once ----------------
  return query select * from pg_temp.c('1a. stock_alerts: low-stock products rise by 4 (own-min low, default low, default boundary 10 = low, multi-batch counted ONCE)', '4', (pg_temp.n(o, 'low') - pg_temp.n(b0, 'low'))::text);
  return query select * from pg_temp.c('1b. stock_alerts: out-of-stock products rise by 2 (own-min out, default out); archived and no-inventory-row products are not counted', '2', (pg_temp.n(o, 'out') - pg_temp.n(b0, 'out'))::text);
  return query select * from pg_temp.c('1c. the low list holds exactly those four (and not own-min ok, default ok, archived, no inventory row)', pg_temp.exp(array['ZZ_TEST Default boundary','ZZ_TEST Default low','ZZ_TEST Multi-batch','ZZ_TEST Own-min low']), pg_temp.names(o->'low'));
  return query select * from pg_temp.c('1d. thresholds: own minimum 20 for Own-min low, the shop default 10 (flagged as default) for the others', 'ZZ_TEST Default boundary:10:true,ZZ_TEST Default low:10:true,ZZ_TEST Multi-batch:10:true,ZZ_TEST Own-min low:20:false', pg_temp.lv(o->'low'));
  return query select * from pg_temp.c('1e. the out list holds exactly the two out-of-stock products', pg_temp.exp(array['ZZ_TEST Out default','ZZ_TEST Out own-min']), pg_temp.names(o->'out'));
  return query select * from pg_temp.c('1f. the multi-batch product appears ONCE in the low list (three batches, one product)', '1', (select count(*)::text from jsonb_array_elements(o->'low') e where e->>'product_name' = 'ZZ_TEST Multi-batch'));
  return query select * from pg_temp.c('1g. dashboard_stats: low_stock +4 and out_of_stock +2, the same numbers', '4|2', (pg_temp.dn(d, 'low_stock') - pg_temp.dn(d0, 'low_stock')) || '|' || (pg_temp.dn(d, 'out_of_stock') - pg_temp.dn(d0, 'out_of_stock')));
  ---------------- 2. expired vs expiring soon (India date, inclusive window) ----------------
  return query select * from pg_temp.c('2a. expired batches +2 (yesterday and 30 days ago); an empty expired batch and a batch without an expiry date are ignored', '2', (pg_temp.n(o, 'expired') - pg_temp.n(b0, 'expired'))::text);
  return query select * from pg_temp.c('2b. expiring soon +2: a batch expiring TODAY (0 days) and one exactly on day 30 (the window is inclusive); day 31 is not included', '2', (pg_temp.n(o, 'expiring_soon') - pg_temp.n(b0, 'expiring_soon'))::text);
  return query select * from pg_temp.c('2c. expired list: E1 is 1 day expired, E2 is 30 days expired (days are negative)', 'ZZ_TEST Batchy:E1:-1,ZZ_TEST Batchy:E2:-30', pg_temp.bn(o->'expired'));
  return query select * from pg_temp.c('2d. expiring-soon list: E3 today (0), E4 in 30 days', 'ZZ_TEST Batchy:E3:0,ZZ_TEST Batchy:E4:30', pg_temp.bn(o->'expiring_soon'));
  return query select * from pg_temp.c('2e. a batch is never in both lists', '0', (select count(*)::text from jsonb_array_elements(o->'expired') a join jsonb_array_elements(o->'expiring_soon') b on a->>'batch_id' = b->>'batch_id'));
  return query select * from pg_temp.c('2f. dashboard_stats: expired +2, expiring_soon +2, and the old key "expiring" = expired + expiring_soon (+4)', '2|2|4', (pg_temp.dn(d, 'expired') - pg_temp.dn(d0, 'expired')) || '|' || (pg_temp.dn(d, 'expiring_soon') - pg_temp.dn(d0, 'expiring_soon')) || '|' || (pg_temp.dn(d, 'expiring') - pg_temp.dn(d0, 'expiring')));
  return query select * from pg_temp.c('2g. the expiry window used is the shop setting (30) in both functions', '30|30', (o->>'expiry_days') || '|' || (d->>'expiry_days'));
  ---------------- 3. stock value from batch cost; hidden from cashiers ----------------
  return query select * from pg_temp.c('3a. dashboard stock_value (owner) rises by exactly 280 = 10 x 12.5 + 4 x 30 (Valued) + 5 x 7 (batch E1); 5 units without a cost are not valued and the product price 99 is never used', '280', ((d->>'stock_value')::numeric - v0)::text);
  return query select * from pg_temp.c('3b. the dashboard value equals the Reports stock value for the whole shop (report_stock_value AND the stock value shown by report_overview)', 'true', (((d->>'stock_value')::numeric = (pg_temp.jx(format('select public.report_stock_value(%L)', ca))->'totals'->>'value')::numeric) and ((d->>'stock_value')::numeric = (ov2->'stock_value'->>'value')::numeric))::text);
  return query select * from pg_temp.c('3c. the owner sees show_stock_value = true', 'true', coalesce(d->>'show_stock_value', 'missing'));
  ---------------- 4. consistency with Reports ----------------
  reset role; perform pg_temp.login(ua);
  return query select * from pg_temp.c('4a. dashboard, stock alerts and Reports agree on low / out of stock', 'true', ((pg_temp.dn(d, 'low_stock') = pg_temp.n(o, 'low')) and (pg_temp.dn(d, 'out_of_stock') = pg_temp.n(o, 'out')) and (pg_temp.dn(d, 'low_stock') = (ov2->'low_stock'->>'low')::numeric) and (pg_temp.dn(d, 'out_of_stock') = (ov2->'low_stock'->>'out')::numeric) )::text);
  return query select * from pg_temp.c('4b. ...and on expired / expiring soon (Reports read before AND after the test data)', 'true', ((pg_temp.dn(d0, 'expired') = (ov->'expiry'->>'expired')::numeric) and (pg_temp.dn(d0, 'expiring_soon') = (ov->'expiry'->>'expiring_soon')::numeric) and (pg_temp.dn(d, 'expired') = pg_temp.n(o, 'expired')) and (pg_temp.dn(d, 'expiring_soon') = pg_temp.n(o, 'expiring_soon')) and (pg_temp.dn(d, 'expired') = (ov2->'expiry'->>'expired')::numeric) and (pg_temp.dn(d, 'expiring_soon') = (ov2->'expiry'->>'expiring_soon')::numeric))::text);
  return query select * from pg_temp.c('4c. list sizes equal the counts (nothing truncated, nothing missing)', 'true', ((jsonb_array_length(o->'expired') = pg_temp.n(o, 'expired')) and (jsonb_array_length(o->'expiring_soon') = pg_temp.n(o, 'expiring_soon')) and (jsonb_array_length(o->'low') = pg_temp.n(o, 'low')) and (jsonb_array_length(o->'out') = pg_temp.n(o, 'out')))::text);
  ---------------- 5. roles: manager and cashier (the Shop B login is temporarily given those roles in Shop A) ----------------
  reset role; if had_b_member then update public.company_members set role = 'manager' where company_id = ca and user_id = ub; else insert into public.company_members(company_id, user_id, role) values (ca, ub, 'manager'); end if;
  perform pg_temp.login(ub); m := pg_temp.sa(ca); dsb := pg_temp.ds(ca);
  return query select * from pg_temp.c('5a. MANAGER sees the same counts as the owner, with costs (show_cost true, stock value shown)', 'true|true|true', ((o->'counts' = m->'counts')::text) || '|' || coalesce(m->>'show_cost', '?') || '|' || ((dsb->>'stock_value')::numeric = (d->>'stock_value')::numeric)::text);
  return query select * from pg_temp.c('5b. manager: the expired row of E1 carries cost 7 and value 35', '7|35', (select (e->>'cost') || '|' || (e->>'value') from jsonb_array_elements(m->'expired') e where e->>'product_name' = 'ZZ_TEST Batchy' and e->>'batch_number' = 'E1'));
  return query select * from pg_temp.c('5c. a manager CANNOT change the alert settings (database policy: owner only; 0 rows updated)', 'OK rows=0', pg_temp.try(format('update public.company_settings set low_stock_threshold = 3 where company_id = %L', ca)));
  reset role; update public.company_members set role = 'cashier' where company_id = ca and user_id = ub;
  perform pg_temp.login(ub); cs := pg_temp.sa(ca); dsb := pg_temp.ds(ca);
  return query select * from pg_temp.c('5d. CASHIER can view the alerts: the same four counts as the owner', 'true', ((o->'counts' = cs->'counts'))::text);
  return query select * from pg_temp.c('5e. cashier: show_cost is false and NO cost or value key exists anywhere in the response', 'false|0|0', coalesce(cs->>'show_cost', '?') || '|' || position('"cost"' in cs::text) || '|' || position('"value"' in cs::text));
  return query select * from pg_temp.c('5f. cashier dashboard: stock_value is empty (null), show_stock_value is false, and the number 245 / the owner''s value appears nowhere', 'null|false|0', coalesce((dsb->'stock_value')::text, 'missing') || '|' || coalesce(dsb->>'show_stock_value', '?') || '|' || position(((d->>'stock_value')) in dsb::text));
  return query select * from pg_temp.c('5g. cashier still gets the low / expired / expiring counts on the dashboard', 'true', (pg_temp.dn(dsb, 'low_stock') = pg_temp.dn(d, 'low_stock') and pg_temp.dn(dsb, 'expired') = pg_temp.dn(d, 'expired') and pg_temp.dn(dsb, 'expiring_soon') = pg_temp.dn(d, 'expiring_soon'))::text);
  return query select * from pg_temp.c('5h. a cashier CANNOT change the alert settings (0 rows updated)', 'OK rows=0', pg_temp.try(format('update public.company_settings set expiry_alert_days = 5 where company_id = %L', ca)));
  return query select * from pg_temp.c('5i. a cashier cannot write off stock (Step 3 rule unchanged)', 'ERR P0001 NOT_ALLOWED', pg_temp.try(format('select public.adjust_stock(%L, %L, ''damage'', 1, ''Expired'')', pe, bex1)));
  reset role; if had_b_member then update public.company_members set role = b_role where company_id = ca and user_id = ub; else delete from public.company_members where company_id = ca and user_id = ub; end if;
  ---------------- 6. shop isolation and unauthorised callers ----------------
  perform pg_temp.login(ub); r := pg_temp.sa(cb); dsb := pg_temp.ds(cb);
  return query select * from pg_temp.c('6a. Shop B owner sees ITS OWN low product, and none of Shop A''s test products', 'ZZ_TEST B-low', pg_temp.names(r->'low') || pg_temp.names(r->'out') || pg_temp.names(r->'expired') || pg_temp.names(r->'expiring_soon'));
  return query select * from pg_temp.c('6b. Shop B owner asking for Shop A: both functions refuse (NOT_ALLOWED)', 'ERR P0001 NOT_ALLOWED|ERR P0001 NOT_ALLOWED', pg_temp.try(format('select public.stock_alerts(%L)', ca)) || '|' || pg_temp.try(format('select public.dashboard_stats(%L)', ca)));
  return query select * from pg_temp.c('6c. no shop id, or an unknown shop id: NOT_ALLOWED', 'ERR P0001 NOT_ALLOWED|ERR P0001 NOT_ALLOWED|ERR P0001 NOT_ALLOWED', pg_temp.try('select public.stock_alerts(null)') || '|' || pg_temp.try(format('select public.stock_alerts(%L)', gen_random_uuid())) || '|' || pg_temp.try(format('select public.dashboard_stats(%L)', gen_random_uuid())));
  reset role; perform pg_temp.login(ua); r := pg_temp.sa(ca);
  return query select * from pg_temp.c('6d. Shop A''s response never contains Shop B''s product', '0', position('ZZ_TEST B-low' in r::text)::text);
  reset role; execute 'set local role anon';
  return query select * from pg_temp.c('6e. a caller who is not logged in is refused by both functions', 'ERR|ERR', left(pg_temp.try(format('select public.stock_alerts(%L)', ca)), 3) || '|' || left(pg_temp.try(format('select public.dashboard_stats(%L)', ca)), 3));
  reset role;
  ---------------- 7. limits ----------------
  perform pg_temp.login(ua); r := pg_temp.sa(ca, 1);
  return query select * from pg_temp.c('7a. p_limit = 1: every list has at most 1 row, the counts are still the full totals, and the limit is reported', 'true|1', ((jsonb_array_length(r->'expired') <= 1 and jsonb_array_length(r->'expiring_soon') <= 1 and jsonb_array_length(r->'low') <= 1 and jsonb_array_length(r->'out') <= 1 and r->'counts' = o->'counts'))::text || '|' || (r->>'limit'));
  return query select * from pg_temp.c('7b. an invalid limit (0, -5, 1001) is refused with INVALID_LIMIT', 'ERR P0001 INVALID_LIMIT|ERR P0001 INVALID_LIMIT|ERR P0001 INVALID_LIMIT', pg_temp.try(format('select public.stock_alerts(%L, 0)', ca)) || '|' || pg_temp.try(format('select public.stock_alerts(%L, -5)', ca)) || '|' || pg_temp.try(format('select public.stock_alerts(%L, 1001)', ca)));
  return query select * from pg_temp.c('7c. no limit given: the default 200 applies', '200', coalesce(pg_temp.jx(format('select public.stock_alerts(%L)', ca))->>'limit', 'missing'));
  ---------------- 8. India date: the same answer whatever time zone the database session uses ----------------
  z0 := pg_temp.sa(ca); zd0 := pg_temp.ds(ca);
  perform set_config('timezone', 'Pacific/Pago_Pago', true); z1 := pg_temp.sa(ca); zd1 := pg_temp.ds(ca);
  perform set_config('timezone', 'Pacific/Kiritimati', true); z2 := pg_temp.sa(ca); zd2 := pg_temp.ds(ca);
  perform set_config('timezone', 'UTC', true);
  return query select * from pg_temp.c('8a. stock_alerts gives identical lists and counts when the session time zone is UTC-11 or UTC+14 (it uses the India date, never the server date)', 'true', ((z0->'counts' = z1->'counts') and (z0->'counts' = z2->'counts') and (z0->'expired' = z1->'expired') and (z0->'expired' = z2->'expired') and (z0->'expiring_soon' = z1->'expiring_soon') and (z0->'expiring_soon' = z2->'expiring_soon'))::text);
  return query select * from pg_temp.c('8b. dashboard_stats gives identical numbers in those time zones too', 'true', ((zd0 = zd1) and (zd0 = zd2))::text);
  return query select * from pg_temp.c('8c. neither function uses the server date (current_date / now()::date) in its source', '0', (select count(*)::text from pg_proc where proname in ('stock_alerts', 'dashboard_stats') and pronamespace = 'public'::regnamespace and (pg_get_functiondef(oid) ilike '%current_date%' or pg_get_functiondef(oid) ilike '%now()::date%' or pg_get_functiondef(oid) ilike '%current_timestamp%')));
  ---------------- 9. the owner changes the settings (database-enforced, owner only) and everything follows ----------------
  r := pg_temp.jx(format('with u as (update public.company_settings set low_stock_threshold = 3 where company_id = %L returning 1) select to_jsonb(count(*)) from u', ca));
  return query select * from pg_temp.c('9a. the owner CAN change the alert settings (1 row updated)', '1', coalesce(r::text, 'null'));
  r := pg_temp.sa(ca); d := pg_temp.ds(ca);
  return query select * from pg_temp.c('9b. shop default 3: only the product with its own minimum (20) is still low (+1); default-based ones with 5 / 8 / 10 units are not', '1', (pg_temp.n(r, 'low') - pg_temp.n(b0, 'low'))::text);
  return query select * from pg_temp.c('9c. the dashboard follows at once (+1) and still agrees with stock alerts', 'true', ((pg_temp.dn(d, 'low_stock') - pg_temp.dn(d0, 'low_stock') = 1) and pg_temp.dn(d, 'low_stock') = pg_temp.n(r, 'low'))::text);
  perform pg_temp.jx(format('with u as (update public.company_settings set low_stock_threshold = 0, expiry_alert_days = 7 where company_id = %L returning 1) select to_jsonb(count(*)) from u', ca));
  r := pg_temp.sa(ca);
  return query select * from pg_temp.c('9d. default 0 = no default: the default-based products are no longer low (only +1) and "low_default" says 0', '1|0', (pg_temp.n(r, 'low') - pg_temp.n(b0, 'low')) || '|' || (r->>'low_default'));
  return query select * from pg_temp.c('9e. expiry window 7 days: only the batch expiring today stays "soon" (+1); the one at day 30 drops out; the window is reported as 7', '1|7', (pg_temp.n(r, 'expiring_soon') - pg_temp.n(b0, 'expiring_soon')) || '|' || (r->>'expiry_days'));
  perform pg_temp.jx(format('with u as (update public.company_settings set low_stock_threshold = 10, expiry_alert_days = 30 where company_id = %L returning 1) select to_jsonb(count(*)) from u', ca));
  ---------------- 10. Step 3 write-off flows into the alerts; nothing else changes ----------------
  perform public.adjust_stock(pe, bex1, 'damage', 5, 'Expired');
  r := pg_temp.sa(ca); d := pg_temp.ds(ca);
  return query select * from pg_temp.c('10a. after writing off the whole expired batch E1 (Step 3 function), expired drops from +2 to +1 and the others are unchanged', '1|4|2|2', (pg_temp.n(r, 'expired') - pg_temp.n(b0, 'expired')) || '|' || (pg_temp.n(r, 'low') - pg_temp.n(b0, 'low')) || '|' || (pg_temp.n(r, 'out') - pg_temp.n(b0, 'out')) || '|' || (pg_temp.n(r, 'expiring_soon') - pg_temp.n(b0, 'expiring_soon')));
  return query select * from pg_temp.c('10b. the dashboard shows the same change', 'true', (pg_temp.dn(d, 'expired') = pg_temp.n(r, 'expired') and pg_temp.dn(d, 'expired') - pg_temp.dn(d0, 'expired') = 1)::text);
  ---------------- 11. old keys, function properties, read-only behaviour ----------------
  reset role;
  return query select * from pg_temp.c('11a. dashboard_stats still returns every key the existing page needs (products, categories, low_stock, out_of_stock, expiring, stock_value)', 'true', (d ?& array['products','categories','low_stock','out_of_stock','expiring','stock_value'])::text);
  return query select * from pg_temp.c('11b. both functions are read-only (STABLE) and run as the caller (not SECURITY DEFINER)', '2|0', (select count(*) filter (where provolatile = 's')::text || '|' || count(*) filter (where prosecdef)::text from pg_proc where pronamespace = 'public'::regnamespace and proname in ('stock_alerts', 'dashboard_stats')));
  return query select * from pg_temp.c('11c. stock_alerts: logged-in users may run it, anonymous may not', 'true|false', case when to_regprocedure('public.stock_alerts(uuid,integer)') is null then 'function missing' else has_function_privilege('authenticated', 'public.stock_alerts(uuid,integer)', 'execute')::text || '|' || has_function_privilege('anon', 'public.stock_alerts(uuid,integer)', 'execute')::text end);
  select count(*) into mv0 from public.inventory_movements; select count(*) into au0 from public.audit_logs;
  perform pg_temp.login(ua); perform pg_temp.sa(ca); perform pg_temp.ds(ca); perform pg_temp.sa(ca, 5); reset role;
  return query select * from pg_temp.c('11d. calling them changes nothing (no stock movement and no audit entry is written)', 'true', ((select count(*) from public.inventory_movements) = mv0 and (select count(*) from public.audit_logs) = au0)::text);
  ---------------- 12. a shop with no settings row falls back to the defaults (10 / 30) ----------------
  if sb_had then delete from public.company_settings where company_id = cb; end if;
  perform pg_temp.login(ub); r := pg_temp.sa(cb); dsb := pg_temp.ds(cb); reset role;
  return query select * from pg_temp.c('12a. Shop B with NO settings row: both functions still work and use the defaults (low level 10, 30 days)', '10|30|ZZ_TEST B-low', (r->>'low_default') || '|' || (r->>'expiry_days') || '|' || pg_temp.names(r->'low'));
  return query select * from pg_temp.c('12b. ...and the dashboard counts the product with minimum 0 as low through the shop default (the old rule never did)', 'true', (pg_temp.dn(dsb, 'low_stock') >= 1)::text);
  if sb_had then insert into public.company_settings select sb_rec.*; end if;

  ---------------- clean up and restore ----------------
  delete from public.audit_logs where company_id in (ca, cb) and created_at = now();
  delete from public.inventory_movements where product_id in (select id from public.products where product_name like 'ZZ\_TEST%');
  delete from public.products where product_name like 'ZZ\_TEST%';  delete from public.categories where name like 'ZZ\_TEST%';
  if sa_had then update public.company_settings set low_stock_threshold = sa_rec.low_stock_threshold, expiry_alert_days = sa_rec.expiry_alert_days, updated_at = sa_rec.updated_at where company_id = ca;
  else delete from public.company_settings where company_id = ca; end if;
  return query select * from pg_temp.c('Cleanup: no test data left, settings values and membership restored',
    '0|0|' || coalesce(b_role, 'none') || '|true|true',
    (select count(*) from public.products where product_name like 'ZZ\_TEST%') || '|' || (select count(*) from public.categories where name like 'ZZ\_TEST%')
    || '|' || coalesce((select role from public.company_members where company_id = ca and user_id = ub), 'none')
    || '|' || case when sa_had then (select (low_stock_threshold = sa_rec.low_stock_threshold and expiry_alert_days = sa_rec.expiry_alert_days)::text from public.company_settings where company_id = ca) else (not exists (select 1 from public.company_settings where company_id = ca))::text end
    || '|' || case when sb_had then (select (cs2 = sb_rec)::text from public.company_settings cs2 where cs2.company_id = cb) else (not exists (select 1 from public.company_settings where company_id = cb))::text end);
  return;
end $$;

select * from pg_temp.step4_test();
