-- Agro POS — Phase 7 Step 3: dedicated test of the request-id (idempotency) rules of adjust_stock.
-- Run in the Supabase SQL Editor AFTER phase7_step3_stock_adjustments.sql.
--
-- BEFORE RUNNING: replace the two emails below with the logins of two DIFFERENT shops (Shop A and Shop B), then Run.
-- You get one table of PASS/FAIL rows. The test creates 'ZZ_TEST ...' products and batches (one expired), checks that the same request id can never be
-- applied twice and can never be used for a different change, then DELETES everything it created. One transaction: an unexpected error rolls the whole
-- thing back. Your real data is never changed.
--
-- THE RULE: a request id identifies ONE change = one product, one batch, one kind (increase / decrease / damage) and one quantity.
--   * same id + same change      -> returns the first result, applies nothing again
--   * same id + any other change -> REQUEST_REUSED, applies nothing

create or replace function pg_temp.try(q text) returns text language plpgsql as $$
declare n bigint;
begin execute q; get diagnostics n = row_count; return 'OK rows=' || n;
exception when others then return 'ERR ' || sqlstate || ' ' || sqlerrm;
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
create or replace function pg_temp.adj(p uuid, b uuid, k text, q numeric, n text, r uuid default null) returns text language sql as
$$ select pg_temp.try(format('select public.adjust_stock(%L, %L, %L, %L, %L, %L)', p, b, k, q, n, r)) $$;
create or replace function pg_temp.bq(b uuid) returns numeric language sql as $$ select quantity from public.product_batches where id = b $$;
create or replace function pg_temp.pt(p uuid) returns numeric language sql as $$ select quantity from public.inventory where product_id = p $$;
create or replace function pg_temp.mv(r uuid, p uuid) returns bigint language sql as $$ select count(*) from public.inventory_movements where reference_id = r::text and product_id = p $$;
create or replace function pg_temp.aud() returns bigint language sql as
$$ select count(*) from public.audit_logs where created_at = now() and action in ('stock_adjusted','stock_written_off') and details->>'product' like 'ZZ\_TEST%' $$;

create or replace function pg_temp.idem_test() returns table(test text, expected text, got text, verdict text)
language plpgsql as $$
declare
  email_a text := 'CHANGE_ME_shop_a@example.com';   -- <<< Shop A login email
  email_b text := 'CHANGE_ME_shop_b@example.com';   -- <<< Shop B login email
  ua uuid; ub uuid; ca uuid; cb uuid; today date := public.today_ist(); cat_a uuid; cat_b uuid; pr uuid; pw uuid; pbr uuid;
  n1 uuid; n2 uuid; bex uuid; w1 uuid; bbr uuid; had_b_member boolean; b_role text;
  r_inc uuid := gen_random_uuid(); r_dec uuid := gen_random_uuid(); r_dmg uuid := gen_random_uuid(); r_exp uuid := gen_random_uuid();
  res text; res2 text; snap0 text; snap1 text; t0 numeric; k text; k2 text; q numeric; rr uuid;
  kinds text[] := array['increase','decrease','damage'];
