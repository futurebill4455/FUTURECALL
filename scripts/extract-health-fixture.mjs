#!/usr/bin/env node
// Disk-only helper: stream Batch 1 CSV and write a tiny UI/test fixture.
import fs from 'fs';
import path from 'path';
import { fileURLToPath } from 'url';
import { iterateTable, pickTableFile } from './import-health-batch.mjs';

const ROOT = path.resolve(path.dirname(fileURLToPath(import.meta.url)), '..');
const dir = path.join(ROOT, 'data', 'health-rates', 'batch-1');
const out = path.join(ROOT, 'js', 'health-sample-fixture.json');

function wantPremium(row) {
  const plan = String(row.plan_name || '');
  const zone = String(row.zone || '');
  const si = String(row.sum_insured || row.sum_insured_label || '');
  const band = String(row.eldest_age_band || '');
  const comp = String(row.family_composition || '');
  const policy = String(row.policy_type || '');
  if (plan.includes('Activ Health Platinum')) return true;
  if (si === 'UNLIMITED' && plan === 'Super Star' && zone === 'Zone B' && (band === '35' || band === '38' || band === '0-15')) return true;
  if (plan.includes('Star Comprehensive') && policy === 'Individual' && zone === 'Zone B' && si === '500000' && band === '3m-35' && comp === '1A') return true;
  if (plan.includes('Star Comprehensive') && policy === 'Family Floater' && zone === 'Zone D' && si === '1000000' && band === '36-45' && comp === '2A+1C') return true;
  if (plan.includes('Family Health Optima') && si === '500000' && comp === '2A+1C' && (zone === 'Zone C' || zone === 'Zone D') && (band === '16 days - 35' || band === '36 - 45')) return true;
  if (plan === 'Super Star' && zone === 'Zone B' && si === '500000' && (
    (comp === '2A (per adult)' && (band === '35' || band === '38')) ||
    (comp === 'Per child (floater)' && band === '0-15') ||
    (policy === 'Individual' && band === '35')
  )) return true;
  if (plan.startsWith('ReAssure 2.0 Gold+') && zone === 'Zone 2' && (
    (policy === 'Individual' && si === '500000' && band === '31-35' && comp === '1A') ||
    (comp === '2A+1C' && si === '1000000' && band === '36-40')
  )) return true;
  if (plan === 'Aspire Gold+' && zone === 'Zone 4' && policy === 'Individual' && si === '500000' && band === '31-35') return true;
  if (plan === 'Activ One NXT' && zone === 'Zone 3' && (
    (policy === 'Individual' && si === '500000' && band === '26 - 35') ||
    (comp === '2A+1C' && si === '1000000' && band === '36 - 40')
  )) return true;
  if (plan === 'Activ One MAX' && zone === 'Zone 3' && (
    (policy === 'Individual' && si === '500000' && band === '26 - 35') ||
    (comp === '2A+2C' && si === '1000000' && band === '36 - 40') ||
    (comp === '2A+1C' && si === '1000000' && band === '36 - 40')
  )) return true;
  return false;
}

const premiums = [];
for await (const row of iterateTable(pickTableFile(dir, 'health_premium_rates'))) {
  if (wantPremium(row)) premiums.push(row);
}

const riders = [];
const riderFile = pickTableFile(dir, 'health_rider_rates');
if (riderFile) {
  for await (const row of iterateTable(riderFile)) {
    const plan = String(row.plan_name || '');
    if (/Star Comprehensive|Aspire|Activ One|ReAssure/.test(plan) && riders.length < 12) riders.push(row);
  }
}

const fixture = {
  source: 'fixture',
  note: 'Tiny local UI/test sample. Full Batch 1 charts live in Supabase after streaming import.',
  premiums,
  riders
};
fs.writeFileSync(out, JSON.stringify(fixture, null, 2));
console.log(JSON.stringify({ ok: true, premium_rows: premiums.length, rider_rows: riders.length, bytes: fs.statSync(out).size }));
