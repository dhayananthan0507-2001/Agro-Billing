-- Agro POS — Phase 7 Step 3 test: stock adjustments + expired stock write-off (rules, permissions, shop isolation, duplicates, history, purchases/sales).
-- Run in the Supabase SQL Editor AFTER running phase7_step3_stock_adjustments.sql.
--
-- BEFORE RUNNING: replace the two emails below with the logins of two DIFFERENT shops (Shop A and Shop B), then Run.
-- You get one table of PASS/FAIL rows. The test creates 'ZZ_TEST ...' products, batches (including expired ones), a sale and a purchase,
-- checks every rule, then DELETES everything it created and restores the counters and memberships it touched. One transaction:
-- any unexpected error rolls the whole thing back. Your real data is never changed.

create or replace function pg_temp.try(q text) returns text language plpgsql as $$
declare n bigint;
begin execute q; get diagnostics n = row_count; return 'OK rows=' || n;
exception when others then return 'ERR ' || sqlstate || ' ' || sqlerrm;
end $$;
-- numbers are compared by VALUE (145 = 145.000)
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
create or replace function pg_temp.ledger_ok() returns text language sql as $$
  select ((select count(*) from public.sales s where s.notes like 'ZZ\_TEST%' and s.amount_paid <> coalesce((select sum(amount) from public.payments where sale_id = s.id and status = 'completed'), 0))
        + (select count(*) from public.purchases u where u.notes like 'ZZ\_TEST%' and u.completed_at is not null and u.amount_paid <> coalesce((select sum(amount) from public.payments where purchase_id = u.id and status = 'completed'), 0)))::text $$;

create or replace function pg_temp.step3_test() returns table(test text, expected text, got text, verdict text)
language plpgsql as $$
declare
  email_a text := 'CHANGE_ME_shop_a@example.com';   -- <<< Shop A login email
  email_b text := 'CHANGE_ME_shop_b@example.com';   -- <<< Shop B login email
  ua uuid; ub uuid; ca uuid; cb uuid; today date := public.today_ist(); cat_a uuid; cat_b uuid;
  pr uuid; pq uuid; pn uuid; pi uuid; pbr uuid;
  bn uuid; bex uuid; bsoon uuid; btoday uuid; bzero uuid; bexz uuid; bq uuid; bpn uuid; bpi uuid; bbr uuid; bzp uuid;
  ctr_s_a int; ctr_s_b int; ctr_p_a int; ctr_p_b int; ctr_in_a int; ctr_out_a int; ctr_in_b int; ctr_out_b int; had_b_member boolean; b_role text;
  r1 uuid := gen_random_uuid(); r2 uuid := gen_random_uuid(); rd uuid := gen_random_uuid(); rw uuid := gen_random_uuid(); rx uuid := gen_random_uuid();
  t0 numeric; b0 numeric; n0 bigint; a0 bigint; res text; j jsonb; sid uuid; moves bigint; cashier_moves bigint; owner_moves bigint;
