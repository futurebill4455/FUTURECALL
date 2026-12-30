#!/usr/bin/env node
// Builds a compact Kerala-only rate pack from the bundle on disk.
// _serve.js uses it so the local estimator works before Supabase is loaded.
//   node scripts/build-health-pack.mjs
import fs from 'fs';
import path from 'path';
import { createRequire } from 'module';
import { fileURLToPath } from 'url';
import { scanBundle, catalogRows } from './import-health-batch.mjs';

const Catalog = createRequire(import.meta.url)('../js/health-catalog.js');
const ROOT = path.resolve(path.dirname(fileURLToPath(import.meta.url)), '..');
export const BUNDLE_DIR = path.join(ROOT, 'data', 'health-rates', 'final-bundle');
export const PACK_FILE = path.join(ROOT, 'data', 'health-rates', '.cache', 'kerala-pack.json');

export async function buildPack(dir = BUNDLE_DIR) {
  const slices = new Map();
  const scan = await scanBundle(dir, {
    onRow(r) {
      const cfg = Catalog.planConfig(r.insurer, r.plan_name);
      if (!cfg || r.base_premium_inr == null) return;
      if (!Catalog.chartZones(cfg, [r.zone]).length) return;
      const pk = [r.batch_id, r.insurer, r.plan_name].join('|');
      if (!slices.has(pk)) slices.set(pk, new Map());
      const m = slices.get(pk);
      const sk = r.zone + '|' + r.sum_insured_label;
      if (!m.has(sk)) m.set(sk, []);
      m.get(sk).push([r.policy_type, r.family_composition, r.eldest_age_band, r.base_premium_inr]);
    }
  });
  const dict = [], idx = new Map();
  const d = (s) => { if (!idx.has(s)) { idx.set(s, dict.length); dict.push(s); } return idx.get(s); };
  const plans = catalogRows(scan).map((c) => {
    const m = slices.get([c.batch_id, c.insurer, c.plan_name].join('|')) || new Map();
    const zones = [...new Set([...m.keys()].map((k) => k.split('|')[0]))];
    const si = [...new Set([...m.keys()].map((k) => k.split('|')[1]))];
    const out = {};
    for (const [k, rows] of m) {
      const flat = [];
      for (const [t, f, a, p] of rows) flat.push(d(t), d(f), d(a), p);
      out[k] = flat;
    }
    return { ...c, zones: zones.length ? zones : c.zones, sum_insured: si.length ? si : c.sum_insured, rows: out };
  });
  return { v: 1, source: scan.batchId, total_rows: scan.premium, dict, plans };
}

export async function ensurePack() {
  const src = ['health_premium_rates.csv', 'health_premium_rates.json'].map((f) => path.join(BUNDLE_DIR, f)).find((f) => fs.existsSync(f));
  if (!src) return null;
  const cfgTime = fs.statSync(path.join(ROOT, 'js', 'health-catalog.js')).mtimeMs;
  if (fs.existsSync(PACK_FILE) && fs.statSync(PACK_FILE).mtimeMs > Math.max(cfgTime, fs.statSync(src).mtimeMs)) return PACK_FILE;
  const pack = await buildPack();
  fs.mkdirSync(path.dirname(PACK_FILE), { recursive: true });
  fs.writeFileSync(PACK_FILE + '.tmp', JSON.stringify(pack));
  fs.renameSync(PACK_FILE + '.tmp', PACK_FILE);
  return PACK_FILE;
}

if (process.argv[1] && path.resolve(process.argv[1]).toLowerCase() === fileURLToPath(import.meta.url).toLowerCase()) {
  ensurePack().then((f) => console.log(f ? f + ' (' + Math.round(fs.statSync(f).size / 1024) + ' KB)' : 'No bundle found'))
    .catch((e) => { console.error(e.message); process.exit(1); });
}
