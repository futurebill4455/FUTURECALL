#!/usr/bin/env node
/**
 * Stream health-rate CSV/JSON from disk to Supabase in chunks.
 * Files are read in 64 KB pieces, so a 100+ MB dump is never held in memory.
 *
 *   node scripts/import-health-batch.mjs                 # data/health-rates/final-bundle
 *   node scripts/import-health-batch.mjs --dry-run
 *   node scripts/import-health-batch.mjs --batch-dir data/health-rates/batch-1
 *   --format json   read the .json files instead of .csv
 */
import fs from 'fs';
import path from 'path';
import crypto from 'crypto';
import { createRequire } from 'module';
import { fileURLToPath } from 'url';

const require = createRequire(import.meta.url);
const Catalog = require('../js/health-catalog.js');
const ROOT = path.resolve(path.dirname(fileURLToPath(import.meta.url)), '..');
const CHUNK = 500;
const MAX_SMALL_FILE = 5 * 1024 * 1024;
const PREMIUM_KEY = ['batch_id', 'insurer', 'plan_name', 'plan_code', 'policy_type', 'family_composition', 'sum_insured_label', 'eldest_age_band', 'zone', 'variant'];
const RIDER_KEY = ['batch_id', 'insurer', 'plan_name', 'rider_name', 'uin_number', 'variant'];
const RULE_KEY = ['batch_id', 'insurer', 'plan_name', 'rule_type'];
const PREMIUM_COLS = ['insurer', 'plan_name', 'policy_type', 'family_composition', 'eldest_age_band', 'zone', 'base_premium_inr'];
const RIDER_COLS = ['insurer', 'plan_name', 'rider_name', 'rate_value'];

class RateFileError extends Error {}

function arg(name, fallback = '') {
  const i = process.argv.indexOf(name);
  return i >= 0 && process.argv[i + 1] ? process.argv[i + 1] : fallback;
}
const hasFlag = (name) => process.argv.includes(name);

const isVerified = (v, id) => (typeof v === 'function' ? !!v(id) : !!v);
const blank = (v) => v === null || v === undefined || v === '';
const labelOf = (v) => (blank(v) ? 'NOT_FOUND' : String(v));
function numericOrNull(v) {
  if (blank(v) || /^(unlimited|not_found)$/i.test(String(v).trim())) return null;
  const n = Number(v);
  return Number.isFinite(n) ? n : null;
}
const siLabelOf = (v) => (/^unlimited$/i.test(String(v).trim()) ? 'UNLIMITED' : labelOf(v));

function mapPremium(row, batchId, verified) {
  const sumLabel = siLabelOf(row.sum_insured_label != null ? row.sum_insured_label : row.sum_insured);
  const premRaw = row.base_premium_label != null ? row.base_premium_label : row.base_premium_inr;
  const premLabel = labelOf(premRaw);
  return {
    batch_id: row.batch_id || batchId,
    is_verified: isVerified(verified, row.batch_id || batchId),
    insurer: row.insurer,
    plan_name: row.plan_name,
    plan_code: labelOf(row.plan_code),
    uin_number: row.uin_number || null,
    policy_type: labelOf(row.policy_type),
    family_composition: labelOf(row.family_composition),
    sum_insured_label: sumLabel,
    sum_insured_inr: numericOrNull(sumLabel) == null ? null : numericOrNull(row.sum_insured_inr != null ? row.sum_insured_inr : sumLabel),
    eldest_age_band: labelOf(row.eldest_age_band),
    zone: labelOf(row.zone),
    base_premium_label: premLabel,
    base_premium_inr: premLabel === 'NOT_FOUND' ? null : numericOrNull(blank(row.base_premium_inr) ? premRaw : row.base_premium_inr),
    effective_from: labelOf(row.effective_from),
    document_version: labelOf(row.document_version),
    source_url: row.source_url || null,
    variant: 0
  };
}

function mapRider(row, batchId, verified) {
  return {
    batch_id: row.batch_id || batchId,
    is_verified: isVerified(verified, row.batch_id || batchId),
    insurer: row.insurer,
    plan_name: row.plan_name,
    uin_number: row.uin_number || 'NOT_FOUND',
    rider_name: row.rider_name,
    pricing_type: labelOf(row.pricing_type),
    rate_value: labelOf(row.rate_value),
    eligibility_notes: row.eligibility_notes || null,
    source_url: row.source_url || null,
    variant: 0
  };
}