begin
  select id into ua from auth.users where lower(email) = lower(email_a);
  select id into ub from auth.users where lower(email) = lower(email_b);
  if ua is null or ub is null then raise exception 'Could not find one of the two emails in auth.users. Edit email_a / email_b.'; end if;
  select company_id into ca from public.company_members where user_id = ua limit 1;
  select company_id into cb from public.company_members where user_id = ub and role = 'owner' limit 1;
  if ca is null or cb is null then raise exception 'One of the accounts has no shop yet (log in once first).'; end if;
  if ca = cb then raise exception 'Both emails belong to the same shop. Use two different shops.'; end if;
  if to_regprocedure('public.adjust_stock(uuid,uuid,text,numeric,text,uuid)') is null then raise exception 'Run phase7_step3_stock_adjustments.sql first.'; end if;
  select last_no into ctr_s_a from public.sale_counters where company_id = ca;     select last_no into ctr_s_b from public.sale_counters where company_id = cb;
  select last_no into ctr_p_a from public.purchase_counters where company_id = ca; select last_no into ctr_p_b from public.purchase_counters where company_id = cb;
  select last_no into ctr_in_a from public.payment_counters where company_id = ca and direction = 'in';  select last_no into ctr_out_a from public.payment_counters where company_id = ca and direction = 'out';
  select last_no into ctr_in_b from public.payment_counters where company_id = cb and direction = 'in';   select last_no into ctr_out_b from public.payment_counters where company_id = cb and direction = 'out';
  select role into b_role from public.company_members where company_id = ca and user_id = ub; had_b_member := b_role is not null;

  -- leftovers from an interrupted earlier run
  delete from public.sales where notes like 'ZZ\_TEST%';  delete from public.payments where doc_no in (select invoice_no from public.sales where notes like 'ZZ\_TEST%');
  delete from public.purchases where notes like 'ZZ\_TEST%';
  delete from public.inventory_movements where product_id in (select id from public.products where product_name like 'ZZ\_TEST%');
  delete from public.products where product_name like 'ZZ\_TEST%';  delete from public.categories where name like 'ZZ\_TEST%';  delete from public.suppliers where supplier_name like 'ZZ\_TEST%';

  -- seed as table owner (bypasses RLS). Rice has six batches: normal, EXPIRED (20), expires in 10 days, expires TODAY, empty, expired+empty.
  insert into public.categories(company_id, name) values (ca, 'ZZ_TEST Cat') returning id into cat_a;
  insert into public.categories(company_id, name) values (cb, 'ZZ_TEST Cat') returning id into cat_b;
  insert into public.products(company_id, category_id, product_name, unit, selling_price, tax_rate) values (ca, cat_a, 'ZZ_TEST Rice', 'Kg', 50, 0) returning id into pr;
  insert into public.products(company_id, category_id, product_name, unit, selling_price) values (ca, cat_a, 'ZZ_TEST Other', 'Kg', 10) returning id into pq;
  insert into public.products(company_id, category_id, product_name, unit, selling_price) values (ca, cat_a, 'ZZ_TEST NoInventoryRow', 'Kg', 10) returning id into pn;
  insert into public.products(company_id, category_id, product_name, unit, selling_price) values (ca, cat_a, 'ZZ_TEST OutOfSync', 'Kg', 10) returning id into pi;
  insert into public.products(company_id, category_id, product_name, unit, selling_price) values (cb, cat_b, 'ZZ_TEST Rice B', 'Kg', 50) returning id into pbr;
  insert into public.inventory(company_id, product_id, quantity) values (ca, pr, 140), (ca, pq, 10), (ca, pi, 3), (cb, pbr, 50);
  insert into public.product_batches(company_id, product_id, batch_number, quantity, purchase_price) values (ca, pr, 'NORMAL', 100, 30) returning id into bn;
  insert into public.product_batches(company_id, product_id, batch_number, quantity, purchase_price, expiry_date) values (ca, pr, 'EXPIRED', 20, 30, today - 5) returning id into bex;
  insert into public.product_batches(company_id, product_id, batch_number, quantity, purchase_price, expiry_date) values (ca, pr, 'SOON', 15, 30, today + 10) returning id into bsoon;
  insert into public.product_batches(company_id, product_id, batch_number, quantity, purchase_price, expiry_date) values (ca, pr, 'TODAY', 5, 30, today) returning id into btoday;
  insert into public.product_batches(company_id, product_id, batch_number, quantity, purchase_price) values (ca, pr, 'EMPTY', 0, 30) returning id into bzero;
  insert into public.product_batches(company_id, product_id, batch_number, quantity, purchase_price, expiry_date) values (ca, pr, 'EXPIRED-EMPTY', 0, 30, today - 9) returning id into bexz;
  insert into public.product_batches(company_id, product_id, batch_number, quantity, purchase_price) values (ca, pq, 'Q1', 10, 10) returning id into bq;
  insert into public.product_batches(company_id, product_id, batch_number, quantity, purchase_price) values (ca, pn, 'N1', 10, 10) returning id into bpn;
  insert into public.product_batches(company_id, product_id, batch_number, quantity, purchase_price) values (ca, pi, 'I1', 10, 10) returning id into bpi;
  insert into public.product_batches(company_id, product_id, batch_number, quantity, purchase_price) values (cb, pbr, 'B1', 50, 10) returning id into bbr;
  insert into public.suppliers(company_id, supplier_name, phone) values (ca, 'ZZ_TEST Supplier', '9876500000');

  ---------------- 1. Owner increases stock ----------------
  perform pg_temp.login(ua); t0 := pg_temp.pt(pr);
  res := public.adjust_stock(pr, bn, 'increase', 10, 'Count correction', r1)::text;
  return query select * from pg_temp.c('1. OWNER increases stock +10: new product total returned (140 -> 150), batch 110, inventory 150', '150|110|150', res || '|' || pg_temp.bq(bn) || '|' || pg_temp.pt(pr));
  return query select * from pg_temp.c('1. The movement records type, signed quantity, previous/new total, reference, reason, user and time', 'adjustment|10|140|150|adjustment|true|Count correction|true|true',
    (select movement_type || '|' || quantity || '|' || previous_quantity || '|' || new_quantity || '|' || reference_type || '|' || (reference_id = r1::text) || '|' || notes || '|' || (created_by = ua) || '|' || (abs(extract(epoch from now() - created_at)) < 60) from public.inventory_movements where company_id = ca and reference_id = r1::text));
  return query select * from pg_temp.c('1. An audit-log entry is written (stock_adjusted, new total 150, batch not expired)', '1|150|false',
    (select count(*) || '|' || min(details->>'new_total') || '|' || min(details->>'batch_expired') from public.audit_logs where company_id = ca and action = 'stock_adjusted' and created_at = now() and (details->>'new_total')::numeric = 150));

  ---------------- 2. Owner decreases stock ----------------
  res := public.adjust_stock(pr, bn, 'decrease', 5, 'Spillage count')::text;
  return query select * from pg_temp.c('2. OWNER decreases stock -5: total 145, batch 105; movement quantity is -5 (150 -> 145)', '145|105|-5|150|145',
    res || '|' || pg_temp.bq(bn) || '|' || (select quantity || '|' || previous_quantity || '|' || new_quantity from public.inventory_movements where product_id = pr and notes = 'Spillage count'));

  ---------------- 3. Manager adjusts stock (Shop B's user temporarily added to Shop A as manager) ----------------
  reset role; if had_b_member then update public.company_members set role = 'manager' where company_id = ca and user_id = ub; else insert into public.company_members(company_id, user_id, role) values (ca, ub, 'manager'); end if;
  perform pg_temp.login(ub);
  res := public.adjust_stock(pr, bsoon, 'increase', 2, 'Count correction')::text;
  return query select * from pg_temp.c('3. MANAGER increases stock +2 (total 147, batch SOON 17)', '147|17', res || '|' || pg_temp.bq(bsoon));
  res := public.adjust_stock(pr, bsoon, 'decrease', 1, 'Count correction')::text;
  return query select * from pg_temp.c('3. MANAGER decreases stock -1 (total 146)', '146', res);
  res := public.adjust_stock(pr, bn, 'damage', 1, 'Damaged bag')::text;
  return query select * from pg_temp.c('3. MANAGER writes off 1 damaged (total 145, batch NORMAL 104); movement is type damage, created by the manager', '145|104|damage|-1|true',
    res || '|' || pg_temp.bq(bn) || '|' || (select movement_type || '|' || quantity || '|' || (created_by = ub) from public.inventory_movements where product_id = pr and notes = 'Damaged bag'));

  ---------------- 4. Cashier cannot adjust ----------------
  reset role; update public.company_members set role = 'cashier' where company_id = ca and user_id = ub; perform pg_temp.login(ub);
  t0 := pg_temp.pt(pr); b0 := pg_temp.bq(bn); n0 := (select count(*) from public.inventory_movements where product_id = pr);
  return query select * from pg_temp.c('4. CASHIER is refused: increase / decrease / write-off', 'ERR P0001 NOT_ALLOWED|ERR P0001 NOT_ALLOWED|ERR P0001 NOT_ALLOWED',
    pg_temp.adj(pr, bn, 'increase', 1, 'Count correction') || '|' || pg_temp.adj(pr, bn, 'decrease', 1, 'Count correction') || '|' || pg_temp.adj(pr, bex, 'damage', 1, 'Expired'));
  return query select * from pg_temp.c('4. Nothing changed (inventory, batch, movements)', 'true|true|true', (pg_temp.pt(pr) = t0)::text || '|' || (pg_temp.bq(bn) = b0)::text || '|' || ((select count(*) from public.inventory_movements where product_id = pr) = n0)::text);

  ---------------- 5. Cashier cannot bypass through API calls ----------------
  return query select * from pg_temp.c('5. CASHIER direct table writes are blocked (batch update, inventory update, movement insert, movement delete, batch delete)', 'OK rows=0|OK rows=0|ERR 42501%|OK rows=0|OK rows=0',
    pg_temp.try(format('update public.product_batches set quantity = 999 where id = %L', bn)) || '|' || pg_temp.try(format('update public.inventory set quantity = 999 where product_id = %L', pr)) || '|'
    || pg_temp.try(format('insert into public.inventory_movements(company_id, product_id, movement_type, quantity, previous_quantity, new_quantity) values (%L, %L, ''adjustment'', 1, 1, 2)', ca, pr)) || '|'
    || pg_temp.try(format('delete from public.inventory_movements where product_id = %L', pr)) || '|' || pg_temp.try(format('delete from public.product_batches where id = %L', bn)));
  return query select * from pg_temp.c('5. Cashier can still READ stock and history (existing permission): same adjustment rows the owner sees', 'true|true',
    ((select count(*) from public.inventory_movements where product_id = pr and movement_type in ('adjustment','damage')) >= 4)::text || '|' || ((select count(*) from public.product_batches where product_id = pr) = 6)::text);
  cashier_moves := (select count(*) from public.inventory_movements where product_id = pr);
  reset role; set local role anon;
  return query select * from pg_temp.c('5. Not logged in (anon key): cannot call the function, sees no stock', 'ERR 42501%|0', pg_temp.adj(pr, bn, 'increase', 1, 'Count correction') || '|' || (select count(*) from public.product_batches where product_id = pr));
  reset role;

  ---------------- 14. One shop cannot modify another shop's stock (Shop B's user only owns Shop B now) ----------------
  if had_b_member then update public.company_members set role = b_role where company_id = ca and user_id = ub; else delete from public.company_members where company_id = ca and user_id = ub; end if;
  t0 := pg_temp.pt(pr); perform pg_temp.login(ub);
  return query select * from pg_temp.c('14. Shop B owner cannot adjust Shop A''s product (increase / decrease / write-off)', 'ERR P0001 NOT_ALLOWED|ERR P0001 NOT_ALLOWED|ERR P0001 NOT_ALLOWED',
    pg_temp.adj(pr, bn, 'increase', 1, 'hack attempt') || '|' || pg_temp.adj(pr, bn, 'decrease', 1, 'hack attempt') || '|' || pg_temp.adj(pr, bex, 'damage', 1, 'hack attempt'));
  return query select * from pg_temp.c('14. Shop B owner using ITS OWN product with Shop A''s batch is refused (BATCH_NOT_FOUND)', 'ERR P0001 BATCH_NOT_FOUND', pg_temp.adj(pbr, bn, 'decrease', 1, 'wrong batch'));
  return query select * from pg_temp.c('14. A random product id looks the same as another shop''s product (NOT_ALLOWED, nothing revealed)', 'ERR P0001 NOT_ALLOWED', pg_temp.adj(gen_random_uuid(), bn, 'decrease', 1, 'unknown product'));
  res := public.adjust_stock(pbr, bbr, 'decrease', 5, 'Count correction')::text;
  reset role;
  return query select * from pg_temp.c('14. Shop B CAN adjust its own stock (50 -> 45) and Shop A''s Rice is unchanged', '45|true', res || '|' || (pg_temp.pt(pr) = t0)::text);
  perform pg_temp.login(ua);

  ---------------- 6. Reason is mandatory ----------------
  t0 := pg_temp.pt(pr); n0 := (select count(*) from public.inventory_movements where product_id = pr);
  return query select * from pg_temp.c('6. Missing / blank / 2-character reason refused (increase)', 'ERR P0001 REASON_REQUIRED|ERR P0001 REASON_REQUIRED|ERR P0001 REASON_REQUIRED|ERR P0001 REASON_REQUIRED',
    pg_temp.adj(pr, bn, 'increase', 1, null) || '|' || pg_temp.adj(pr, bn, 'increase', 1, '') || '|' || pg_temp.adj(pr, bn, 'increase', 1, '    ') || '|' || pg_temp.adj(pr, bn, 'increase', 1, 'ab'));
  return query select * from pg_temp.c('6. A write-off without a reason is refused too (expired batch and damaged stock)', 'ERR P0001 REASON_REQUIRED|ERR P0001 REASON_REQUIRED', pg_temp.adj(pr, bex, 'damage', 1, null) || '|' || pg_temp.adj(pr, bn, 'damage', 1, ' '));
  return query select * from pg_temp.c('6. A reason over 300 characters is refused', 'ERR P0001 REASON_TOO_LONG', pg_temp.adj(pr, bn, 'increase', 1, repeat('a', 301)));
  return query select * from pg_temp.c('6. Nothing changed by the refused attempts', 'true|true', (pg_temp.pt(pr) = t0)::text || '|' || ((select count(*) from public.inventory_movements where product_id = pr) = n0)::text);
  res := public.adjust_stock(pr, bsoon, 'increase', 1, repeat('a', 300))::text;
  return query select * from pg_temp.c('6. A 300-character reason is accepted', 'true', (res::numeric = pg_temp.pt(pr))::text);
  res := public.adjust_stock(pr, bsoon, 'increase', 1, '   Count correction   ')::text;
  return query select * from pg_temp.c('6. Reason stored without the surrounding spaces', 'Count correction', (select notes from public.inventory_movements where product_id = pr order by id desc limit 1));

  ---------------- 7 + 8. Quantity rules, no negative stock ----------------
  t0 := pg_temp.pt(pr); b0 := pg_temp.bq(bn);
  return query select * from pg_temp.c('7. Invalid quantities refused: 0, negative, 4 decimals, empty', 'ERR P0001 INVALID_QUANTITY|ERR P0001 INVALID_QUANTITY|ERR P0001 INVALID_QUANTITY|ERR P0001 INVALID_QUANTITY',
    pg_temp.adj(pr, bn, 'increase', 0, 'Count correction') || '|' || pg_temp.adj(pr, bn, 'decrease', -1, 'Count correction') || '|' || pg_temp.adj(pr, bn, 'increase', 0.0005, 'Count correction') || '|' || pg_temp.adj(pr, bn, 'increase', null, 'Count correction'));
  return query select * from pg_temp.c('7. Unknown / missing type refused', 'ERR P0001 INVALID_TYPE|ERR P0001 INVALID_TYPE', pg_temp.adj(pr, bn, 'sell', 1, 'Count correction') || '|' || pg_temp.adj(pr, bn, null, 1, 'Count correction'));
  return query select * from pg_temp.c('7. More than the batch holds is refused: decrease 1000, write-off 1000, decrease from an EMPTY batch', 'ERR P0001 INSUFFICIENT_STOCK|ERR P0001 INSUFFICIENT_STOCK|ERR P0001 INSUFFICIENT_STOCK',
    pg_temp.adj(pr, bn, 'decrease', 1000, 'Count correction') || '|' || pg_temp.adj(pr, bn, 'damage', 1000, 'Damaged') || '|' || pg_temp.adj(pr, bzero, 'decrease', 1, 'Count correction'));
  return query select * from pg_temp.c('7. Nothing changed by the refused attempts', 'true|true', (pg_temp.pt(pr) = t0)::text || '|' || (pg_temp.bq(bn) = b0)::text);
  res := public.adjust_stock(pq, bq, 'decrease', 10, 'Count correction')::text;
  return query select * from pg_temp.c('8. Taking out EXACTLY everything is allowed (10 -> 0)...', '0|0', res || '|' || pg_temp.bq(bq));
  return query select * from pg_temp.c('8. ...and one more unit is refused: stock can never go negative', 'ERR P0001 INSUFFICIENT_STOCK|0', pg_temp.adj(pq, bq, 'decrease', 1, 'Count correction') || '|' || pg_temp.pt(pq));
  return query select * from pg_temp.c('8. Product TOTAL guard: batch holds 10 but the product total is only 3 (out of sync) -> decrease 5 refused', 'ERR P0001 INSUFFICIENT_STOCK|10|3', pg_temp.adj(pi, bpi, 'decrease', 5, 'Count correction') || '|' || pg_temp.bq(bpi) || '|' || pg_temp.pt(pi));
  return query select * from pg_temp.c('8. A batch of another product, or an unknown batch, is refused', 'ERR P0001 BATCH_NOT_FOUND|ERR P0001 BATCH_NOT_FOUND', pg_temp.adj(pr, bq, 'increase', 1, 'Count correction') || '|' || pg_temp.adj(pr, gen_random_uuid(), 'increase', 1, 'Count correction'));
  return query select * from pg_temp.c('8. A product with no inventory row: clear error, nothing changed', 'ERR P0001 INVENTORY_ROW_MISSING|10', pg_temp.adj(pn, bpn, 'decrease', 1, 'Count correction') || '|' || pg_temp.bq(bpn));

  ---------------- 9 + 10. Expired batches ----------------
  t0 := pg_temp.pt(pr);
  reset role; perform pg_temp.login(ua);
  res := pg_temp.try(format('select public.create_sale(%L::jsonb)', jsonb_build_object('company_id', ca, 'notes', 'ZZ_TEST', 'payment_method', 'cash', 'amount_paid', t0 * 50, 'items', jsonb_build_array(jsonb_build_object('product_id', pr, 'quantity', t0, 'unit_price', 50, 'discount', 0)))));
  return query select * from pg_temp.c('Context: expired stock is NOT sellable (selling the full product total fails because 20 kg sit in the expired batch)', 'ERR P0001 INSUFFICIENT_STOCK%', res);
  return query select * from pg_temp.c('10. An EXPIRED batch can never be increased (batch with stock / empty expired batch)', 'ERR P0001 BATCH_EXPIRED|ERR P0001 BATCH_EXPIRED', pg_temp.adj(pr, bex, 'increase', 1, 'Count correction') || '|' || pg_temp.adj(pr, bexz, 'increase', 1, 'Count correction'));
  res := public.adjust_stock(pr, btoday, 'increase', 1, 'Count correction')::text;
  return query select * from pg_temp.c('10. A batch expiring TODAY is not expired yet: increase allowed (5 -> 6)', '6', pg_temp.bq(btoday)::text);
  return query select * from pg_temp.c('10. A batch expiring in 10 days can still be increased', 'OK rows=1', pg_temp.adj(pr, bsoon, 'increase', 1, 'Count correction'));
  t0 := pg_temp.pt(pr);
  res := public.adjust_stock(pr, bex, 'damage', 8, 'Expired', rw)::text;
  return query select * from pg_temp.c('9. EXPIRED write-off, partial 8 of 20: batch 12, product total down by 8; movement is type damage, -8, reason Expired', '12|true|damage|-8|Expired',
    pg_temp.bq(bex) || '|' || ((res::numeric) = t0 - 8)::text || '|' || (select movement_type || '|' || quantity || '|' || notes from public.inventory_movements where reference_id = rw::text));
  return query select * from pg_temp.c('9. The write-off is in the audit log, marked as an expired batch', 'stock_written_off|true|8', (select action || '|' || (details->>'batch_expired') || '|' || (details->>'quantity') from public.audit_logs where company_id = ca and created_at = now() and action = 'stock_written_off' and details->>'batch' = 'EXPIRED' limit 1));
  res := public.adjust_stock(pr, bn, 'damage', 3, 'Damaged in storage')::text;
  return query select * from pg_temp.c('9. DAMAGED (not expired) stock can be written off too: type damage, batch NORMAL down by 3', 'damage|-3|false', (select movement_type || '|' || quantity || '|' || (select details->>'batch_expired' from public.audit_logs where company_id = ca and created_at = now() and details->>'reason' = 'Damaged in storage' limit 1) from public.inventory_movements where product_id = pr and notes = 'Damaged in storage'));
  return query select * from pg_temp.c('9. Writing off MORE than the expired batch holds is refused (13 of 12)', 'ERR P0001 INSUFFICIENT_STOCK|12', pg_temp.adj(pr, bex, 'damage', 13, 'Expired') || '|' || pg_temp.bq(bex));
  res := public.adjust_stock(pr, bex, 'damage', 12, 'Expired')::text;
  return query select * from pg_temp.c('9. Writing off the REMAINING 12 empties the expired batch (0)', '0', pg_temp.bq(bex)::text);

  ---------------- 11. Duplicate deductions are prevented ----------------
  t0 := pg_temp.pt(pr); n0 := (select count(*) from public.inventory_movements where product_id = pr); a0 := (select count(*) from public.audit_logs where company_id = ca and created_at = now());
  res := public.adjust_stock(pr, bsoon, 'increase', 4, 'Count correction', rd)::text;
  return query select * from pg_temp.c('11. Same request id sent twice: the second returns the SAME total and changes nothing', 'true|true', (res::numeric = t0 + 4)::text || '|' || (public.adjust_stock(pr, bsoon, 'increase', 4, 'Count correction', rd) = res::numeric)::text);
  return query select * from pg_temp.c('11. Exactly ONE movement, ONE audit entry and one +4 on the stock', '1|1|true', ((select count(*) from public.inventory_movements where product_id = pr) - n0) || '|' || ((select count(*) from public.audit_logs where company_id = ca and created_at = now()) - a0) || '|' || (pg_temp.pt(pr) = t0 + 4)::text);
  return query select * from pg_temp.c('11. The same request id for a DIFFERENT adjustment (other quantity / other batch / other kind) is refused', 'ERR P0001 REQUEST_REUSED|ERR P0001 REQUEST_REUSED|ERR P0001 REQUEST_REUSED',
    pg_temp.adj(pr, bsoon, 'increase', 5, 'Count correction', rd) || '|' || pg_temp.adj(pr, bn, 'increase', 4, 'Count correction', rd) || '|' || pg_temp.adj(pr, bsoon, 'decrease', 4, 'Count correction', rd));
  t0 := pg_temp.pt(pr); res := public.adjust_stock(pr, bn, 'damage', 2, 'Damaged', rx)::text;
  return query select * from pg_temp.c('11. DUPLICATE WRITE-OFF (same request id twice) deducts once: total down by 2, one movement', 'true|1', ((public.adjust_stock(pr, bn, 'damage', 2, 'Damaged', rx) = res::numeric) and pg_temp.pt(pr) = t0 - 2)::text || '|' || (select count(*) from public.inventory_movements where reference_id = rx::text));
  return query select * from pg_temp.c('11. A second write-off of the same expired quantity (new request id) finds nothing left and is refused', 'ERR P0001 INSUFFICIENT_STOCK', pg_temp.adj(pr, bex, 'damage', 1, 'Expired', gen_random_uuid()));
  reset role;
  return query select * from pg_temp.c('11. The database itself enforces it: a second movement with the same reference is rejected by the unique index', 'ERR 23505%',
    pg_temp.try(format('insert into public.inventory_movements(company_id, product_id, batch_id, movement_type, quantity, previous_quantity, new_quantity, reference_type, reference_id) values (%L, %L, %L, ''adjustment'', 1, 1, 2, ''adjustment'', %L)', ca, pr, bn, rd::text)));
  perform pg_temp.login(ua); t0 := pg_temp.pt(pr);
  res := public.adjust_stock(pr, bn, 'increase', 1, 'Count correction')::text;
  return query select * from pg_temp.c('11. The old 5-argument call (no request id) still works', 'true|adjustment', (res::numeric = t0 + 1)::text || '|' || (select reference_type from public.inventory_movements where product_id = pr order by id desc limit 1));

  ---------------- 12. Stock History shows the correct movements (the page's own query shape) ----------------
  reset role; perform pg_temp.login(ua);
  moves := (select count(*) from public.inventory_movements where company_id = ca and product_id = pr and movement_type in ('adjustment','damage'));
  return query select * from pg_temp.c('12. History query (company, newest first, with the product join) returns every adjustment / write-off of Rice (each is a movement)', 'true|true',
    ((select count(*) from (select m.id from public.inventory_movements m join public.products p on p.id = m.product_id and p.company_id = m.company_id where m.company_id = ca and m.product_id = pr order by m.created_at desc, m.id desc limit 25) x) >= 12)::text || '|' || (moves >= 12)::text);
  return query select * from pg_temp.c('12. Every movement is consistent: new = previous + quantity, and never negative', '0', (select count(*) from public.inventory_movements where product_id = pr and (new_quantity <> previous_quantity + quantity or new_quantity < 0))::text);
  return query select * from pg_temp.c('12. Movement types / references: adjustments use "adjustment", write-offs use "damage", both reference "adjustment"', 'true', (select (bool_and(movement_type in ('adjustment','damage') and reference_type = 'adjustment')) from public.inventory_movements where product_id = pr)::text);
  return query select * from pg_temp.c('12. The product total equals its starting 140 plus every recorded movement (nothing is missing from the history)', 'true', (pg_temp.pt(pr) = 140 + (select sum(quantity) from public.inventory_movements where product_id = pr))::text);

  ---------------- 15. Purchases and sales continue to work (and stay consistent with adjustments) ----------------
  t0 := pg_temp.pt(pr);
  j := public.create_sale(jsonb_build_object('company_id', ca, 'notes', 'ZZ_TEST', 'payment_method', 'cash', 'amount_paid', 500, 'items', jsonb_build_array(jsonb_build_object('product_id', pr, 'quantity', 10, 'unit_price', 50, 'discount', 0)))); sid := (j->>'id')::uuid;
  return query select * from pg_temp.c('15. SALE of 10 works: total down by 10, movement type sale', 'true|sale', (pg_temp.pt(pr) = t0 - 10)::text || '|' || (select movement_type from public.inventory_movements where product_id = pr order by id desc limit 1));
  t0 := pg_temp.pt(pr);
  j := public.create_purchase(jsonb_build_object('company_id', ca, 'supplier_id', (select id from public.suppliers where supplier_name = 'ZZ_TEST Supplier'), 'status', 'completed', 'notes', 'ZZ_TEST', 'amount_paid', 0,
        'items', jsonb_build_array(jsonb_build_object('product_id', pr, 'quantity', 20, 'unit_price', 30, 'batch_number', 'ZZP1'))));
  select id into bzp from public.product_batches where product_id = pr and batch_number = 'ZZP1';
  return query select * from pg_temp.c('15. PURCHASE of 20 works: total up by 20, new batch ZZP1 holds 20, movement type purchase', 'true|20|purchase', (pg_temp.pt(pr) = t0 + 20)::text || '|' || coalesce(pg_temp.bq(bzp)::text, 'no batch') || '|' || (select movement_type from public.inventory_movements where product_id = pr order by id desc limit 1));
  t0 := pg_temp.pt(pr); res := public.adjust_stock(pr, bzp, 'decrease', 5, 'Count correction')::text;
  return query select * from pg_temp.c('15. A purchased batch can be adjusted straight away (20 -> 15)', 'true|15', (res::numeric = t0 - 5)::text || '|' || pg_temp.bq(bzp));
  t0 := pg_temp.pt(pr); perform public.cancel_sale(sid);
  return query select * from pg_temp.c('15. CANCELLING the sale returns the 10 (movement sale_return)', 'true|sale_return', (pg_temp.pt(pr) = t0 + 10)::text || '|' || (select movement_type from public.inventory_movements where product_id = pr order by id desc limit 1));
  return query select * from pg_temp.c('15. Invoice payments still equal the payment records (Phase 6 rule)', '0', pg_temp.ledger_ok());

  ---------------- 13. Inventory totals match batch quantities ----------------
  return query select * from pg_temp.c('13. Inventory total = sum of its batches for every consistent test product (Rice, Other, Shop B Rice)', '0',
    (select count(*) from public.inventory i where i.product_id in (pr, pq, pbr) and i.quantity <> coalesce((select sum(quantity) from public.product_batches b where b.product_id = i.product_id and b.company_id = i.company_id), 0))::text);
  return query select * from pg_temp.c('13. The deliberately out-of-sync product was never touched by the refused attempts (batch 10, total 3)', '10|3', pg_temp.bq(bpi) || '|' || pg_temp.pt(pi));
  return query select * from pg_temp.c('Hygiene: exactly one adjust_stock function exists, anon cannot execute it, logged-in users can', '1|false|true',
    (select count(*) from pg_proc where proname = 'adjust_stock' and pronamespace = 'public'::regnamespace) || '|' || has_function_privilege('anon', 'public.adjust_stock(uuid,uuid,text,numeric,text,uuid)', 'execute')::text || '|' || has_function_privilege('authenticated', 'public.adjust_stock(uuid,uuid,text,numeric,text,uuid)', 'execute')::text);

  ---------------- Clean up everything this test created ----------------
  reset role;
  delete from public.audit_logs where company_id in (ca, cb) and created_at = now();
  delete from public.sales where notes like 'ZZ\_TEST%';  delete from public.payments where doc_no in (select invoice_no from public.sales where notes like 'ZZ\_TEST%') or party_name like 'ZZ\_TEST%';
  delete from public.purchases where notes like 'ZZ\_TEST%';
  delete from public.inventory_movements where product_id in (select id from public.products where product_name like 'ZZ\_TEST%');
  delete from public.products where product_name like 'ZZ\_TEST%';  delete from public.categories where name like 'ZZ\_TEST%';  delete from public.suppliers where supplier_name like 'ZZ\_TEST%';
  if ctr_s_a is null then delete from public.sale_counters where company_id = ca; else update public.sale_counters set last_no = ctr_s_a where company_id = ca; end if;
  if ctr_s_b is null then delete from public.sale_counters where company_id = cb; else update public.sale_counters set last_no = ctr_s_b where company_id = cb; end if;
  if ctr_p_a is null then delete from public.purchase_counters where company_id = ca; else update public.purchase_counters set last_no = ctr_p_a where company_id = ca; end if;
  if ctr_p_b is null then delete from public.purchase_counters where company_id = cb; else update public.purchase_counters set last_no = ctr_p_b where company_id = cb; end if;
  delete from public.payment_counters where company_id in (ca, cb);
  if ctr_in_a is not null then insert into public.payment_counters values (ca, 'in', ctr_in_a); end if;   if ctr_out_a is not null then insert into public.payment_counters values (ca, 'out', ctr_out_a); end if;
  if ctr_in_b is not null then insert into public.payment_counters values (cb, 'in', ctr_in_b); end if;   if ctr_out_b is not null then insert into public.payment_counters values (cb, 'out', ctr_out_b); end if;
  return query select * from pg_temp.c('Cleanup: no test data left, memberships restored', '0|0|0|0|' || coalesce(b_role, 'none'),
    (select count(*) from public.products where product_name like 'ZZ\_TEST%') || '|' || (select count(*) from public.sales where notes like 'ZZ\_TEST%') || '|' || (select count(*) from public.purchases where notes like 'ZZ\_TEST%')
    || '|' || (select count(*) from public.inventory_movements where product_id in (pr, pq, pn, pi, pbr)) || '|' || coalesce((select role from public.company_members where company_id = ca and user_id = ub), 'none'));
  return;
end $$;

select * from pg_temp.step3_test();
