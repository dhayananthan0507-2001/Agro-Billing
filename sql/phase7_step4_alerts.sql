-- Agro POS — Phase 7 Step 4: stock alerts + dashboard consistency (SQL)
-- Run in the Supabase SQL Editor, BEFORE uploading the Step 4 front-end files. Safe to run more than once. No tables, columns, policies or triggers are changed.
--
-- WHAT THIS DOES
--   1. NEW  public.stock_alerts(p_company, p_limit = 200)  - read-only: expired batches, expiring-soon batches, low-stock and out-of-stock products.
--           It only COMPOSES the Step 2 report functions report_expiry() and report_low_stock(); it contains no business rule of its own.
--   2. REPLACED  public.dashboard_stats(p_company)  - same name and the same keys the current dashboard page reads (products, categories, low_stock, out_of_stock,
--           expiring, stock_value), but the numbers now come from the SAME report functions, so Dashboard, Stock alerts and Reports cannot disagree:
--             low_stock / out_of_stock : own minimum when > 0, otherwise the shop default (company_settings.low_stock_threshold, 10 if unset)
--             expired / expiring_soon  : separate counts (NEW keys), by the India date and the shop's expiry window (company_settings.expiry_alert_days, 30 if unset)
--             expiring                 : kept for the old page = expired + expiring_soon
--             stock_value              : from each BATCH's own cost (as in Reports), only for owner / manager; NULL for a cashier (show_stock_value tells the page)
--
-- SECURITY (same conventions as the Step 2 reports)
--   * SECURITY INVOKER: everything runs as the logged-in user, row-level security still applies; nothing is bypassed.
--   * Any member of the shop may call them; a non-member (or no shop id) gets NOT_ALLOWED; anonymous callers have no execute right.
--   * Cost data: only for owner / manager. For a cashier stock_alerts removes the "cost" and "value" keys completely and dashboard_stats returns no stock value.
--   * Read-only (STABLE): they cannot write anything.
--   * Behaviour change worth knowing: dashboard_stats used to answer a stranger / a wrong shop id with all-zero numbers; it now refuses with NOT_ALLOWED.

create or replace function public.stock_alerts(p_company uuid, p_limit integer default 200)
returns jsonb
language plpgsql stable set search_path = public as $$
declare lim int := coalesce(p_limit, 200); lo jsonb; xp jsonb; cost boolean;
begin
  if p_company is null or not public.is_member(p_company) then raise exception 'NOT_ALLOWED'; end if;
  if lim < 1 or lim > 1000 then raise exception 'INVALID_LIMIT'; end if;
  lo := public.report_low_stock(p_company);
  xp := public.report_expiry(p_company);
  cost := coalesce((xp->>'show_cost')::boolean, false);
  return jsonb_build_object(
    'counts', jsonb_build_object('expired', xp->'counts'->'expired', 'expiring_soon', xp->'counts'->'expiring_soon', 'low', lo->'counts'->'low', 'out', lo->'counts'->'out'),
    'expiry_days', xp->'days',
    'low_default', lo->'low_default',
    'show_cost', cost,
    'limit', lim,
    -- the lists are the first p_limit rows of each report list, in the report's own order; the counts above are always the full totals
    'expired', coalesce((select jsonb_agg(case when cost then e else e - 'cost' - 'value' end order by n)
                           from jsonb_array_elements(xp->'expired') with ordinality t(e, n) where n <= lim), '[]'::jsonb),
    'expiring_soon', coalesce((select jsonb_agg(case when cost then e else e - 'cost' - 'value' end order by n)
                           from jsonb_array_elements(xp->'expiring_soon') with ordinality t(e, n) where n <= lim), '[]'::jsonb),
    'low', coalesce((select jsonb_agg(e order by n) from (select e, n, row_number() over (order by n) rn
                           from jsonb_array_elements(lo->'rows') with ordinality t(e, n) where e->>'status' = 'low') s where rn <= lim), '[]'::jsonb),
    'out', coalesce((select jsonb_agg(e order by n) from (select e, n, row_number() over (order by n) rn
                           from jsonb_array_elements(lo->'rows') with ordinality t(e, n) where e->>'status' = 'out') s where rn <= lim), '[]'::jsonb));
end $$;

revoke all on function public.stock_alerts(uuid, integer) from public, anon;
grant execute on function public.stock_alerts(uuid, integer) to authenticated;

create or replace function public.dashboard_stats(p_company uuid)
returns jsonb
language plpgsql stable set search_path = public as $$
declare lo jsonb; xp jsonb; sv jsonb; can_value boolean;
begin
  if p_company is null or not public.is_member(p_company) then raise exception 'NOT_ALLOWED'; end if;
  lo := public.report_low_stock(p_company);
  xp := public.report_expiry(p_company);
  can_value := public.has_role(p_company, array['owner','manager']);
  if can_value then sv := public.report_stock_value(p_company); end if;       -- the report refuses cashiers, so it is only called for owner / manager
  return jsonb_build_object(
    'products',      (select count(*) from products where company_id = p_company and is_active),
    'categories',    (select count(*) from categories where company_id = p_company and status = 'active'),
    'low_stock',     lo->'counts'->'low',
    'out_of_stock',  lo->'counts'->'out',
    'expired',       xp->'counts'->'expired',
    'expiring_soon', xp->'counts'->'expiring_soon',
    'expiring',      (xp->'counts'->>'expired')::int + (xp->'counts'->>'expiring_soon')::int,     -- kept for the old dashboard page (expired + expiring soon, each batch once)
    'expiry_days',   xp->'days',
    'show_stock_value', can_value,
    'stock_value',   case when can_value then sv->'totals'->'value' end);                          -- NULL for a cashier
end $$;

revoke all on function public.dashboard_stats(uuid) from public, anon;
grant execute on function public.dashboard_stats(uuid) to authenticated;