// Batch 1 rules were first imported with full names; keep those keys so a re-import updates them.
function canonicalRule(row) {
  const ins = Catalog.insurerOf(row.insurer);
  let plan = row.plan_name;
  if (row.batch_id === 'batch-1') {
    plan = { 'Star Comprehensive': 'Star Comprehensive Insurance Policy', 'Family Health Optima': 'Family Health Optima Insurance Plan',
      'All three plans': 'Star Comprehensive / Family Health Optima / Super Star' }[plan] || plan;
  }
  return { ...row, insurer: ins ? ins.full : row.insurer, plan_name: plan };
}

function mapRule(row, batchId, verified) {
  const r = canonicalRule({ ...row, batch_id: row.batch_id || batchId });
  return {
    batch_id: r.batch_id,
    is_verified: isVerified(verified, r.batch_id),
    insurer: r.insurer,
    plan_name: r.plan_name,
    rule_type: r.rule_type,
    rule_text: labelOf(r.rule_text != null ? r.rule_text : r.rule),
    source_url: r.source_url || null
  };
}

// Batch 2 stores one nested object per insurer. Flatten it into rule rows.
function flattenRules(entry) {
  if (entry.rule_type) return [entry];
  const skip = new Set(['batch_id', 'insurer_key', 'insurer', 'generated_from_official_sources_only', 'as_of', 'source_urls', 'plans', 'plan_name', 'uin_number']);
  const text = (v) => (typeof v === 'string' ? v : JSON.stringify(v));
  const first = (o) => [].concat(o.source_urls || o.source_url || [])[0] || null;
  const out = [];
  const add = (o, plan, src) => Object.keys(o).forEach((k) => {
    if (!skip.has(k) && !blank(o[k])) out.push({ batch_id: entry.batch_id, insurer: entry.insurer, plan_name: plan, rule_type: k, rule_text: text(o[k]), source_url: src });
  });
  const plans = [].concat(entry.plans || []);
  add(entry, 'All plans', first(entry) || (plans[0] && first(plans[0])) || null);
  plans.forEach((p) => add(p, p.plan_name, first(p)));
  return out;
}

function resolveBatchDir() {
  const given = arg('--batch-dir', '');
  if (given) return path.resolve(ROOT, given);
  const base = path.join(ROOT, 'data', 'health-rates');
  const batch = arg('--batch', fs.existsSync(path.join(base, 'final-bundle')) ? 'final-bundle' : 'batch-1');
  return path.join(base, batch);
}

function pickTableFile(dir, base, format = 'csv') {
  const order = format === 'json' ? ['.json', '.csv'] : ['.csv', '.json'];
  return order.map((ext) => path.join(dir, base + ext)).find((f) => fs.existsSync(f)) || null;
}

const syncHint = ' If this folder is in OneDrive, choose "Always keep on this device" and wait for sync to finish.';
function fileError(file, msg) {
  return new RateFileError(path.basename(file) + ': ' + msg + '.' + syncHint);
}

// Confirms the file exists, is non-empty, and both ends can be read.
function checkReadable(file) {
  let fd;
  try {
    const st = fs.statSync(file);
    if (!st.isFile()) throw fileError(file, 'not a file');
    if (st.size === 0) throw fileError(file, 'file is empty');
    fd = fs.openSync(file, 'r');
    const n = Math.min(4096, st.size);
    for (const pos of [0, st.size - n]) {
      const buf = Buffer.alloc(n);
      const got = fs.readSync(fd, buf, 0, n, pos);
      if (got !== n) throw fileError(file, 'could only read part of the file');
      if (buf.includes(0)) throw fileError(file, 'file contains blank (unsynced) data');
    }
    return st.size;
  } catch (e) {
    if (e instanceof RateFileError) throw e;
    throw fileError(file, 'cannot read file (' + (e.code || e.message) + ')');
  } finally {
    if (fd !== undefined) fs.closeSync(fd);
  }
}

async function* chunks(file) {
  try {
    for await (const c of fs.createReadStream(file, { encoding: 'utf8', highWaterMark: 64 * 1024 })) yield c;
  } catch (e) {
    throw fileError(file, 'read failed (' + (e.code || e.message) + ')');
  }
}