begin
  select id into ua from auth.users where lower(email) = lower(email_a);
  select id into ub from auth.users where lower(email) = lower(email_b);
  if ua is null or ub is null then raise exception 'Could not find one of the two emails in auth.users. Edit email_a / email_b.'; end if;
  select company_id into ca from public.company_members where user_id = ua limit 1;
  select company_id into cb from public.company_members where user_id = ub and role = 'owner' limit 1;
  if ca is null or cb is null then raise exception 'One of the accounts has no shop yet (log in once first).'; end if;
  if ca = cb then raise exception 'Both emails belong to the same shop. Use two different shops.'; end if;
  if to_regprocedure('public.adjust_stock(uuid,uuid,text,numeric,text,uuid)') is null then raise exception 'Run phase7_step3_stock_adjustments.sql first.'; end if;
  select role into b_role from public.company_members where company_id = ca and user_id = ub; had_b_member := b_role is not null;
  delete from public.inventory_movements where product_id in (select id from public.products where product_name like 'ZZ\_TEST%');
  delete from public.products where product_name like 'ZZ\_TEST%';  delete from public.categories where name like 'ZZ\_TEST%';

  -- seed (table owner): Rice has two normal batches and one EXPIRED batch; Wheat has one batch; Shop B has its own product
  insert into public.categories(company_id, name) values (ca, 'ZZ_TEST Cat') returning id into cat_a;
  insert into public.categories(company_id, name) values (cb, 'ZZ_TEST Cat') returning id into cat_b;
  insert into public.products(company_id, category_id, product_name, unit, selling_price) values (ca, cat_a, 'ZZ_TEST Rice', 'Kg', 50) returning id into pr;
  insert into public.products(company_id, category_id, product_name, unit, selling_price) values (ca, cat_a, 'ZZ_TEST Wheat', 'Kg', 40) returning id into pw;
  insert into public.products(company_id, category_id, product_name, unit, selling_price) values (cb, cat_b, 'ZZ_TEST Rice B', 'Kg', 50) returning id into pbr;
  insert into public.inventory(company_id, product_id, quantity) values (ca, pr, 180), (ca, pw, 40), (cb, pbr, 50);
  insert into public.product_batches(company_id, product_id, batch_number, quantity, purchase_price) values (ca, pr, 'N1', 100, 30) returning id into n1;
  insert into public.product_batches(company_id, product_id, batch_number, quantity, purchase_price) values (ca, pr, 'N2', 50, 30) returning id into n2;
  insert into public.product_batches(company_id, product_id, batch_number, quantity, purchase_price, expiry_date) values (ca, pr, 'EXP', 30, 30, today - 5) returning id into bex;
  insert into public.product_batches(company_id, product_id, batch_number, quantity, purchase_price) values (ca, pw, 'W1', 40, 25) returning id into w1;
  insert into public.product_batches(company_id, product_id, batch_number, quantity, purchase_price) values (cb, pbr, 'B1', 50, 30) returning id into bbr;

  perform pg_temp.login(ua);
  ---------------- 1. same request id + same change = idempotent success ----------------
  res := public.adjust_stock(pr, n1, 'increase', 4, 'Count correction', r_inc)::text;
  res2 := public.adjust_stock(pr, n1, 'increase', 4, 'Count correction', r_inc)::text;
  return query select * from pg_temp.c('1a. INCREASE +4 sent twice with the same request id: both answers are the same total (184)', '184|184', res || '|' || res2);
  res := public.adjust_stock(pr, n1, 'decrease', 5, 'Count correction', r_dec)::text;
  res2 := public.adjust_stock(pr, n1, 'decrease', 5, 'Count correction', r_dec)::text;
  return query select * from pg_temp.c('1b. DECREASE -5 sent twice: both answers are the same total (179)', '179|179', res || '|' || res2);
  res := public.adjust_stock(pr, n1, 'damage', 3, 'Damaged', r_dmg)::text;
  res2 := public.adjust_stock(pr, n1, 'damage', 3, 'Damaged', r_dmg)::text;
  return query select * from pg_temp.c('1c. DAMAGE (write-off) -3 sent twice: both answers are the same total (176)', '176|176', res || '|' || res2);
  perform public.adjust_stock(pr, n1, 'increase', 4, 'Count correction', r_inc); perform public.adjust_stock(pr, n1, 'increase', 4, 'Count correction', r_inc);
  perform public.adjust_stock(pr, n1, 'decrease', 5, 'Count correction', r_dec); perform public.adjust_stock(pr, n1, 'damage', 3, 'Damaged', r_dmg);
  return query select * from pg_temp.c('1d. After 3 more replays each: batch N1 = 100 + 4 - 5 - 3 = 96, product total 176 (nothing applied twice)', '96|176', pg_temp.bq(n1) || '|' || pg_temp.pt(pr));
  return query select * from pg_temp.c('1e. Exactly ONE movement per request id, and exactly 3 audit entries in total', '1|1|1|3', pg_temp.mv(r_inc, pr) || '|' || pg_temp.mv(r_dec, pr) || '|' || pg_temp.mv(r_dmg, pr) || '|' || pg_temp.aud());
  return query select * from pg_temp.c('1f. The stored movements are the originals: adjustment +4, adjustment -5, damage -3', 'adjustment|4.000,adjustment|-5.000,damage|-3.000',
    (select string_agg(movement_type || '|' || quantity, ',' order by id) from public.inventory_movements where reference_id in (r_inc::text, r_dec::text, r_dmg::text) and product_id = pr));

  ---------------- 2. same request id + DIFFERENT KIND = rejected (all six ordered pairs) ----------------
  snap0 := pg_temp.pt(pr) || '|' || pg_temp.bq(n1) || '|' || (select count(*) from public.inventory_movements where product_id = pr) || '|' || pg_temp.aud();
  foreach k in array kinds loop
    rr := case k when 'increase' then r_inc when 'decrease' then r_dec else r_dmg end; q := case k when 'increase' then 4 when 'decrease' then 5 else 3 end;
    foreach k2 in array kinds loop
      if k2 <> k then
        return query select * from pg_temp.c('2. request id of a ' || upper(k) || ' replayed as a ' || upper(k2) || ' (same product, batch and quantity) is refused', 'ERR P0001 REQUEST_REUSED', pg_temp.adj(pr, n1, k2, q, 'Count correction', rr));
      end if;
    end loop;
  end loop;
  ---------------- 3. same request id + DIFFERENT QUANTITY = rejected ----------------
  return query select * from pg_temp.c('3a. the decrease id with quantity 6 instead of 5', 'ERR P0001 REQUEST_REUSED', pg_temp.adj(pr, n1, 'decrease', 6, 'Count correction', r_dec));
  return query select * from pg_temp.c('3b. the write-off id with quantity 2 instead of 3', 'ERR P0001 REQUEST_REUSED', pg_temp.adj(pr, n1, 'damage', 2, 'Damaged', r_dmg));
  return query select * from pg_temp.c('3c. the increase id with quantity 5 instead of 4', 'ERR P0001 REQUEST_REUSED', pg_temp.adj(pr, n1, 'increase', 5, 'Count correction', r_inc));
  return query select * from pg_temp.c('3d. a difference of one thousandth (5.001 instead of 5) is a different quantity too', 'ERR P0001 REQUEST_REUSED', pg_temp.adj(pr, n1, 'decrease', 5.001, 'Count correction', r_dec));
  ---------------- 4. same request id + DIFFERENT BATCH / PRODUCT = rejected ----------------
  return query select * from pg_temp.c('4a. the decrease id on another batch of the same product (N2)', 'ERR P0001 REQUEST_REUSED', pg_temp.adj(pr, n2, 'decrease', 5, 'Count correction', r_dec));
  return query select * from pg_temp.c('4b. the write-off id on another batch (N2)', 'ERR P0001 REQUEST_REUSED', pg_temp.adj(pr, n2, 'damage', 3, 'Damaged', r_dmg));
  return query select * from pg_temp.c('4c. the increase id on another batch (N2)', 'ERR P0001 REQUEST_REUSED', pg_temp.adj(pr, n2, 'increase', 4, 'Count correction', r_inc));
  return query select * from pg_temp.c('4d. the decrease id used for a different PRODUCT (Wheat, with its own batch)', 'ERR P0001 REQUEST_REUSED', pg_temp.adj(pw, w1, 'decrease', 5, 'Count correction', r_dec));
  snap1 := pg_temp.pt(pr) || '|' || pg_temp.bq(n1) || '|' || (select count(*) from public.inventory_movements where product_id = pr) || '|' || pg_temp.aud();
  return query select * from pg_temp.c('5. None of the refused replays changed anything: stock, batch, movements and audit entries are exactly as before', snap0, snap1);
  return query select * from pg_temp.c('5b. ...and Wheat and the other Rice batch were never touched (Wheat 40, N2 50)', '40|50', pg_temp.pt(pw) || '|' || pg_temp.bq(n2));

  ---------------- 6. expired batch ----------------
  res := public.adjust_stock(pr, bex, 'damage', 10, 'Expired', r_exp)::text;
  return query select * from pg_temp.c('6a. EXPIRED write-off -10 (30 -> 20), then the same request replayed: same answer, still 20', '166|166|20', res || '|' || public.adjust_stock(pr, bex, 'damage', 10, 'Expired', r_exp)::text || '|' || pg_temp.bq(bex));
  return query select * from pg_temp.c('6b. the expired write-off id replayed as a plain DECREASE is refused', 'ERR P0001 REQUEST_REUSED', pg_temp.adj(pr, bex, 'decrease', 10, 'Expired', r_exp));
  return query select * from pg_temp.c('6c. ...and as an INCREASE is refused (it can never be applied to an expired batch)', 'ERR P0001 REQUEST_REUSED', pg_temp.adj(pr, bex, 'increase', 10, 'Expired', r_exp));
  return query select * from pg_temp.c('6d. expired batch still 20, one movement for that id', '20|1', pg_temp.bq(bex) || '|' || pg_temp.mv(r_exp, pr));

  ---------------- 7. rules unchanged around it ----------------
  return query select * from pg_temp.c('7a. validation still comes first: a replay with an invalid quantity / missing reason / unknown kind gets that error, not REQUEST_REUSED', 'ERR P0001 INVALID_QUANTITY|ERR P0001 REASON_REQUIRED|ERR P0001 INVALID_TYPE',
    pg_temp.adj(pr, n1, 'decrease', 0, 'Count correction', r_dec) || '|' || pg_temp.adj(pr, n1, 'decrease', 5, null, r_dec) || '|' || pg_temp.adj(pr, n1, 'sell', 5, 'Count correction', r_dec));
  t0 := pg_temp.pt(pr);
  res := public.adjust_stock(pr, n1, 'decrease', 1, 'Count correction')::text; res2 := public.adjust_stock(pr, n1, 'decrease', 1, 'Count correction')::text;
  return query select * from pg_temp.c('7b. WITHOUT a request id nothing is de-duplicated (two identical calls both apply: -2), exactly as before', 'true', (pg_temp.pt(pr) = t0 - 2)::text);
  reset role;
  return query select * from pg_temp.c('7c. the database itself still enforces one movement per request id (unique index, direct duplicate insert)', 'ERR 23505%',
    pg_temp.try(format('insert into public.inventory_movements(company_id, product_id, batch_id, movement_type, quantity, previous_quantity, new_quantity, reference_type, reference_id) values (%L, %L, %L, ''adjustment'', 1, 1, 2, ''adjustment'', %L)', ca, pr, n1, r_dec::text)));

  ---------------- 8. other users ----------------
  if had_b_member then update public.company_members set role = 'cashier' where company_id = ca and user_id = ub; else insert into public.company_members(company_id, user_id, role) values (ca, ub, 'cashier'); end if;
  perform pg_temp.login(ub);
  return query select * from pg_temp.c('8a. a CASHIER replaying an existing request id is simply NOT_ALLOWED (nothing about the earlier request is revealed)', 'ERR P0001 NOT_ALLOWED', pg_temp.adj(pr, n1, 'decrease', 5, 'Count correction', r_dec));
  reset role; if had_b_member then update public.company_members set role = b_role where company_id = ca and user_id = ub; else delete from public.company_members where company_id = ca and user_id = ub; end if;
  perform pg_temp.login(ub);
  res := public.adjust_stock(pbr, bbr, 'decrease', 5, 'Count correction', r_dec)::text; res2 := public.adjust_stock(pbr, bbr, 'decrease', 5, 'Count correction', r_dec)::text;
  return query select * from pg_temp.c('8b. the SAME request id used in ANOTHER shop is independent: Shop B applies its own change once (50 -> 45), a replay returns 45 again', '45|45', res || '|' || res2);
  return query select * from pg_temp.c('8c. ...and in another shop the same id for a different change is refused too', 'ERR P0001 REQUEST_REUSED', pg_temp.adj(pbr, bbr, 'damage', 5, 'Damaged', r_dec));
  reset role;
  return query select * from pg_temp.c('8d. Shop A is unaffected by Shop B (batch N1 is 94 after the two -1 calls of 7b; one movement for that id in Shop A, one in Shop B)', 'true|1|1', (pg_temp.bq(n1) = 94)::text || '|' || pg_temp.mv(r_dec, pr) || '|' || pg_temp.mv(r_dec, pbr));
  return query select * from pg_temp.c('9. Inventory totals still equal the sum of the batches (Rice, Wheat, Shop B Rice)', '0',
    (select count(*) from public.inventory i where i.product_id in (pr, pw, pbr) and i.quantity <> coalesce((select sum(quantity) from public.product_batches b where b.product_id = i.product_id), 0))::text);

  ---------------- clean up everything this test created ----------------
  delete from public.audit_logs where company_id in (ca, cb) and created_at = now();
  delete from public.inventory_movements where product_id in (select id from public.products where product_name like 'ZZ\_TEST%');
  delete from public.products where product_name like 'ZZ\_TEST%';  delete from public.categories where name like 'ZZ\_TEST%';
  return query select * from pg_temp.c('Cleanup: no test data left, membership restored', '0|0|0|' || coalesce(b_role, 'none'),
    (select count(*) from public.products where product_name like 'ZZ\_TEST%') || '|' || (select count(*) from public.categories where name like 'ZZ\_TEST%') || '|' || (select count(*) from public.inventory_movements where product_id in (pr, pw, pbr))
    || '|' || coalesce((select role from public.company_members where company_id = ca and user_id = ub), 'none'));
  return;
end $$;

select * from pg_temp.idem_test();
