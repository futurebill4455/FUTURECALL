(function (root, factory) {
  if (typeof module === 'object' && module.exports) module.exports = factory(require('./health-catalog.js'), require('./health-plan-features.js'), require('./health-settings.js'), require('./health-share.js'));
  else root.HealthEstimator = factory(root.HealthCatalog, root.HealthPlanFeatures, root.HealthSettings, root.HealthShare);
})(typeof self !== 'undefined' ? self : this, function (Cat, Features, Settings, Share) {
  const KERALA_DISTRICTS = [
    'Thiruvananthapuram', 'Kollam', 'Pathanamthitta', 'Alappuzha', 'Kottayam', 'Idukki',
    'Ernakulam', 'Thrissur', 'Palakkad', 'Malappuram', 'Kozhikode', 'Wayanad', 'Kannur', 'Kasaragod'
  ];
  // Aluva sits inside Ernakulam district but has its own Care Supreme zone.
  const LOCATIONS = KERALA_DISTRICTS.concat(['Aluva']);
  const COMMON_SI = ['100000', '200000', '300000', '400000', '500000', '750000', '1000000', '1500000', '2000000', '2500000', '3000000', '5000000', '7500000', '10000000', '20000000', 'UNLIMITED'];

  function esc(s) {
    return String(s ?? '').replace(/[&<>"']/g, (c) => ({ '&': '&amp;', '<': '&lt;', '>': '&gt;', '"': '&quot;', "'": '&#39;' }[c]));
  }
  const inr = (n) => '₹' + Number(n || 0).toLocaleString('en-IN', { maximumFractionDigits: 0 });
  const blank = (v) => v === null || v === undefined || v === '';
  const labelOf = (v) => (blank(v) ? 'NOT_FOUND' : String(v));
  const known = (v) => !blank(v) && v !== 'NOT_FOUND' && v !== 'unmatched';
  const normSi = (v) => (/^unlimited$/i.test(String(v).trim()) ? 'UNLIMITED' : labelOf(v));
  function numericOrNull(v) {
    if (blank(v) || /^(unlimited|not_found)$/i.test(String(v))) return null;
    const n = Number(v);
    return Number.isFinite(n) ? n : null;
  }
  const siNumber = (v) => (v === 'UNLIMITED' ? 1e15 : numericOrNull(v));
  function siLabel(value) {
    if (value === 'UNLIMITED') return 'Unlimited';
    const n = numericOrNull(value);
    if (n == null) return String(value ?? '');
    if (n >= 10000000) return '₹' + +(n / 10000000).toFixed(2) + ' Cr';
    if (n >= 100000) return '₹' + +(n / 100000).toFixed(2) + ' L';
    return inr(n);
  }

  function normalizePremium(row, batchId) {
    const si = normSi(row.sum_insured_label != null ? row.sum_insured_label : row.sum_insured);
    const prem = labelOf(row.base_premium_label != null ? row.base_premium_label : row.base_premium_inr);
    return {
      batch_id: row.batch_id || batchId || 'batch-1',
      is_verified: !!row.is_verified,
      insurer: row.insurer,
      plan_name: row.plan_name,
      plan_code: labelOf(row.plan_code),
      uin_number: row.uin_number || 'NOT_FOUND',
      policy_type: labelOf(row.policy_type),
      family_composition: labelOf(row.family_composition),
      sum_insured_label: si,
      sum_insured_inr: numericOrNull(si),
      eldest_age_band: labelOf(row.eldest_age_band),
      zone: labelOf(row.zone),
      base_premium_label: prem,
      base_premium_inr: prem === 'NOT_FOUND' ? null : numericOrNull(blank(row.base_premium_inr) ? prem : row.base_premium_inr),
      effective_from: labelOf(row.effective_from),
      document_version: labelOf(row.document_version),
      source_url: row.source_url || ''
    };
  }

  // ---------------------------------------------------------------- age bands
  const bandCache = new Map();
  function parseAgeBand(label) {
    const key = String(label || '').trim();
    if (!bandCache.has(key)) bandCache.set(key, parseBand(key));
    return bandCache.get(key);
  }
  function parseBand(raw) {
    if (!raw || raw === 'NOT_FOUND') return null;
    let s = raw.toLowerCase().replace(/[–—]/g, '-').replace(/^(up)\s+to/, '$1to').replace(/\s+to\s+/, '-').replace(/\s+/g, ' ');
    s = s.replace(/(\d)\s*(?:years?|yrs?|y)\b/g, '$1').replace(/(\d)\s*(?:months?|mths?|m)\b/g, '$1m').replace(/(\d)\s*(?:days?|d)\b/g, '$1d');
    const unit = { m: 1 / 12, d: 1 / 365 };
    const age = (n, u) => Number(n) * (unit[u] || 1);
    let m;
    if ((m = s.match(/^(?:>|above|over)\s*(\d+)$/))) return { min: Number(m[1]) + 0.0001, max: 200 };
    if ((m = s.match(/^>=\s*(\d+)$/))) return { min: Number(m[1]), max: 200 };
    if ((m = s.match(/^(\d+)\s*(?:&|and)?\s*(?:above|over)$/))) return { min: Number(m[1]), max: 200 };
    if ((m = s.match(/^(\d+)\s*\+$/))) return { min: Number(m[1]), max: 200, plus: true };
    if ((m = s.match(/^(?:<=|up ?to|upto|below)\s*(\d+)$/))) return { min: 0, max: Number(m[1]) };
    // "<20" followed by "21-25" in the source chart covers age 20 too.
    if ((m = s.match(/^<\s*(\d+)$/))) return { min: 0, max: Number(m[1]) };
    if ((m = s.match(/^([\d.]+)\s*([md]?)\s*-\s*([\d.]+)\s*([md]?)$/))) {
      const u1 = m[2] || m[4];
      return { min: age(m[1], u1), max: age(m[3], m[4]) };
    }
    if ((m = s.match(/^(\d+)$/))) return { min: Number(m[1]), max: Number(m[1]), exact: true };
    return null;
  }

  function bandMatches(age, label, allLabels) {
    const p = parseAgeBand(label);
    if (!p || !Number.isFinite(age)) return false;
    if (p.exact) return age === p.min;
    // An infant entered as age 0 belongs in a band that starts at 91 days or 3 months.
    if (age === 0 && p.min > 0 && p.min < 1 && p.max >= 1) return true;
    let min = p.min;
    if (p.plus && (allLabels || []).some((o) => { const q = parseAgeBand(o); return q && !q.plus && !q.exact && q.max === p.min; })) min += 1;
    return age + 1e-9 >= min && age - 1e-9 <= p.max;
  }

  function pickAgeBand(age, labels) {
    const unique = [...new Set(labels.filter(Boolean))];
    const hits = unique.filter((l) => bandMatches(age, l, unique));
    if (!hits.length && age === 0) {
      // Infant-only day bands: use the one that ends latest.
      const infant = unique.filter((l) => { const p = parseAgeBand(l); return p && p.max < 1; }).sort((a, b) => parseAgeBand(b).max - parseAgeBand(a).max);
      return infant[0] || null;
    }
    const span = (l) => { const p = parseAgeBand(l); return p.max - p.min - (p.exact ? 1 : 0); };
    hits.sort((a, b) => span(a) - span(b));
    return hits[0] || null;
  }

  function nearestBand(age, labels) {
    const dist = (l) => { const p = parseAgeBand(l); return age < p.min ? p.min - age : age > p.max ? age - p.max : 0; };
    return [...new Set(labels)].filter(parseAgeBand).sort((a, b) => dist(a) - dist(b))[0] || null;
  }
  function nearestSi(wanted, labels) {
    const t = siNumber(wanted);
    const dist = (l) => (t == null ? 0 : Math.abs(siNumber(l) - t));
    return [...new Set(labels)].filter((l) => siNumber(l) != null).sort((a, b) => dist(a) - dist(b) || siNumber(b) - siNumber(a))[0] || null;
  }

  // ---------------------------------------------------------------- family
  function compositionOf(adults, children) {
    const a = Math.max(1, Number(adults) || 1);
    const c = Math.max(0, Number(children) || 0);
    if (a === 1 && c === 0) return { policy_type: 'Individual', family_composition: '1A' };
    return { policy_type: 'Family Floater', family_composition: a + 'A' + (c ? '+' + c + 'C' : '') };
  }
  function normComp(c) {
    const s = String(c || '').trim();
    if (/^individual$/i.test(s)) return '1A';
    const m = s.match(/^(\d)A\+?(\d)[KC]$/i);
    return m ? m[1] + 'A+' + m[2] + 'C' : s;
  }
  const finiteAge = (v) => (blank(v) || !Number.isFinite(Number(v)) ? null : Number(v));

  function eldestMemberAge(input) {
    const ages = [];
    const push = (v) => { const a = finiteAge(v); if (a != null) ages.push(a); };
    (input.adult_ages || []).forEach(push);
    (input.child_ages || []).forEach(push);
    push(input.eldest_age);
    if (input.policy_type === 'Family Floater' || Number(input.adults) > 1) push(input.second_adult_age);
    if (Number(input.children) > 0) push(input.child_age);
    return ages.length ? Math.max(...ages) : null;
  }

  function familyOf(input) {
    const a = Math.max(1, Number(input.adults) || 1);
    const c = Math.max(0, Number(input.children) || 0);
    const p = Math.max(0, Number(input.parents) || 0);
    const eldest = eldestMemberAge(input);
    const list = (arr, n, fill) => Array.from({ length: n }, (_, i) => finiteAge(arr && arr.length ? arr[i] : fill(i)));
    const adults = list(input.adult_ages, a, (i) => (i === 1 && finiteAge(input.second_adult_age) != null ? input.second_adult_age : eldest));
    const children = list(input.child_ages, c, () => input.child_age);
    const parents = list(input.parent_ages, p, () => input.parent_age);
    return { a, c, p, adults, children, parents, eldest, wanted: compositionOf(a, c) };
  }

  // ---------------------------------------------------------------- store
  const batchNo = (b) => Number((String(b).match(/\d+/) || [0])[0]);
  const planKey = (insurer, plan) => insurer + '|' + plan;
  const sliceKey = (s) => [s.b, s.i, s.p, s.z, s.s].join('|');

  function genericConfig(entry) {
    const zones = (entry.zones || []).filter(known);
    const comps = (entry.compositions || []).map(normComp);
    return {
      insurer: Cat.insurerOf(entry.insurer), group: entry.plan_name, mode: 'chart', generic: true,
      zone: zones.length === 1 ? zones[0] : zones.length ? null : Cat.ALL,
      gst: { excluding: 'excl', including: 'incl' }[entry.gst_basis] || 'unknown',
      kind: 'base', caveats: entry.caveats || [], riders: [entry.plan_name],
      individualOnly: comps.length > 0 && comps.every((c) => c === '1A')
    };
  }

  function configFor(entry) {
    const cfg = Cat.planConfig(entry.insurer, entry.plan_name);
    if (!cfg) return genericConfig(entry);
    // A later batch that publishes rates for a quote-only plan is priced from its own chart.
    if (cfg.mode === 'quote' && !entry.is_placeholder && !Cat.BUNDLE.batches.includes(entry.batch_id)) {
      return Object.assign({}, cfg, { mode: 'chart', quoteNote: '', zone: cfg.zone || genericConfig(entry).zone });
    }
    return cfg;
  }

  function catalogFromRows(rows) {
    const map = new Map();
    rows.forEach((r) => {
      const k = r.batch_id + '|' + planKey(r.insurer, r.plan_name);
      let e = map.get(k);
      if (!e) map.set(k, e = { batch_id: r.batch_id, insurer: r.insurer, plan_name: r.plan_name, uin_number: r.uin_number, source_url: r.source_url,
        document_version: r.document_version, row_count: 0, is_placeholder: true, zones: new Set(), sum_insured: new Set(), compositions: new Set(), age_bands: new Set() });
      e.row_count += 1;
      if (r.base_premium_inr != null) e.is_placeholder = false;
      e.zones.add(r.zone); e.sum_insured.add(r.sum_insured_label); e.compositions.add(r.family_composition); e.age_bands.add(r.eldest_age_band);
    });
    return [...map.values()].map((e) => Object.assign(e, { zones: [...e.zones], sum_insured: [...e.sum_insured], compositions: [...e.compositions], age_bands: [...e.age_bands] }));
  }

  function indexRows(rows) {
    const idx = new Map();
    rows.forEach((r) => {
      const k = sliceKey({ b: r.batch_id, i: r.insurer, p: r.plan_name, z: r.zone, s: r.sum_insured_label });
      if (!idx.has(k)) idx.set(k, []);
      idx.get(k).push(r);
    });
    return idx;
  }

  // Builds groups of plans (component tables of one product are merged).
  function prepare(store) {
    if (store._ready && store._rowsRef === store.premiums) return store;
    const rows = store.premiums || [];
    let catalog = store.catalog && store.catalog.length ? store.catalog : catalogFromRows(rows);
    const latest = new Map();
    catalog.forEach((e) => {
      const k = planKey(e.insurer, e.plan_name);
      const cur = latest.get(k);
      if (!cur || batchNo(e.batch_id) > batchNo(cur.batch_id)) latest.set(k, e);
    });
    catalog = [...latest.values()];
    const groups = new Map();
    catalog.forEach((e) => {
      const cfg = configFor(e);
      const k = planKey(e.insurer, cfg.group);
      if (!groups.has(k)) groups.set(k, { key: k, insurer: e.insurer, plan_name: cfg.group, cfg, entries: [] });
      groups.get(k).entries.push(e);
    });
    groups.forEach((g) => {
      if (g.cfg.ranks) {
        const rank = (e) => { const i = g.cfg.ranks.findIndex((re) => re.test(e.plan_name)); return i < 0 ? 99 : i; };
        g.entries.sort((x, y) => rank(x) - rank(y));
      }
      g.head = g.entries[0];
      g.quoteOnly = g.cfg.mode === 'quote' || g.head.is_placeholder;
    });
    store.groups = [...groups.values()].sort((x, y) => x.plan_name.localeCompare(y.plan_name));
    if (!store.slices || !store.remoteSlices) store.slices = indexRows(rows);
    store._ready = true;
    store._rowsRef = store.premiums;
    return store;
  }

  function storeFromPack(pack) {
    const slices = new Map();
    const catalog = pack.plans.map((p) => {
      Object.keys(p.rows || {}).forEach((k) => {
        const [z, s] = k.split('|');
        const flat = p.rows[k], rows = [];
        for (let i = 0; i < flat.length; i += 4) {
          rows.push({ policy_type: pack.dict[flat[i]], family_composition: pack.dict[flat[i + 1]], eldest_age_band: pack.dict[flat[i + 2]],
            base_premium_inr: flat[i + 3], base_premium_label: String(flat[i + 3]), zone: z, sum_insured_label: s });
        }
        slices.set(sliceKey({ b: p.batch_id, i: p.insurer, p: p.plan_name, z, s }), rows);
      });
      const { rows, ...entry } = p;
      return entry;
    });
    return prepare({ source: 'local', catalog, premiums: [], slices, remoteSlices: true, riders: [], rules: [], total_rows: pack.total_rows });
  }

  function zoneForPlan(planName, district) {
    for (const ins of Cat.INSURERS) {
      const cfg = Cat.planConfig(ins.full, planName);
      if (cfg) return Cat.zoneFor(cfg, district) || 'NOT_FOUND';
    }
    return 'NOT_FOUND';
  }

  function chartZone(g, e, zone) {
    const stored = e.zones || [];
    if (g.cfg.chartZone) return g.cfg.chartZone;
    if (zone === Cat.ALL) return stored[0] || 'NOT_FOUND';
    return zone;
  }
  const sliceOf = (e, z, s) => ({ b: e.batch_id, i: e.insurer, p: e.plan_name, z, s });

  // ---------------------------------------------------------------- pricing
  function pick(rows, age) {
    const band = pickAgeBand(age, rows.map((r) => r.eldest_age_band));
    if (!band) return { band: null, amount: null };
    const hits = rows.filter((r) => r.eldest_age_band === band);
    const amounts = [...new Set(hits.map((r) => r.base_premium_inr))];
    if (amounts.length > 1) return { band, amount: null, conflict: true };
    return { band, amount: amounts[0], official: amounts[0] == null };
  }

  // Decides how a family maps onto one plan. Returns null when the plan does not apply.
  function shapeFor(g, fam, input) {
    const cfg = g.cfg;
    const comps = new Set((g.head.compositions || []).map(normComp));
    let a = fam.a, p = 0, comp = fam.wanted.family_composition, ages = fam.adults.concat(fam.children);
    const withParents = fam.p > 0 && input.policy_type !== 'Individual';
    if (withParents) {
      const tail = fam.c ? '+' + fam.c + 'C' : '';
      const offers = (c) => comps.has(c) || (g.head.legacy && a + fam.p <= 4);
      if (cfg.parents === 'adults' && offers((a + fam.p) + 'A' + tail)) { p = fam.p; comp = (a + p) + 'A' + tail; ages = ages.concat(fam.parents); }
      else if (cfg.parents === 'coded' && offers(a + 'A+' + fam.p + 'P' + tail)) { p = fam.p; comp = a + 'A+' + p + 'P' + tail; }
      else if (cfg.parents === true && (!cfg.maxAdults || a + fam.p <= cfg.maxAdults)) { p = fam.p; ages = ages.concat(fam.parents); }
      else if (cfg.parentRow && fam.wanted.policy_type === 'Family Floater') p = fam.p;
    }
    const n = a + fam.c + p;
    const floater = n > 1;
    if (cfg.floaterOnly && !floater) return null;
    if (cfg.individualOnly && floater) return null;
    if (cfg.noChildren && fam.c) return null;
    if (cfg.maxMembers && n > cfg.maxMembers) return null;
    if (cfg.siRange) { const si = numericOrNull(input.sum_insured); if (si == null || si < cfg.siRange[0] || si > cfg.siRange[1]) return null; }
    const valid = ages.filter((x) => x != null);
    return { a, c: fam.c, p, n, comp, floater, eldest: valid.length ? Math.max(...valid) : null, missingAge: valid.length < ages.length };
  }

  function priceGroup(store, g, fam, shape, si, zone) {
    const cfg = g.cfg;
    const rowsFor = (e) => store.slices.get(sliceKey(sliceOf(e, chartZone(g, e, zone), si))) || [];
    const components = [];
    const adjustments = [];
    const add = (label, age, rows, weight) => {
      const hit = pick(rows, age);
      const c = { label: label + ' · age ' + age, age, age_band: hit.band, premium: { amount: hit.amount, official: !!hit.official, label: hit.amount == null ? (hit.official ? 'NOT_FOUND' : 'unmatched') : String(hit.amount) },
        weight: weight == null ? 1 : weight, conflict: !!hit.conflict, bands: hit.band ? null : rows.map((r) => r.eldest_age_band) };
      components.push(c);
      return c;
    };
    const head = rowsFor(g.head);
    if (!head.length) return { miss: 'sum_insured', components, adjustments };

    if (cfg.mode === 'members') {
      let members = fam.adults.map((age, i) => ({ age, label: 'Adult ' + (i + 1) }))
        .concat(shape.p ? fam.parents.map((age, i) => ({ age, label: 'Parent ' + (i + 1) })) : [])
        .concat(fam.children.map((age, i) => ({ age, label: 'Child ' + (i + 1) })));
      if (!cfg.keepOrder) members = members.slice().sort((x, y) => y.age - x.age);
      members.forEach((m, i) => {
        const e = g.entries[Math.min(i, g.entries.length - 1)];
        let w = 1;
        if (cfg.weights) w = cfg.weights[Math.min(i, cfg.weights.length - 1)];
        if (cfg.extraOff && i > 0) w = 1 - cfg.extraOff / 100;
        add(m.label, m.age, rowsFor(e), w);
      });
      if (shape.n > 1 && cfg.extraOff) adjustments.push({ label: cfg.extraOff + '% off each additional member', pct: 0 });
      if (shape.n > 1 && cfg.off) { const pct = cfg.off(shape); if (pct) adjustments.push({ label: pct + '% floater discount', pct }); }
    } else if (cfg.perRole && shape.floater) {
      const by = (c) => head.filter((r) => r.family_composition === c);
      fam.adults.forEach((age, i) => add('Adult ' + (i + 1) + ' · ' + cfg.perRole.adult, age, by(cfg.perRole.adult)));
      fam.children.forEach((age, i) => add('Child ' + (i + 1) + ' · ' + cfg.perRole.child, age, by(cfg.perRole.child)));
    } else {
      const rows = head.filter((r) => normComp(r.family_composition) === shape.comp);
      if (!rows.length) return { miss: 'family_composition', components, adjustments };
      add((shape.floater ? 'Family Floater' : 'Individual') + ' · ' + shape.comp, shape.eldest, rows);
      if (cfg.parentRow && shape.p) {
        const pr = head.filter((r) => r.family_composition === cfg.parentRow);
        fam.parents.forEach((age, i) => add('Parent ' + (i + 1), age, pr));
      }
    }
    if (cfg.zoneOff) adjustments.push({ label: cfg.zoneOff + '% ' + zone + ' discount', pct: cfg.zoneOff });
    if (components.some((c) => c.conflict)) return { miss: 'conflict', components, adjustments };
    if (components.some((c) => c.premium.official)) return { miss: 'official', components, adjustments };
    if (components.some((c) => c.premium.amount == null)) return { miss: 'eldest_age_band', components, adjustments };
    let total = components.reduce((t, c) => t + c.premium.amount * c.weight, 0);
    adjustments.forEach((x) => { total *= 1 - x.pct / 100; });
    return { miss: null, total: Math.round(total * 100) / 100, components, adjustments };
  }

  function nearestFor(store, g, fam, shape, si, zone, priced) {
    const e = g.head;
    const near = { zone: zone === Cat.ALL ? '' : zone, sum_insured: null, eldest_age_band: null, family_composition: null, premium_inr: null };
    if (priced.miss === 'sum_insured') {
      near.sum_insured = nearestSi(si, e.sum_insured || []);
      if (near.sum_insured) {
        const alt = priceGroup(store, g, fam, shape, near.sum_insured, zone);
        if (!alt.miss) { near.premium_inr = alt.total; near.eldest_age_band = alt.components[0].age_band; }
      }
      return near.sum_insured ? near : null;
    }
    if (priced.miss === 'eldest_age_band') {
      const c = priced.components.find((x) => x.premium.amount == null);
      near.sum_insured = si;
      near.eldest_age_band = nearestBand(c.age, c.bands || []);
      near.member_age = c.age;
      return near.eldest_age_band ? near : null;
    }
    if (priced.miss === 'family_composition') {
      const rows = store.slices.get(sliceKey(sliceOf(e, chartZone(g, e, zone), si))) || [];
      const score = (c) => { const m = c.match(/^(\d)A(?:\+(\d)C)?$/); return m ? Math.abs(m[1] - shape.a) * 10 + Math.abs((+m[2] || 0) - shape.c) : 99; };
      const best = [...new Set(rows.map((r) => normComp(r.family_composition)))].filter((c) => score(c) < 99).sort((x, y) => score(x) - score(y))[0];
      if (!best) return null;
      near.sum_insured = si; near.family_composition = best;
      return near;
    }
    return null;
  }

  function ridersFor(store, g) {
    return (store.riders || []).filter((r) => (!r.insurer || r.insurer === g.insurer) && g.cfg.riders.includes(r.plan_name) && (!r.batch_id || r.batch_id === g.head.batch_id));
  }

  function coverRange(g) {
    if (g.coverRange !== undefined) return g.coverRange;
    // Platinum Infinite's chart also lists component amounts below its real cover.
    const all = g.quoteOnly || /Platinum Infinite/.test(g.plan_name) ? [] : (g.head.sum_insured || []).filter((s) => siNumber(s) != null).sort((a, b) => siNumber(a) - siNumber(b));
    g.coverRange = all.length > 1 ? 'Cover options from ' + siLabel(all[0]) + ' to ' + siLabel(all[all.length - 1]).replace('Unlimited', 'unlimited') : all.length ? 'Cover amount: ' + siLabel(all[0]) : '';
    return g.coverRange;
  }

  function estimateGroup(store, g, input, fam) {
    fam = fam || familyOf(input);
    const cfg = g.cfg, e = g.head;
    const shape = shapeFor(g, fam, input);
    if (!shape) return null;
    const si = normSi(input.sum_insured);
    const zone = Cat.zoneFor(cfg, input.district);
    const q = {
      insurer: g.insurer, plan_name: g.plan_name, uin_number: e.uin_number || 'NOT_FOUND', source_url: e.source_url || '',
      document_version: e.document_version || '', batch_id: e.batch_id, zone: zone || 'NOT_FOUND',
      premium_label: 'unmatched', premium_inr: null, age_band: shape.eldest != null ? 'eldest ' + shape.eldest : 'age missing',
      cover_range: coverRange(g), composition: fam.wanted.family_composition, policy_type: shape.floater ? 'Family Floater' : 'Individual',
      parents_included: shape.p, parents_left_out: fam.p > 0 && !shape.p,
      sum_insured: si, gst: cfg.gst, gst_note: cfg.gstNote || '', kind: cfg.kind, cfg,
      lookup: { insurer: g.insurer, plan_name: g.plan_name, policy_type: shape.floater ? 'Family Floater' : 'Individual', family_composition: shape.comp, sum_insured: si, eldest_age: shape.eldest, zone: zone || 'NOT_FOUND', batch_id: e.batch_id },
      match_status: 'unseeded', zero_filter: null, nearest: null, quote_note: '',
      warnings: cfg.caveats.slice(), notes: [], riders: ridersFor(store, g), components: [], adjustments: []
    };
    if (cfg.gst === 'unknown') q.warnings.push('GST treatment is NOT_FOUND for this plan.');
    const onQuote = (note) => Object.assign(q, { match_status: 'official_not_found', premium_label: 'NOT_FOUND', quote_note: note || '' });
    if (g.quoteOnly) return onQuote(cfg.quoteNote);
    if (cfg.floaterQuote && shape.floater) return onQuote('Floater rates not published');
    if (shape.missingAge || shape.eldest == null) return miss(q, 'eldest_age_band', 'age missing');
    const cz = chartZone(g, e, zone);
    if (!zone || !(e.zones || []).includes(cz)) {
      if (store.source !== 'fixture' || !zone) return miss(q, 'zone', zone || 'NOT_FOUND');
    }
    const priced = priceGroup(store, g, fam, shape, si, zone);
    q.components = priced.components;
    q.adjustments = priced.adjustments;
    if (cfg.perRole && shape.floater) q.notes.push('Super Star floater total = sum of per-adult and per-child chart rows.');
    if (priced.miss === 'official') return onQuote();
    if (priced.miss === 'conflict') return onQuote('Chart lists two prices');
    if (priced.miss) {
      q.nearest = nearestFor(store, g, fam, shape, si, zone, priced);
      const bad = priced.components.find((c) => c.premium.amount == null);
      return miss(q, priced.miss, priced.miss === 'sum_insured' ? si : priced.miss === 'family_composition' ? shape.comp : bad && bad.age);
    }
    const lead = priced.components.find((c) => c.age === shape.eldest) || priced.components[0];
    q.age_band = lead.age_band;
    q.lookup.eldest_age_band = lead.age_band;
    q.premium_inr = priced.total;
    q.premium_label = String(priced.total);
    q.match_status = 'matched';
    if (cfg.renewOnly && shape.eldest >= cfg.renewOnly) q.renewal_only = true;
    return q;
  }

  function miss(q, filter, value) {
    q.zero_filter = filter;
    q.zero_value = value;
    q.warnings.push('0 matches for ' + filter + ' = ' + value + '.');
    return q;
  }

  const ALL_PLANS = 'ALL';
  const anyInsurer = (v) => blank(v) || /^all$/i.test(v);
  const anyPlan = (v) => blank(v) || /^all$/i.test(v);
  // Fresh and renewal charts of one product share a single entry in the Plan list.
  const planFamily = (name) => String(name).replace(/\s*\((Fresh|Other) Customers\)/i, '').replace(/(Sixty Plus.*?) - (Fresh|Renewal)/, '$1');

  function groupsFor(store, input) {
    prepare(store);
    const plan = anyPlan(input.plan_name) ? '' : input.plan_name;
    return store.groups.filter((g) => {
      if (!Settings.planOn(g.insurer, g.plan_name)) return false;
      if (!anyInsurer(input.insurer)) {
        const want = Cat.insurerOf(input.insurer);
        if (want ? !(g.cfg.insurer && g.cfg.insurer.id === want.id) : !String(g.insurer).includes(input.insurer)) return false;
      }
      if (plan) {
        const family = planFamily(g.plan_name);
        // Naming one exact chart overrides the customer type.
        if (g.plan_name === plan && family !== plan) return true;
        if (family !== plan) return false;
      } else if (input.kind && input.kind !== 'all' && g.cfg.kind !== input.kind) return false;
      if (input.star_customer === 'fresh' && /Other Customers|Sixty Plus.*Renewal/.test(g.plan_name)) return false;
      if (input.star_customer === 'other' && /Fresh Customers|Sixty Plus.*Fresh/.test(g.plan_name)) return false;
      return true;
    });
  }

  // Active plans of one insurer, for the Plan dropdown.
  function planOptions(store, insurer) {
    if (anyInsurer(insurer)) return [];
    const map = new Map();
    groupsFor(store, { insurer }).forEach((g) => {
      const value = planFamily(g.plan_name);
      if (!map.has(value)) map.set(value, { value, label: planTitle(value).name, kind: g.cfg.kind || 'base', quoteOnly: true });
      if (!g.quoteOnly) map.get(value).quoteOnly = false;
    });
    const list = [...map.values()];
    const count = {};
    list.forEach((p) => { count[p.label] = (count[p.label] || 0) + 1; });
    list.forEach((p) => { if (count[p.label] > 1) p.label = p.value; });
    return list.sort((a, b) => a.label.localeCompare(b.label, 'en', { numeric: true }));
  }

  // Explains why a chosen plan produced no card.
  function planMissReason(store, input) {
    const name = planTitle(input.plan_name).name;
    const groups = groupsFor(store, input);
    if (!groups.length) {
      return groupsFor(store, { insurer: input.insurer, plan_name: input.plan_name }).length
        ? name + ' is not available for this customer type. Try another customer type.'
        : name + ' is no longer available. Choose another plan.';
    }
    const cfg = groups[0].cfg, fam = familyOf(input);
    if (cfg.floaterOnly && fam.a + fam.c + fam.p < 2) return name + ' is a family floater plan. Switch the policy type to Family Floater.';
    if (cfg.individualOnly) return name + ' covers one person only. Switch the policy type to Individual.';
    if (cfg.noChildren && fam.c) return name + ' does not cover children.';
    if (cfg.maxMembers && fam.a + fam.c + fam.p > cfg.maxMembers) return name + ' covers up to ' + cfg.maxMembers + ' members.';
    if (cfg.siRange) return name + ' is available for cover from ' + siLabel(cfg.siRange[0]) + ' to ' + siLabel(cfg.siRange[1]) + '.';
    return name + ' is not available for this family. Try another policy type.';
  }

  function estimateAll(store, input) {
    const fam = familyOf(input);
    const seen = new Set();
    return groupsFor(store, input).map((g) => estimateGroup(store, g, input, fam)).filter((q) => {
      if (!q) return false;
      // Many room-rent variants of one product: keep a single "unavailable" card per product.
      if (q.cfg.collapse && q.match_status === 'unseeded' && anyPlan(input.plan_name)) {
        const k = q.plan_name.replace(q.cfg.collapse, '');
        if (seen.has(k)) return false;
        seen.add(k);
        q.title = k + ' · from ' + inr((q.plan_name.match(/(\d+)\)$/) || [0, 0])[1]) + '/day room';
      }
      return true;
    });
  }
  function estimatePlan(store, planName, input) {
    const g = prepare(store).groups.find((x) => x.plan_name === planName && (!input.insurer || input.insurer === 'all' || x.insurer === input.insurer));
    return g ? estimateGroup(store, g, input) : null;
  }

  // ---------------------------------------------------------------- loading
  async function fetchJson(url) {
    const res = await fetch(url, { cache: 'no-store' });
    if (!res.ok) throw new Error('Missing ' + url);
    return res.json();
  }

  async function loadFixtureStore() {
    try {
      const fx = await fetchJson('js/health-sample-fixture.json');
      const premiums = (fx.premiums || []).map((r) => normalizePremium(r, r.batch_id || 'batch-1'));
      if (!premiums.length) return null;
      return prepare({ source: 'fixture', premiums, riders: (fx.riders || []).map((r) => ({ ...r, batch_id: r.batch_id || 'batch-1' })), rules: [] });
    } catch (e) { return null; }
  }

  async function loadLocalStore() {
    if (typeof location === 'undefined' || !/^(localhost|127\.0\.0\.1)$/.test(location.hostname)) return null;
    try { return storeFromPack(await fetchJson('/api/health-pack')); } catch (e) { return null; }
  }

  async function fetchAll(db, table, cols) {
    const out = [];
    for (let from = 0; from < 20000; from += 1000) {
      const res = await db.from(table).select(cols || '*').order('id').range(from, from + 999);
      if (res.error) return { data: out, error: res.error };
      out.push(...(res.data || []));
      if ((res.data || []).length < 1000) break;
    }
    return { data: out, error: null };
  }

  async function legacyCatalog(db) {
    const rpc = await db.rpc('health_rate_catalog');
    let rows = rpc.data || [];
    if (!rows.length) {
      const cols = 'batch_id,is_verified,insurer,plan_name,uin_number,source_url,document_version';
      const probe = await db.from('health_premium_rates').select(cols).limit(500);
      if (probe.error || !probe.data || !probe.data.length) return { rows: [], error: rpc.error || probe.error };
      const seen = new Map();
      const collect = (list) => list.forEach((r) => { if (!seen.has(r.plan_name)) seen.set(r.plan_name, r); });
      collect(probe.data);
      for (let i = 0; i < 300; i++) {
        const list = '(' + [...seen.keys()].map((n) => '"' + String(n).replace(/["\\]/g, '\\$&') + '"').join(',') + ')';
        const next = await db.from('health_premium_rates').select(cols).not('plan_name', 'in', list).limit(1);
        if (next.error || !next.data || !next.data.length || seen.has(next.data[0].plan_name)) break;
        collect(next.data);
      }
      rows = [...seen.values()];
    }
    return { rows, error: null };
  }

  async function loadRemoteStore(db) {
    if (!db) return { store: null, error: null };
    const cat = await db.from('health_plan_catalog').select('*').limit(2000);
    let catalog = cat.data || [], legacy = false;
    if (!catalog.length) {
      const old = await legacyCatalog(db);
      if (!old.rows.length) return { store: null, error: old.error };
      legacy = true;
      catalog = old.rows.map((r) => {
        const cfg = Cat.planConfig(r.insurer, r.plan_name);
        const zones = !cfg ? [] : cfg.chartZone ? [cfg.chartZone] : cfg.zone === Cat.ALL ? ['NOT_FOUND'] : Cat.keralaZones(cfg);
        return { ...r, zones, sum_insured: [], compositions: [], age_bands: [], is_placeholder: false, legacy: true };
      });
    }
    let legacySi = [];
    if (legacy) {
      const res = await db.rpc('health_rate_si_options');
      legacySi = (res.data || []).map((r) => normSi(r.sum_insured_label)).filter((s) => siNumber(s) != null);
    }
    const [riders, rules] = await Promise.all([
      fetchAll(db, 'health_rider_rates', 'id,batch_id,insurer,plan_name,rider_name,rate_value'),
      fetchAll(db, 'health_rate_rules', 'id,batch_id,insurer,plan_name,rule_type,rule_text')
    ]);
    const store = prepare({ source: 'supabase', db, catalog, legacy, legacySi, premiums: [], slices: new Map(), remoteSlices: true, riders: riders.data, rules: rules.data,
      total_rows: catalog.reduce((t, c) => t + (c.row_count || 0), 0) });
    return { store, error: null };
  }

  const insurerCount = (store) => new Set(store.groups.map((g) => g.insurer)).size;

  async function loadStore(db) {
    let remote = { store: null, error: null };
    try { remote = await loadRemoteStore(db); } catch (e) { remote.error = e; }
    if (remote.store && !remote.store.legacy) return remote.store;
    const local = await loadLocalStore();
    if (local && (!remote.store || insurerCount(local) > insurerCount(remote.store))) {
      local.sourceNote = remote.store ? 'Supabase has only ' + insurerCount(remote.store) + ' insurers. Run health_rates_v2.sql and import the bundle.' : 'Supabase rates are not loaded.';
      return local;
    }
    if (remote.store) { remote.store.sourceNote = 'Run health_rates_v2.sql and import final-bundle for full coverage.'; return remote.store; }
    const fx = await loadFixtureStore();
    if (fx) fx.sourceNote = remote.error ? 'Supabase rates did not load (' + (remote.error.message || 'unavailable') + ').' : 'Supabase health rates are empty.';
    return fx;
  }

  function neededSlices(store, input, withNearest) {
    const fam = familyOf(input), si = normSi(input.sum_insured), out = new Map();
    groupsFor(store, input).forEach((g) => {
      if (g.quoteOnly) return;
      const shape = shapeFor(g, fam, input);
      const zone = Cat.zoneFor(g.cfg, input.district);
      if (!shape || !zone) return;
      let target = si;
      if (!store.legacy && !(g.head.sum_insured || []).includes(si)) {
        if (!withNearest) return;
        target = nearestSi(si, g.head.sum_insured || []);
        if (!target) return;
      }
      g.entries.forEach((e) => {
        const s = sliceOf(e, chartZone(g, e, zone), target);
        if (!store.slices.has(sliceKey(s))) out.set(sliceKey(s), s);
      });
    });
    return [...out.values()];
  }

  const toRow = (t, c, a, p) => ({ policy_type: t, family_composition: c, eldest_age_band: a, base_premium_label: labelOf(p), base_premium_inr: numericOrNull(p) });

  async function fetchSliceTable(db, s, legacy) {
    const rows = [];
    for (let from = 0; ; from += 1000) {
      let q = db.from('health_premium_rates').select('id,policy_type,family_composition,eldest_age_band,base_premium_label,sum_insured_label,zone')
        .eq('insurer', s.i).eq('plan_name', s.p).eq('batch_id', s.b);
      q = legacy ? q.or('and(zone.eq."' + s.z + '",sum_insured_label.eq."' + s.s + '"),sum_insured_label.eq.NOT_FOUND') : q.eq('zone', s.z).eq('sum_insured_label', s.s);
      const res = await q.order('id').range(from, from + 999);
      if (res.error) throw res.error;
      rows.push(...(res.data || []));
      if ((res.data || []).length < 1000) return rows;
    }
  }

  async function hydrate(store, input) {
    if (store.source !== 'supabase') return store;
    const need = neededSlices(store, input, true);
    if (!need.length) return store;
    const got = new Map(need.map((s) => [sliceKey(s), []]));
    let done = false;
    if (!store.legacy && !store.noSliceRpc) {
      for (let i = 0; i < need.length; i += 150) {
        const res = await store.db.rpc('health_rate_slices', { p_slices: need.slice(i, i + 150) });
        if (res.error || !Array.isArray(res.data)) { store.noSliceRpc = true; got.forEach((v, k) => got.set(k, [])); break; }
        res.data.forEach(([b, ins, p, z, s, t, c, a, prem]) => { const arr = got.get(sliceKey({ b, i: ins, p, z, s })); if (arr) arr.push(toRow(t, c, a, prem)); });
      }
      done = !store.noSliceRpc;
    }
    if (!done) {
      const queue = need.slice();
      const worker = async () => {
        while (queue.length) {
          const s = queue.shift();
          const rows = await fetchSliceTable(store.db, s, store.legacy);
          if (store.legacy && rows.some((r) => r.sum_insured_label === 'NOT_FOUND' && r.base_premium_label === 'NOT_FOUND')) {
            const g = store.groups.find((x) => x.insurer === s.i && x.entries.some((e) => e.plan_name === s.p));
            if (g) g.quoteOnly = true;
          }
          got.set(sliceKey(s), rows.filter((r) => r.sum_insured_label === s.s).map((r) => toRow(r.policy_type, r.family_composition, r.eldest_age_band, r.base_premium_label)));
        }
      };
      await Promise.all(Array.from({ length: 8 }, worker));
    }
    got.forEach((v, k) => store.slices.set(k, v));
    return store;
  }

  // A narrow insurer or plan-type filter lists every cover those plans offer.
  function siOptions(store, filter) {
    prepare(store);
    const all = new Set(store.legacySi || []);
    const onePlan = !!filter && !anyPlan(filter.plan_name);
    const narrow = filter && (onePlan || !anyInsurer(filter.insurer) || (filter.kind && !['base', 'all'].includes(filter.kind)));
    (narrow ? groupsFor(store, { insurer: filter.insurer, kind: filter.kind, plan_name: filter.plan_name }) : store.groups)
      .forEach((g) => {
        if (!g.quoteOnly) (g.head.sum_insured || []).forEach((s) => { if (siNumber(s) != null) all.add(s); });
        else if (onePlan && g.cfg.siRange) {
          const [lo, hi] = g.cfg.siRange;
          COMMON_SI.concat([String(lo), String(hi)]).forEach((s) => { if (Number(s) >= lo && Number(s) <= hi) all.add(s); });
        }
      });
    if (onePlan && !all.size) return siOptions(store, { insurer: filter.insurer, kind: filter.kind });
    if (narrow && !all.size) return siOptions(store);
    let list = [...all];
    if (!list.length) list = COMMON_SI.slice();
    else if (list.length > (narrow ? 60 : 25)) {
      const common = COMMON_SI.filter((s) => all.has(s));
      if (common.length) list = common;
    }
    return list.sort((a, b) => siNumber(a) - siNumber(b));
  }

  // ---------------------------------------------------------------- cards
  const LOGOS = {
    star: '<rect width="48" height="48" rx="12" fill="#1B3C8C"/><path d="M24 9l4.3 9.4 10.2 1.1-7.6 6.9 2.1 10.1L24 31.3l-9 5.2 2.1-10.1-7.6-6.9 10.2-1.1z" fill="#fff"/><path d="M24 9v22.3l9 5.2-2.1-10.1 7.6-6.9-10.2-1.1z" fill="#C9D8FF"/><rect x="14" y="40" width="20" height="2.5" rx="1.25" fill="#E8412C"/>',
    niva: '<rect width="48" height="48" rx="12" fill="#0079C8"/><path d="M8 26h8l3-7 4.5 13 4-17 3.5 11H40" fill="none" stroke="#fff" stroke-width="3.4" stroke-linecap="round" stroke-linejoin="round"/>',
    abhi: '<rect width="48" height="48" rx="12" fill="#C7222A"/><path d="M10 34a14 14 0 0128 0z" fill="#F7941D"/><path d="M24 34L12 27a14 14 0 015-5z" fill="#F15A22"/><path d="M24 34l7-12a14 14 0 015 5z" fill="#F15A22"/><path d="M24 34l-4-13.4a14 14 0 018 0z" fill="#FFD23F"/><rect x="10" y="36.5" width="28" height="2.5" rx="1.25" fill="#fff"/>'
  };
  // Pastel card accents: [accent, tint].
  const ACCENTS = {
    star: ['#5B7BD5', '#EEF2FD'], niva: ['#4BA3D9', '#EAF5FC'], abhi: ['#E08A5B', '#FDF1E9'], care: ['#D9B23A', '#FCF7E3'],
    manipal: ['#4FB286', '#E9F7F0'], hdfc: ['#E07A7F', '#FDEEEF'], icici: ['#E9A04F', '#FEF3E6'], bajaj: ['#4C8FD6', '#EBF3FC'],
    tata: ['#7C83D6', '#F0F0FC'], sbi: ['#A07CC8', '#F5EFFB'], indusind: ['#C27C8E', '#FAEEF1'], digit: ['#CFAE45', '#FBF6E6'],
    acko: ['#8F7BE0', '#F2EFFD'], newindia: ['#5C9BB8', '#EBF5F8'], national: ['#6FAF6A', '#EEF7ED'], oriental: ['#E58F6E', '#FDF0EB'],
    united: ['#D47FA6', '#FCEEF5']
  };
  function insurerBrand(insurer) {
    const ins = Cat.insurerOf(insurer);
    if (ins) {
      const size = !ins.mark ? 0 : ins.mark.length > 4 ? 13 : ins.mark.length > 3 ? 15 : ins.mark.length > 2 ? 14 : 18;
      const svg = LOGOS[ins.id] || `<rect width="48" height="48" rx="12" fill="${ins.bg}"/><text x="24" y="25" text-anchor="middle" dominant-baseline="central" font-family="Arial,sans-serif" font-weight="800" font-size="${size}" fill="${ins.fg}">${ins.mark}</text>`;
      const badge = `<svg class="hq-logo" viewBox="0 0 48 48" aria-hidden="true">${svg}</svg>`;
      const file = (Cat.LOGO_FILES || {})[ins.id];
      const src = file ? 'assets/logos/' + file : '';
      const [accent, tint] = ACCENTS[ins.id];
      return { id: ins.id, name: ins.name, mapped: true, src, badge, accent, tint, logoBg: (Cat.LOGO_DARK || []).includes(ins.id) ? '#0F172A' : '',
        logo: src ? `<span class="hq-brand" data-ins="${ins.id}"><img src="${src}" alt="${esc(ins.name)} logo" decoding="async" onerror="HealthEstimator.logoFailed(this)"></span>` : badge };
    }
    const full = String(insurer || '').trim();
    const name = full.replace(/^the\s+/i, '').replace(/\s+(and allied\s+)?((health|general)\s+)?(insurance|assurance)\b.*$/i, '').trim() || full || 'Insurer';
    const initials = name.split(/\s+/).filter(Boolean).slice(0, 2).map((w) => w[0]).join('').toUpperCase();
    return { name, mapped: false, src: '', badge: '', accent: '#7C93C3', tint: '#F0F4FB', logo: `<span class="hq-logo hq-logo-fallback" aria-hidden="true">${esc(initials)}</span>` };
  }
  function logoFailed(img) {
    const box = img.parentNode;
    if (box) box.outerHTML = insurerBrand(box.getAttribute('data-ins')).badge;
  }

  function planTitle(planName) {
    const raw = String(planName || '');
    let tag = '';
    const t = raw.match(/\((Fresh|Other) Customers\)/i);
    if (t) tag = t[1] + ' customers';
    let name = raw.replace(/\s*\((Fresh|Other) Customers\)/i, '')
      .replace(/^my: Optima Secure - /, '')
      .replace(/^Digit Health Insurance Policy - /, 'Digit ')
      .replace(/^(ACKO|ManipalCigna|TATA AIG|ICICI Lombard|IndusInd) /i, '')
      .replace(/, (ManipalCigna|Go Digit|IndusInd General)/, '')
      .replace(/ - National$/, '')
      .replace(/\s*\((per[ -](person|member|individual)[^)]*)\)/i, (m) => { const d = m.match(/\d{5,}/); return d ? ' · ' + siLabel(d[0]) + ' deductible' : ''; })
      .replace(/ - per individual$/, '')
      .replace(/ - threshold (?:Rs )?(\d+)/i, (m, n) => ' · ' + siLabel(n) + ' threshold')
      .replace(/\(per-day room rent (\d+)\)/, (m, n) => '· ' + inr(n) + '/day room')
      .replace(/\s+Insurance (Policy|Plan)\b/i, '')
      .replace(/\s+Policy\b/, '')
      .trim();
    return { name: name || raw, tag };
  }

  const plural = (n, one, many) => n + ' ' + (n === 1 ? one : many);
  function compositionText(comp, parents) {
    const m = normComp(comp).match(/^(\d+)A(?:\+(\d+)C)?$/i);
    if (!m) return known(comp) ? String(comp) : '';
    const parts = [plural(Number(m[1]), 'Adult', 'Adults')];
    if (Number(m[2])) parts.push(plural(Number(m[2]), 'Child', 'Children'));
    if (parents) parts.push(plural(parents, 'Parent', 'Parents'));
    return parts.join(', ');
  }
  const coverText = (v) => (!known(v) ? '' : v === 'UNLIMITED' ? 'Unlimited cover' : siLabel(v) + ' cover');
  const zoneText = (z) => (!known(z) ? '' : z === Cat.ALL ? 'All zones' : z);

  function ageText(band) {
    const s = String(band || '').trim();
    const m = s.match(/^eldest\s+([\d.]+)$/i);
    if (m) return 'Age ' + m[1];
    const p = parseAgeBand(s);
    if (!p) return known(s) && s !== 'age missing' ? 'Age ' + s : '';
    if (p.exact) return 'Age ' + p.min;
    if (p.max >= 200) return Number.isInteger(p.min) ? 'Age ' + p.min + '+' : 'Age above ' + Math.floor(p.min);
    if (p.max < 1) return 'Age under 1';
    if (p.min > 0 && p.min < 1) return /d/i.test(s) && !/m/i.test(s) ? 'Age ' + Math.round(p.min * 365) + ' days – ' + p.max + ' yrs' : 'Age ' + Math.round(p.min * 12) + ' mo – ' + p.max + ' yrs';
    if (p.min === 0 && /^(<|up|below)/i.test(s)) return 'Age up to ' + p.max;
    return 'Age ' + p.min + '–' + p.max;
  }

  const TONES = { g: 'good', p: 'plus', w: 'warn', m: 'muted' };
  function cleanText(value) {
    return String(value || '').replace(/https?:\/\/\S+/gi, '').replace(/\([^()]*\bUIN\b[^()]*\)/gi, '')
      .replace(/,?\s*\bUIN\b[:\s]*[A-Z0-9\/-]+/gi, '').replace(/^(optional cover|add-on):\s*/i, '')
      .replace(/\s*\((?:C\.)?\d+(?:\.\d+)*\)/g, '').replace(/NOT_FOUND/g, 'not stated').replace(/\s+/g, ' ').trim();
  }
  function shortText(value) {
    const text = cleanText(value).split(/(?<=[a-z0-9%)])\.\s|;\s/i)[0].replace(/\.$/, '');
    return text.length > 90 ? text.slice(0, 87).replace(/\s+\S*$/, '') + '…' : text;
  }
  // Plans with no configuration build bullets from loaded rules and riders.
  function derivedFeatures(q, store) {
    const plan = String(q.plan_name || '').toLowerCase();
    const rules = ((store && store.rules) || []).filter((r) => (!r.insurer || r.insurer === q.insurer) && (!r.batch_id || r.batch_id === q.batch_id)
      && known(r.rule_text) && !/^NOT_FOUND/i.test(r.rule_text)
      && String(r.plan_name || '').toLowerCase().split(/\s+\/\s+/).some((part) => { const k = part.replace(/\s*\(.*\)\s*$/, '').trim(); return k && plan.includes(k); }));
    const rule = (re) => rules.find((r) => re.test(r.rule_type || ''));
    const rider = (re) => (q.riders || []).find((r) => re.test(r.rider_name || ''));
    const cons = /consumable|non[-_ ]?medical|non[-_ ]?payable/i, copay = /co[-_ ]?pay/i;
    const out = [rule(cons) ? 'p:Consumables cover: ' + shortText(rule(cons).rule_text) : rider(cons) ? 'p:Consumables cover: optional add-on' : 'm:Consumables cover: not stated'];
    const cr = rule(copay);
    if (cr) {
      const pct = cr.rule_text.match(/(\d+(?:\.\d+)?)\s*%/), age = cr.rule_text.match(/(\d{2})\s*\+/);
      if (/not applicable|^none|^no mandatory/i.test(cr.rule_text)) out.push('g:No mandatory co-pay');
      else if (pct && age) out.push('w:Mandatory ' + pct[1] + '% co-pay if entry age ' + age[1] + '+');
      else out.push('w:Co-pay: ' + shortText(cr.rule_text));
    } else out.push(rider(copay) ? 'p:Optional co-pay available' : 'm:Co-pay: not stated');
    [/room/i, /restor|reinstat|refill/i, /bonus/i, /multi[-_ ]?year/i].forEach((re, i) => {
      if (out.length >= 4) return;
      if (rule(re)) out.push('p:' + (i === 3 ? 'Multi-year discount: ' : '') + shortText(rule(re).rule_text));
      else if (i < 3 && rider(re)) out.push('p:Optional: ' + shortText(rider(re).rider_name));
    });
    if (out.length < 3) out.push('m:Room rent and restoration: not stated');
    return out;
  }
  const FEATURE_ORDER = ['bonus', 'restore', 'consumables', 'room', 'prepost', 'ambulance', 'copay'];
  const MAX_FEATURES = 7;
  const kindOf = (t) => (/consumable|non[- ]medical/i.test(t) ? 'consumables' : /co-?pay|cost-shar/i.test(t) ? 'copay' : /restor|recharg|refill|reinstat|rebound/i.test(t) ? 'restore'
    : /bonus/i.test(t) ? 'bonus' : /room|icu/i.test(t) ? 'room' : /ambulance/i.test(t) ? 'ambulance' : /hospitali[sz]ation/i.test(t) && /pre|post/i.test(t) ? 'prepost' : '');
  const isFiller = (t) => /not stated|no published|not available|chart covers/i.test(t);

  const isPriceFact = (s) => /2024 chart|TPA charge|renewal and porting|price is before|price includes|extra premium/i.test(s);
  const baseFacts = (cfg, q) => (typeof cfg.f === 'function' ? cfg.f({ plan: q.plan_name, si: q.sum_insured, zone: q.zone }) : cfg.f);
  // Discounts and charges that affect the quoted price sit beside the premium.
  function priceFacts(q) {
    const cfg = q.cfg || Cat.planConfig(q.insurer, q.plan_name);
    return cfg && cfg.f && q.premium_inr != null ? baseFacts(cfg, q).filter(isPriceFact).map((s) => s.slice(2)) : [];
  }

  function planFeatures(q, store) {
    const cfg = q.cfg || Cat.planConfig(q.insurer, q.plan_name);
    const base = (cfg && cfg.f ? baseFacts(cfg, q) : derivedFeatures(q, store)).filter((s) => !isFiller(s) && !isPriceFact(s));
    const found = (Features && Features.lookup(q.insurer, q.plan_name, siNumber(q.sum_insured))) || { extras: [] };
    const main = {}, extra = [];
    FEATURE_ORDER.forEach((k) => { if (found[k]) main[k] = found[k]; });
    // Facts taken from the plan name or the rate rules fill any gap.
    const lead = [];
    base.forEach((s) => {
      const k = kindOf(s);
      if (k && !main[k] && !/rider needs/i.test(s)) main[k] = s;
      else if (/deductible of|threshold of/i.test(s)) lead.push(s);
      else if (!k) extra.push(s);
    });
    const head = lead.slice(0, 1).concat(found.headline || []);
    // Make room for headline facts by pairing pre/post cover with ambulance cover.
    const has = (k) => main[k] && main[k] !== '-';
    if (head.length + FEATURE_ORDER.filter(has).length > MAX_FEATURES && has('prepost') && has('ambulance')) {
      const amb = main.ambulance.slice(2);
      main.prepost = 'm:' + main.prepost.slice(2) + '; ' + (/^[A-Z][a-z]/.test(amb) ? amb[0].toLowerCase() + amb.slice(1) : amb);
      delete main.ambulance;
    }
    const keys = FEATURE_ORDER.filter(has);
    // Co-pay rules always stay on the card.
    ['consumables', 'room', 'restore', 'bonus', 'ambulance', 'prepost'].forEach((k) => {
      if (head.length + keys.length > MAX_FEATURES && keys.includes(k)) keys.splice(keys.indexOf(k), 1);
    });
    const out = head.concat(keys.map((k) => main[k])).slice(0, MAX_FEATURES);
    const norm = (s) => s.slice(2).toLowerCase().replace(/[^a-z0-9]/g, '');
    const seen = new Set(out.map(norm));
    const more = lead.slice(1).concat(found.extras || []);
    if (out.length + more.length < 5) more.push(...extra);
    if (q.cover_range) more.push('m:' + q.cover_range);
    if (q.zone === Cat.ALL) more.push('m:Same premium across all zones');
    more.forEach((s) => {
      const n = norm(s);
      if (out.length >= MAX_FEATURES || seen.has(n)) return;
      if (out.length >= 6 && !lead.includes(s) && !(found.extras || []).includes(s)) return;
      if (out.length >= 5 && /same premium|cover options|cover amount/i.test(s)) return;
      if (/same price|same premium/i.test(s) && out.some((o) => /same (price|premium)/i.test(o))) return;
      seen.add(n); out.push(s);
    });
    return out.map((s) => ({ tone: TONES[s[0]] || 'muted', text: s.slice(2) }));
  }

  const FEATURE_ICONS = { good: '<path d="M5 12.5l4.5 4.5L19 7.5"/>', plus: '<path d="M12 6v12M6 12h12"/>', warn: '<path d="M12 6v8M12 18h.01"/>', muted: '<path d="M7 12h10"/>' };
  const MISS_TEXT = { sum_insured: 'Sum insured', family_composition: 'Family size', eldest_age_band: 'Age', zone: 'Zone' };

  const gstText = (q) => q.gst_note || (q.gst === 'excl' ? 'excl. GST' : q.gst === 'incl' ? 'incl. GST' : 'GST not stated');
  const gstWarn = (q) => !(q.gst === 'excl' && !q.gst_note);
  const priceNote = (q) => [q.parents_left_out ? 'Parents not included' : '', q.renewal_only ? 'Renewal only at this age' : ''].filter(Boolean).join(' · ');
  function gstBadge(q) {
    return `<span class="hq-gst${gstWarn(q) ? ' hq-gst-warn' : ''}">${esc(gstText(q))}</span>`;
  }
  function priceHtml(q) {
    if (q.premium_inr != null) {
      const extra = priceNote(q);
      return `<div class="hq-price"><span class="hq-amount tabular">${inr(q.premium_inr)}</span><span class="hq-per">/ yr</span></div>
        <div class="hq-price-note">${gstBadge(q)}${extra ? `<span>${esc(extra)}</span>` : ''}</div>`;
    }
    if (q.match_status === 'official_not_found') return `<div class="hq-price hq-price-alt">Rate on quote</div><div class="hq-price-note">${esc(q.quote_note || 'Check with the insurer')}</div>`;
    return '<div class="hq-price hq-price-alt">Rate unavailable</div>';
  }
  function missHtml(q) {
    if (q.match_status !== 'unseeded' || !q.zero_filter) return '';
    const v = q.zero_filter === 'sum_insured' ? siLabel(q.zero_value) : q.zero_filter === 'family_composition' ? compositionText(q.zero_value) : known(q.zero_value) ? q.zero_value : 'not mapped';
    const n = q.nearest;
    const near = n ? [n.family_composition && compositionText(n.family_composition), n.sum_insured && coverText(n.sum_insured), n.eldest_age_band && ageText(n.eldest_age_band), n.premium_inr != null ? inr(n.premium_inr) + ' / yr' : ''].filter(Boolean).join(' · ') : '';
    return `<div class="hq-miss"><b>No rate for ${esc(MISS_TEXT[q.zero_filter] || q.zero_filter)}: ${esc(v)}</b>${near ? `<span>Nearest available: ${esc(near)}</span>` : ''}</div>`;
  }

  function policyInfoHtml(q) {
    const row = (k, v) => (v ? `<div><span>${k}</span> ${v}</div>` : '');
    const val = (k, v) => (known(v) ? row(k, esc(v)) : '');
    const link = /^https?:\/\//i.test(q.source_url || '') ? `<a href="${esc(q.source_url)}" target="_blank" rel="noopener noreferrer">Open source document</a>` : '';
    const list = (items) => (items.length ? `<ul>${items.map((i) => `<li>${esc(i)}</li>`).join('')}</ul>` : '');
    const comps = (q.components || []).map((c) => c.label + ' · ' + (c.age_band || 'no band') + ' · ' + (c.premium.amount == null ? 'no rate' : inr(c.premium.amount)) + (c.weight !== 1 ? ' × ' + Math.round(c.weight * 100) + '%' : ''));
    const seen = new Set();
    const riders = (q.riders || []).filter((r) => !seen.has(r.rider_name) && seen.add(r.rider_name)).slice(0, 12)
      .map((r) => cleanText(r.rider_name) + ' · ' + (known(r.rate_value) ? String(r.rate_value).slice(0, 60) : 'rate on quote'));
    const found = Features && Features.lookup(q.insurer, q.plan_name, siNumber(q.sum_insured));
    const refs = ((found && found.sources) || []).filter((u) => /^https?:\/\//i.test(u)).slice(0, 4)
      .map((u, i) => `<a href="${esc(u)}" target="_blank" rel="noopener noreferrer">Feature source ${i + 1}</a>`).join(' · ');
    return `<details class="hq-info"><summary>Policy info</summary><div class="hq-info-body">
      ${val('Plan', q.plan_name)}${val('UIN', q.uin_number)}${row('Source', link)}${row('Features', refs)}${val('Version', q.document_version)}${val('Batch', q.batch_id)}
      ${q.zero_filter ? val('No match on', q.zero_filter + ' = ' + q.zero_value) : ''}
      ${list(comps.concat((q.adjustments || []).map((a) => a.label)))}${list([...new Set([...(q.warnings || []), ...(q.notes || [])])])}
      ${riders.length ? `<div><span>Optional riders</span></div>${list(riders)}` : ''}
    </div></details>`;
  }

  const chipsOf = (q) => [compositionText(q.composition, q.parents_included), coverText(q.sum_insured), ageText(q.age_band), zoneText(q.zone)].filter(Boolean);
  const WA_ICON = '<svg viewBox="0 0 24 24" aria-hidden="true"><path fill="currentColor" d="M12.04 2a9.9 9.9 0 00-8.5 15L2 22l5.1-1.34A9.93 9.93 0 1012.04 2zm0 18.15a8.2 8.2 0 01-4.2-1.15l-.3-.18-3.12.82.83-3.04-.2-.31a8.24 8.24 0 1114-4.38 8.25 8.25 0 01-7.01 8.24zm4.52-6.16c-.25-.12-1.47-.72-1.69-.8-.23-.09-.39-.13-.56.12-.16.25-.64.8-.78.97-.15.16-.29.18-.54.06a6.76 6.76 0 01-3.37-2.95c-.25-.44.25-.4.73-1.36.08-.16.04-.3-.02-.43l-.76-1.83c-.2-.48-.4-.41-.56-.42h-.48a.92.92 0 00-.66.31 2.78 2.78 0 00-.87 2.07 4.84 4.84 0 001.01 2.56c.13.17 1.75 2.67 4.24 3.74 1.58.68 2.2.74 2.98.62.48-.07 1.47-.6 1.68-1.18.2-.58.2-1.08.14-1.18-.06-.1-.23-.17-.47-.3z"/></svg>';

  function shareModel(q, store, brand) {
    const b = insurerBrand(q.insurer), t = planTitle(q.title || q.plan_name);
    return { insurer: b.name, plan: t.name, tag: t.tag, logo: b.src, fallback: b.badge, logoBg: b.logoBg, accent: b.accent, tint: b.tint,
      amount: q.premium_inr != null ? inr(q.premium_inr) : '', gst: gstText(q), gstWarn: gstWarn(q), note: q.premium_inr != null ? [priceNote(q)].concat(priceFacts(q)).filter(Boolean).join(' · ') : '',
      alt: 'Rate on quote', altNote: 'Contact us for your personalised premium',
      chips: chipsOf(q), summary: [compositionText(q.composition, q.parents_included), coverText(q.sum_insured), ageText(q.age_band)].filter(Boolean), features: planFeatures(q, store), brand: brand || Settings.branding(),
      date: new Date().toLocaleDateString('en-IN', { timeZone: 'Asia/Kolkata', day: 'numeric', month: 'short', year: 'numeric' }) };
  }
  async function share(i, btn) {
    const q = ui.quotes[i];
    if (!q || ui.sharing) return;
    const seq = ui.seq, box = $('hq-results');
    ui.sharing = true;
    if (btn) { btn.disabled = true; btn.classList.add('hq-busy'); }
    try {
      // Cancelling the share sheet resolves quietly.
      await Share.share(shareModel(q, ui.store), { opener: btn, host: box, stale: () => seq !== ui.seq || (box && !box.isConnected) });
    } catch (e) {
      if (!(e && e.name === 'AbortError') && ui.toast) ui.toast('Could not create the quote image. Try again.', 'error');
    } finally { if (seq === ui.seq) ui.sharing = false; if (btn) { btn.disabled = false; btn.classList.remove('hq-busy'); } }
  }

  function quoteCard(q, opts) {
    const o = opts || {};
    const store = o.store || ui.store;
    const admin = o.admin != null ? o.admin : ui.admin;
    const brand = insurerBrand(q.insurer);
    const title = planTitle(q.title || q.plan_name);
    const badges = chipsOf(q);
    const idx = o.index != null ? o.index : -1;
    const canShare = q.match_status !== 'unseeded';
    return `<article class="panel health-quote-card" style="--hq-accent:${brand.accent};--hq-tint:${brand.tint}">
      <div class="hq-top">
        ${brand.logo}
        ${canShare ? `<button type="button" class="hq-share" title="Share on WhatsApp" aria-label="Share ${esc(title.name)} quote on WhatsApp" onclick="HealthEstimator.share(${idx}, this)">${WA_ICON}</button>` : ''}
      </div>
      <div class="hq-head">
        <div class="hq-title">
          <div class="hq-insurer">${esc(brand.name)}${title.tag ? `<span class="hq-tag">${esc(title.tag)}</span>` : ''}</div>
          <h3 class="hq-plan">${esc(title.name)}</h3>
        </div>
        <div class="hq-cost">${priceHtml(q)}</div>
      </div>
      ${priceFacts(q).map((t) => `<p class="hq-fact">${esc(t)}</p>`).join('')}
      <ul class="hq-badges">${badges.map((b) => `<li>${esc(b)}</li>`).join('')}</ul>
      ${missHtml(q)}
      <ul class="hq-features">${planFeatures(q, store).map((x) => `<li><svg class="hq-ico hq-ico-${x.tone}" viewBox="0 0 24 24" aria-hidden="true">${FEATURE_ICONS[x.tone]}</svg><span>${esc(x.text)}</span></li>`).join('')}</ul>
      ${admin ? policyInfoHtml(q) : ''}
    </article>`;
  }

  // ---------------------------------------------------------------- UI
  const PAGE = 12;
  const defaultForm = () => ({ district: 'Ernakulam', policy_type: 'Individual', adults: 1, children: 0, parents: 0, eldest_age: 35, second_adult_age: 32,
    child_age: 10, parent_age: 60, sum_insured: '500000', star_customer: 'fresh', insurer: 'all', plan_name: ALL_PLANS, kind: 'base' });
  const ui = { store: null, quotes: [], form: defaultForm(), shown: PAGE, admin: false, running: false, owner: null, seq: 0 };

  function reset() {
    Settings.reset();
    if (Share) Share.closePreview();
    Object.assign(ui, { sharing: false, store: null, quotes: [], form: defaultForm(), shown: PAGE, admin: false, running: false, owner: null, quoted: null, marketKind: null, seq: ui.seq + 1 });
  }
  const clampCount = (v, min, max) => Math.min(max, Math.max(min, Math.floor(Number(v) || 0)));
  const $ = (id) => document.getElementById(id);

  function readForm() {
    const g = (id, k) => { const el = $('hq-' + id); return el ? el.value : ui.form[k]; };
    const f = {
      district: g('district', 'district'), policy_type: g('policy', 'policy_type'),
      adults: clampCount(g('adults', 'adults'), 1, 2), children: clampCount(g('children', 'children'), 0, 4), parents: clampCount(g('parents', 'parents'), 0, 4),
      eldest_age: finiteAge(g('age', 'eldest_age')), second_adult_age: finiteAge(g('age2', 'second_adult_age')),
      child_age: finiteAge(g('child-age', 'child_age')), parent_age: finiteAge(g('parent-age', 'parent_age')),
      sum_insured: g('si', 'sum_insured'), star_customer: g('star', 'star_customer'), insurer: g('insurer', 'insurer'), plan_name: g('plan', 'plan_name') || ALL_PLANS, kind: g('kind', 'kind')
    };
    ui.form = f;
    return f;
  }
  function inputFromForm(form) {
    const f = { ...form };
    if (f.policy_type === 'Individual') Object.assign(f, { adults: 1, children: 0, parents: 0 });
    return { ...f, adult_ages: f.adults > 1 ? [f.eldest_age, f.second_adult_age] : [f.eldest_age],
      child_ages: Array.from({ length: f.children }, () => f.child_age), parent_ages: Array.from({ length: f.parents }, () => f.parent_age) };
  }

  function syncForm() {
    const f = readForm();
    const fam = f.policy_type === 'Family Floater';
    if (fam && f.adults === 1 && !f.children && !f.parents && ui.lastPolicy !== f.policy_type && $('hq-adults')) { $('hq-adults').value = 2; f.adults = 2; }
    ui.lastPolicy = f.policy_type;
    const show = { adults: fam, children: fam, parents: fam, age2: fam && f.adults > 1, 'child-age': fam && f.children > 0, 'parent-age': fam && f.parents > 0 };
    Object.keys(show).forEach((k) => { const el = $('hq-' + k); if (el) el.closest('label').classList.toggle('hidden', !show[k]); });
    syncPlans(f);
    const sel = $('hq-si');
    if (sel && ui.store) {
      const list = siOptions(ui.store, f);
      if (list.join() !== [...sel.options].map((o) => o.value).join()) {
        f.sum_insured = list.includes(f.sum_insured) ? f.sum_insured : nearestSi(f.sum_insured, list);
        sel.innerHTML = list.map((v) => opt(v, siLabel(v), f.sum_insured)).join('');
      }
    }
  }
  const opt = (v, label, cur) => `<option value="${esc(v)}" ${String(cur) === String(v) ? 'selected' : ''}>${esc(label)}</option>`;

  const KIND_LABELS = { base: 'Base health plans', topup: 'Top-up plans', special: 'Special cover' };
  function planOptionsHtml(list, cur) {
    if (!list.length) return opt(ALL_PLANS, 'All Plans', ALL_PLANS);
    const item = (p) => opt(p.value, p.label + (p.quoteOnly ? ' (on quote)' : ''), cur);
    const kinds = [...new Set(Object.keys(KIND_LABELS).concat(list.map((p) => p.kind)))].filter((k) => list.some((p) => p.kind === k));
    return opt(ALL_PLANS, 'All Plans (' + list.length + ')', cur) + (kinds.length < 2 ? list.map(item).join('')
      : kinds.map((k) => `<optgroup label="${esc(KIND_LABELS[k] || k)}">${list.filter((p) => p.kind === k).map(item).join('')}</optgroup>`).join(''));
  }
  const validPlan = (form, list) => ((list || planOptions(ui.store, form.insurer)).some((p) => p.value === form.plan_name) ? form.plan_name : ALL_PLANS);
  function syncPlans(f) {
    const sel = $('hq-plan');
    if (!sel || !ui.store) return;
    const list = planOptions(ui.store, f.insurer);
    // A new insurer always starts from All Plans, even when both insurers use the same plan name.
    const prev = sel.dataset.insurer;
    f.plan_name = prev === f.insurer ? validPlan(f, list) : ALL_PLANS;
    const kind = $('hq-kind');
    // All Plans for one insurer covers every active plan; comparing insurers keeps the earlier type.
    if (kind && prev !== f.insurer) {
      if (anyInsurer(prev)) { ui.marketKind = f.kind; f.kind = 'all'; }
      else if (anyInsurer(f.insurer)) f.kind = ui.marketKind || 'base';
      kind.value = f.kind;
    }
    const sig = JSON.stringify([f.insurer, list]);
    if (sel._sig !== sig) { sel.innerHTML = planOptionsHtml(list, f.plan_name); sel._sig = sig; sel.dataset.insurer = f.insurer; }
    sel.value = f.plan_name;
    sel.disabled = !list.length;
    sel.title = list.length ? sel.options[sel.selectedIndex].text : '';
    const help = $('hq-plan-help');
    if (help) {
      help.textContent = list.length ? '' : anyInsurer(f.insurer) ? 'Choose an insurer to pick one plan.' : 'No plans are loaded for this insurer.';
      help.classList.toggle('hidden', !!list.length);
    }
    // A chosen plan is priced whatever its type.
    if (kind) { kind.disabled = !anyPlan(f.plan_name); kind.title = kind.disabled ? 'Set Plan to All Plans to filter by type' : ''; }
  }

  function sourceLabel(store) {
    const name = { supabase: 'Supabase', local: 'Local bundle', fixture: 'Sample data' }[store.source] || store.source;
    const rows = store.total_rows || (store.premiums || []).length;
    return name + ' · ' + plural(insurerCount(store), 'insurer', 'insurers') + (rows ? ' · ' + rows.toLocaleString('en-IN') + ' rates' : '') + (store.sourceNote ? '. ' + store.sourceNote : '');
  }

  const rank = (q) => (q.premium_inr != null ? 0 : q.match_status === 'official_not_found' ? 1 : 2);
  const sortQuotes = (list) => list.sort((a, b) => rank(a) - rank(b) || (a.parents_left_out - b.parents_left_out) || (a.premium_inr || 0) - (b.premium_inr || 0) || a.plan_name.localeCompare(b.plan_name));

  function resultsHtml() {
    if (!ui.quoted) return '<div class="panel p-4 text-sm text-slate-500">Enter the family details and estimate to compare plans.</div>';
    const onePlan = !anyPlan(ui.quoted.plan_name);
    if (!ui.quotes.length) return `<div class="panel p-4 text-sm text-slate-500">${onePlan ? esc(planMissReason(ui.store, ui.quoted)) : 'No plans match these filters. Try another insurer or plan type.'}</div>`;
    const groups = [0, 1, 2].map((r) => ui.quotes.filter((q) => rank(q) === r));
    const [priced, quote, none] = groups;
    const insurers = new Set(priced.map((q) => q.insurer)).size;
    const cards = (l) => l.map((q) => quoteCard(q, { index: ui.quotes.indexOf(q) })).join('');
    const fold = (title, l) => (l.length ? `<details class="hq-fold"${priced.length && !onePlan ? '' : ' open'}><summary>${esc(title)} (${l.length})</summary><div class="hq-results">${cards(l)}</div></details>` : '');
    return `<p class="hq-summary">${priced.length && onePlan ? 'Indicative annual estimate. Confirm the final premium with the insurer.' : priced.length ? plural(priced.length, 'plan', 'plans') + ' priced from ' + plural(insurers, 'insurer', 'insurers') + (ui.quoted.parents ? ', plans covering parents first.' : ', lowest first.') + ' Indicative annual estimates. Confirm the final premium with the insurer.' : 'No published price for this combination.'}</p>`
      + cards(priced.slice(0, ui.shown))
      + (priced.length > ui.shown ? `<button type="button" class="btn-ghost hq-more" onclick="HealthEstimator.more()">Show ${Math.min(PAGE, priced.length - ui.shown)} more of ${priced.length - ui.shown}</button>` : '')
      + fold('Rate on quote', quote) + fold('Not available for this combination', none);
  }
  function paint() { const box = $('hq-results'); if (box) box.innerHTML = resultsHtml(); }

  function insurerOptions(cur) {
    const loaded = new Set(), live = new Set();
    ui.store.groups.forEach((g) => { const id = Settings.insurerId(g.insurer); loaded.add(id); if (Settings.planOn(g.insurer, g.plan_name)) live.add(id); });
    const list = Cat.INSURERS.map((i) => [i.id, i.name]).concat([...loaded].filter((id) => !Cat.INSURERS.some((i) => i.id === id)).map((id) => [id, insurerBrand(id).name]))
      .filter(([id]) => Settings.insurerOn(id) && (live.has(id) || !loaded.has(id))).sort((a, b) => a[1].localeCompare(b[1]));
    return opt('all', 'All insurers (' + list.length + ')', cur) + list.map(([id, n]) => opt(id, n + (loaded.has(id) ? '' : ' (not loaded)'), cur)).join('');
  }
  const visibleInsurer = (id) => id === 'all' || (Settings.insurerOn(id) && (!ui.store.groups.some((g) => Settings.insurerId(g.insurer) === id) || groupsFor(ui.store, { insurer: id }).length > 0));
  // Re-applies visibility when an admin changes it while results are open.
  async function applyVisibility() {
    if (!ui.store) return;
    const store = ui.store;
    if (!visibleInsurer(ui.form.insurer)) ui.form.insurer = 'all';
    const sel = $('hq-insurer');
    if (sel) { sel.innerHTML = insurerOptions(ui.form.insurer); syncForm(); }
    if (!ui.quoted) return;
    if (!visibleInsurer(ui.quoted.insurer || 'all')) ui.quoted = { ...ui.quoted, insurer: 'all', plan_name: ALL_PLANS, kind: ui.marketKind || 'base' };
    const input = ui.quoted;
    ui.quotes = ui.quotes.filter((q) => Settings.planOn(q.insurer, q.plan_name));
    paint();
    try { await hydrate(store, input); } catch (e) { return; }
    if (ui.store === store && ui.quoted === input) { ui.quotes = sortQuotes(estimateAll(store, input)); paint(); }
  }
  Settings.onChange(applyVisibility);
  function more() { ui.shown += PAGE; paint(); }

  async function render(main, ctx) {
    const db = ctx && ctx.db;
    const owner = (ctx && ctx.user) || null;
    if (ui.owner !== owner) { reset(); ui.owner = owner; }
    ui.admin = !!(ctx && ctx.admin);
    ui.toast = ctx && ctx.toast;
    Settings.configure(settingsCtx(ctx));
    const settingsJob = Settings.load(db).catch(() => {});
    main.innerHTML = '<div class="panel p-4" data-hq-loading="1"><div class="skeleton h-4 w-48 rounded mb-3"></div><div class="skeleton h-24 w-full rounded"></div></div>';
    const placeholder = main.firstElementChild;
    if (!ui.store || ui.store.source === 'fixture') {
      const seq = ui.seq;
      const store = await loadStore(db);
      if (seq !== ui.seq) return;
      if (!ui.store || (store && store.source !== 'fixture')) { ui.store = store; ui.quotes = []; ui.quoted = null; }
    }
    await settingsJob;
    if (placeholder && !placeholder.isConnected) return;
    if (!ui.store) {
      main.innerHTML = `<div class="mb-4"><div class="page-kicker">HEALTH</div><h2 class="page-title">Quick Premium Estimator</h2></div>
        <div class="panel p-4 text-sm text-slate-600">${ui.admin ? 'Health rates are not loaded. Run <code>health_rates.sql</code> and <code>health_rates_v2.sql</code>, then <code>node scripts/import-health-batch.mjs</code>.' : 'Health rates are not available right now. Ask your manager.'}</div>`;
      return;
    }
    const form = ui.form;
    if (!visibleInsurer(form.insurer)) Object.assign(form, { insurer: 'all', kind: ui.marketKind || 'base' });
    const plans = planOptions(ui.store, form.insurer);
    form.plan_name = validPlan(form, plans);
    const si = siOptions(ui.store, form);
    if (!si.includes(String(form.sum_insured))) form.sum_insured = si.includes('500000') ? '500000' : si[0];
    const sel = (id, label, html) => `<label class="text-sm">${label}<select id="hq-${id}" class="field mt-1">${html}</select></label>`;
    const num = (id, label, v, min, max) => `<label class="text-sm">${label}<input id="hq-${id}" type="number" inputmode="numeric" min="${min}" max="${max}" value="${esc(v)}" class="field mt-1"></label>`;
    main.innerHTML = `
      <div class="mb-4">
        <div class="page-kicker">HEALTH ONLY</div>
        <h2 class="page-title">Quick Premium Estimator</h2>
        <p class="text-sm text-slate-500 mt-1">Compare yearly health premiums from official insurer charts. Zones are set automatically for each plan.</p>
      </div>
      <form class="panel p-4 mb-4" id="hq-form" novalidate oninput="HealthEstimator.syncForm()" onchange="HealthEstimator.syncForm()" onsubmit="event.preventDefault();runHealthEstimate()">
        <div class="grid gap-3 grid-cols-1 sm:grid-cols-2 mb-3 hq-pick">
          ${sel('insurer', 'Insurer', insurerOptions(form.insurer))}
          <label class="text-sm">Plan<select id="hq-plan" class="field mt-1" data-insurer="${esc(form.insurer)}" aria-describedby="hq-plan-help"${plans.length ? '' : ' disabled'}>${planOptionsHtml(plans, form.plan_name)}</select><span id="hq-plan-help" class="hq-help hidden"></span></label>
        </div>
        <div class="grid gap-3 grid-cols-2 lg:grid-cols-4">
          ${sel('district', 'Kerala district', LOCATIONS.map((d) => opt(d, d === 'Aluva' ? 'Aluva (Ernakulam)' : d, form.district)).join(''))}
          ${sel('policy', 'Policy type', ['Individual', 'Family Floater'].map((v) => opt(v, v, form.policy_type)).join(''))}
          ${num('adults', 'Adults', form.adults, 1, 2)}
          ${num('children', 'Children', form.children, 0, 4)}
          ${num('parents', 'Parents / in-laws', form.parents, 0, 4)}
          ${num('age', 'Primary adult age', form.eldest_age, 0, 99)}
          ${num('age2', 'Second adult age', form.second_adult_age, 18, 99)}
          ${num('child-age', 'Child age', form.child_age, 0, 25)}
          ${num('parent-age', 'Parent age', form.parent_age, 18, 99)}
          ${sel('si', 'Sum insured', si.map((v) => opt(v, siLabel(v), form.sum_insured)).join(''))}
          ${sel('kind', 'Plan type', opt('base', 'Base health plans', form.kind) + opt('topup', 'Top-up plans', form.kind) + opt('special', 'Special cover', form.kind) + opt('all', 'All plan types', form.kind))}
          ${sel('star', 'Customer type', opt('fresh', 'New customer', form.star_customer) + opt('other', 'Renewal / other', form.star_customer) + opt('both', 'Show both', form.star_customer))}
        </div>
        <div class="mt-4 flex flex-wrap gap-2">
          <button type="submit" id="hq-run" class="btn-primary">Estimate premiums</button>
          ${ui.admin ? `<span class="text-xs text-slate-500 self-center break-words min-w-0">Source: ${esc(sourceLabel(ui.store))}</span>` : ui.store.source === 'fixture' ? '<span class="text-xs text-amber-700 self-center">Only a few sample rates are loaded.</span>' : ''}
        </div>
      </form>
      <div id="hq-results" class="hq-results">${resultsHtml()}</div>`;
    ui.lastPolicy = form.policy_type;
    syncForm();
    if (ctx && ctx.icons) ctx.icons();
  }

  async function run(ctx) {
    const notify = (msg, type) => { if (ctx && ctx.toast) ctx.toast(msg, type); };
    if (!ui.store) return notify('Health rates are still loading. Try again in a moment.', 'warn');
    if (ui.running) return;
    const input = inputFromForm(readForm());
    if (input.policy_type === 'Family Floater' && input.adults + input.children + input.parents < 2) return notify('Add at least one more member for a floater', 'error');
    const bad = (v, max) => v == null || v < 0 || v > max || !Number.isInteger(v);
    const missing = bad(input.eldest_age, 99) ? 'primary adult age' : input.adults > 1 && bad(input.second_adult_age, 99) ? 'second adult age'
      : input.children > 0 && bad(input.child_age, 25) ? 'child age (0–25)' : input.parents > 0 && bad(input.parent_age, 99) ? 'parent age' : '';
    if (missing) return notify('Enter a valid ' + missing, 'error');
    const seq = ui.seq, store = ui.store, btn = $('hq-run');
    ui.running = true;
    if (btn) { btn.disabled = true; btn.textContent = 'Calculating…'; }
    try {
      await Settings.load(store.db).catch(() => {});
      if (!visibleInsurer(input.insurer || 'all')) Object.assign(input, { insurer: 'all', plan_name: ALL_PLANS, kind: ui.marketKind || 'base' });
      await hydrate(store, input);
    }
    catch (e) { if (seq === ui.seq) notify('Could not load health rates. Try again.', 'error'); return; }
    finally {
      if (seq === ui.seq) ui.running = false;
      const b = $('hq-run'); if (b) { b.disabled = false; b.textContent = 'Estimate premiums'; }
    }
    if (seq !== ui.seq) return;
    ui.quoted = input;
    ui.shown = PAGE;
    ui.quotes = sortQuotes(estimateAll(store, input));
    paint();
    notify(plural(ui.quotes.filter((q) => q.premium_inr != null).length, 'plan', 'plans') + ' priced', 'success');
  }

  async function adminImportFromFiles(db, toast) {
    toast('Import rate files from disk with node scripts/import-health-batch.mjs', 'error');
  }
  function settingsCtx(ctx) {
    return { db: ctx && ctx.db, toast: ctx && ctx.toast, company: ctx && ctx.company, admin: !!(ctx && ctx.admin),
      logo: (i) => insurerBrand(i).logo, store: () => ui.store,
      title: (n) => { const t = planTitle(n); return t.name + (t.tag ? ' (' + t.tag + ')' : ''); } };
  }
  function mountAdmin(ctx) {
    const owner = (ctx && ctx.user) || null;
    if (ui.owner !== owner) { reset(); ui.owner = owner; }
    return Settings.mountAdmin($('hs-admin'), settingsCtx(ctx));
  }
  function adminLoaderHtml() {
    return `<div class="panel p-4 mt-4">
      <h2 class="font-semibold mb-2">Health rate batches</h2>
      <p class="text-xs text-slate-500 mb-3">Run <code>health_rates_v2.sql</code> in Supabase, then load all ${Cat.INSURERS.length} insurers from disk with <code>node scripts/import-health-batch.mjs</code>. Re-running updates the same rows. UNLIMITED and NOT_FOUND stay as labels, never ₹0.</p>
      <p class="text-xs text-slate-500">Not yet covered: ${esc(Cat.BUNDLE.unextracted.join(', '))}.</p>
    </div>`;
  }

  return {
    KERALA_DISTRICTS, parseAgeBand, pickAgeBand, zoneForPlan, compositionOf, estimateAll, estimatePlan,
    loadStore, loadFixtureStore, storeFromPack, prepare, hydrate, siOptions, planOptions, planMissReason, render, run, reset, more, syncForm,
    adminImportFromFiles, adminLoaderHtml, mountAdmin, share, shareModel, logoFailed, normalizePremium, quoteCard, planFeatures, insurerBrand, ui
  };
});