async function* iterateCsv(filePath) {
  let header = null, row = [], cell = '', quoted = false, pendingQuote = false, line = 0;
  const endRow = () => {
    row.push(cell.endsWith('\r') ? cell.slice(0, -1) : cell);
    cell = '';
    const cells = row;
    row = [];
    line += 1;
    if (!header) { header = cells.map((h) => h.replace(/^\uFEFF/, '').trim()); return null; }
    if (cells.length === 1 && !cells[0].trim()) return null;
    if (cells.length !== header.length) throw fileError(filePath, 'row ' + line + ' has ' + cells.length + ' columns, expected ' + header.length);
    const obj = {};
    header.forEach((h, i) => { obj[h] = cells[i]; });
    return obj;
  };
  for await (const chunk of chunks(filePath)) {
    let start = 0;
    for (let i = 0; i < chunk.length; i += 1) {
      const ch = chunk.charCodeAt(i);
      if (pendingQuote) {
        pendingQuote = false;
        if (ch === 34) { cell += '"'; start = i + 1; continue; }
        quoted = false;
      }
      if (quoted) {
        if (ch === 34) { cell += chunk.slice(start, i); start = i + 1; pendingQuote = true; }
      } else if (ch === 34) { cell += chunk.slice(start, i); start = i + 1; quoted = true; }
      else if (ch === 44) { row.push(cell + chunk.slice(start, i)); cell = ''; start = i + 1; }
      else if (ch === 10) {
        cell += chunk.slice(start, i); start = i + 1;
        const obj = endRow();
        if (obj) yield obj;
      }
    }
    cell += chunk.slice(start);
  }
  if (quoted && !pendingQuote) throw fileError(filePath, 'file ends inside a quoted value');
  if (cell.length || row.length) { const obj = endRow(); if (obj) yield obj; }
}

async function* iterateJsonArray(filePath) {
  let started = false, ended = false, inStr = false, esc = false, depth = 0, obj = '';
  for await (const chunk of chunks(filePath)) {
    let start = 0;
    for (let i = 0; i < chunk.length; i += 1) {
      const ch = chunk[i];
      if (!started) {
        if (ch === '[') started = true;
        else if (!/[\s\uFEFF]/.test(ch)) throw fileError(filePath, 'expected a JSON array');
        continue;
      }
      if (depth === 0) {
        if (ch === '{' && !ended) { depth = 1; obj = ''; start = i; }
        else if (ch === ']') ended = true;
        else if (!/[\s,]/.test(ch)) throw fileError(filePath, 'unexpected content in JSON array');
        continue;
      }
      if (inStr) {
        if (esc) esc = false;
        else if (ch === '\\') esc = true;
        else if (ch === '"') inStr = false;
      } else if (ch === '"') inStr = true;
      else if (ch === '{') depth += 1;
      else if (ch === '}' && --depth === 0) {
        obj += chunk.slice(start, i + 1);
        let parsed;
        try { parsed = JSON.parse(obj); } catch (e) { throw fileError(filePath, 'invalid JSON record'); }
        obj = '';
        yield parsed;
      }
    }
    if (depth > 0) obj += chunk.slice(start);
  }
  if (!ended || depth > 0) throw fileError(filePath, 'JSON file is incomplete');
}

async function* iterateTable(filePath) {
  if (!filePath) return;
  checkReadable(filePath);
  yield* (filePath.endsWith('.csv') ? iterateCsv(filePath) : iterateJsonArray(filePath));
}

function readSmall(file) {
  if (checkReadable(file) > MAX_SMALL_FILE) throw new RateFileError(path.basename(file) + ' is too large to read whole.');
  return fs.readFileSync(file, 'utf8');
}

