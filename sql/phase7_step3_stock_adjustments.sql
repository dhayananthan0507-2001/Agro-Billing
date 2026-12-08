-- Agro POS — Phase 7, Step 3: Stock adjustments + expired stock write-off.
-- Safe to re-run. No table or column is created or changed and NO data is touched. This file does exactly two things:
--   1. replaces the function adjust_stock (the Phase 2 version) with a safer one;
--   2. adds ONE partial unique index on inventory_movements (database-level protection against saving the same adjustment twice).
-- Tenant column is `company_id` (this app's name for "shop_id").
--
-- WHAT THE NEW adjust_stock(p_product, p_batch, p_kind, p_qty, p_notes, p_request) DOES
--   p_kind  'increase'  -> adds stock to the batch                       (movement type 'adjustment')
--           'decrease'  -> removes stock from the batch                  (movement type 'adjustment')
--           'damage'    -> writes stock off (expired OR damaged stock)   (movement type 'damage')
--   Who:    owner or manager of the product's shop ONLY. A cashier, a user of another shop, a missing product and a not-logged-in
--           caller all get the same NOT_ALLOWED (nothing is revealed about whether a product exists).
--   Rules:  * a reason is mandatory (3 to 300 characters after trimming)      -> REASON_REQUIRED / REASON_TOO_LONG
--           * quantity must be more than 0, at most 3 decimals                 -> INVALID_QUANTITY
--           * the batch must belong to that product in that shop               -> BATCH_NOT_FOUND
--           * the product must have an inventory row                           -> INVENTORY_ROW_MISSING
--           * an EXPIRED batch (expiry date before today, India date) can NEVER be increased -> BATCH_EXPIRED
--           * stock can never go below 0, in the batch or in the product total -> INSUFFICIENT_STOCK
--           * the same request id can never be applied twice: a repeat returns the first result and deducts nothing more;
--             re-using an id for a DIFFERENT adjustment (other product, batch, quantity or kind) is refused -> REQUEST_REUSED
--   Records: the batch and inventory quantities, one inventory_movements row (signed quantity, previous and new product total,
--            reference 'adjustment' + the request id, the reason, created_by = the user, created_at = now) and one audit_logs entry.
--   Atomic: the whole function is one transaction; any error undoes everything.
--   Locking: batch row first, then the inventory row - the same order purchases use, and compatible with sales (which lock a product's
--            batches first, then inventory), so adjustments can wait for a sale or purchase but can never deadlock with one.
-- The old 5-argument call adjust_stock(product, batch, kind, qty, notes) still works: the new 6th argument is optional.

do $$ begin
  if to_regclass('public.inventory') is null or to_regclass('public.product_batches') is null or to_regclass('public.inventory_movements') is null
     or to_regclass('public.audit_logs') is null or to_regprocedure('public.has_role(uuid,text[])') is null or to_regprocedure('public.today_ist()') is null then
    raise exception 'Phase 1-2 objects not found. Run the earlier SQL files first.';
  end if;
end $$;

-- One adjustment per request id per shop. (Existing rows are unaffected: the old function never wrote reference_type 'adjustment'.)
create unique index if not exists movements_adjust_request_uq on public.inventory_movements(company_id, reference_id) where reference_type = 'adjustment';

drop function if exists public.adjust_stock(uuid, uuid, text, numeric, text);
create or replace function public.adjust_stock(p_product uuid, p_batch uuid, p_kind text, p_qty numeric, p_notes text default null, p_request uuid default null)
returns numeric language plpgsql security definer set search_path = public as $$
declare
  cid uuid; pname text; b product_batches; inv inventory; delta numeric; ex inventory_movements;
  v_notes text := nullif(btrim(coalesce(p_notes, '')), ''); v_expired boolean; v_mtype text;
begin
  select company_id, product_name into cid, pname from products where id = p_product;
  if cid is null or not has_role(cid, array['owner','manager']) then raise exception 'NOT_ALLOWED'; end if;
  if p_qty is null or p_qty <= 0 or p_qty <> round(p_qty, 3) then raise exception 'INVALID_QUANTITY'; end if;
  if p_kind is null or p_kind not in ('increase','decrease','damage') then raise exception 'INVALID_TYPE'; end if;
  if v_notes is null or char_length(v_notes) < 3 then raise exception 'REASON_REQUIRED'; end if;
  if char_length(v_notes) > 300 then raise exception 'REASON_TOO_LONG'; end if;
  delta := case when p_kind = 'increase' then p_qty else -p_qty end;

  select * into b from product_batches where id = p_batch and product_id = p_product and company_id = cid for update;     -- lock 1: the batch
  if not found then raise exception 'BATCH_NOT_FOUND'; end if;

  -- Duplicate protection. Checked AFTER the batch lock: two identical requests arriving together queue up here, so the second one
  -- sees the first one's committed movement and applies nothing.
  if p_request is not null then
    select * into ex from inventory_movements where company_id = cid and reference_type = 'adjustment' and reference_id = p_request::text;
    if found then
      -- The stored movement IS the original change: product, batch, signed quantity AND type ('adjustment' for increase / decrease, 'damage' for a write-off).
      -- increase vs decrease differ by the sign of the quantity; decrease vs write-off have the same sign and differ only by the TYPE, so the type is compared too.
      v_mtype := case when p_kind = 'damage' then 'damage' else 'adjustment' end;      -- (kept out of the IF: PL/pgSQL would take the THEN inside a CASE as the end of the condition)
      if ex.product_id = p_product and ex.batch_id = p_batch and ex.quantity = delta and ex.movement_type = v_mtype then return ex.new_quantity; end if;
      raise exception 'REQUEST_REUSED';
    end if;
  end if;

  select * into inv from inventory where product_id = p_product and company_id = cid for update;                       -- lock 2: the inventory row
  if not found then raise exception 'INVENTORY_ROW_MISSING'; end if;
  v_expired := b.expiry_date is not null and b.expiry_date < public.today_ist();
  if p_kind = 'increase' and v_expired then raise exception 'BATCH_EXPIRED'; end if;
  if b.quantity + delta < 0 or inv.quantity + delta < 0 then raise exception 'INSUFFICIENT_STOCK'; end if;

  update product_batches set quantity = quantity + delta where id = b.id;
  update inventory set quantity = quantity + delta, updated_at = now() where id = inv.id;
  insert into inventory_movements(company_id, product_id, batch_id, movement_type, quantity, previous_quantity, new_quantity, reference_type, reference_id, notes)
    values (cid, p_product, b.id, case when p_kind = 'damage' then 'damage' else 'adjustment' end, delta, inv.quantity, inv.quantity + delta,
            'adjustment', coalesce(p_request::text, gen_random_uuid()::text), v_notes);
  insert into audit_logs(company_id, user_id, action, record_type, record_id, details)
    values (cid, auth.uid(), case when p_kind = 'damage' then 'stock_written_off' else 'stock_adjusted' end, 'product', p_product::text,
            jsonb_build_object('product', pname, 'batch', b.batch_number, 'kind', p_kind, 'quantity', p_qty, 'reason', v_notes,
                               'previous_total', inv.quantity, 'new_total', inv.quantity + delta, 'batch_expired', v_expired));
  return inv.quantity + delta;
end $$;

revoke all on function public.adjust_stock(uuid, uuid, text, numeric, text, uuid) from public, anon;
grant execute on function public.adjust_stock(uuid, uuid, text, numeric, text, uuid) to authenticated;
