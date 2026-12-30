#!/usr/bin/env node
'use strict';

const fs = require('fs');
const path = require('path');
const { pathToFileURL } = require('url');
const HealthEstimator = require('../js/health-estimator.js');

const ROOT = path.resolve(__dirname, '..');
const fixturePath = path.join(ROOT, 'js', 'health-sample-fixture.json');

function assert(cond, msg) {
  if (!cond) throw new Error(msg);
}

function quote(store, input, planPart) {
  const hits = HealthEstimator.estimateAll(store, input).filter((q) => q.plan_name.includes(planPart));
  if (!hits.length) throw new Error('No quote for ' + planPart);
  return hits[0];
}

async function streamBatchCounts() {
  const importer = await import(pathToFileURL(path.join(__dirname, 'import-health-batch.mjs')).href);
  const dir = path.join(ROOT, 'data', 'health-rates', 'batch-1');
  const premiumFile = importer.pickTableFile(dir, 'health_premium_rates');
  let unlimited = 0;
  let missing = 0;
  let fresh = 0;
  let other = 0;
  let rows = 0;
  for await (const raw of importer.iterateTable(premiumFile)) {
    const row = importer.mapPremium(raw, 'batch-1', true);
    rows += 1;
    if (row.sum_insured_label === 'UNLIMITED') {
      unlimited += 1;
      assert(row.sum_insured_inr == null, 'UNLIMITED must not become a number');
    }
    if (row.base_premium_label === 'NOT_FOUND') {
      missing += 1;
      assert(row.base_premium_inr == null, 'NOT_FOUND premium must stay null, not 0');
    }
    if (String(row.plan_name).includes('Fresh Customers')) fresh += 1;
    if (String(row.plan_name).includes('Other Customers')) other += 1;
  }
  return { rows, unlimited, missing, fresh, other };
}

const collect = async (it) => { const out = []; for await (const r of it) out.push(r); return out; };
async function rejects(p, re, msg) {
  try { await p; } catch (e) { assert(re.test(e.message), msg + ': ' + e.message); return; }
  throw new Error(msg + ': no error');
}

async function verifyImporter(I) {
  const dir = fs.mkdtempSync(path.join(require('os').tmpdir(), 'rates-'));
  const file = (n, body) => { const f = path.join(dir, n); fs.writeFileSync(f, body); return f; };
  try {
    // Push an escaped quote onto the 64 KB chunk boundary.
    const pad = 'x'.repeat(64 * 1024 - 6);
    const rows = await collect(I.iterateTable(file('a.csv', 'a,b\r\n"' + pad + '""q"",\n",2\r\n')));
    assert(rows.length === 1 && rows[0].a === pad + '"q",\n' && rows[0].b === '2', 'CSV parsing across chunks failed');
    await rejects(collect(I.iterateTable(file('b.csv', 'a,b\n1,2\n3'))), /columns/, 'Truncated CSV');
    await rejects(collect(I.iterateTable(file('c.json', '[{"a":1},{"a":'))), /incomplete/, 'Truncated JSON');
    await rejects(collect(I.iterateTable(file('d.csv', ''))), /empty/, 'Empty file');
    const head = 'batch_id,insurer,plan_name,policy_type,family_composition,sum_insured,eldest_age_band,zone,base_premium_inr\n';
    file('health_premium_rates.csv', head + 'batch-9,X,P,Individual,1A,Unlimited,30,Z,100\nbatch-9,X,P,Individual,1A,Unlimited,30,Z,120\n');
    file('README.md', '| health_premium_rates.csv / .json | 3 |\n');
    await rejects(I.scanBundle(dir), /expected 3, found 2/, 'Row count check');
    file('README.md', '| health_premium_rates.csv / .json | 2 |\n');
    const seen = [];
    const scan = await I.scanBundle(dir, { onRow: (r) => seen.push(r) });
    assert(scan.conflicts === 1 && seen[1].variant === 1 && seen[0].batch_id === 'batch-9', 'Row batch_id or variant lost');
    assert(seen[0].sum_insured_label === 'UNLIMITED' && seen[0].sum_insured_inr === null, 'Unlimited not normalized');
    assert(I.mapRule({ insurer: 'Niva Bupa', plan_name: 'Aspire', rule_type: 't', rule: 'text' }, 'batch-1', true).rule_text === 'text', 'rule field dropped');
  } finally { fs.rmSync(dir, { recursive: true, force: true }); }
}

