// Health estimator visibility and share branding, stored in Supabase with a local fallback.
(function (root, factory) {
  if (typeof module === 'object' && module.exports) module.exports = factory(require('./health-catalog.js'));
  else root.HealthSettings = factory(root.HealthCatalog);
})(typeof self !== 'undefined' ? self : this, function (Cat) {
  const KEY = 'fs_health_settings';
  const TABLE = 'health_estimator_settings';
  const esc = (s) => String(s ?? '').replace(/[&<>"']/g, (c) => ({ '&': '&amp;', '<': '&lt;', '>': '&gt;', '"': '&quot;', "'": '&#39;' }[c]));
  const defaults = () => ({ agency_name: '', agency_phone: '', show_agent_name: false, show_agent_phone: false, disabled_insurers: [], disabled_plans: [] });
  const list = (v) => (Array.isArray(v) ? [...new Set(v.map(String))] : []);
  function clean(s) {
    s = s || {};
    return { agency_name: String(s.agency_name || '').trim().slice(0, 80), agency_phone: String(s.agency_phone || '').trim().slice(0, 30),
      show_agent_name: !!s.show_agent_name, show_agent_phone: !!s.show_agent_phone, disabled_insurers: list(s.disabled_insurers), disabled_plans: list(s.disabled_plans) };
  }

  const insurerId = (insurer) => { const i = Cat.insurerOf(insurer); return i ? i.id : String(insurer || ''); };
  const planId = (insurer, plan) => insurerId(insurer) + '|' + plan;

  const state = { data: defaults(), mode: 'local', db: null, loaded: false, channel: null, ctx: null, pending: 0, queue: Promise.resolve(), offI: new Set(), offP: new Set() };
  const listeners = new Set();
  function set(data, notify) {
    const next = clean(data);
    const changed = JSON.stringify(next) !== JSON.stringify(state.data);
    state.data = next;
    state.offI = new Set(next.disabled_insurers);
    state.offP = new Set(next.disabled_plans);
    if (changed && notify) listeners.forEach((fn) => fn(next));
    return changed;
  }
  function readLocal() { try { return JSON.parse(localStorage.getItem(KEY) || 'null'); } catch (e) { return null; } }
  function writeLocal(extra) { try { localStorage.setItem(KEY, JSON.stringify({ ...state.data, ...extra })); } catch (e) {} }
  const missing = (e) => !!e && (['42P01', 'PGRST205', 'PGRST202', '42883'].includes(e.code) || /does not exist|schema cache|could not find/i.test(e.message || ''));

  async function load(db) {
    if (db) state.db = db;
    let res = { data: null, error: { code: 'PGRST205' } };
    if (state.db) { try { res = await state.db.from(TABLE).select('*').eq('id', 1).maybeSingle(); } catch (e) { res = { error: e }; } }
    if (state.pending) return state.data;
    const local = readLocal();
    if (!res.error && res.data) {
      state.mode = 'supabase';
      // Changes made on this device before the table existed are carried over once.
      if (local && local.unsynced && state.ctx && state.ctx.admin) {
        const up = await state.db.from(TABLE).update({ ...clean(local), updated_at: new Date().toISOString() }).eq('id', 1).select().maybeSingle();
        if (!up.error && up.data) res = up;
      }
      set(res.data, state.loaded);
      writeLocal();
      watch();
    } else if (!state.loaded || state.mode === 'local') {
      state.mode = 'local';
      set(local || defaults(), state.loaded);
    }
    state.loaded = true;
    return state.data;
  }
  function watch() {
    if (state.channel || !state.db || !state.db.channel) return;
    try {
      state.channel = state.db.channel('health-settings').on('postgres_changes', { event: 'UPDATE', schema: 'public', table: TABLE }, (p) => {
        if (state.pending || !p.new) return;
        if (set(p.new, true)) { writeLocal(); paintAdmin(); }
      }).subscribe();
    } catch (e) { state.channel = null; }
  }
  function reset() {
    if (state.channel && state.db && state.db.removeChannel) state.db.removeChannel(state.channel);
    Object.assign(state, { channel: null, loaded: false, ctx: null, db: null, mode: 'local' });
    admin.open.clear(); admin.q = ''; admin.plans = null;
    set(defaults());
  }

  const insurerOn = (insurer) => !state.offI.has(insurerId(insurer));
  const planOn = (insurer, plan) => insurerOn(insurer) && !state.offP.has(planId(insurer, plan));

  function apply(kind, keys, enabled, branding) {
    const d = { ...state.data };
    if (kind === 'branding') Object.assign(d, branding);
    else {
      const f = kind === 'insurer' ? 'disabled_insurers' : 'disabled_plans';
      d[f] = d[f].filter((k) => !keys.includes(k)).concat(enabled ? [] : keys);
    }
    set(d, true);
  }
  function save(kind, keys, enabled, branding) {
    apply(kind, keys || [], enabled, branding);
    if (state.mode !== 'supabase') { writeLocal({ unsynced: true }); return Promise.resolve(true); }
    state.pending += 1;
    const job = state.queue.then(async () => {
      let res;
      try { res = await state.db.rpc('save_health_settings', { p_kind: kind, p_keys: keys || [], p_enabled: enabled !== false, p_branding: branding || null }); } catch (e) { res = { error: e }; }
      state.pending -= 1;
      if (res.error || !res.data) {
        if (missing(res.error)) { state.mode = 'local'; writeLocal({ unsynced: true }); return true; }
        notify('Could not save: ' + ((res.error && res.error.message) || 'try again'), 'error');
        if (!state.pending) await load();
        paintAdmin();
        return false;
      }
      if (!state.pending) { set(res.data, true); writeLocal(); }
      return true;
    });
    state.queue = job.catch(() => {});
    return job;
  }

  // Branding for the shared image. Blank fields fall back to the company settings.
  function branding(ctx) {
    const c = ctx || state.ctx || {}, d = state.data, co = c.company ? c.company() : {};
    const agent = co.agent || {};
    return { name: d.agency_name || co.name || 'Future Shield', phone: d.agency_phone || co.phone || '', logo: co.logo || '',
      agentName: d.show_agent_name ? agent.name || '' : '', agentPhone: d.show_agent_phone ? agent.phone || '' : '' };
  }

  // ---------------------------------------------------------------- admin panel
  const admin = { open: new Set(), q: '', plans: null };
  const notify = (m, t) => { if (state.ctx && state.ctx.toast) state.ctx.toast(m, t); };
  const el = (id) => (typeof document === 'undefined' ? null : document.getElementById(id));

  function planIndex(store) {
    const map = new Map();
    Object.keys(Cat.PLAN_INDEX || {}).forEach((id) => map.set(id, { id, name: Cat.insurerOf(id).name, full: Cat.insurerOf(id).full,
      plans: new Map(Cat.PLAN_INDEX[id].map((p) => [p[0], { name: p[0], kind: p[1] || 'base', quote: !!p[2] }])) }));
    ((store && store.groups) || []).forEach((g) => {
      const id = insurerId(g.insurer);
      if (!map.has(id)) map.set(id, { id, name: g.insurer, full: g.insurer, plans: new Map() });
      map.get(id).plans.set(g.plan_name, { name: g.plan_name, kind: g.cfg.kind, quote: g.quoteOnly });
    });
    return [...map.values()].map((i) => ({ ...i, plans: [...i.plans.values()].sort((a, b) => a.name.localeCompare(b.name)) })).sort((a, b) => a.name.localeCompare(b.name));
  }
  function counts(index) {
    const idx = index || admin.plans || planIndex();
    let insurers = 0, plans = 0, total = 0;
    idx.forEach((i) => {
      const on = i.plans.filter((p) => planOn(i.id, p.name)).length;
      total += i.plans.length; plans += on; if (on) insurers += 1;
    });
    return { insurers, insurersTotal: idx.length, plans, plansTotal: total };
  }

  const sw = (on, attrs, label) => `<label class="hs-switch"><input type="checkbox" role="switch" ${on ? 'checked' : ''} ${attrs} aria-label="${esc(label)}"><span></span></label>`;
  const KIND = { topup: 'Top-up', special: 'Special' };

  function listHtml() {
    const q = admin.q.trim().toLowerCase();
    const title = (n) => (state.ctx && state.ctx.title ? state.ctx.title(n) : n);
    const logo = (i) => (state.ctx && state.ctx.logo ? state.ctx.logo(i.full) : '');
    return admin.plans.map((i, n) => {
      const on = insurerOn(i.id);
      const hitI = !q || i.name.toLowerCase().includes(q);
      const plans = i.plans.map((p, k) => ({ ...p, k })).filter((p) => hitI || p.name.toLowerCase().includes(q));
      if (!plans.length) return '';
      const live = i.plans.filter((p) => !state.offP.has(i.id + '|' + p.name)).length;
      const open = admin.open.has(i.id) || (!!q && !hitI);
      return `<div class="hs-ins${on ? '' : ' hs-off'}">
        <div class="hs-row">
          <button type="button" class="hs-expand" aria-expanded="${open}" onclick="HealthSettings.toggleOpen(${n})">
            <svg class="hs-chev${open ? ' hs-chev-open' : ''}" viewBox="0 0 24 24" aria-hidden="true"><path d="M9 6l6 6-6 6"/></svg>
            ${logo(i)}
            <span class="min-w-0"><b>${esc(i.name)}</b><small>${on ? live + ' of ' + i.plans.length + ' plans on' : 'Hidden from estimator'}</small></span>
          </button>
          ${sw(on, `onchange="HealthSettings.toggleInsurer(${n}, this.checked)"`, 'Show ' + i.name)}
        </div>
        ${open ? `<div class="hs-plans">
          <div class="hs-bulk"><button type="button" onclick="HealthSettings.toggleAll(${n}, true)">All on</button><button type="button" onclick="HealthSettings.toggleAll(${n}, false)">All off</button></div>
          ${plans.map((p) => `<div class="hs-plan"><span class="min-w-0">${esc(title(p.name))}${KIND[p.kind] ? `<em>${KIND[p.kind]}</em>` : ''}${p.quote ? '<em>On quote</em>' : ''}</span>
            ${sw(!state.offP.has(i.id + '|' + p.name), `onchange="HealthSettings.togglePlan(${n}, ${p.k}, this.checked)"`, 'Show ' + p.name)}</div>`).join('')}
        </div>` : ''}
      </div>`;
    }).join('') || '<p class="text-sm text-slate-500 p-3">No insurer or plan matches that search.</p>';
  }
  function statusHtml() {
    const c = counts();
    return `<b>${c.insurers}</b> of ${c.insurersTotal} insurers and <b>${c.plans}</b> of ${c.plansTotal} plans visible`;
  }
  function paintAdmin() {
    if (!admin.plans || !el('hs-list')) return;
    el('hs-list').innerHTML = listHtml();
    el('hs-count').innerHTML = statusHtml();
  }

  function panelHtml() {
    const d = state.data, co = state.ctx.company ? state.ctx.company() : {};
    return `<div class="flex flex-wrap items-start justify-between gap-2 mb-1">
        <h2 class="font-semibold">Health Insurer &amp; Plan Management</h2>
        <span id="hs-count" class="text-xs text-slate-600 bg-slate-100 rounded-full px-3 py-1">${statusHtml()}</span>
      </div>
      <p class="text-xs text-slate-500 mb-3">Turned-off insurers and plans are hidden from the Quick Premium Estimator for everyone. Changes save immediately.</p>
      ${state.mode === 'local' ? '<p class="text-xs rounded-xl bg-amber-50 text-amber-900 ring-1 ring-amber-200 p-3 mb-3">Saved on this device only. Run <code>health_settings.sql</code> in the Supabase SQL editor to apply these settings for all telecallers.</p>' : ''}
      <div class="grid gap-5 lg:grid-cols-3">
        <div class="grid gap-3 content-start">
          <h3 class="text-sm font-semibold">Shared quote card</h3>
          <label class="text-sm">Agency name<input id="hs-name" maxlength="80" value="${esc(d.agency_name || co.name || 'Future Shield')}" class="field mt-1"></label>
          <label class="text-sm">Agency WhatsApp / contact number<input id="hs-phone" type="tel" maxlength="30" value="${esc(d.agency_phone || co.phone || '')}" class="field mt-1"></label>
          <label class="flex items-center gap-2 text-sm"><input id="hs-agent" type="checkbox" ${d.show_agent_name ? 'checked' : ''}> Show telecaller name</label>
          <label class="flex items-center gap-2 text-sm"><input id="hs-agent-phone" type="checkbox" ${d.show_agent_phone ? 'checked' : ''}> Show telecaller phone number</label>
          <p class="text-xs text-slate-500">These details appear in the footer of quote images shared on WhatsApp. Telecaller details come from each user's profile.</p>
          <button type="button" onclick="HealthSettings.saveBranding()" class="btn-primary">Save card details</button>
        </div>
        <div class="lg:col-span-2 min-w-0">
          <input id="hs-q" type="search" value="${esc(admin.q)}" placeholder="Search insurer or plan" aria-label="Search insurer or plan" class="field mb-3" oninput="HealthSettings.search(this.value)">
          <div id="hs-list" class="hs-list">${listHtml()}</div>
        </div>
      </div>`;
  }

  function configure(ctx) { state.ctx = { ...(state.ctx || {}), ...ctx }; if (ctx.db) state.db = ctx.db; }
  async function mountAdmin(box, ctx) {
    if (!box) return;
    configure({ ...ctx, admin: true });
    box.innerHTML = '<div class="skeleton h-6 w-64 rounded"></div>';
    await load(ctx.db);
    if (!box.isConnected) return;
    admin.plans = planIndex(ctx.store && ctx.store());
    box.innerHTML = panelHtml();
  }
  function toggleOpen(n) { const id = admin.plans[n].id; if (!admin.open.delete(id)) admin.open.add(id); paintAdmin(); }
  function search(v) { admin.q = v; paintAdmin(); }
  function toggleInsurer(n, on) { const p = save('insurer', [admin.plans[n].id], on); paintAdmin(); return p; }
  function togglePlan(n, k, on) { const i = admin.plans[n]; const p = save('plan', [i.id + '|' + i.plans[k].name], on); paintAdmin(); return p; }
  function toggleAll(n, on) { const i = admin.plans[n]; const p = save('plan', i.plans.map((x) => i.id + '|' + x.name), on); paintAdmin(); return p; }
  async function saveBranding() {
    const name = el('hs-name').value.trim(), phone = el('hs-phone').value.trim();
    if (!name) return notify('Enter the agency name', 'error');
    const digits = phone.replace(/\D/g, '');
    if (phone && (!/^[+\d\s()-]+$/.test(phone) || digits.length < 10 || digits.length > 13)) return notify('Enter a valid contact number', 'error');
    // Values equal to the company settings stay blank so later company edits carry through.
    const co = state.ctx.company ? state.ctx.company() : {};
    const ok = await save('branding', [], true, { agency_name: name === co.name ? '' : name, agency_phone: phone === co.phone ? '' : phone, show_agent_name: el('hs-agent').checked, show_agent_phone: el('hs-agent-phone').checked });
    if (ok) notify('Quote card details saved', 'success');
  }

  return { load, save, reset, configure, branding, insurerOn, planOn, planId, insurerId, planIndex, counts, mountAdmin,
    toggleOpen, search, toggleInsurer, togglePlan, toggleAll, saveBranding, onChange: (fn) => listeners.add(fn), get: () => state.data, state };
});