function loadRules(dir, batchId) {
  const jsonFile = path.join(dir, 'health_rate_rules.json');
  if (fs.existsSync(jsonFile)) {
    let data;
    try { data = JSON.parse(readSmall(jsonFile)); } catch (e) {
      if (e instanceof RateFileError) throw e;
      throw fileError(jsonFile, 'invalid or incomplete JSON');
    }
    const list = Array.isArray(data) ? data : (data.rules || []);
    return { entries: list.length, rules: list.flatMap(flattenRules) };
  }
  const mdFile = path.join(dir, 'health_rate_rules.md');
  if (!fs.existsSync(mdFile)) return { entries: 0, rules: [] };
  const text = readSmall(mdFile);
  const rules = parseRulesMd(text, batchId);
  // The README counts each nested batch-2 insurer block as one entry.
  const entries = rules.filter((r) => r.batch_id !== 'batch-2').length + (text.match(/^## [a-z]+(-[a-z]+)*\s*$/gm) || []).length;
  return { entries, rules };
}

function parseRulesMd(text, batchId) {
  const rules = [];
  let batch = batchId, insurer = '', cur = null, plan = 'All plans', free = null;
  const flush = () => { if (cur && cur.rule_text) rules.push(cur); cur = null; };
  for (const raw of text.split(/\r?\n/)) {
    const line = raw.trim();
    let m;
    if ((m = line.match(/^## (batch-\d+)$/))) { flush(); batch = m[1]; continue; }
    if (batch === 'batch-2') {
      // Free-form sections: "Label: text" paragraphs under a plan heading.
      if ((m = line.match(/^## ([a-z]+(?:-[a-z]+)*)$/))) { const ins = Catalog.insurerOf(m[1].replace(/-/g, ' ')); insurer = ins ? ins.full : m[1]; plan = 'All plans'; free = null; continue; }
      if ((m = line.match(/^## (.+)$/))) { plan = m[1].replace(/\s*\(.*$/, '').trim(); free = null; continue; }
      if (!line || line === '---' || line.startsWith('# ') || !insurer) continue;
      if ((m = line.match(/^([A-Z][^:]{1,60}):\s*(.*)$/))) {
        free = { batch_id: batch, insurer, plan_name: plan, rule_type: m[1].toLowerCase().replace(/[^a-z0-9]+/g, '_').replace(/^_|_$/g, ''), rule_text: m[2], source_url: null };
        rules.push(free);
      } else if (free) free.rule_text = (free.rule_text + '\n' + line).trim();
      continue;
    }
    if ((m = line.match(/^## (.+?)\s+[—-]\s+([a-z_]+)$/))) {
      flush();
      cur = { batch_id: batch, insurer, plan_name: m[1].replace(/\s*\((?:[A-Z]{3}HLIP\w+|NOT_FOUND)\)$/, ''), rule_type: m[2], rule_text: '', source_url: null };
      continue;
    }
    if (/^#{1,2} /.test(line) || line === '---') {
      flush();
      const h = line.replace(/^#+ /, '');
      const ins = Catalog.insurerOf(h) || Catalog.insurerOf(h.replace(/-/g, ' '));
      if (ins) insurer = ins.full;
      continue;
    }
    if ((m = line.match(/^- \*\*(.+?) — ([^*]+)\*\*: (.+)$/))) {
      flush();
      cur = { batch_id: batch, insurer, plan_name: m[1].trim(), rule_type: m[2].trim(), rule_text: m[3].trim(), source_url: null };
      continue;
    }
    if (!cur || !line) continue;
    if ((m = line.match(/^\**Source(?:s|\s*URL)?\**:?\**:?\s*(https?:\S+)/i))) { cur.source_url = m[1]; continue; }
    if (!cur.rule_text) cur.rule_text = line;
  }
  flush();
  return rules.filter((r) => r.rule_text);
}

// Two rules with the same key would make a chunked upsert fail, so merge their text.
function mergeRules(rules) {
  const map = new Map();
  for (const r of rules) {
    const k = RULE_KEY.map((c) => r[c]).join('\u0001');
    const cur = map.get(k);
    if (!cur) map.set(k, r);
    else if (!cur.rule_text.includes(r.rule_text)) cur.rule_text += '\n' + r.rule_text;
  }
  return [...map.values()];
}

// Expected counts and caveats from the bundle README.
function parseReadme(dir) {
  const file = path.join(dir, 'README.md');
  const out = { perInsurer: [], caveats: [], gaps: '', unextracted: [] };
  if (!fs.existsSync(file)) return out;
  const text = readSmall(file);
  const num = (re) => { const m = text.match(re); return m ? Number(m[1].replace(/,/g, '')) : null; };
  out.premium_rows = num(/health_premium_rates\.csv \/ \.json \| ([\d,]+)/);
  out.rider_rows = num(/health_rider_rates\.csv \/ \.json \| ([\d,]+)/);
  out.rule_entries = num(/health_rate_rules\.md \/ \.json \| ([\d,]+)/);
  out.base_not_found = num(/Base `NOT_FOUND`: \*\*([\d,]+)/);
  out.rider_not_found = num(/rider `NOT_FOUND`: \*\*([\d,]+)/);
  out.unlimited_si = num(/`UNLIMITED` SI: \*\*([\d,]+)/);
  for (const m of text.matchAll(/^\| (batch-\d+) \| (.+?) \| ([\d,]+) \| ([\d,]+) \|/gm)) {
    out.perInsurer.push({ batch_id: m[1], insurer: m[2], premium_rows: Number(m[3].replace(/,/g, '')), rider_rows: Number(m[4].replace(/,/g, '')) });
  }
  const section = (title) => ((text.split(new RegExp('^## ' + title + '.*$', 'm'))[1] || '').split(/^## /m)[0]).trim();
  out.caveats = section('Quoting caveats').split(/\r?\n/).filter((l) => l.startsWith('- ')).map((l) => l.slice(2).replace(/`/g, ''));
  out.no_charts = ((text.match(/No published base rate charts at all:\*\* (.+)/) || [])[1] || '').trim();
  out.gaps = ((text.match(/Other unpublished gaps: (.+)/) || [])[1] || '').trim();
  const un = section('Not yet extracted');
  out.unextracted = un ? un.replace(/\.$/, '').split(/,\s*/) : [];
  return out;
}

function expectedCounts(dir) {
  const r = parseReadme(dir);
  if (r.premium_rows) return r;
  const manifest = path.join(ROOT, 'data', 'health-rates', 'batch-manifest.json');
  if (fs.existsSync(manifest)) {
    const hit = (JSON.parse(fs.readFileSync(manifest, 'utf8')).batches || []).find((b) => b.batch_id === path.basename(dir));
    if (hit) Object.assign(r, { premium_rows: hit.premium_rows, rider_rows: hit.rider_rows, rule_entries: hit.rule_rows });
  }
  return r;
}

// Rows that share a natural key but differ in value get variant 1, 2, ... in file order.
function variantCounter(cols) {
  const seen = new Map();
  let extra = 0;
  return {
    assign(row) {
      const k = crypto.createHash('md5').update(cols.slice(0, -1).map((c) => row[c]).join('\u0001')).digest('base64');
      const n = seen.get(k) || 0;
      seen.set(k, n + 1);
      if (n) extra += 1;
      row.variant = n;
      return row;
    },
    get extra() { return extra; }
  };
}

function requireCols(file, row, cols) {
  const missing = cols.filter((c) => !(c in row));
  if (missing.length) throw new RateFileError(path.basename(file) + ': missing columns ' + missing.join(', '));
  if (blank(row.insurer) || blank(row.plan_name)) throw fileError(file, 'row without insurer or plan name');
}

function createScan() {
  return { premium: 0, riders: 0, unlimited: 0, unlimitedAlias: 0, notFoundPremium: 0, notFoundRider: 0, perInsurer: new Map(), plans: new Map(), conflicts: 0, riderVariants: 0 };
}
function insurerStat(scan, row) {
  const k = row.batch_id + '|' + row.insurer;
  if (!scan.perInsurer.has(k)) scan.perInsurer.set(k, { batch_id: row.batch_id, insurer: row.insurer, premium_rows: 0, rider_rows: 0 });
  return scan.perInsurer.get(k);
}
function addPlanRow(scan, r) {
  const k = [r.batch_id, r.insurer, r.plan_name].join('|');
  let p = scan.plans.get(k);
  if (!p) scan.plans.set(k, p = { batch_id: r.batch_id, insurer: r.insurer, plan_name: r.plan_name, uin_number: r.uin_number, source_url: r.source_url,
    document_version: r.document_version, row_count: 0, priced: 0, zones: new Set(), si: new Set(), comps: new Set(), bands: new Set() });
  p.row_count += 1;
  if (r.base_premium_inr != null) p.priced += 1;
  p.zones.add(r.zone); p.si.add(r.sum_insured_label); p.comps.add(r.family_composition); p.bands.add(r.eldest_age_band);
}
function catalogRows(scan) {
  return [...scan.plans.values()].map((p) => {
    const cfg = Catalog.planConfig(p.insurer, p.plan_name);
    const placeholder = p.priced === 0;
    const zones = [...p.zones];
    const caveats = cfg ? cfg.caveats.slice() : ['No estimator mapping for this plan.'];
    if (cfg && cfg.quoteNote) caveats.push(cfg.quoteNote);
    return {
      batch_id: p.batch_id, insurer: p.insurer, plan_name: p.plan_name, uin_number: p.uin_number, source_url: p.source_url,
      document_version: p.document_version, row_count: p.row_count, is_placeholder: placeholder,
      zones, sum_insured: [...p.si], compositions: [...p.comps], age_bands: [...p.bands],
      gst_basis: cfg ? { excl: 'excluding', incl: 'including', unknown: 'NOT_FOUND' }[cfg.gst] : 'NOT_FOUND',
      pricing_mode: placeholder ? 'quote' : cfg ? cfg.mode : 'chart',
      plan_kind: cfg ? cfg.kind : 'base',
      kerala_zones: cfg ? Catalog.keralaZones(cfg).map((z) => (z === Catalog.ALL ? 'Single chart' : z)) : [],
      caveats
    };
  });
}

async function scanBundle(dir, { format = 'csv', verified = false, onRow } = {}) {
  const batchId = path.basename(dir);
  const premiumFile = pickTableFile(dir, 'health_premium_rates', format);
  const riderFile = pickTableFile(dir, 'health_rider_rates', format);
  if (!premiumFile) throw new RateFileError(batchId + ' has no health_premium_rates.csv/json');
  const scan = createScan();
  const pv = variantCounter(PREMIUM_KEY);
  for await (const raw of iterateTable(premiumFile)) {
    requireCols(premiumFile, raw, PREMIUM_COLS);
    const r = pv.assign(mapPremium(raw, batchId, verified));
    if (r.base_premium_label !== 'NOT_FOUND' && r.base_premium_inr == null) throw fileError(premiumFile, 'unreadable premium "' + r.base_premium_label + '"');
    scan.premium += 1;
    if (r.sum_insured_label === 'UNLIMITED') {
      scan.unlimited += 1;
      // The README total counts only the exact upper-case spelling.
      if (String(raw.sum_insured_label != null ? raw.sum_insured_label : raw.sum_insured) !== 'UNLIMITED') scan.unlimitedAlias += 1;
    }
    if (r.base_premium_label === 'NOT_FOUND') scan.notFoundPremium += 1;
    insurerStat(scan, r).premium_rows += 1;
    addPlanRow(scan, r);
    if (onRow) onRow(r);
  }
  scan.conflicts = pv.extra;
  const rv = variantCounter(RIDER_KEY);
  scan.riderList = [];
  for await (const raw of iterateTable(riderFile)) {
    requireCols(riderFile, raw, RIDER_COLS);
    const r = rv.assign(mapRider(raw, batchId, verified));
    scan.riders += 1;
    if (r.rate_value === 'NOT_FOUND') scan.notFoundRider += 1;
    insurerStat(scan, r).rider_rows += 1;
    scan.riderList.push(r);
  }
  scan.riderVariants = rv.extra;
  const loaded = loadRules(dir, batchId);
  scan.ruleEntries = loaded.entries;
  scan.rules = mergeRules(loaded.rules.map((r) => mapRule(r, batchId, verified)));
  scan.expected = expectedCounts(dir);
  scan.premiumFile = premiumFile;
  scan.batchId = batchId;

  const e = scan.expected, errs = [];
  const cmp = (what, want, got) => { if (want != null && want !== got) errs.push(what + ': expected ' + want + ', found ' + got); };
  if (!scan.premium) errs.push('no premium rows found');
  cmp('premium rows', e.premium_rows, scan.premium);
  cmp('rider rows', e.rider_rows, scan.riders);
  cmp('rule entries', e.rule_entries, scan.ruleEntries);
  cmp('NOT_FOUND premiums', e.base_not_found, scan.notFoundPremium);
  cmp('NOT_FOUND riders', e.rider_not_found, scan.notFoundRider);
  if (e.unlimited_si !== scan.unlimited) cmp('UNLIMITED sum insured', e.unlimited_si, scan.unlimited - scan.unlimitedAlias);
  for (const x of e.perInsurer) {
    const got = scan.perInsurer.get(x.batch_id + '|' + x.insurer) || { premium_rows: 0, rider_rows: 0 };
    cmp(x.insurer + ' premium rows', x.premium_rows, got.premium_rows);
    cmp(x.insurer + ' rider rows', x.rider_rows, got.rider_rows);
  }
  if (errs.length) throw new RateFileError('Validation failed for ' + batchId + '. Nothing was uploaded.\n  ' + errs.slice(0, 10).join('\n  ') + '\n' + syncHint.trim());
  return scan;
}

function batchRows(scan, verified) {
  const e = scan.expected;
  const ids = [...new Set([...scan.perInsurer.values(), ...scan.rules].map((x) => x.batch_id))].sort();
  return ids.map((id) => {
    const list = [...scan.perInsurer.values()].filter((x) => x.batch_id === id);
    return {
      batch_id: id, source_path: 'data/health-rates/' + scan.batchId, imported_at: new Date().toISOString(), is_verified: isVerified(verified, id),
      notes: 'Imported by scripts/import-health-batch.mjs from ' + scan.batchId,
      meta: {
        bundle: scan.batchId, insurers: list,
        bundle_totals: { premium_rows: scan.premium, rider_rows: scan.riders, rule_entries: scan.ruleEntries, base_not_found: scan.notFoundPremium, rider_not_found: scan.notFoundRider, unlimited_si: scan.unlimited, unlimited_si_readme: e.unlimited_si ?? null },
        no_base_charts: e.no_charts || '', unpublished_gaps: e.gaps || '', unextracted_insurers: e.unextracted || [], caveats: e.caveats || []
      }
    };
  });
}

function loadEnv() {
  const file = path.join(ROOT, '.env');
  if (!fs.existsSync(file)) return;
  for (const line of fs.readFileSync(file, 'utf8').split(/\r?\n/)) {
    const m = line.match(/^\s*([A-Z_]+)\s*=\s*(.*?)\s*$/);
    if (m && !process.env[m[1]]) process.env[m[1]] = m[2].replace(/^["']|["']$/g, '');
  }
}

async function rest(db, pathname, { method = 'GET', body, prefer, raw } = {}) {
  const headers = { apikey: db.key, 'Content-Type': 'application/json', Prefer: prefer || 'return=minimal' };
  if (!db.key.startsWith('sb_')) headers.Authorization = 'Bearer ' + db.key;
  for (let attempt = 0; ; attempt += 1) {
    let res, text;
    try {
      res = await fetch(db.url.replace(/\/$/, '') + pathname, { method, headers, body: body ? JSON.stringify(body) : undefined });
      text = await res.text();
    } catch (e) {
      if (attempt >= 4) throw new Error(method + ' ' + pathname + ' failed: ' + e.message);
    }
    if (res && res.ok) return raw ? res : text ? JSON.parse(text) : null;
    if (res && !((res.status === 429 || res.status >= 500) && attempt < 4)) throw new Error(method + ' ' + pathname.split('?')[0] + ' ' + res.status + ' ' + text.slice(0, 300));
    await new Promise((r) => setTimeout(r, 500 * 2 ** attempt));
  }
}

async function upsert(db, table, rows, key) {
  for (let i = 0; i < rows.length; i += CHUNK) {
    await rest(db, '/rest/v1/' + table + '?on_conflict=' + key.join(','), {
      method: 'POST', prefer: 'resolution=merge-duplicates,return=minimal', body: rows.slice(i, i + CHUNK)
    });
  }
}

async function countRows(db, table, filter) {
  const q = Object.entries(filter).map(([k, v]) => k + '=eq.' + encodeURIComponent(v)).join('&');
  const res = await rest(db, '/rest/v1/' + table + '?select=id&limit=1&' + q, { method: 'HEAD', prefer: 'count=exact', raw: true });
  return Number((res.headers.get('content-range') || '').split('/')[1]);
}

async function main() {
  loadEnv();
  const dir = resolveBatchDir();
  if (!fs.existsSync(dir)) throw new Error('Missing batch dir: ' + dir);
  const dry = hasFlag('--dry-run');
  // Batch 1 keeps the verified flag it was first imported with.
  const verified = (id) => hasFlag('--verified') || (!hasFlag('--unverified') && id === 'batch-1');
  const db = { url: process.env.SUPABASE_URL || 'https://texrnecxxuiidwybjtng.supabase.co', key: process.env.SUPABASE_SERVICE_ROLE_KEY };
  if (!dry && !db.key) throw new Error('Set SUPABASE_SERVICE_ROLE_KEY in .env or the environment (or pass --dry-run). Never put the secret key in the browser.');

  console.log('Validating ' + path.relative(ROOT, dir) + ' ...');
  let scan;
  try { scan = await scanBundle(dir, { format: arg('--format', 'csv'), verified }); } catch (e) {
    // Fall back to the JSON twin when the CSV is damaged.
    if (!(e instanceof RateFileError) || hasFlag('--format') || !fs.existsSync(path.join(dir, 'health_premium_rates.json'))) throw e;
    console.warn(e.message + '\nRetrying with the JSON files ...');
    scan = await scanBundle(dir, { format: 'json', verified });
  }
  const catalog = catalogRows(scan);
  const perInsurer = [...scan.perInsurer.values()];

  if (!dry) {
    try { await rest(db, '/rest/v1/health_plan_catalog?select=plan_name&limit=1'); await rest(db, '/rest/v1/health_premium_rates?select=variant&limit=1'); } catch (e) {
      throw new Error('Run health_rates_v2.sql in the Supabase SQL editor first. (' + e.message + ')');
    }
    await upsert(db, 'health_rate_batches', batchRows(scan, verified), ['batch_id']);
    const pv = variantCounter(PREMIUM_KEY);
    let chunk = [], n = 0;
    for await (const raw of iterateTable(scan.premiumFile)) {
      chunk.push(pv.assign(mapPremium(raw, scan.batchId, verified)));
      if (chunk.length >= CHUNK) {
        await upsert(db, 'health_premium_rates', chunk, PREMIUM_KEY);
        n += chunk.length; chunk = [];
        if (n % 10000 === 0) console.log('  health_premium_rates ' + n + ' / ' + scan.premium);
      }
    }
    await upsert(db, 'health_premium_rates', chunk, PREMIUM_KEY);
    await upsert(db, 'health_rider_rates', scan.riderList, RIDER_KEY);
    await upsert(db, 'health_rate_rules', scan.rules, RULE_KEY);
    for (const x of perInsurer) {
      x.supabase_premium_rows = await countRows(db, 'health_premium_rates', { batch_id: x.batch_id, insurer: x.insurer });
      x.supabase_rider_rows = await countRows(db, 'health_rider_rates', { batch_id: x.batch_id, insurer: x.insurer });
      if (x.supabase_premium_rows < x.premium_rows || x.supabase_rider_rows < x.rider_rows) throw new Error('Row count mismatch in Supabase for ' + x.insurer + '. Re-run the import.');
    }
    // The catalog goes last, so the estimator only sees fully imported batches.
    await upsert(db, 'health_plan_catalog', catalog, ['batch_id', 'insurer', 'plan_name']);
  }

  console.table(perInsurer.map((x) => ({ ...x, insurer: (Catalog.insurerOf(x.insurer) || { name: x.insurer }).name })));
  console.log(JSON.stringify({
    ok: true, dry_run: dry, source: scan.batchId, premium_rows: scan.premium, rider_rows: scan.riders,
    rule_entries: scan.ruleEntries, rule_rows: scan.rules.length, plans: catalog.length,
    unlimited_si: scan.unlimited, unlimited_normalized_from_mixed_case: scan.unlimitedAlias, not_found_premiums: scan.notFoundPremium, not_found_riders: scan.notFoundRider,
    conflicting_premium_rows: scan.conflicts, extra_rider_variants: scan.riderVariants,
    unmapped_plans: catalog.filter((c) => !Catalog.planConfig(c.insurer, c.plan_name)).map((c) => c.insurer + ' / ' + c.plan_name)
  }, null, 2));
}

const isDirect = process.argv[1] && path.resolve(fileURLToPath(import.meta.url)).toLowerCase() === path.resolve(process.argv[1]).toLowerCase();
if (isDirect) main().catch((err) => { console.error(err.message || err); process.exit(1); });

export { iterateCsv, iterateJsonArray, iterateTable, mapPremium, mapRider, mapRule, pickTableFile, checkReadable, scanBundle, catalogRows, batchRows, parseRulesMd, loadRules, RateFileError };