// Minimal stand-in for the supabase-js calls the estimator makes.
function mockDb(tables, rpc) {
  return {
    rpc: async (name, args) => (rpc[name] ? { data: rpc[name](args), error: null } : { data: null, error: { message: 'missing ' + name } }),
    from(t) {
      let rows = tables[t];
      const q = {
        select: () => q, order: () => q,
        eq: (k, v) => { rows = rows && rows.filter((r) => r[k] === v); return q; },
        or: (expr) => { const [, z, s] = expr.match(/zone\.eq\."(.*)",sum_insured_label\.eq\."(.*)"\)/); rows = rows.filter((r) => (r.zone === z && r.sum_insured_label === s) || r.sum_insured_label === 'NOT_FOUND'); return q; },
        limit: async (n) => (rows ? { data: rows.slice(0, n), error: null } : { data: null, error: { message: 'missing ' + t } }),
        range: async (a, b) => ({ data: rows.slice(a, b + 1), error: null })
      };
      return q;
    }
  };
}

async function verifyBundle(I, individual, floater) {
  const dir = path.join(ROOT, 'data', 'health-rates', 'final-bundle');
  if (!fs.existsSync(dir)) return 'skipped (no final-bundle on disk)';
  const Cat = require('../js/health-catalog.js');
  const B = await import(pathToFileURL(path.join(__dirname, 'build-health-pack.mjs')).href);
  const rows = [];
  const scan = await I.scanBundle(dir, { onRow: (r) => { if (['500000', '600000', '1000000', 'NOT_FOUND'].includes(r.sum_insured_label)) rows.push(r); } });
  assert(scan.premium === 197901 && scan.riders === 920 && scan.ruleEntries === 213, 'Bundle totals');
  assert(scan.notFoundPremium === 28 && scan.notFoundRider === 235 && scan.unlimited - scan.unlimitedAlias === 888, 'Bundle flags');
  const meta = I.batchRows(scan, false);
  assert(meta.length === 6 && meta[0].meta.unextracted_insurers.length === 8 && /ACKO/.test(meta[0].meta.no_base_charts) && meta[0].meta.caveats.length >= 4, 'README caveats not stored');
  const md = I.parseRulesMd(fs.readFileSync(path.join(dir, 'health_rate_rules.md'), 'utf8'), 'final-bundle');
  assert(new Set(md.map((r) => r.batch_id)).size === 6 && md.every((r) => Cat.insurerOf(r.insurer)), 'Markdown rules fallback');

  const catalog = I.catalogRows(scan);
  catalog.forEach((c) => {
    const cfg = Cat.planConfig(c.insurer, c.plan_name);
    assert(cfg, 'Unmapped plan ' + c.plan_name);
    c.age_bands.forEach((b) => assert(b === 'NOT_FOUND' || HealthEstimator.parseAgeBand(b), 'Unparsed age band ' + b));
    if (!c.is_placeholder && cfg.mode !== 'quote') assert(Cat.chartZones(cfg, c.zones).length, 'No Kerala zone rows for ' + c.plan_name);
  });
  assert(new Set(catalog.map((c) => c.insurer)).size === 17, 'Expected 17 insurers');
  Cat.INSURERS.forEach((i) => assert(HealthEstimator.insurerBrand(i.full).mapped, 'No logo for ' + i.name));

  const store = HealthEstimator.storeFromPack(JSON.parse(fs.readFileSync(await B.ensurePack(), 'utf8')));
  const ind = { ...individual, kind: 'base' }, fl = { ...floater, kind: 'base' };
  const z = (plan, d) => HealthEstimator.zoneForPlan(plan, d);
  assert(z('Care Supreme', 'Aluva') === 'Zone 5' && z('Super Star', 'Aluva') === 'Zone B' && z('Care Advantage', 'Aluva') === 'Zone 7', 'Aluva zones');
  assert(z('Family Medicare Policy', 'Kottayam') === 'Zone B' && z('Family Medicare Policy', 'Kollam') === 'Zone C', 'United India zones');
  assert(quote(store, ind, 'Star Comprehensive').premium_inr === 10417 && quote(store, fl, 'Star Comprehensive').premium_inr === 24686, 'Batch 1 prices changed');

  const raw = (q) => q.components.reduce((t, c) => t + c.premium.amount, 0);
  const near = (a, b) => Math.abs(a - b) < 0.02;
  const alpha = quote(store, fl, 'Health Alpha');
  assert(alpha.components.length === 3 && near(alpha.premium_inr, raw(alpha) * 0.7 * 0.8), 'Health Alpha discount math');
  const optima = quote(store, fl, 'my: Optima Secure - Optima Secure');
  const oc = optima.components.map((c) => c.premium.amount);
  assert(near(optima.premium_inr, oc[0] + 0.45 * (oc[1] + oc[2])), 'Optima Secure discount math');
  const withParent = { ...fl, parents: 1, parent_ages: [62] };
  const fm = quote(store, withParent, 'Family Medicare');
  assert(fm.parents_included === 1 && fm.lookup.eldest_age === 62, 'Parent age should set the eldest age');
  assert(quote(store, withParent, 'Super Health Insurance - Prime').lookup.family_composition === '2A+1P+1C', 'SBI parent composition');

  const missSi = quote(store, ind, 'Arogya Supreme - Plus');
  assert(missSi.zero_filter === 'sum_insured' && missSi.nearest.sum_insured === '600000' && missSi.nearest.premium_inr > 0, 'Nearest SI');
  const missAge = quote(store, { ...ind, eldest_age: 80, sum_insured: '1000000' }, 'Optima Restore');
  assert(missAge.zero_filter === 'eldest_age_band' && missAge.nearest.eldest_age_band === '65', 'Nearest age band');
  const arogya = HealthEstimator.estimateAll(store, ind).filter((q) => q.plan_name === 'Arogya Sanjeevani Policy');
  assert(arogya.length === 2 && arogya.some((q) => q.premium_inr) && arogya.some((q) => !q.premium_inr), 'Shared plan name across insurers');

  for (const input of [ind, fl, { ...ind, kind: 'all', sum_insured: 'UNLIMITED' }]) {
    for (const q of HealthEstimator.estimateAll(store, { ...input, star_customer: 'both' })) {
      const html = HealthEstimator.quoteCard(q, { store, admin: false });
      assert(!/https?:|NOT_FOUND|UNLIMITED|UIN|batch-|undefined|NaN/.test(html), 'Clutter on card for ' + q.plan_name);
      const n = (html.match(/class="hq-ico /g) || []).length;
      assert(n <= 7 && (n >= 5 || q.match_status === 'official_not_found'), 'Expected 5-7 features for ' + q.plan_name + ', got ' + n);
    }
  }

  // Same answers through the slice RPC and the table fallback.
  const tables = { health_plan_catalog: catalog, health_premium_rates: rows, health_rider_rates: [], health_rate_rules: [] };
  const slices = ({ p_slices }) => { const k = new Set(p_slices.map((s) => [s.b, s.i, s.p, s.z, s.s].join('|'))); return rows.filter((r) => k.has([r.batch_id, r.insurer, r.plan_name, r.zone, r.sum_insured_label].join('|'))).map((r) => [r.batch_id, r.insurer, r.plan_name, r.zone, r.sum_insured_label, r.policy_type, r.family_composition, r.eldest_age_band, r.base_premium_label]); };
  const sig = (s, input) => JSON.stringify(HealthEstimator.estimateAll(s, input).map((q) => [q.plan_name, q.premium_inr, q.match_status, q.zero_filter]));
  for (const rpc of [{ health_rate_slices: slices }, {}]) {
    const remote = await HealthEstimator.loadStore(mockDb(tables, rpc));
    assert(remote.source === 'supabase', 'Supabase store not used');
    for (const input of [ind, fl]) { await HealthEstimator.hydrate(remote, input); assert(sig(remote, input) === sig(store, input), 'Supabase path differs from local'); }
  }
  const legacy = await HealthEstimator.loadStore(mockDb({ ...tables, health_plan_catalog: null }, { health_rate_catalog: () => catalog, health_rate_si_options: () => [{ sum_insured_label: '500000' }] }));
  const one = { ...ind, insurer: 'star' };
  await HealthEstimator.hydrate(legacy, one);
  assert(quote(legacy, one, 'Star Comprehensive').premium_inr === 10417, 'Legacy fallback');

  // Visibility toggles and share content.
  const S = require('../js/health-settings.js'), Share = require('../js/health-share.js'), F = require('../js/health-plan-features.js');
  store.groups.forEach((g) => {
    assert(F.lookup(g.insurer, g.plan_name, 1000000), 'No feature entry for ' + g.plan_name);
    assert((Cat.PLAN_INDEX[S.insurerId(g.insurer)] || []).some((p) => p[0] === g.plan_name), 'Plan index missing ' + g.plan_name);
  });
  Object.values(Cat.LOGO_FILES).forEach((f) => assert(fs.existsSync(path.join(ROOT, 'assets', 'logos', f)), 'Missing logo ' + f));
  // Cascading insurer -> plan filter.
  const E = HealthEstimator, starPlan = 'Star Comprehensive Insurance Policy';
  assert(!E.planOptions(store, 'all').length, 'All insurers should list no plans');
  assert(E.planOptions(store, 'star').length === 3, 'Star should list 3 plans');
  const pick = (extra) => E.estimateAll(store, { ...ind, insurer: 'star', plan_name: starPlan, ...extra });
  assert(pick({}).length === 1 && pick({})[0].premium_inr === 10417, 'Single plan, fresh');
  assert(pick({ star_customer: 'other' })[0].premium_inr === 11838, 'Single plan, other');
  assert(pick({ star_customer: 'both' }).length === 2, 'Single plan, both variants');
  assert(pick({ plan_name: starPlan + ' (Other Customers)' })[0].premium_inr === 11838, 'Exact variant');
  assert(sig(store, { ...ind, insurer: 'star', plan_name: 'ALL' }) === sig(store, { ...ind, insurer: 'star' }), 'All Plans should match the insurer list');
  assert(E.estimateAll(store, { ...ind, insurer: 'acko', plan_name: 'Arogya Sanjeevani Policy' }).every((q) => /acko/i.test(q.insurer)), 'Plan filter leaked across insurers');
  assert(/floater/i.test(E.planMissReason(store, { ...ind, insurer: 'star', plan_name: 'Family Health Optima Insurance Plan' })), 'Floater-only reason');
  assert(E.siOptions(store, { insurer: 'star', plan_name: 'Super Star' }).includes('UNLIMITED'), 'Plan cover list lost UNLIMITED');
  Cat.INSURERS.forEach((i) => E.planOptions(store, i.id).forEach((p) => {
    const q = { ...fl, insurer: i.id, plan_name: p.value, star_customer: 'both' };
    assert(E.siOptions(store, q).length, 'No cover options for ' + p.value);
    assert(E.estimateAll(store, q).length || E.planMissReason(store, q), 'No result for ' + p.value);
  }));
  const onePlan = { ...ind, insurer: 'star', plan_name: starPlan };
  const remoteOne = await E.loadStore(mockDb(tables, { health_rate_slices: slices }));
  await E.hydrate(remoteOne, onePlan);
  assert(remoteOne.slices.size === 1 && sig(remoteOne, onePlan) === sig(store, onePlan), 'Single plan through Supabase');

  const before = S.counts();
  await S.load(null);
  await S.save('insurer', ['acko'], false);
  await S.save('plan', ['star|Super Star'], false);
  assert(!E.planOptions(store, 'star').some((p) => p.value === 'Super Star') && !E.planOptions(store, 'acko').length, 'Disabled plans in the Plan list');
  assert(!E.estimateAll(store, { ...ind, insurer: 'star', plan_name: 'Super Star' }).length, 'Disabled plan was priced');
  const shown = HealthEstimator.estimateAll(store, ind);
  assert(!shown.some((q) => /ACKO/.test(q.insurer) || q.plan_name === 'Super Star') && shown.some((q) => /Star Comprehensive/.test(q.plan_name)), 'Visibility filter');
  assert(S.counts().insurers === before.insurers - 1, 'Visibility count');
  S.configure({ company: () => ({ name: 'Future Shield', phone: '9000000000', agent: { name: 'Agent', phone: '9111111111' } }) });
  assert(S.branding().phone === '9000000000' && !S.branding().agentName, 'Default branding');
  await S.save('branding', [], true, { agency_name: 'Agency X', agency_phone: '9222222222', show_agent_name: true });
  const model = HealthEstimator.shareModel(shown.find((q) => q.premium_inr), store);
  assert(model.brand.name === 'Agency X' && model.brand.agentName === 'Agent' && !model.brand.agentPhone, 'Configured branding');
  assert(Share.message(model).includes('+91 92222 22222') && /\.png$/.test(Share.fileName(model)), 'Share message');
  const starModel = E.shareModel(pick({})[0], store);
  assert(Share.fileName(starModel) === 'quote-star-health-star-comprehensive.png', 'Share file name');
  assert(Share.fileName({ insurer: 'Niva Bupa', plan: 'Aspire Gold+' }) === 'quote-niva-bupa-aspire-gold-plus.png', 'Plus plans need their own file name');
  const caption = Share.message(starModel);
  ['Star Health', 'Star Comprehensive', '₹10,417', '1 Adult', '₹5 L cover', 'Agency X', '+91 92222 22222'].concat(starModel.features.map((f) => f.text))
    .forEach((t) => assert(caption.includes(t), 'Share caption missing ' + t));
  for (const input of [ind, fl, { ...ind, kind: 'all', sum_insured: 'UNLIMITED' }]) {
    for (const q of E.estimateAll(store, { ...input, kind: 'all', star_customer: 'both' })) {
      if (q.match_status === 'unseeded') continue;
      const text = Share.message(E.shareModel(q, store));
      assert(!/https?:|NOT_FOUND|NOT FOUND|UNLIMITED|UIN|batch-|undefined|NaN|null/.test(text), 'Clutter in caption for ' + q.plan_name);
    }
  }
  S.reset();
  assert(S.counts().plans === before.plans, 'Settings reset');

  const sample = (input) => {
    const out = {};
    HealthEstimator.estimateAll(store, input).sort((a, b) => (a.premium_inr || 1e12) - (b.premium_inr || 1e12)).forEach((q) => {
      const n = HealthEstimator.insurerBrand(q.insurer).name;
      if (!out[n]) out[n] = q.plan_name + ' | ' + q.zone + ' | ' + q.age_band + ' | ' + (q.premium_inr == null ? (q.match_status === 'official_not_found' ? 'Rate on quote' : 'no rate') : Math.round(q.premium_inr));
    });
    return out;
  };
  return { plans: catalog.length, visible: before, individual: sample(ind), floater: sample(fl) };
}

async function main() {
  const counts = await streamBatchCounts();
  assert(counts.rows === 65743, 'Expected 65743 premium rows, got ' + counts.rows);
  assert(counts.unlimited === 393, 'Expected 393 UNLIMITED Super Star rows');
  assert(counts.missing === 2, 'Expected 2 Platinum NOT_FOUND placeholders');
  assert(counts.fresh && counts.other, 'Star Fresh and Other charts must both exist');

  const fixture = JSON.parse(fs.readFileSync(fixturePath, 'utf8'));
  const store = {
    source: 'fixture',
    premiums: (fixture.premiums || []).map((row) => HealthEstimator.normalizePremium(row, 'batch-1')),
    riders: (fixture.riders || []).map((row) => ({ ...row, batch_id: 'batch-1' })),
    rules: [],
    meta: null
  };

  assert(HealthEstimator.zoneForPlan('Star Comprehensive Insurance Policy (Fresh Customers)', 'Ernakulam', store.meta) === 'Zone B', 'Comprehensive Ernakulam should be Zone B');
  assert(HealthEstimator.zoneForPlan('Family Health Optima Insurance Plan (Fresh Customers)', 'Ernakulam', store.meta) === 'Zone C', 'FHO Ernakulam should be Zone C');
  assert(HealthEstimator.zoneForPlan('Super Star', 'Ernakulam', store.meta) === 'Zone B', 'Super Star Ernakulam should be Zone B');
  assert(HealthEstimator.zoneForPlan('Star Comprehensive Insurance Policy (Fresh Customers)', 'Kozhikode', store.meta) === 'Zone D', 'Comprehensive Kozhikode should be Zone D');
  assert(HealthEstimator.zoneForPlan('Family Health Optima Insurance Plan (Fresh Customers)', 'Kozhikode', store.meta) === 'Zone D', 'FHO Kozhikode should be Zone D');
  assert(HealthEstimator.zoneForPlan('Super Star', 'Kozhikode', store.meta) === 'Zone C', 'Super Star Kozhikode should be Zone C');
  assert(HealthEstimator.zoneForPlan('ReAssure 2.0 Gold+', 'Kozhikode', store.meta) === 'Zone 2', 'ReAssure Kerala should be Zone 2');
  assert(HealthEstimator.zoneForPlan('Aspire Gold+', 'Kozhikode', store.meta) === 'Zone 4', 'Aspire Kerala should be Zone 4');
  assert(HealthEstimator.zoneForPlan('Activ One NXT', 'Kozhikode', store.meta) === 'Zone 3', 'Activ One Kerala should be Zone 3');

  const individual = {
    district: 'Ernakulam', policy_type: 'Individual', adults: 1, children: 0, parents: 0,
    eldest_age: 35, sum_insured: '500000', star_customer: 'fresh', insurer: 'all'
  };
  const starInd = quote(store, individual, 'Star Comprehensive Insurance Policy (Fresh Customers)');
  assert(starInd.zone === 'Zone B', 'Star Comprehensive individual used the wrong zone');
  assert(starInd.age_band === '3m-35', 'Star Comprehensive individual age 35 should use 3m-35, got ' + starInd.age_band);
  assert(starInd.premium_inr === 10417, 'Star Comprehensive individual premium mismatch: ' + starInd.premium_inr);
  assert(starInd.uin_number && starInd.source_url, 'Star quote missing UIN or source');

  const nivaInd = quote(store, individual, 'ReAssure 2.0 Gold+');
  assert(nivaInd.zone === 'Zone 2' && nivaInd.age_band === '31-35' && nivaInd.premium_inr === 9854, 'Niva ReAssure individual mismatch');

  const aspireInd = quote(store, individual, 'Aspire Gold+');
  assert(aspireInd.zone === 'Zone 4' && aspireInd.premium_inr === 6782, 'Aspire individual mismatch');
  assert(aspireInd.warnings.some((w) => /First Step/i.test(w)), 'Aspire First Step caveat missing');

  const abInd = quote(store, individual, 'Activ One NXT');
  assert(abInd.zone === 'Zone 3' && abInd.age_band === '26 - 35' && abInd.premium_inr === 5301, 'Activ One NXT individual mismatch');

  const maxInd = quote(store, { ...individual, insurer: 'Aditya' }, 'Activ One MAX');
  assert(maxInd.warnings.some((w) => /GST/i.test(w)), 'Activ One MAX GST caveat missing');

  const platinum = quote(store, individual, 'Activ Health Platinum Essential');
  assert(platinum.premium_inr == null && platinum.premium_label === 'NOT_FOUND', 'Platinum placeholder must stay NOT_FOUND');

  const floater = {
    district: 'Kozhikode', policy_type: 'Family Floater', adults: 2, children: 1, parents: 0,
    eldest_age: 38, second_adult_age: 35, child_age: 8, sum_insured: '1000000',
    star_customer: 'fresh', insurer: 'all',
    adult_ages: [38, 35], child_ages: [8]
  };
  const starFl = quote(store, floater, 'Star Comprehensive Insurance Policy (Fresh Customers)');
  assert(starFl.zone === 'Zone D' && starFl.composition === '2A+1C' && starFl.age_band === '36-45', 'Star floater lookup mismatch');
  assert(starFl.premium_inr === 24686, 'Star floater premium mismatch: ' + starFl.premium_inr);

  const fho = quote(store, { ...floater, district: 'Ernakulam', sum_insured: '500000', eldest_age: 40 }, 'Family Health Optima Insurance Plan (Fresh Customers)');
  assert(fho.zone === 'Zone C' && fho.premium_inr === 23981, 'FHO floater mismatch: ' + fho.zone + ' ' + fho.premium_inr);

  const fhoYoung = quote(store, { ...floater, district: 'Kozhikode', sum_insured: '500000', eldest_age: 35, adult_ages: [35, 32] }, 'Family Health Optima Insurance Plan (Fresh Customers)');
  assert(fhoYoung.zone === 'Zone D' && fhoYoung.age_band === '16 days - 35' && fhoYoung.premium_inr === 15920, 'FHO Zone D age 35 mismatch: ' + fhoYoung.zone + ' ' + fhoYoung.age_band + ' ' + fhoYoung.premium_inr);

  const fhoOlder = quote(store, { ...floater, district: 'Kozhikode', sum_insured: '500000', eldest_age: 32, second_adult_age: 40, adult_ages: [32, 40] }, 'Family Health Optima Insurance Plan (Fresh Customers)');
  assert(fhoOlder.age_band === '36 - 45' && fhoOlder.premium_inr === 18735, 'FHO should use the older adult as eldest');

  const unseeded = quote(store, { ...floater, district: 'Kozhikode', sum_insured: '2000000' }, 'Family Health Optima Insurance Plan (Fresh Customers)');
  assert(unseeded.match_status === 'unseeded' && unseeded.premium_inr == null, 'Unseeded FHO row should explain the miss');
  assert(unseeded.zero_filter === 'sum_insured', 'Unseeded FHO should name the sum_insured filter, got ' + unseeded.zero_filter);
  assert(unseeded.age_band !== 'NOT_FOUND', 'Valid member ages must not produce age band NOT_FOUND');
  assert(unseeded.nearest && unseeded.nearest.sum_insured === '500000', 'Unseeded FHO should offer the nearest loaded SI');
  assert(unseeded.warnings.some((w) => /0 matches for sum_insured/i.test(w)), 'Unseeded FHO warning missing');

  const fhoOther = quote(store, { ...floater, district: 'Kozhikode', sum_insured: '500000', eldest_age: 35, adult_ages: [35, 32], star_customer: 'other' }, 'Family Health Optima Insurance Plan (Other Customers)');
  assert(fhoOther.zone === 'Zone D' && fhoOther.premium_inr != null, 'FHO Other Zone D should match after fixture includes those rows: ' + fhoOther.age_band + ' ' + fhoOther.premium_inr);

  const childEldest = quote(store, { ...floater, district: 'Kozhikode', sum_insured: '500000', eldest_age: 32, second_adult_age: 30, child_age: 40, adult_ages: [32, 30], child_ages: [40] }, 'Family Health Optima Insurance Plan (Fresh Customers)');
  assert(childEldest.age_band === '36 - 45', 'Eldest age must include child ages, got ' + childEldest.age_band);

  const superStar = quote(store, { ...floater, district: 'Ernakulam', sum_insured: '500000' }, 'Super Star');
  assert(superStar.zone === 'Zone B', 'Super Star floater zone mismatch');
  assert(superStar.components.length === 3, 'Super Star floater should sum 2 adults + 1 child');
  assert(superStar.notes.some((n) => /per-adult/i.test(n)), 'Super Star per-member note missing');
  assert(superStar.premium_inr > 4123, 'Super Star floater should be greater than one per-adult row');

  const nivaFl = quote(store, floater, 'ReAssure 2.0 Gold+');
  assert(nivaFl.zone === 'Zone 2' && nivaFl.composition === '2A+1C' && nivaFl.premium_inr != null, 'Niva floater missing');

  const abFl = quote(store, { ...floater, children: 2, child_ages: [8, 6], sum_insured: '1000000', eldest_age: 38 }, 'Activ One MAX');
  assert(abFl.zone === 'Zone 3' && abFl.composition === '2A+2C' && abFl.premium_inr === 20883, 'Activ One MAX floater mismatch: ' + abFl.premium_inr);

  const otherStar = quote(store, { ...individual, star_customer: 'other' }, 'Star Comprehensive Insurance Policy (Other Customers)');
  assert(otherStar.premium_inr === 11838, 'Star Other Customers must stay separate from Fresh');

  const card = (q, form, admin) => HealthEstimator.quoteCard(q, { store, form, admin: !!admin });
  const starCard = card(starFl, floater);
  ['Star Health', '>Star Comprehensive<', '₹24,686', 'excl. GST', '2 Adults, 1 Child', '₹10 L cover', 'Age 36–45', 'Zone D', 'hq-share']
    .forEach((t) => assert(starCard.includes(t), 'Star card missing ' + t));
  assert(/10%[^<]*co-pay|co-pay[^<]*10%/i.test(starCard), 'Star co-pay missing');
  assert(/20%[^<]*co-pay|co-pay[^<]*20%/i.test(card(fho, floater)), 'FHO co-pay missing');
  assert(!/Future Shield/.test(starCard), 'Agency footer belongs on the shared image only');
  assert(card(platinum, individual).includes('Rate on quote'), 'NOT_FOUND should read Rate on quote');
  assert(card(maxInd, individual).includes('GST not stated'), 'MAX GST note missing');
  assert(card(superStar, floater).includes('Age 38'), 'Super Star should show the eldest band');
  assert(card(quote(store, { ...floater, parents: 1, parent_ages: [65] }, 'Star Comprehensive'), floater).includes('Parents not included'), 'Unpriced parents must be flagged');
  for (const input of [individual, floater, { ...individual, sum_insured: 'UNLIMITED' }]) {
    for (const q of HealthEstimator.estimateAll(store, { ...input, star_customer: 'both' })) {
      const html = card(q, input);
      assert(!/https?:|NOT_FOUND|UNLIMITED|UIN|batch-1|undefined/.test(html), 'Clutter on card for ' + q.plan_name);
      const n = (html.match(/class="hq-ico /g) || []).length;
      assert(n >= 5 && n <= 7, 'Expected 5-7 features for ' + q.plan_name + ', got ' + n);
    }
  }
  const adminCard = card(starFl, floater, true);
  assert(adminCard.includes('<details class="hq-info">') && adminCard.includes(starFl.uin_number), 'Admin policy info missing');
  const nextBatch = { ...starFl, cfg: null, insurer: 'Acme Care Insurance Company Limited', plan_name: 'Acme Shield', batch_id: 'batch-2', riders: [{ rider_name: 'Consumables Cover' }] };
  const nextCard = HealthEstimator.quoteCard(nextBatch, { form: floater, admin: false, store: { rules: [{ batch_id: 'batch-2', plan_name: 'Acme Shield', rule_type: 'mandatory_co_pay_by_age', rule_text: '15% co-pay for entry age 65+.' }] } });
  ['Acme Care', 'hq-logo-fallback', 'optional add-on', 'Mandatory 15% co-pay if entry age 65+'].forEach((t) => assert(nextCard.includes(t), 'Future batch card missing ' + t));

  const importer = await import(pathToFileURL(path.join(__dirname, 'import-health-batch.mjs')).href);
  await verifyImporter(importer);
  const bundle = await verifyBundle(importer, individual, floater);

  console.log(JSON.stringify({
    ok: true,
    bundle,
    streamed: counts,
    fixture_rows: store.premiums.length,
    individual: {
      star_fresh: starInd.premium_inr,
      niva_reassure_gold_plus: nivaInd.premium_inr,
      aspire_gold_plus: aspireInd.premium_inr,
      activ_one_nxt: abInd.premium_inr,
      activ_one_max_gst: 'NOT_FOUND caveat shown',
      platinum: platinum.premium_label
    },
    floater: {
      star_comprehensive: starFl.premium_inr,
      fho: fho.premium_inr,
      super_star: superStar.premium_inr,
      niva_reassure_gold_plus: nivaFl.premium_inr,
      activ_one_max: abFl.premium_inr
    }
  }, null, 2));
}

main().catch((err) => {
  console.error(err.message || err);
  process.exit(1);
});
