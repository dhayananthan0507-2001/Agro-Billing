// Stock page (Phase 7): Overview (stock by batch), History, Adjust stock / Write-off, and (dormant) expiry + low-stock alerts.
// STEP 4: stock.html enables all four tabs (window.STOCK_TABS): Overview, History, Adjust stock and Expiry & low stock (read-only lists from stock_alerts, which reuses the Reports rules).
// Reads use the existing tables under their existing RLS. EVERY stock change goes through the database function adjust_stock() (owner / manager only,
// reason required, expired batches cannot be increased, no negative stock, a request id makes a repeated submit harmless). No cost column is ever read.
(() => {
const db = client(), T = Tools, { esc, money, num, fdate, fdt } = T, $$ = id => document.getElementById(id);
const PAGE = 25;
const TYPES = { opening: ['Opening stock', 'arc'], purchase: ['Purchase', 'in'], purchase_return: ['Purchase cancelled / returned', 'low'], sale: ['Sale', 'in'], sale_return: ['Sale cancelled / returned', 'low'], adjustment: ['Adjustment', 'low'], damage: ['Write-off / damage', 'out'] };
const REASONS = { adjust: ['Count correction', 'Spillage / loss', 'Sample / gift', 'Other'], writeoff: ['Expired', 'Damaged', 'Spillage / loss', 'Other'] };
// The database decides "expired" by the India date (expiry date before today). Use the same day here, whatever the device's time zone is.
const istToday = () => new Date().toLocaleDateString('en-CA', { timeZone: 'Asia/Kolkata' });
const daysTo = d => Math.round((new Date(d + 'T00:00:00Z') - new Date(istToday() + 'T00:00:00Z')) / 86400000);
const isExpired = b => !!b.expiry_date && b.expiry_date < istToday();
const D3 = v => T.dec(String(v ?? '').trim(), 3);                 // exact thousandths as BigInt, or null if not a valid number with at most 3 decimals
const ENABLED = window.STOCK_TABS || ['overview', 'hist', 'adj', 'alerts'];   // which tabs exist; Step 3 enables overview + hist + adj (stock.html)
let cid, role, tab = 'overview', page = 0, total = 0, reqId = 0, timer, prod = null, names = {}, bnames = {}, searchSeq = 0, adj = null, alerts = null, rows = [], busy = false;
let confirming = false, amode = 'adjust', histLoaded = false, histDirty = false, otimer, ahtimer, atimer;
const ov = { page: 0, total: 0, req: 0, prod: null, rows: [], days: null, dirty: true };            // Overview state
const ah = { page: 0, total: 0, req: 0, prod: null, rows: [], dirty: true };                      // adjustment-history state
const canAdj = () => role === 'owner' || role === 'manager', isOwner = () => role === 'owner';

const ERR = {
  NOT_ALLOWED: 'You do not have permission for this action. Only owners and managers can adjust stock.', INVALID_QUANTITY: 'Quantity must be more than 0 (up to 3 decimals).', INVALID_TYPE: 'Choose what kind of adjustment this is.',
  REASON_REQUIRED: 'A reason is required (at least 3 characters).', REASON_TOO_LONG: 'The reason is too long (max 300 characters).', BATCH_NOT_FOUND: 'That batch was not found for this product.',
  INVENTORY_ROW_MISSING: 'This product has no stock record, so it cannot be adjusted. Please contact support.', BATCH_EXPIRED: 'This batch has expired, so stock cannot be added to it. You can still write it off.',
  INSUFFICIENT_STOCK: 'There is not enough stock in this batch for that.',
  REQUEST_REUSED: 'This form was already used for a different change. Please reload the page and try again.'
};
function friendly(e) {
  const m = e?.message || '', low = (m + ' ' + (e?.details || '')).toLowerCase();
  if (ERR[m]) return { text: ERR[m], reused: m === 'REQUEST_REUSED' };
  if (e?.code === 'PGRST202' || e?.code === '42883' || /could not find the function/i.test(m)) return { text: 'Stock adjustment is not available yet: the database update for it has not been installed. Nothing was changed.', missing: true };
  if (/jwt|expired|not authenticated/.test(low) || e?.code === 'PGRST301') return { text: 'Your session has expired. Please sign in again.', auth: true };
  if (/failed to fetch|network|load failed/.test(low)) return { text: 'Network problem. Please check your connection and try again.' };
  if (e?.code === '23505') return { text: 'This adjustment was already saved.', dup: true };
  if (e?.code === '40P01' || e?.code === '40001') return { text: 'Another change was happening at the same moment. Please try again.' };
  return { text: 'Something went wrong. Please try again.' };
}
function fail(e, ctx, prefix = '') {
  console.error('[stock]', ctx, e);
  const f = friendly(e); T.toast((prefix ? prefix + ' ' : '') + f.text, false);
  if (f.auth) setTimeout(() => location.replace('login.html'), 1500);
  return f;
}

function shell() {
  $$('app').innerHTML = `
  <div class="top"><div><h2>Stock</h2><p class="sub">See what is in stock by batch, review every stock movement, and correct or write off stock.</p><small id="who"></small></div></div>
  <div class="tabs" role="tablist"><button data-tab="overview" class="on">Overview</button><button data-tab="hist">History</button><button data-tab="adj" id="tabadj">Adjust stock</button><button data-tab="alerts">Expiry &amp; low stock</button></div>

  <section id="s-over">
    <div class="cards s5" style="margin-top:14px"><div class="card"><small>Batches in stock</small><b id="ocnt">–</b></div><div class="card"><small>Expired batches with stock</small><b id="oexpcnt">–</b></div></div>
    <div class="bar">
      <div id="opwrap" style="min-width:230px"><input id="op" placeholder="Filter by product…" autocomplete="off" aria-label="Filter by product"></div>
      <label class="chk"><input type="checkbox" id="oexp"> Expired only</label>
      <label class="chk"><input type="checkbox" id="oempty"> Show empty batches</label>
      <button class="ghost" id="oref">Refresh</button>
    </div>
    <div class="tw" id="otw"><table><thead><tr><th>Product</th><th>Batch</th><th>Expiry date</th><th class="rt">Available</th><th>Status</th><th id="oact">Actions</th></tr></thead><tbody id="orows"></tbody></table></div>
    <div id="ostate"></div>
    <div class="pg"><button class="ghost" id="oprev" aria-label="Previous page">‹</button><span id="opn"></span><button class="ghost" id="onext" aria-label="Next page">›</button></div>
  </section>

  <section id="s-hist" hidden>
    <div class="bar" style="margin-top:14px">
      <div id="pfwrap" style="min-width:230px"><input id="hp" placeholder="Filter by product…" autocomplete="off" aria-label="Filter by product"></div>
      <select id="htype" aria-label="Movement type"><option value="">All movement types</option>${Object.entries(TYPES).map(([k, v]) => `<option value="${k}">${v[0]}</option>`).join('')}</select>
      <select id="hdate" aria-label="Date range">${T.presetOptions('')}</select>
      <input id="hfrom" type="date" aria-label="From date" hidden><input id="hto" type="date" aria-label="To date" hidden>
      <input id="hq" type="search" placeholder="Search reference or reason…" aria-label="Search" autocomplete="off">
      <button class="ghost" id="hcsv">Export CSV</button>
    </div>
    <div class="tw" id="htw"><table><thead><tr><th>Date &amp; time</th><th>Product</th><th>Batch</th><th>Type</th><th class="rt">Change</th><th class="rt">Stock after</th><th>Reference</th><th>Reason / note</th><th>By</th></tr></thead><tbody id="hrows"></tbody></table></div>
    <div id="hstate"></div>
    <div class="pg"><button class="ghost" id="hprev" aria-label="Previous page">‹</button><span id="hpn"></span><button class="ghost" id="hnext" aria-label="Next page">›</button></div>
  </section>

  <section id="s-adj" hidden>
    <div class="modes" id="amodes" role="tablist"><button type="button" data-mode="adjust" class="on">Adjust stock</button><button type="button" data-mode="writeoff">Write off damaged / expired</button></div>
    <div id="aform"></div>
    <div class="sec" id="ahsec">
      <h3>Adjustments &amp; write-offs</h3>
      <div class="bar">
        <div id="ahpwrap" style="min-width:230px"><input id="ahp" placeholder="Filter by product…" autocomplete="off" aria-label="Filter by product"></div>
        <select id="ahtype" aria-label="Type"><option value="">All types</option><option value="inc">Increase</option><option value="dec">Decrease</option><option value="wo">Write-off</option></select>
        <select id="ahdate" aria-label="Date range">${T.presetOptions('')}</select>
        <input id="ahfrom" type="date" aria-label="From date" hidden><input id="ahto" type="date" aria-label="To date" hidden>
        <input id="ahq" type="search" placeholder="Search reason…" aria-label="Search reason" autocomplete="off">
      </div>
      <div class="tw" id="ahtw"><table><thead><tr><th>Date &amp; time</th><th>Product</th><th>Batch</th><th>Type</th><th class="rt">Quantity</th><th class="rt" title="Product total before this change">Stock before</th><th class="rt" title="Product total after this change">Stock after</th><th>Reason</th><th>By</th></tr></thead><tbody id="ahrows"></tbody></table></div>
      <div id="ahstate"></div>
      <div class="pg"><button class="ghost" id="ahprev" aria-label="Previous page">‹</button><span id="ahpn"></span><button class="ghost" id="ahnext" aria-label="Next page">›</button></div>
    </div>
  </section>
  <section id="s-alerts" hidden></section>

  <dialog id="cdlg"><h2 id="ct"></h2><p id="cm"></p><div class="acts-row"><button type="button" class="ghost" id="cno">Go back</button><button type="button" id="cyes">Confirm</button></div></dialog>`;
}
function setTab(t) {
  if (!ENABLED.includes(t)) return;      // a tab that is switched off can never be opened (not even from the browser console)
  tab = t; PopList.hide();
  document.querySelectorAll('.tabs button').forEach(b => b.classList.toggle('on', b.dataset.tab === t));
  $$('s-over').hidden = t !== 'overview'; $$('s-hist').hidden = t !== 'hist'; $$('s-adj').hidden = t !== 'adj'; $$('s-alerts').hidden = t !== 'alerts';
  if (t === 'overview' && ov.dirty) loadOver();
  if (t === 'hist' && (!histLoaded || histDirty)) { histLoaded = true; histDirty = false; loadHist(); }
  if (t === 'adj') { renderAdj(); if (canAdj() && ah.dirty) loadAdjHist(); }
  if (t === 'alerts') loadAlerts();
}

// ---------- History ----------
function histQuery(q) {
  if (prod) q = q.eq('product_id', prod.id);
  if ($$('htype').value) q = q.eq('movement_type', $$('htype').value);
  const [from, to] = T.range($$('hdate').value, $$('hfrom').value, $$('hto').value);
  if (from) q = q.gte('created_at', new Date(from + 'T00:00:00').toISOString());
  if (to) q = q.lt('created_at', new Date(new Date(to + 'T00:00:00').getTime() + 86400000).toISOString());
  const s = $$('hq').value.trim().replace(/[,()%\\*"]/g, ' ').replace(/\s+/g, ' ').trim();
  if (s) q = q.or(`reference_id.ilike.%${s}%,notes.ilike.%${s}%`);
  return q;
}
const SEL = 'id,product_id,batch_id,movement_type,quantity,previous_quantity,new_quantity,reference_type,reference_id,notes,created_by,created_at,products(product_name,unit)';
async function enrich(data) {
  const bs = [...new Set(data.map(r => r.batch_id).filter(b => b && !(b in bnames)))], us = [...new Set(data.map(r => r.created_by).filter(u => u && !(u in names)))];
  const [b, u] = await Promise.all([bs.length ? db.from('product_batches').select('id,batch_number').in('id', bs) : { data: [] }, us.length ? db.from('profiles').select('id,full_name').in('id', us) : { data: [] }]);
  (b.data || []).forEach(x => { bnames[x.id] = x.batch_number; }); (u.data || []).forEach(x => { names[x.id] = x.full_name; }); us.forEach(x => { if (!(x in names)) names[x] = '—'; });
}
function histRow(r) {
  const t = TYPES[r.movement_type] || [r.movement_type, 'arc'], q = Number(r.quantity), ref = ['purchase', 'sale'].includes(r.reference_type) ? r.reference_id : '';
  return [r.created_at, r.products?.product_name || '—', bnames[r.batch_id] || '—', t[0], q, r.new_quantity, ref || '', r.notes || '', names[r.created_by] || '—', r.products?.unit || '', t[1]];
}
async function loadHist() {
  const my = ++reqId;
  $$('hstate').innerHTML = ''; $$('htw').hidden = false;
  $$('hrows').innerHTML = '<tr><td colspan="9"><div class="sk"></div></td></tr>'.repeat(4);
  const { data, count, error } = await histQuery(db.from('inventory_movements').select(SEL, { count: 'exact' }).eq('company_id', cid)).order('created_at', { ascending: false }).order('id', { ascending: false }).range(page * PAGE, page * PAGE + PAGE - 1);
  if (my !== reqId) return;
  if (error) {
    const f = fail(error, 'history'); $$('hrows').innerHTML = ''; $$('hpn').textContent = ''; $$('hprev').disabled = $$('hnext').disabled = true; $$('htw').hidden = true;
    return void ($$('hstate').innerHTML = `<div class="st"><h3>Unable to load stock history.</h3><p>${esc(f.auth ? f.text : 'Please check your connection and try again.')}</p><button id="hretry">Try again</button></div>`);
  }
  total = count || 0;
  if (!data.length && page > 0) { page = Math.max(0, Math.ceil(total / PAGE) - 1); return loadHist(); }
  await enrich(data); if (my !== reqId) return;
  rows = data;
  $$('hpn').textContent = total ? `${page * PAGE + 1}–${Math.min(total, (page + 1) * PAGE)} of ${total}` : '0';
  $$('hprev').disabled = page === 0; $$('hnext').disabled = (page + 1) * PAGE >= total;
  if (!data.length) { $$('hrows').innerHTML = ''; $$('htw').hidden = true; const f = prod || $$('htype').value || $$('hdate').value || $$('hq').value.trim();
    return void ($$('hstate').innerHTML = f ? '<div class="st"><h3>No movements match your filters</h3><p>Try changing or clearing the filters.</p></div>' : '<div class="st"><h3>No stock movements yet</h3><p>Purchases, sales and adjustments will appear here.</p></div>'); }
  $$('hrows').innerHTML = data.map(r => { const [dt, pn, bn, tl, q, after, ref, note, by, unit, cls] = histRow(r);
    return `<tr><td>${fdt(dt)}</td><td>${esc(pn)}</td><td>${esc(bn)}</td><td><span class="b ${cls}">${esc(tl)}</span></td><td class="rt ${q >= 0 ? 'up' : 'down'}">${q >= 0 ? '+' : '−'}${num(Math.abs(q))} ${esc(unit)}</td><td class="rt">${num(after)} ${esc(unit)}</td><td>${esc(ref || '—')}</td><td style="white-space:normal;min-width:160px">${esc(note || '—')}</td><td>${esc(by)}</td></tr>`; }).join('');
}
async function exportHist() {
  const { data, error } = await histQuery(db.from('inventory_movements').select(SEL).eq('company_id', cid)).order('created_at', { ascending: false }).order('id', { ascending: false }).range(0, 1999);
  if (error) return void fail(error, 'export');
  await enrich(data);
  T.csv('stock-history.csv', ['Date time', 'Product', 'Batch', 'Type', 'Change', 'Unit', 'Stock after', 'Reference', 'Reason', 'By'], data.map(r => { const [dt, pn, bn, tl, q, after, ref, note, by, unit] = histRow(r); return [new Date(dt).toLocaleString('en-IN'), pn, bn, tl, q, unit, after, ref, note, by]; }));
  if (data.length === 2000) T.toast('Exported the newest 2,000 movements. Narrow the dates to export older ones.', false);
}

// ---------- product picker (shared by history filter and the adjust form) ----------
async function pickProduct(input, onPick, activeOnly) {
  const s = input.value.trim().replace(/[,()%\\*"]/g, ' ').replace(/\s+/g, ' ').trim();
  if (!s) { PopList.hide(); return; }
  const my = ++searchSeq;
  let q = db.from('products').select('id,product_name,sku,product_code,unit,is_active').eq('company_id', cid).or(`product_name.ilike.%${s}%,sku.ilike.%${s}%,product_code.ilike.%${s}%`).order('product_name').limit(10);
  if (activeOnly) q = q.eq('is_active', true);
  const { data, error } = await q;
  if (my !== searchSeq || !input.isConnected) return;
  if (error) { console.warn(error); PopList.show(input, '<div class="none">Search failed. Try again.</div>', null); return; }
  PopList.show(input, data.length ? data.map((p, i) => `<button type="button" data-i="${i}"><b>${esc(p.product_name)}</b><span class="hint">${esc([p.sku || p.product_code, p.unit, p.is_active ? '' : 'archived'].filter(Boolean).join(' · '))}</span></button>`).join('') : '<div class="none">No product found.</div>', i => onPick(data[i]));
}
function renderProdChip() {
  $$('pfwrap').innerHTML = prod ? `<span class="chip"><b>${esc(prod.product_name)}</b><button class="ghost" id="pclear" aria-label="Clear product filter">✕</button></span>` : '<input id="hp" placeholder="Filter by product…" autocomplete="off" aria-label="Filter by product">';
}

// ---------- Overview (stock by batch) ----------
const OVSEL = 'id,product_id,batch_number,quantity,expiry_date,products(product_name,unit)';
function statusOf(b) {
  if (!b.expiry_date) return ['in', 'Normal'];
  const d = daysTo(b.expiry_date);
  return d < 0 ? ['out', 'Expired'] : d <= ov.days ? ['low', 'Expiring soon'] : ['in', 'Normal'];
}
const chipHtml = (inputId, obj, clearId) => obj ? `<span class="chip"><b>${esc(obj.product_name)}</b><button class="ghost" id="${clearId}" aria-label="Clear product filter">✕</button></span>` : `<input id="${inputId}" placeholder="Filter by product…" autocomplete="off" aria-label="Filter by product">`;
async function loadOver() {
  const my = ++ov.req; ov.dirty = false;
  $$('ostate').innerHTML = ''; $$('otw').hidden = false; $$('oact').hidden = !canAdj();
  $$('orows').innerHTML = '<tr><td colspan="6"><div class="sk"></div></td></tr>'.repeat(4);
  try {
    if (ov.days === null) {      // the shop's own "expiring soon" window (company_settings.expiry_alert_days); 30 when there is no settings row
      const s = await db.from('company_settings').select('expiry_alert_days').eq('company_id', cid).maybeSingle();
      ov.days = s.data && s.data.expiry_alert_days != null ? Number(s.data.expiry_alert_days) : 30;
    }
    const today = istToday();
    let q = db.from('product_batches').select(OVSEL, { count: 'exact' }).eq('company_id', cid);
    if (!$$('oempty').checked) q = q.gt('quantity', 0);
    if ($$('oexp').checked) q = q.lt('expiry_date', today);
    if (ov.prod) q = q.eq('product_id', ov.prod.id);
    const cnt = () => db.from('product_batches').select('id', { count: 'exact', head: true }).eq('company_id', cid).gt('quantity', 0);
    const [list, c1, c2] = await Promise.all([q.order('expiry_date', { ascending: true, nullsFirst: false }).order('batch_number').range(ov.page * PAGE, ov.page * PAGE + PAGE - 1), cnt(), cnt().lt('expiry_date', today)]);
    if (my !== ov.req) return;
    const err = list.error || c1.error || c2.error; if (err) throw err;
    $$('ocnt').textContent = num(c1.count || 0, 0); $$('oexpcnt').textContent = num(c2.count || 0, 0);
    ov.total = list.count || 0;
    if (!list.data.length && ov.page > 0) { ov.page = Math.max(0, Math.ceil(ov.total / PAGE) - 1); return loadOver(); }
    ov.rows = list.data;
    $$('opn').textContent = ov.total ? `${ov.page * PAGE + 1}–${Math.min(ov.total, (ov.page + 1) * PAGE)} of ${ov.total}` : '0';
    $$('oprev').disabled = ov.page === 0; $$('onext').disabled = (ov.page + 1) * PAGE >= ov.total;
    if (!list.data.length) {
      $$('orows').innerHTML = ''; $$('otw').hidden = true;
      return void ($$('ostate').innerHTML = ov.prod || $$('oexp').checked ? '<div class="st"><h3>No batches match your filters</h3><p>Try changing or clearing the filters.</p></div>' : '<div class="st"><h3>No batches with stock</h3><p>Stock added by purchases or adjustments will appear here.</p></div>');
    }
    const adm = canAdj();
    $$('orows').innerHTML = list.data.map((b, i) => { const [cls, lbl] = statusOf(b), u = b.products?.unit || '';
      return `<tr><td><b>${esc(b.products?.product_name || '—')}</b></td><td>${esc(b.batch_number)}</td><td>${b.expiry_date ? fdate(b.expiry_date) : '—'}</td><td class="rt">${num(b.quantity)} ${esc(u)}</td><td><span class="b ${cls}">${lbl}</span></td>${adm ? `<td><div class="acts"><button class="ghost" data-oact="adj" data-i="${i}">Adjust</button>${Number(b.quantity) > 0 ? `<button class="ghost" data-oact="wo" data-i="${i}">Write off</button>` : ''}</div></td>` : ''}</tr>`; }).join('');
  } catch (e) {
    if (my !== ov.req) return;
    const f = fail(e, 'overview'); $$('orows').innerHTML = ''; $$('opn').textContent = ''; $$('oprev').disabled = $$('onext').disabled = true; $$('otw').hidden = true;
    $$('ostate').innerHTML = `<div class="st"><h3>Unable to load stock.</h3><p>${esc(f.auth ? f.text : 'Please check your connection and try again.')}</p><button id="oretry">Try again</button></div>`;
  }
}
function wireOverview() {
  const so = $$('s-over'), reload = () => { ov.page = 0; loadOver(); };
  so.addEventListener('input', e => { if (e.target.id === 'op') { clearTimeout(otimer); otimer = setTimeout(() => pickProduct(e.target, p => { ov.prod = p; $$('opwrap').innerHTML = chipHtml('op', p, 'opclear'); reload(); }, false), 250); } });
  so.addEventListener('keydown', e => { if (e.target.id === 'op') PopList.key(e); });
  so.addEventListener('change', e => { if (e.target.id === 'oexp' || e.target.id === 'oempty') reload(); });
  so.onclick = e => {
    const id = e.target.id, a = e.target.closest('[data-oact]');
    if (id === 'opclear') { ov.prod = null; $$('opwrap').innerHTML = chipHtml('op', null, 'opclear'); reload(); }
    if (id === 'oref' || id === 'oretry') loadOver();
    if (a) { const b = ov.rows[+a.dataset.i]; if (b) openAdjust({ product_id: b.product_id, product_name: b.products?.product_name, unit: b.products?.unit, batch_id: b.id, quantity: b.quantity }, a.dataset.oact === 'wo' ? 'writeoff' : 'adjust'); }
  };
  $$('oprev').onclick = () => { ov.page--; loadOver(); }; $$('onext').onclick = () => { ov.page++; loadOver(); };
}

// ---------- Adjust stock / Write-off ----------
// Database call (the only write): rpc('adjust_stock', { p_product, p_batch, p_kind: 'increase' | 'decrease' | 'damage', p_qty, p_notes (the reason), p_request })
const unitOf = () => adj?.product?.unit || '';
const batchOf = () => adj?.batches?.find(x => x.id === $$('abatch')?.value);
const kindNow = () => amode === 'writeoff' ? 'damage' : ($$('akind')?.value || 'decrease');
const fmt3 = v => num(Number(v) / 1000);
function setSaveBusy(on) { const s = $$('asave'); if (s) s.disabled = on || !adj?.product; }
function setDefaultReason() { const r = $$('areason'); if (!r) return; const b = batchOf(); r.value = amode === 'writeoff' ? (b && isExpired(b) ? 'Expired' : 'Damaged') : 'Count correction'; }
function openAdjust(item, mode) {       // from an Overview row (or the dormant alerts tab): open the Adjust tab with the product and batch already chosen
  if (!canAdj()) return;
  amode = mode;
  adj = { req: T.uuid(), product: { id: item.product_id, product_name: item.product_name, unit: item.unit }, batches: [], batch: item.batch_id, total: null, pre: { qty: mode === 'writeoff' ? String(item.quantity) : '' } };
  setTab('adj'); selectAdjProduct(adj.product);
}
const startWriteOff = item => openAdjust({ product_id: item.product_id, product_name: item.product_name, unit: item.unit, batch_id: item.batch_id, quantity: item.quantity }, 'writeoff');
async function selectAdjProduct(p) {
  adj = { ...(adj || {}), product: p, batches: [], batch: adj?.batch || '', total: null };
  renderAdj();
  const [b, i] = await Promise.all([
    db.from('product_batches').select('id,batch_number,quantity,expiry_date').eq('company_id', cid).eq('product_id', p.id).order('expiry_date', { ascending: true, nullsFirst: false }).order('batch_number'),
    db.from('inventory').select('quantity').eq('company_id', cid).eq('product_id', p.id).maybeSingle()]);
  if (adj?.product?.id !== p.id) return;
  if (b.error) return void fail(b.error, 'batches');
  adj.batches = b.data; adj.total = i.data ? Number(i.data.quantity) : null;
  if (!adj.batches.some(x => x.id === adj.batch)) adj.batch = '';
  const pre = adj.pre; adj.pre = null; renderAdj();
  if (pre) { if (pre.qty) $$('aqty').value = pre.qty; setDefaultReason(); refreshAdj(); }
}
function renderAdj(reset = false) {      // reset = true: start from a completely blank form (after a save, or when the product is changed)
  const el = $$('aform'), allowed = canAdj();
  $$('amodes').hidden = $$('ahsec').hidden = !allowed;
  if (!allowed) { el.innerHTML = '<div class="st" style="margin-top:20px"><h3>Stock adjustments are for owners and managers</h3><p>Ask the shop owner or a manager to correct or write off stock.</p></div>'; return; }
  document.querySelectorAll('#amodes button').forEach(b => b.classList.toggle('on', b.dataset.mode === amode));
  const cur = !reset && $$('aqty') ? { mode: el.dataset.mode, kind: $$('akind')?.value, qty: $$('aqty').value, reason: $$('areason').value, note: $$('anote').value } : null;
  const p = adj?.product, wo = amode === 'writeoff', batches = (adj?.batches || []).filter(b => !wo || Number(b.quantity) > 0);
  el.dataset.mode = amode;
  el.innerHTML = `<div id="aerr" class="errbox" hidden></div>
    <div class="card2"><div class="g">
      <div class="f"><label for="ap">Product</label>${p ? `<div class="chip"><b>${esc(p.product_name)}</b>${adj.total !== null ? `<span class="hint">In stock: ${num(adj.total)} ${esc(p.unit)}</span>` : ''}<button class="ghost" id="aclear" aria-label="Change product">Change</button></div>` : '<input id="ap" placeholder="Search product, SKU or code…" autocomplete="off">'}</div>
      <div class="f"><label for="abatch">Batch</label><select id="abatch" ${p ? '' : 'disabled'}><option value="">${p ? (adj.batches.length ? (batches.length ? 'Select batch' : 'No batch with stock') : 'Loading batches…') : 'Choose a product first'}</option>${batches.map(b => `<option value="${b.id}">${esc(b.batch_number)} · ${num(b.quantity)} ${esc(p.unit)}${b.expiry_date ? ' · exp ' + fdate(b.expiry_date) : ''}${isExpired(b) ? ' · EXPIRED' : ''}</option>`).join('')}</select><p class="ainfo" id="ainfo"></p></div>
      ${wo ? '<div><label>Type</label><div class="static">Write-off (−) of damaged or expired stock</div></div>' : '<div><label for="akind">Type</label><select id="akind"><option value="increase">Increase stock (+)</option><option value="decrease">Decrease stock (−)</option></select></div>'}
      <div><label for="aqty">Quantity${p ? ' (' + esc(p.unit) + ')' : ''}</label><div class="qrow"><input id="aqty" inputmode="decimal" placeholder="0" autocomplete="off"><button type="button" class="ghost" id="afull" title="Use the whole quantity of the batch">Full batch</button></div></div>
      <div><label for="areason">Reason *</label><select id="areason">${REASONS[wo ? 'writeoff' : 'adjust'].map(r => `<option>${r}</option>`).join('')}</select></div>
      <div><label for="anote">Note <span class="hint">(required for “Other”)</span></label><input id="anote" maxlength="250" autocomplete="off"></div>
    </div><div id="apreview" class="preview" hidden aria-live="polite"></div></div>
    <div class="acts-row"><button id="asave" type="button" ${p && !busy && !confirming ? '' : 'disabled'}>${wo ? 'Review &amp; write off' : 'Review &amp; save adjustment'}</button></div>`;
  const same = cur && cur.mode === amode;
  if (same) { if ($$('akind') && cur.kind) $$('akind').value = cur.kind; $$('aqty').value = cur.qty; if (cur.reason) $$('areason').value = cur.reason; $$('anote').value = cur.note; }
  if (adj?.batch) { $$('abatch').value = adj.batch; if (adj.batches.length && $$('abatch').value !== adj.batch) adj.batch = ''; }   // forget it only once the batch list has really loaded
  if (!same) setDefaultReason();
  refreshAdj();
}
function refreshAdj() {         // current quantities, kind rules and the expected result, recalculated on every change
  const info = $$('ainfo'), pv = $$('apreview'); if (!info) return;
  const b = batchOf(), k = kindNow(), exp = !!b && isExpired(b), u = esc(unitOf()), ko = $$('akind');
  if (ko) { const inc = ko.querySelector('option[value="increase"]'); inc.disabled = exp; if (exp && ko.value === 'increase') ko.value = 'decrease'; }
  const kk = kindNow();
  $$('afull').hidden = kk === 'increase';
  info.innerHTML = b ? `Batch <b>${esc(b.batch_number)}</b> holds <b>${num(b.quantity)} ${u}</b>${adj.total != null ? ` · product total <b>${num(adj.total)} ${u}</b>` : ''}${b.expiry_date ? ` · expires ${fdate(b.expiry_date)}${exp ? ' <span class="exp">EXPIRED</span>' : ''}` : ''}${exp && amode === 'adjust' ? '<br>An expired batch cannot be increased. Use “Write off damaged / expired” to remove it.' : ''}` : '';
  const q = D3($$('aqty').value);
  if (!b || q === null || q <= 0n) { pv.hidden = true; return; }
  const bq = D3(b.quantity), delta = kk === 'increase' ? q : -q, nb = bq + delta, nt = adj.total != null ? D3(adj.total) + delta : null;
  const bad = nb < 0n || (nt !== null && nt < 0n) || (kk === 'increase' && exp);
  pv.hidden = false; pv.className = 'preview' + (bad ? ' bad' : '');
  pv.innerHTML = `After this change: batch <b>${fmt3(bq)} → ${fmt3(nb)} ${u}</b>${nt !== null ? ` · product total <b>${fmt3(D3(adj.total))} → ${fmt3(nt)} ${u}</b>` : ''}${bad ? ' — <b>not allowed</b>' : ''}`;
}
function adjValidate() {
  const errs = [], b = batchOf(), k = kindNow(), raw = $$('aqty').value.trim(), q = D3(raw), r = $$('areason').value, note = $$('anote').value.trim();
  if (!adj?.product) errs.push('Choose a product.');
  if (!b) errs.push('Choose a batch.');
  if (raw === '') errs.push('Enter the quantity.'); else if (q === null) errs.push('Enter a valid quantity (up to 3 decimals).'); else if (q <= 0n) errs.push('Quantity must be more than 0.');
  if (b && q !== null && q > 0n) {
    if (k === 'increase' && isExpired(b)) errs.push('This batch has expired, so stock cannot be added to it. Use “Write off damaged / expired” to remove it.');
    if (k !== 'increase' && q > D3(b.quantity)) errs.push(`The batch only holds ${num(b.quantity)} ${unitOf()}.`);
    if (k !== 'increase' && adj.total != null && q > D3(adj.total)) errs.push(`The product total is only ${num(adj.total)} ${unitOf()}.`);
  }
  if (!r) errs.push('Choose a reason.'); else if (r === 'Other' && note.length < 3) errs.push('Please type a short note for “Other”.');
  const box = $$('aerr'); box.hidden = !errs.length; box.innerHTML = errs.length ? `<b>Please fix the following:</b><ul>${errs.map(e => `<li>${esc(e)}</li>`).join('')}</ul>` : '';
  return errs;
}
function afterSave() { adj = null; ov.dirty = true; histDirty = true; ah.page = 0; renderAdj(true); loadAdjHist(); }
async function submitAdj() {
  if (busy || confirming || !canAdj()) return;        // a second click while a confirmation is open or a request is running does nothing
  if (adjValidate().length) return;
  const b = batchOf(), k = kindNow(), q = D3($$('aqty').value), qtyS = $$('aqty').value.trim(), unit = unitOf(), name = adj.product.product_name;
  const notes = ($$('areason').value + ($$('anote').value.trim() ? ': ' + $$('anote').value.trim() : '')).slice(0, 300);
  const bq = D3(b.quantity), delta = k === 'increase' ? q : -q, expired = isExpired(b);
  const msg = `${k === 'increase' ? 'Add' : k === 'damage' ? 'Write off' : 'Remove'} ${num(qtyS)} ${unit} ${k === 'increase' ? 'to' : 'from'} ${name}, batch ${b.batch_number}. Batch: ${fmt3(bq)} → ${fmt3(bq + delta)} ${unit}${adj.total != null ? `. Product total: ${num(adj.total)} → ${fmt3(D3(adj.total) + delta)} ${unit}` : ''}. Reason: ${notes}.`
    + (expired && k !== 'increase' ? ' This cannot be reversed from the app: an expired batch can never be increased.' : ' You can undo it later with another adjustment.');
  confirming = true; setSaveBusy(true);
  const yes = await T.ask({ title: k === 'damage' ? 'Write off this stock?' : k === 'increase' ? 'Save this stock increase?' : 'Save this stock decrease?', msg, ok: k === 'damage' ? 'Write off stock' : 'Save adjustment', danger: k !== 'increase' });
  confirming = false;
  if (!yes) return void setSaveBusy(false);
  busy = true;
  try {
    const res = await db.rpc('adjust_stock', { p_product: adj.product.id, p_batch: b.id, p_kind: k, p_qty: qtyS, p_notes: notes, p_request: adj.req });
    if (res.error) {
      if (res.error.code === '23505') { T.toast('This change was already saved. It was not applied twice.'); return void afterSave(); }
      const f = fail(res.error, 'adjust', 'Stock was not changed.');
      if (f.reused) adj.req = T.uuid();
      return;
    }
    T.toast(`${k === 'damage' ? 'Written off.' : 'Stock updated.'} ${name} now has ${num(res.data)} ${unit} in total.`);
    afterSave();
  } catch (e) { fail(e, 'adjust', 'Stock was not changed.'); }
  finally { busy = false; setSaveBusy(false); }
}
function wireAdjust() {
  const sa = $$('s-adj');
  sa.addEventListener('input', e => {
    const id = e.target.id;
    if (id === 'ap') { clearTimeout(atimer); atimer = setTimeout(() => pickProduct(e.target, p => { adj = { req: T.uuid() }; selectAdjProduct(p); }, true), 250); }
    if (id === 'aqty' || id === 'anote') refreshAdj();
    if (id === 'ahq') { clearTimeout(ahtimer); ahtimer = setTimeout(() => { ah.page = 0; loadAdjHist(); }, 300); }
    if (id === 'ahp') { clearTimeout(ahtimer); ahtimer = setTimeout(() => pickProduct(e.target, p => { ah.prod = p; $$('ahpwrap').innerHTML = chipHtml('ahp', p, 'ahpclear'); ah.page = 0; loadAdjHist(); }, false), 250); }
  });
  sa.addEventListener('keydown', e => { if (e.target.id === 'ap' || e.target.id === 'ahp') PopList.key(e); });
  sa.addEventListener('change', e => {
    const id = e.target.id;
    if (id === 'abatch') { adj.batch = e.target.value; if (amode === 'writeoff') setDefaultReason(); refreshAdj(); }
    if (id === 'akind' || id === 'areason') refreshAdj();
    if (id === 'ahtype' || id === 'ahfrom' || id === 'ahto') { ah.page = 0; loadAdjHist(); }
    if (id === 'ahdate') { const c = e.target.value === 'custom'; $$('ahfrom').hidden = $$('ahto').hidden = !c; ah.page = 0; loadAdjHist(); }
  });
  sa.onclick = e => {
    const id = e.target.id, mb = e.target.closest('#amodes button');
    if (mb) { if (busy || confirming || mb.dataset.mode === amode) return; amode = mb.dataset.mode; if (adj) adj.req = T.uuid(); renderAdj(); return; }
    if (id === 'asave') submitAdj();
    if (id === 'aclear') { adj = null; renderAdj(true); }
    if (id === 'afull') { const b = batchOf(); if (b) { $$('aqty').value = String(b.quantity); refreshAdj(); } }
    if (id === 'ahpclear') { ah.prod = null; $$('ahpwrap').innerHTML = chipHtml('ahp', null, 'ahpclear'); ah.page = 0; loadAdjHist(); }
    if (id === 'ahretry') loadAdjHist();
  };
  $$('ahprev').onclick = () => { ah.page--; loadAdjHist(); }; $$('ahnext').onclick = () => { ah.page++; loadAdjHist(); };
}

// ---------- Adjustments & write-offs history (same look and paging as Stock History) ----------
function ahQuery(q) {
  q = q.in('movement_type', ['adjustment', 'damage']);
  if (ah.prod) q = q.eq('product_id', ah.prod.id);
  const t = $$('ahtype').value;
  if (t === 'inc') q = q.eq('movement_type', 'adjustment').gt('quantity', 0);
  else if (t === 'dec') q = q.eq('movement_type', 'adjustment').lt('quantity', 0);
  else if (t === 'wo') q = q.eq('movement_type', 'damage');
  const [from, to] = T.range($$('ahdate').value, $$('ahfrom').value, $$('ahto').value);
  if (from) q = q.gte('created_at', new Date(from + 'T00:00:00').toISOString());
  if (to) q = q.lt('created_at', new Date(new Date(to + 'T00:00:00').getTime() + 86400000).toISOString());
  const s = $$('ahq').value.trim().replace(/[,()%\\*"]/g, ' ').replace(/\s+/g, ' ').trim();
  if (s) q = q.ilike('notes', `%${s}%`);
  return q;
}
const adjType = r => r.movement_type === 'damage' ? ['out', 'Write-off'] : Number(r.quantity) > 0 ? ['in', 'Increase'] : ['low', 'Decrease'];
async function loadAdjHist() {
  if (!canAdj()) return;
  const my = ++ah.req; ah.dirty = false;
  $$('ahstate').innerHTML = ''; $$('ahtw').hidden = false;
  $$('ahrows').innerHTML = '<tr><td colspan="9"><div class="sk"></div></td></tr>'.repeat(3);
  const { data, count, error } = await ahQuery(db.from('inventory_movements').select(SEL, { count: 'exact' }).eq('company_id', cid)).order('created_at', { ascending: false }).order('id', { ascending: false }).range(ah.page * PAGE, ah.page * PAGE + PAGE - 1);
  if (my !== ah.req) return;
  if (error) {
    const f = fail(error, 'adjustment history'); $$('ahrows').innerHTML = ''; $$('ahpn').textContent = ''; $$('ahprev').disabled = $$('ahnext').disabled = true; $$('ahtw').hidden = true;
    return void ($$('ahstate').innerHTML = `<div class="st"><h3>Unable to load adjustments.</h3><p>${esc(f.auth ? f.text : 'Please check your connection and try again.')}</p><button id="ahretry">Try again</button></div>`);
  }
  ah.total = count || 0;
  if (!data.length && ah.page > 0) { ah.page = Math.max(0, Math.ceil(ah.total / PAGE) - 1); return loadAdjHist(); }
  await enrich(data); if (my !== ah.req) return;
  $$('ahpn').textContent = ah.total ? `${ah.page * PAGE + 1}–${Math.min(ah.total, (ah.page + 1) * PAGE)} of ${ah.total}` : '0';
  $$('ahprev').disabled = ah.page === 0; $$('ahnext').disabled = (ah.page + 1) * PAGE >= ah.total;
  if (!data.length) {
    $$('ahrows').innerHTML = ''; $$('ahtw').hidden = true; const f = ah.prod || $$('ahtype').value || $$('ahdate').value || $$('ahq').value.trim();
    return void ($$('ahstate').innerHTML = f ? '<div class="st"><h3>No adjustments match your filters</h3><p>Try changing or clearing the filters.</p></div>' : '<div class="st"><h3>No adjustments or write-offs yet</h3><p>Stock corrections and write-offs will appear here.</p></div>');
  }
  $$('ahrows').innerHTML = data.map(r => { const [cls, lbl] = adjType(r), q = Number(r.quantity), u = r.products?.unit || '';
    return `<tr><td>${fdt(r.created_at)}</td><td>${esc(r.products?.product_name || '—')}</td><td>${esc(bnames[r.batch_id] || '—')}</td><td><span class="b ${cls}">${lbl}</span></td><td class="rt ${q >= 0 ? 'up' : 'down'}">${q >= 0 ? '+' : '−'}${num(Math.abs(q))} ${esc(u)}</td><td class="rt">${num(r.previous_quantity)} ${esc(u)}</td><td class="rt">${num(r.new_quantity)} ${esc(u)}</td><td style="white-space:normal;min-width:160px">${esc(r.notes || '—')}</td><td>${esc(names[r.created_by] || '—')}</td></tr>`; }).join('');
}

// ---------- Alerts (Step 4): expired / expiring batches, low and out-of-stock products, alert settings. Read-only; "Write off" opens the Step 3 write-off form ----------
async function loadAlerts() {
  const el = $$('s-alerts'); el.innerHTML = '<div class="sk" style="margin-top:14px"></div>';
  const { data, error } = await db.rpc('stock_alerts', { p_company: cid, p_limit: 200 });
  if (error || !data || !data.counts) { const f = error ? fail(error, 'alerts') : {}; el.innerHTML = `<div class="st"><h3>Unable to load alerts.</h3><p>${esc(f.auth ? f.text : f.missing ? 'The database update for stock alerts has not been installed yet. Please ask your administrator to run the Step 4 SQL.' : 'Please check your connection and try again.')}</p><button id="aretry">Try again</button></div>`; return; }
  alerts = data; const c = data.counts, cost = data.show_cost;
  const batchTable = (title, list, cls, writeoff, total) => `<div class="sec"><h3>${title} <span class="b ${cls}">${total}</span></h3>${list.length ? `<div class="tw"><table><thead><tr><th>Product</th><th>Batch</th><th>Expiry</th><th class="rt">Days</th><th class="rt">Quantity</th>${cost ? '<th class="rt">Cost value</th>' : ''}<th></th></tr></thead><tbody>
    ${list.map((x, i) => `<tr><td><b>${esc(x.product_name)}</b></td><td>${esc(x.batch_number)}</td><td>${fdate(x.expiry_date)}</td><td class="rt ${x.days < 0 ? 'down' : ''}">${x.days < 0 ? 'expired ' + (-x.days) + ' d ago' : x.days === 0 ? 'today' : x.days + ' d'}</td><td class="rt">${num(x.quantity)} ${esc(x.unit)}</td>${cost ? `<td class="rt">${Number(x.cost) > 0 ? money(x.value) : '<span class="hint">cost not recorded</span>'}</td>` : ''}
      <td>${writeoff && canAdj() ? `<button class="ghost" data-wo="${i}">Write off</button>` : ''}</td></tr>`).join('')}</tbody></table></div>
    ${cost && list.some(x => !(Number(x.cost) > 0)) ? '<p class="hint">Batches with no recorded cost are not given a value.</p>' : ''}${total > list.length ? `<p class="hint">Showing the first ${list.length} of ${total}.</p>` : ''}` : '<p class="hint">None.</p>'}</div>`;
  const prodTable = (title, list, cls, low, total) => `<div class="sec"><h3>${title} <span class="b ${cls}">${total}</span></h3>${list.length ? `<div class="tw"><table><thead><tr><th>Product</th>${low ? '<th class="rt">In stock</th><th class="rt">Alert level</th>' : ''}</tr></thead><tbody>
    ${list.map(x => `<tr><td><b>${esc(x.product_name)}</b></td>${low ? `<td class="rt">${num(x.quantity)} ${esc(x.unit)}</td><td class="rt">${num(x.threshold)} ${esc(x.unit)} <span class="hint">${x.uses_default ? '(shop default)' : '(product minimum)'}</span></td>` : ''}</tr>`).join('')}</tbody></table></div>${total > list.length ? `<p class="hint">Showing the first ${list.length} of ${total}.</p>` : ''}` : '<p class="hint">None.</p>'}</div>`;
  const known = l => l.reduce((a, x) => a + (Number(x.cost) > 0 ? Number(x.value) : 0), 0);
  el.innerHTML = `<div class="cards s5" style="margin-top:14px">${[['Expired batches', c.expired], ['Expiring within ' + data.expiry_days + ' days', c.expiring_soon], ['Low stock', c.low], ['Out of stock', c.out]].map(([k, v]) => `<div class="card"><small>${k}</small><b>${v}</b></div>`).join('')}
      ${cost ? `<div class="card"><small>Expired + expiring (known cost)</small><b>${money(known(data.expired) + known(data.expiring_soon))}</b></div>` : ''}</div>
    ${batchTable('Expired stock', data.expired, 'out', true, c.expired)}${batchTable('Expiring soon', data.expiring_soon, 'low', false, c.expiring_soon)}${prodTable('Low stock', data.low, 'low', true, c.low)}${prodTable('Out of stock', data.out, 'out', false, c.out)}
    <div class="sec card2"><h3>Alert settings</h3><p class="hint">A product uses its own minimum stock. If that is 0, the shop default below applies (0 = no default). “Expiring soon” looks this many days ahead.</p>
      ${isOwner() ? `<div class="g"><div><label for="slow">Shop default low-stock level</label><input id="slow" type="number" min="0" step="1" value="${data.low_default}"></div><div><label for="sexp">Expiry warning (days)</label><input id="sexp" type="number" min="1" max="365" step="1" value="${data.expiry_days}"></div></div><div class="acts-row"><button id="ssave" type="button">Save settings</button></div>`
        : `<p>Shop default low-stock level: <b>${data.low_default}</b> · Expiry warning: <b>${data.expiry_days} days</b>. Only the owner can change these.</p>`}</div>`;
}
async function saveSettings() {
  if (!isOwner() || busy) return;
  const low = Number($$('slow').value), exp = Number($$('sexp').value);
  if ($$('slow').value.trim() === '' || !Number.isInteger(low) || low < 0 || low > 100000) return T.toast('Low-stock level must be a whole number, 0 or more.', false);
  if (!Number.isInteger(exp) || exp < 1 || exp > 365) return T.toast('Expiry warning must be between 1 and 365 days.', false);
  busy = true;
  try {
    const res = await db.from('company_settings').update({ low_stock_threshold: low, expiry_alert_days: exp }).eq('company_id', cid).select('company_id');
    if (res.error) return void fail(res.error, 'settings', 'Settings were not saved.');
    if (!res.data.length) return void T.toast('Shop settings were not found, or you do not have permission to change them.', false);
    T.toast('Settings saved.'); loadAlerts();
  } catch (e) { fail(e, 'settings'); } finally { busy = false; }
}

function wire() {
  const reload = () => { page = 0; loadHist(); };
  document.querySelector('.tabs').onclick = e => { const b = e.target.closest('button[data-tab]'); if (b) setTab(b.dataset.tab); };
  ['htype', 'hfrom', 'hto'].forEach(i => $$(i).onchange = reload);
  $$('hdate').onchange = () => { const c = $$('hdate').value === 'custom'; $$('hfrom').hidden = $$('hto').hidden = !c; reload(); };
  $$('hq').oninput = () => { clearTimeout(timer); timer = setTimeout(reload, 300); };
  $$('hprev').onclick = () => { page--; loadHist(); }; $$('hnext').onclick = () => { page++; loadHist(); };
  $$('hcsv').onclick = exportHist;
  $$('s-hist').addEventListener('input', e => { if (e.target.id === 'hp') { clearTimeout(timer); timer = setTimeout(() => pickProduct(e.target, p => { prod = p; renderProdChip(); reload(); }, false), 250); } });
  $$('s-hist').addEventListener('keydown', e => { if (e.target.id === 'hp') PopList.key(e); });
  $$('s-hist').onclick = e => { if (e.target.id === 'pclear') { prod = null; renderProdChip(); reload(); } if (e.target.id === 'hretry') loadHist(); };
  wireOverview(); wireAdjust();
  const al = $$('s-alerts');
  al.onclick = e => { if (e.target.id === 'ssave') saveSettings(); if (e.target.id === 'aretry') loadAlerts(); const w = e.target.closest('[data-wo]'); if (w) startWriteOff(alerts.expired[+w.dataset.wo]); };
  $$('out').onclick = async e => { e.preventDefault(); await db.auth.signOut(); location.replace('login.html'); };
  db.auth.onAuthStateChange(evt => { if (evt === 'SIGNED_OUT') location.replace('login.html'); });
}

function init() { shell(); wire(); return boot(); }
async function boot() {
  const { data: { session } } = await db.auth.getSession();
  if (!session) return location.replace('login.html');
  const { data: m, error } = await db.from('company_members').select('company_id,role,companies(name)').eq('user_id', session.user.id).limit(1);
  if (error) { const f = fail(error, 'membership'); $$('ostate').innerHTML = `<div class="st"><h3>Unable to load.</h3><p>${esc(f.auth ? f.text : 'Please check your connection and try again.')}</p><button id="retry-init">Try again</button></div>`; return; }
  if (!m.length) return location.replace('login.html');
  cid = m[0].company_id; role = m[0].role; $$('who').textContent = `${m[0].companies?.name || ''} · ${role}`;
  document.querySelectorAll('.tabs button').forEach(b => { if (!ENABLED.includes(b.dataset.tab)) b.hidden = true; });
  if (ENABLED.length === 1) document.querySelector('.tabs').hidden = true;
  if (!canAdj()) $$('tabadj').hidden = true;
  adj = null; await loadOver();
}
document.addEventListener('click', e => { if (e.target.id === 'retry-init') boot().catch(x => fail(x, 'retry')); });
init().catch(e => { console.error(e); T.toast('Something went wrong. Please refresh the page.', false); });
})();
