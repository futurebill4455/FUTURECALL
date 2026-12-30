// Plan configuration for the consolidated health bundle (Batches 1-6).
// Sources: data/health-rates/final-bundle/README.md, health_rate_rules, health_rider_rates.
// Feature prefixes: g = included benefit, p = optional, w = caution, m = not stated.
(function (root, factory) {
  if (typeof module === 'object' && module.exports) module.exports = factory();
  else root.HealthCatalog = factory();
})(typeof self !== 'undefined' ? self : this, function () {
  const INSURERS = [
    { id: 'star', name: 'Star Health', full: 'Star Health and Allied Insurance Company Limited', test: /star health/i, batch: 'batch-1' },
    { id: 'niva', name: 'Niva Bupa', full: 'Niva Bupa Health Insurance Company Limited', test: /niva|bupa/i, batch: 'batch-1' },
    { id: 'abhi', name: 'Aditya Birla', full: 'Aditya Birla Health Insurance Co. Limited', test: /aditya|birla/i, batch: 'batch-1' },
    { id: 'care', name: 'Care Health', full: 'Care Health Insurance Limited', test: /^care health/i, batch: 'batch-2', mark: 'care', bg: '#FDD835', fg: '#0B4F9C' },
    { id: 'manipal', name: 'ManipalCigna', full: 'ManipalCigna Health Insurance', test: /manipal|cigna/i, batch: 'batch-2', mark: 'MC', bg: '#00A651', fg: '#fff' },
    { id: 'hdfc', name: 'HDFC ERGO', full: 'HDFC ERGO General Insurance Company Limited', test: /hdfc/i, batch: 'batch-2', mark: 'HE', bg: '#E31E24', fg: '#fff' },
    { id: 'icici', name: 'ICICI Lombard', full: 'ICICI Lombard', test: /icici/i, batch: 'batch-2', mark: 'IL', bg: '#F58220', fg: '#fff' },
    { id: 'bajaj', name: 'Bajaj Allianz', full: 'Bajaj Allianz General Insurance Company Limited', test: /bajaj/i, batch: 'batch-3', mark: 'BA', bg: '#005DAC', fg: '#fff' },
    { id: 'tata', name: 'Tata AIG', full: 'Tata AIG General Insurance Company Limited', test: /tata aig/i, batch: 'batch-3', mark: 'TA', bg: '#1F3C88', fg: '#fff' },
    { id: 'sbi', name: 'SBI General', full: 'SBI General Insurance Company Limited', test: /^sbi/i, batch: 'batch-4', mark: 'SBI', bg: '#5B2C83', fg: '#fff' },
    { id: 'indusind', name: 'IndusInd (Reliance)', full: 'Reliance General Insurance Company Limited (now IndusInd General Insurance Company Limited)', test: /reliance|indusind/i, batch: 'batch-4', mark: 'II', bg: '#8B1E2D', fg: '#fff' },
    { id: 'digit', name: 'Go Digit', full: 'Go Digit General Insurance Limited', test: /digit/i, batch: 'batch-5', mark: 'digit', bg: '#FFBB00', fg: '#111' },
    { id: 'acko', name: 'ACKO', full: 'ACKO General Insurance Limited', test: /acko/i, batch: 'batch-5', mark: 'acko', bg: '#5B2EE0', fg: '#fff' },
    { id: 'newindia', name: 'New India Assurance', full: 'The New India Assurance Company Limited', test: /new india/i, batch: 'batch-6', mark: 'NIA', bg: '#0B4EA2', fg: '#fff' },
    { id: 'national', name: 'National Insurance', full: 'National Insurance Company Limited', test: /^national insurance/i, batch: 'batch-6', mark: 'NIC', bg: '#0F7B3F', fg: '#FFD200' },
    { id: 'oriental', name: 'Oriental Insurance', full: 'The Oriental Insurance Company Limited', test: /oriental/i, batch: 'batch-6', mark: 'OIC', bg: '#E8590C', fg: '#fff' },
    { id: 'united', name: 'United India', full: 'United India Insurance Company Limited', test: /united india/i, batch: 'batch-6', mark: 'UI', bg: '#B5121B', fg: '#fff' }
  ];

  const BUNDLE = {
    id: 'final-bundle',
    batches: ['batch-1', 'batch-2', 'batch-3', 'batch-4', 'batch-5', 'batch-6'],
    premium_rows: 197901, rider_rows: 920, rule_entries: 213,
    base_not_found: 28, rider_not_found: 235, unlimited_si: 888,
    no_base_charts: ['indusind', 'acko'],
    unextracted: ['Galaxy Health', 'Narayana Health', 'Zurich Kotak / Kotak General', 'Chola MS', 'Future Generali', 'IFFCO Tokio', 'Royal Sundaram', 'Universal Sompo']
  };

  const NC = 'm:Consumables cover: not stated';
  const OC = 'p:Consumables cover: optional add-on';
  const NCP = 'm:Co-pay: not stated';
  const NOAGE = 'm:No mandatory age co-pay stated';
  const ASP = 'w:5% co-pay on every claim';
  const ALL = 'ALL'; // single chart for every location
  const byCount = (two, three, more) => (f) => (f.n === 2 ? two : f.n === 3 ? three : more);
  const tataDisc = (f) => (f.n === 2 || !f.c ? 22 : f.c >= 2 ? 32 : 28);
  const uiicDisc = (f) => {
    const mid = f.eldest >= 40 && f.eldest <= 50;
    if (f.a >= 2) return f.p ? 30 : mid ? 30 : 25;
    if (f.p && f.c) return 30;
    return mid ? 20 : 15;
  };
  const UIIC_ZONE = { 'Zone B': ['Ernakulam', 'Kottayam', 'Thiruvananthapuram'], rest: 'Zone C' };
  const STAR4 = ['Ernakulam', 'Thiruvananthapuram', 'Kollam', 'Wayanad'];
  const NIA_C = (si) => (Number(si) >= 500000 ? 'p:Consumables cover: optional rider up to ₹15,000' : 'm:Consumables rider needs ₹5 L cover or more');
  const NIA_R = 'p:Optional rider removes proportionate room-rent deduction';

  // mode: 'chart' (default) whole-policy price by composition and eldest age
  //       'members' sum of per-member rows
  //       'quote' no usable Kerala rate
  // zone: Kerala zone. chartZone + zoneOff: price = chartZone rate less zoneOff %.
  const PLANS = [
    // Batch 1
    { ins: 'star', match: /^Star Comprehensive/, zone: { 'Zone B': STAR4, rest: 'Zone D' }, riders: 'Star Comprehensive Insurance Policy',
      caveats: ['Fresh Customers and Other Customers are separate charts. Do not merge them.', 'Star zone letters are not comparable across Star plans.'],
      f: [NC, 'w:10% co-pay if entry age 61+', 'p:Optional add-on cuts pre-existing wait from 36 to 12 months', 'p:Up to 12.5% off later-year premiums on multi-year terms'] },
    { ins: 'star', match: /^Family Health Optima/, zone: { 'Zone C': STAR4, rest: 'Zone D' }, riders: 'Family Health Optima Insurance Plan', floaterOnly: true, parentRow: 'For each parent/parent-in-law',
      caveats: ['Family Health Optima is a floater plan. Parent / parent-in-law rows are per-member add-ons, not a full policy premium.'],
      f: [NC, 'w:Mandatory 20% co-pay if entry age 61+', 'p:Optional 10% or 20% co-pay for an equal premium discount', 'p:10% off 2nd-year premium on a 2-year term'] },
    { ins: 'star', match: /^Super Star/, zone: { 'Zone B': STAR4, rest: 'Zone C' }, perRole: { adult: '2A (per adult)', child: 'Per child (floater)' },
      caveats: ['Super Star floater premium is the sum of each adult (2A per adult) plus each child component. A per-adult row is not a 2A total.'],
      f: (q) => ['p:Consumables cover: optional add-on (68 items)', 'g:No mandatory co-pay; optional 10–50% available', 'p:Optional room rent choice: single private AC, shared or general',
        q.si === 'UNLIMITED' ? 'p:Up to 16% off later-year premiums on multi-year terms' : 'p:Super Star Bonus available as an optional add-on'] },
    { ins: 'niva', match: /^ReAssure 2\.0/, zone: 'Zone 2', riders: 'ReAssure 2.0', caveats: ['ReAssure 2.0 chart premiums are before First Step and other discounts.'],
      f: [NC, 'p:Optional co-pay available (20–50%)', 'p:Room type can be changed as an option', 'g:Price is before the 7% First Step discount on new 1-year policies'] },
    { ins: 'niva', match: /^Aspire/, zone: 'Zone 4', riders: 'Aspire', caveats: ['Aspire chart premiums already include the First Step new-business discount (4.5% on a 1-year term). Renewal or port premiums will be higher.'],
      f: [NC, 'p:Optional co-pay available (up to 50%)', 'p:Room type can be changed as an option', 'w:Includes 4.5% new-business discount; renewal and porting cost more'] },
    { ins: 'abhi', match: /^Activ One (NXT|MAX)/, zone: 'Zone 3', riders: 'Activ One', gst: (n) => (/MAX/.test(n) ? 'unknown' : 'excl'),
      caveats: (n) => [/MAX/.test(n) ? 'Activ One MAX charts are headed Gross Premium and do not state GST treatment.' : 'Activ One NXT charts are headed excluding GST and come from an older 2023 filing.'],
      f: ['p:Consumables cover: optional add-on on select variants', 'm:No mandatory co-pay stated', 'p:Room category options on select variants', 'p:7.5% off 2-year and 10% off 3-year terms'] },
    { ins: 'abhi', match: /^Activ Health Platinum/, zone: null, mode: 'quote', gst: 'unknown', riders: 'Activ Health Platinum', caveats: ['No official Activ Health Platinum rate chart was published.'],
      f: [NC, 'w:Mandatory co-pay as per policy schedule', 'p:Optional add-on to waive mandatory co-pay', 'p:7.5% off 2-year and 10% off 3-year single-premium terms'] },

    // Batch 2
    { ins: 'care', match: /^Care Supreme/, zone: { 'Zone 5': ['Kollam', 'Aluva'], 'Zone 6': ['Ernakulam', 'Thiruvananthapuram'], rest: 'Zone 7' },
      caveats: ['Care zone cities include adjoining cities, so border locations may fall in another zone.'],
      f: [NC, 'p:No mandatory age co-pay stated; optional 5–50%', 'p:Choose a single private or twin-sharing room to save 10–22.5%', 'p:Cumulative Bonus Super available as an add-on'] },
    { ins: 'care', match: /^Care Advantage/, zone: { 'Zone 6': ['Ernakulam'], 'Zone 7': ['Aluva'], rest: 'Zone 7' },
      caveats: ['Manually transcribed chart; validate before quoting. Zones 1-5 were not extracted.', 'Rates apply to new business. New customers typically get a further 30% LifeTime Health Score discount.'],
      f: [NC, 'p:No mandatory age co-pay stated; optional 5–20%', 'p:Unlimited Automatic Recharge available as an add-on', 'g:Price is before the 30% health-score discount for new customers'] },
    { ins: 'manipal', match: /ProHealth Prime/, zone: { 'Zone 2': ['Wayanad'], rest: 'Zone 3' }, mode: 'quote', quoteNote: 'No published Kerala rates', individualOnly: (n) => /Active/.test(n), riders: 'ManipalCigna ProHealth Prime - Protect/Advantage/Active',
      f: (q) => [NC, /Active/.test(q.plan) ? 'w:Mandatory 10% co-pay at all ages; waiver optional' : 'm:No mandatory age co-pay stated',
        'w:10–20% co-pay for treatment in a higher zone', /Active/.test(q.plan) ? 'p:Critical illness add-on available' : 'g:10–20% family discount, based on eldest age'] },
    { ins: 'manipal', match: /ProHealth Select/, zone: 'Zone 3', riders: 'ManipalCigna ProHealth Select A/B', mode: 'quote', quoteNote: 'No published Kerala rates',
      f: [NC, 'm:No mandatory age co-pay stated', 'w:10–20% co-pay for treatment in a higher zone', 'p:7.5% off 2-year and 10% off 3-year terms'] },
    { ins: 'manipal', match: /Sarvah - Uttam/, zone: { 'Zone 3': ['Wayanad'], rest: 'Zone 4' }, mode: 'quote', quoteNote: 'No published Kerala rates',
      f: [NC, NOAGE, 'g:10% discount for 2+ members on individual cover', 'p:7.5% off 2-year and 10% off 3-year terms'] },
    { ins: 'manipal', match: /Sarvah - Param|Infinix|Lifetime Health/, zone: null, mode: 'quote', quoteNote: 'No published Kerala rates', sparse: true,
      f: (q) => [NC, NCP, /Lifetime/.test(q.plan) ? 'g:15% family discount shown in the insurer illustration' : /Sarvah/.test(q.plan) ? 'g:10% discount for 2+ members on individual cover' : 'm:Floater price depends on each member\'s age'] },
    { ins: 'manipal', match: /Arogya Sanjeevani/, zone: ALL, caveats: ['No zone split in the chart.'],
      f: [NC, 'w:5% co-pay per claim (confirm in policy wording)', 'm:Cover from ₹50,000 to ₹10 L'] },
    { ins: 'manipal', match: /SecureHealth/, zone: ALL, individualOnly: true, kind: 'special', caveats: ['No zone split in the chart.'],
      f: [NC, 'w:20% co-pay on each claim, all ages', 'p:Half-yearly, quarterly and monthly payment options'] },
    { ins: 'hdfc', match: /^my: Optima Secure/, zone: 'Tier 6', mode: 'members', extraOff: 55, maxAdults: 4, parents: true, riders: 'my: Optima Secure',
      caveats: ['Kerala is Tier 6 by exclusion. Chart price is before the Favourable Claims Experience Discount.'],
      f: (q) => [NC, 'g:No co-pay for treatment in a higher tier', 'p:Unlimited Restore add-on listed for this product',
        /Global Plus/.test(q.plan) ? 'g:Price is before a 5.25% first-year discount for new buyers' : 'g:Price is before a 21% first-year discount for new buyers'] },
    { ins: 'hdfc', match: /^Optima Restore/, zone: 'Tier 6', mode: 'members', extraOff: 55, maxMembers: 6,
      caveats: ['Kerala is Tier 6 by exclusion. Chart covers ages up to 65 only.'],
      f: [NC, 'p:Optional 10% or 20% co-pay for an equal discount', 'p:Unlimited Restore available as an optional benefit', 'g:Price is before a 20% first-year discount for new buyers under 60'] },
    { ins: 'hdfc', match: /^my:health Suraksha/, zone: 'Tier 2', mode: 'members', extraOff: 50, riders: 'my:health Suraksha', caveats: ['Kerala is Tier 2 by exclusion.'],
      f: [OC, 'w:20% co-pay for treatment in Tier 1 cities', 'p:Sum Insured Rebound available as an option', 'p:7.5% off 2-year and 10% off 3-year terms'] },
    { ins: 'icici', match: /^Elevate/, zone: 'Zone C', chartZone: 'Zone A', zoneOff: 15, caveats: ['Zone A chart less 15% for Kerala (Zone C). Validate before quoting.'],
      f: [NC, 'g:No zone-based co-pay; optional co-pay available', 'g:Up to 30% wellness discount at renewal', 'p:Up to 15% off later-year premiums on multi-year terms'] },
    { ins: 'icici', match: /^Health AdvantEdge/, zone: 'Zone C', chartZone: 'Zone A', zoneOff: 15, floaterQuote: true, caveats: ['Floater discount tables by age are not in the bundle.'],
      f: [NC, 'p:No mandatory age co-pay stated; optional co-pay available', 'p:Optional deductible available', 'p:10% off 2nd-year and 15% off 3rd-year premium'] },
    { ins: 'icici', match: /Complete Health/, zone: null, mode: 'quote', quoteNote: 'Kerala zone not published',
      f: [NC, 'w:Co-pay applies for treatment in a higher zone', 'p:Optional co-pay as per policy schedule', 'p:Outpatient and maternity add-ons available'] },

    // Batch 3
    { ins: 'bajaj', match: /^Health Guard/, zone: 'Zone B', chartZone: 'Zone A', zoneOff: 20, gst: 'unknown', caveats: ['Zone A chart less 20% for Kerala (Zone B).'],
      f: [NC, 'w:15% co-pay for treatment in Zone A cities', 'p:Optional add-on waives the room rent cap', 'p:Optional 10% or 20% co-pay for a discount'] },
    { ins: 'bajaj', match: /^My Health Care Plan - Plan 5/, zone: 'Zone B', gst: 'unknown',
      f: [NC, 'p:No mandatory age co-pay stated; optional 5–20%', 'g:Up to 12.5% wellness discount at renewal', 'p:Up to 10.5% off on multi-year terms'] },
    { ins: 'bajaj', match: /^My Health Care Plan 6/, zone: 'Zone B', gst: 'unknown',
      caveats: (n) => (/Plan 2$/.test(n) ? ['The source chart has two different prices for some cells; those cells are not quoted.'] : []),
      f: [NC, 'p:No mandatory age co-pay stated; cost-sharing optional', 'p:Health Prime and SMART riders available'] },
    { ins: 'bajaj', match: /^My Health Care Plan EDGE/, zone: 'Zone B', chartZone: 'Zone A', zoneOff: 15, gst: 'unknown', caveats: ['Zone A chart less 15% for Kerala (Zone B).'],
      f: [NC, 'p:No mandatory age co-pay stated; cost-sharing optional', 'g:Price includes the 15% Kerala zone discount', 'p:Health Prime and SMART riders available'] },
    { ins: 'bajaj', match: /^Health Infinity/, zone: ALL, gst: 'unknown', individualOnly: true, collapse: / \(per-day.*$/,
      f: (q) => { const m = q.plan.match(/(\d+)% Cost-share \(per-day room rent (\d+)\)/) || [0, '', 0];
        return [NC, 'w:' + m[1] + '% co-pay only on claims above 100× daily room rent', 'g:Room rent up to ₹' + Number(m[2]).toLocaleString('en-IN') + ' per day', 'p:4% off 2-year and 8% off 3-year terms']; } },
    { ins: 'bajaj', match: /^Extra Care Plus/, zone: null, mode: 'quote', gst: 'unknown', kind: 'topup', sparse: true,
      f: [OC, NCP, 'p:Health Prime and Respect riders available'] },
    { ins: 'tata', match: /MediCare Select/, zone: 'Zone C', gst: 'unknown', mode: 'members', off: tataDisc, riders: 'TATA AIG MediCare Select',
      f: [OC, NOAGE, 'p:Room category can be chosen as an option', 'p:Supercharge Bonus rider available'] },
    { ins: 'tata', match: /MediCare Premier/, zone: 'Zone C', gst: 'unknown', mode: 'members', off: tataDisc,
      f: [NC, NOAGE, 'g:Built-in accidental death benefit up to ₹50 L', 'g:22–32% family floater discount'] },
    { ins: 'tata', match: /MediCare$/, zone: 'Zone C', gst: 'unknown', mode: 'members', off: tataDisc,
      f: [NC, NOAGE, 'p:6% off for choosing a shared room', 'g:Price is before a 20% first-year experience discount'] },
    { ins: 'tata', match: /Elder Care/, zone: 'Zone C', gst: 'unknown', mode: 'members', off: () => 20, maxMembers: 2, noChildren: true,
      f: ['g:Consumables cover: included, with 20% co-pay', 'w:Mandatory 20% co-pay on most claims', 'g:20% floater discount for 2 members', 'p:5% off 2-year and 10% off 3-year terms'] },

    // Batch 4
    { ins: 'sbi', match: /^Arogya Supreme/, zone: 'Zone 2', gst: 'unknown', parents: 'adults', riders: 'Arogya Supreme',
      f: [NC, 'g:No zone co-pay anywhere in India', 'p:Optional 10% or 20% co-pay for a discount', 'g:Floater covers up to 4 adults'] },
    { ins: 'sbi', match: /^Health Alpha/, zone: 'Zone B', chartZone: 'Zone A', zoneOff: 20, mode: 'members', off: byCount(25, 30, 35), riders: 'Health Alpha', caveats: ['Zone A chart less 20% for Kerala (Zone B).'],
      f: [OC, 'w:20% co-pay for treatment in Zone A cities', 'g:25–35% family floater discount', 'p:Up to 14% off on multi-year terms'] },
    { ins: 'sbi', match: /^Super Health/, zone: ALL, parents: 'coded', riders: 'Super Health Insurance', caveats: ['Floater price uses the eldest adult age; parent age is ignored.'],
      f: [NC, 'p:No mandatory age co-pay stated; optional 10% or 20%', 'p:Enhanced Cumulative Bonus Safeguard add-on', 'p:4% off 2-year and 6% off 3-year terms'] },
    { ins: 'sbi', match: /^Arogya Top Up/, zone: ALL, mode: 'members', off: byCount(10, 15, 20), kind: 'topup', riders: 'Arogya Top Up',
      f: (q) => [NC, NCP, 'w:Pays after a deductible of ' + lakh(q.plan), 'g:10–20% family floater discount'] },
    { ins: 'indusind', match: /HealthGain/, zone: 'Zone B', mode: 'quote', gst: 'unknown', riders: 'IndusInd HealthGain Policy',
      f: [OC, 'w:20% co-pay for treatment in Zone A cities', 'p:Room rent limit can be changed as an option', 'p:Guaranteed cumulative bonus add-on'] },
    { ins: 'indusind', match: /Health Infinity/, zone: 'Zone B', mode: 'quote', gst: 'unknown',
      f: [NC, 'w:20% co-pay for treatment in Zone A cities', 'p:Limitless / Unlimited Restore add-on', 'p:10% off 2-year and 3-year terms'] },
    { ins: 'indusind', match: /HealthWise/, zone: 'Zone B', mode: 'quote', gst: 'unknown',
      f: [NC, 'w:25% co-pay for treatment in Zone A states', 'p:Optional 10% or 25% co-pay', 'g:5% no-claim discount per year, up to 20%'] },
    { ins: 'indusind', match: /Arogya Sanjeevani/, zone: null, mode: 'quote', gst: 'unknown',
      f: [NC, ASP, 'g:10% discount for multiple members on individual cover'] },
    { ins: 'indusind', match: /Super Top Up/, zone: null, mode: 'quote', gst: 'unknown', kind: 'topup',
      f: [NC, NCP, 'p:Optional deductible buy-back', 'p:6% off 2-year and 11% off 3-year terms'] },

    // Batch 5
    { ins: 'digit', match: /^Digit Health Insurance Policy/, zone: 'Zone 2', riders: 'Digit Health Insurance Policy', caveats: ['Chart taken from a partner-hosted PDF; validate before quoting.'],
      f: [OC, 'g:No mandatory age or zone co-pay in base plans', 'p:Room rent can be changed as an option', 'p:Infinite Cumulative Bonus add-on'] },
    { ins: 'digit', match: /Health Care Plus/, zone: 'Zone C', mode: 'quote', sparse: true,
      f: [NC, 'w:10–20% co-pay for treatment in a higher zone', 'm:No published base rate chart'] },
    { ins: 'digit', match: /Arogya Sanjeevani/, zone: ALL, mode: 'quote',
      f: [NC, ASP, 'g:10% off for 2 years if you join before 40', 'g:5–10% family discount on individual cover'] },
    { ins: 'acko', match: /ACKO Health III/, zone: 'Zone B', mode: 'quote', gst: 'unknown', kind: (n) => (/Top-up/i.test(n) ? 'topup' : 'base'), riders: 'ACKO Health III',
      f: [OC, 'p:No mandatory age co-pay; optional 5–50%', 'p:Restore Sum Insured add-on', 'p:Cumulative bonus add-on'] },
    { ins: 'acko', match: /Arogya Sanjeevani/, zone: ALL, mode: 'quote', gst: 'unknown',
      f: [NC, ASP, 'm:Cover from ₹1 L to ₹5 L; entry age 18–65'] },
    { ins: 'acko', match: /Specially Abled/, zone: null, mode: 'quote', gst: 'unknown', kind: 'special', sparse: true,
      f: [NC, NCP, 'm:No published base rate chart'] },

    // Batch 6
    { ins: 'newindia', match: /Uplift/, zone: 'Zone 2', mode: 'quote', sparse: true, siRange: [2500000, 50000000], f: [NC, NCP, 'm:Cover from ₹25 L to ₹5 Cr'] },
    { ins: 'newindia', match: /^New India Mediclaim Policy$/, zone: 'Zone 2', individualOnly: true, riders: ['New India Mediclaim Policy', 'Retail health base policies (Mediclaim/Floater/Arogya Sanjeevani etc.)', 'New India Mediclaim / Floater Mediclaim'],
      f: (q) => [NIA_C(q.si), 'w:20% co-pay for treatment in Maharashtra or Gujarat', 'p:Optional 20% co-pay for a 15% discount', NIA_R] },
    { ins: 'newindia', match: /^New India Floater/, zone: 'Zone 2', mode: 'members', off: byCount(5, 10, 15), floaterOnly: true, riders: ['New India Floater Mediclaim Policy', 'Retail health base policies (Mediclaim/Floater/Arogya Sanjeevani etc.)', 'New India Mediclaim / Floater Mediclaim'],
      f: (q) => [NIA_C(q.si), 'w:20% co-pay for treatment in Maharashtra or Gujarat', NIA_R, 'g:5–15% floater discount by family size'] },
    { ins: 'newindia', match: /^New India Premier/, zone: ALL, mode: 'members', group: / \((Primary|Secondary) Member\)$/, ranks: [/\(Primary Member\)/, /\(Secondary Member\)/],
      caveats: ['Premium rises 2% a year above age 70; not applied here.'],
      f: (q) => [NIA_C(q.si), NCP, 'g:Same price across India', 'm:Chart covers ages up to 70'] },
    { ins: 'newindia', match: /^Arogya Sanjeevani.*per-member/, zone: ALL, mode: 'members', off: byCount(5, 10, 15), caveats: ['Floater discount taken from the prospectus illustration.'],
      f: (q) => [NIA_C(q.si), ASP, NIA_R, 'g:5–15% floater discount by family size'] },
    { ins: 'newindia', match: /^Arogya Sanjeevani/, zone: ALL, mode: 'quote', siRange: [550000, 1000000],
      f: (q) => [NIA_C(q.si), ASP, NIA_R] },
    { ins: 'newindia', match: /Sixty Plus/, zone: ALL, mode: 'members', group: / \((Primary Member|Spouse)\)$/, ranks: [/\(Primary Member\)/, /\(Spouse\)/], maxMembers: 2, noChildren: true, keepOrder: true,
      f: (q) => [NC, /total 20%/.test(q.plan) ? 'w:20% co-pay (10% mandatory + 10% extra)' : 'w:Mandatory 10% co-pay', 'g:5% off for a single woman senior citizen', 'g:Same price across India'] },
    { ins: 'newindia', match: /Top Up/, zone: ALL, mode: 'members', kind: 'topup', group: / \((Primary|Additional) Member\)$/, ranks: [/\(Primary Member\)/, /\(Additional Member\)/],
      f: (q) => [NC, NCP, 'w:Pays after a threshold of ' + lakh(q.plan), 'g:Same price across India'] },
    { ins: 'newindia', match: /^Senior Citizen/, zone: null, mode: 'quote', sparse: true, f: [NC, NCP, 'm:No published base rate chart'] },

    { ins: 'national', match: /^National Mediclaim Policy/, zone: ALL, mode: 'members', gstNote: 'excl. GST & TPA', riders: 'National Mediclaim Policy', caveats: ['TPA charge of 6% is extra.'],
      f: [NC, 'g:No mandatory co-pay in the chart', 'p:Optional 15% or 20% co-pay for a 10–15% discount', 'w:6% TPA charge is extra'] },
    { ins: 'national', match: /^New National Parivar/, zone: 'Zone 4', mode: 'members', floaterOnly: true, gstNote: 'excl. GST & TPA', group: / - (senior-most|dependent) member.*$/, ranks: [/senior-most/, /dependent/], riders: 'New National Parivar Mediclaim Policy',
      f: [NC, 'w:20–30% co-pay for treatment in higher zones', 'p:Optional 15% or 20% co-pay for a 12–16% discount', 'p:Critical illness add-on available'] },
    { ins: 'national', match: /^National Senior Citizen/, zone: 'Zone 2', mode: 'members', gstNote: 'excl. GST & TPA', group: / - (individual\/eldest member|dependent in floater)$/, ranks: [/eldest/, /dependent/], maxMembers: 2, noChildren: true, riders: 'National Senior Citizen Mediclaim Policy',
      f: [NC, 'm:No mandatory or zone co-pay stated in the chart', 'p:Optional cover for pre-existing diabetes or BP', 'w:3.5% TPA charge extra if TPA is used'] },
    { ins: 'national', match: /^Arogya Sanjeevani/, zone: ALL, mode: 'members', group: / - (individual\/senior-most|2nd eldest|3rd eldest|other) members?.*$/, ranks: [/senior-most/, /2nd eldest/, /3rd eldest/, /other members/], riders: 'Arogya Sanjeevani Policy - National',
      f: [NC, ASP, 'g:Same price across India', 'g:TPA charges included in the price'] },
    { ins: 'national', match: /^National Super Top Up/, zone: ALL, mode: 'members', kind: 'topup', group: / - (individual\/senior-most member|additional family member.*)$/, ranks: [/senior-most/, /additional/], off: () => 5, riders: 'National Super Top Up Mediclaim Policy',
      f: (q) => [NC, NCP, 'w:Pays after a threshold of ' + lakh(q.plan), 'g:5% family discount'] },
    { ins: 'national', match: /Mediclaim Plus|Make Your Own/, zone: null, mode: 'quote', sparse: true, floaterOnly: (n) => /Parivar/.test(n), f: [NC, NCP, 'm:Official rate chart not available'] },

    { ins: 'oriental', match: /^Happy Family Floater 2024/, zone: (n) => (/Silver/.test(n) ? 'Zone 2' : 'Pan India'), mode: 'members', floaterOnly: true, weights: [1, 1, 0.5, 0.4],
      riders: (n) => ['Happy Family Floater 2024', n], caveats: ['2024 chart. The 2026 version is on sale without a published chart.'],
      f: (q) => [NC, /Silver/.test(q.plan) ? 'w:Compulsory 10% co-pay; removable with an add-on' : NCP,
        Number(q.si) <= 1000000 ? 'p:Optional 50% or 100% restoration of cover' : 'p:Life hardship survival benefit add-on',
        'w:Price from the 2024 chart; 2026 rates unpublished'] },
    { ins: 'oriental', match: /^Happy Family Floater 2026/, zone: null, mode: 'quote', floaterOnly: true,
      f: [NC, 'w:10% co-pay on Silver; 20% if joining at 66–70', 'p:Silver co-pay removable with an add-on', 'm:Maximum entry age 65, or 70 on Silver and Gold'] },
    { ins: 'oriental', match: /^Oriental Mediclaim/, zone: ALL, mode: 'quote', individualOnly: true,
      f: [NC, 'p:No compulsory co-pay; optional 10% or 20%', 'g:10% family discount for 2+ people', 'w:10% extra premium if joining at 66–70'] },
    { ins: 'oriental', match: /Arogya Sanjeevani/, zone: ALL, mode: 'quote',
      f: [NC, ASP, 'g:2% no-claim bonus or discount per claim-free year'] },

    { ins: 'united', match: /^Family Medicare/, zone: UIIC_ZONE, mode: 'members', floaterOnly: true, parents: true, off: uiicDisc, renewOnly: 61,
      caveats: ['The 40-50 floater discount slab is applied using the eldest member age.'],
      f: [NC, NOAGE, 'g:Cumulative bonus up to 200% or up to 50% no-claim discount', 'g:15–30% family floater discount'] },
    { ins: 'united', match: /^Individual Health/, zone: UIIC_ZONE, individualOnly: true, renewOnly: 61,
      f: [NC, NOAGE, 'g:5% family discount for 2+ members on one policy', 'p:Daily cash allowance add-on'] },
    { ins: 'united', match: /^Yuvaan/, zone: UIIC_ZONE, gst: 'incl', mode: 'members', off: (f) => (f.a >= 2 ? 25 : 15), renewOnly: 46,
      f: (q) => [NC, 'w:' + (q.zone === 'Zone B' ? '10' : '15') + '% co-pay for treatment in Zone A cities', 'g:Cumulative bonus up to 100%', 'm:Adult entry age 18–45'] },
    { ins: 'united', match: /^Arogya Sanjeevani/, zone: ALL,
      f: [NC, 'm:No mandatory age co-pay stated in the chart', 'g:Cumulative bonus up to 50%', 'g:10% off when bought on the insurer website'] }
  ];

  function lakh(name) {
    const n = Number((String(name).match(/(\d{5,})/) || [])[1]);
    return n ? '₹' + n / 100000 + ' L' : '';
  }
  const val = (v, arg) => (typeof v === 'function' ? v(arg) : v);

  function insurerOf(name) {
    const s = String(name || '').trim();
    return INSURERS.find((i) => i.id === s || i.full === s || i.test.test(s)) || null;
  }

  const cache = new Map();
  function planConfig(insurer, planName) {
    const key = insurer + '|' + planName;
    if (cache.has(key)) return cache.get(key);
    const ins = insurerOf(insurer);
    const name = String(planName || '');
    const hit = ins && PLANS.find((p) => p.ins === ins.id && p.match.test(name));
    let cfg = null;
    if (hit) {
      cfg = Object.assign({}, hit, {
        insurer: ins,
        group: hit.group ? name.replace(hit.group, '') : name,
        isGroup: !!hit.group,
        zone: val(hit.zone, name),
        mode: hit.mode || 'chart',
        gst: val(hit.gst, name) || 'excl',
        kind: val(hit.kind, name) || 'base',
        floaterOnly: !!val(hit.floaterOnly, name),
        individualOnly: !!val(hit.individualOnly, name),
        caveats: val(hit.caveats, name) || [],
        riders: [].concat(val(hit.riders, name) || name)
      });
    }
    cache.set(key, cfg);
    return cfg;
  }

  function zoneFor(cfg, district) {
    if (!cfg || !cfg.zone) return null;
    if (typeof cfg.zone === 'string') return cfg.zone;
    const find = (d) => Object.keys(cfg.zone).find((z) => z !== 'rest' && cfg.zone[z].includes(d));
    return find(district) || (district === 'Aluva' && find('Ernakulam')) || cfg.zone.rest;
  }
  function keralaZones(cfg) {
    if (!cfg || !cfg.zone) return [];
    return typeof cfg.zone === 'string' ? [cfg.zone] : [...new Set(Object.keys(cfg.zone).map((z) => (z === 'rest' ? cfg.zone.rest : z)))];
  }
  // Raw zone values stored in the rate table for a plan.
  function chartZones(cfg, stored) {
    if (!cfg || cfg.mode === 'quote') return [];
    if (cfg.chartZone) return [cfg.chartZone];
    if (cfg.zone === ALL) return stored.slice(0, 1);
    return keralaZones(cfg).filter((z) => stored.includes(z));
  }

  // <generated>
  const LOGO_FILES = {"abhi":"abhi.png","acko":"acko.svg","bajaj":"bajaj.png","care":"care.svg","digit":"digit.svg","hdfc":"hdfc.png","icici":"icici.png","indusind":"indusind.png","manipal":"manipal.png","national":"national.svg","newindia":"newindia.png","niva":"niva.svg","oriental":"oriental.png","sbi":"sbi.png","star":"star.png","tata":"tata.png","united":"united.png"};
  const LOGO_DARK = [];
  // [plan, kind, quoteOnly] so Admin settings can list plans before rates load.
  const PLAN_INDEX = {
    star: [["Star Comprehensive Insurance Policy (Fresh Customers)"],["Star Comprehensive Insurance Policy (Other Customers)"],["Family Health Optima Insurance Plan (Fresh Customers)"],["Family Health Optima Insurance Plan (Other Customers)"],["Super Star"]],
    niva: [["Aspire Gold+"],["Aspire Diamond+"],["Aspire Platinum+"],["Aspire Titanium+"],["ReAssure 2.0 Bronze+"],["ReAssure 2.0 Silver+"],["ReAssure 2.0 Gold+"],["ReAssure 2.0 Diamond+"],["ReAssure 2.0 Platinum+"],["ReAssure 2.0 Titanium+"],["ReAssure 2.0 Bronze"],["ReAssure 2.0 Silver"],["ReAssure 2.0 Gold"]],
    abhi: [["Activ One NXT"],["Activ One MAX"],["Activ Health Platinum Essential","",1],["Activ Health Platinum Enhanced","",1]],
    care: [["Care Supreme"],["Care Advantage"]],
    hdfc: [["Optima Restore"],["my: Optima Secure - Optima Lite"],["my: Optima Secure - Optima Secure"],["my: Optima Secure - Optima Secure +"],["my: Optima Secure - Optima Secure Global"],["my: Optima Secure - Optima Secure Global Plus"],["my: Optima Secure - Optima Select"],["my: Optima Secure - Optima Super Secure"],["my:health Suraksha - Classic"],["my:health Suraksha - Diamond"],["my:health Suraksha - Global"],["my:health Suraksha - Global Smart"],["my:health Suraksha - Gold"],["my:health Suraksha - Gold Essential"],["my:health Suraksha - Gold Smart"],["my:health Suraksha - Platinum"],["my:health Suraksha - Platinum Smart"],["my:health Suraksha - Silver"],["my:health Suraksha - Silver Smart"]],
    icici: [["Elevate (Classic Plan)"],["ICICI Lombard Complete Health Insurance","",1],["Health AdvantEdge"]],
    manipal: [["ManipalCigna ProHealth Prime - Protect","",1],["ManipalCigna ProHealth Prime - Advantage","",1],["ManipalCigna ProHealth Prime - Active","",1],["ManipalCigna ProHealth Select A","",1],["ManipalCigna ProHealth Select B","",1],["ManipalCigna Sarvah - Uttam","",1],["ManipalCigna Sarvah - Param","",1],["ManipalCigna Infinix - Core","",1],["ManipalCigna Infinix - Now","",1],["ManipalCigna Lifetime Health - India Plan","",1],["ManipalCigna Lifetime Health - Global Plan","",1],["Arogya Sanjeevani Policy, ManipalCigna"],["SecureHealth, ManipalCigna - HIV","special"],["SecureHealth, ManipalCigna - Non-HIV","special"]],
    bajaj: [["My Health Care Plan - Plan 5"],["My Health Care Plan EDGE+"],["My Health Care Plan 6 - Plan 1"],["My Health Care Plan 6 - Plan 2"],["My Health Care Plan 6 - Plan 3"],["Health Guard - Silver"],["Health Guard - Gold"],["Health Guard - Platinum"],["Health Infinity Plan 1: 25% Cost-share (per-day room rent 3000)"],["Health Infinity Plan 1: 25% Cost-share (per-day room rent 4000)"],["Health Infinity Plan 1: 25% Cost-share (per-day room rent 5000)"],["Health Infinity Plan 1: 25% Cost-share (per-day room rent 8000)"],["Health Infinity Plan 1: 25% Cost-share (per-day room rent 10000)"],["Health Infinity Plan 1: 25% Cost-share (per-day room rent 15000)"],["Health Infinity Plan 1: 25% Cost-share (per-day room rent 20000)"],["Health Infinity Plan 1: 25% Cost-share (per-day room rent 25000)"],["Health Infinity Plan 1: 25% Cost-share (per-day room rent 30000)"],["Health Infinity Plan 1: 25% Cost-share (per-day room rent 35000)"],["Health Infinity Plan 1: 25% Cost-share (per-day room rent 40000)"],["Health Infinity Plan 1: 25% Cost-share (per-day room rent 50000)"],["Health Infinity Plan 2: 20% Cost-share (per-day room rent 3000)"],["Health Infinity Plan 2: 20% Cost-share (per-day room rent 4000)"],["Health Infinity Plan 2: 20% Cost-share (per-day room rent 5000)"],["Health Infinity Plan 2: 20% Cost-share (per-day room rent 8000)"],["Health Infinity Plan 2: 20% Cost-share (per-day room rent 10000)"],["Health Infinity Plan 2: 20% Cost-share (per-day room rent 15000)"],["Health Infinity Plan 2: 20% Cost-share (per-day room rent 20000)"],["Health Infinity Plan 2: 20% Cost-share (per-day room rent 25000)"],["Health Infinity Plan 2: 20% Cost-share (per-day room rent 30000)"],["Health Infinity Plan 2: 20% Cost-share (per-day room rent 35000)"],["Health Infinity Plan 2: 20% Cost-share (per-day room rent 40000)"],["Health Infinity Plan 2: 20% Cost-share (per-day room rent 50000)"],["Health Infinity Plan 3: 15% Cost-share (per-day room rent 10000)"],["Health Infinity Plan 3: 15% Cost-share (per-day room rent 15000)"],["Health Infinity Plan 3: 15% Cost-share (per-day room rent 20000)"],["Health Infinity Plan 3: 15% Cost-share (per-day room rent 25000)"],["Health Infinity Plan 3: 15% Cost-share (per-day room rent 30000)"],["Health Infinity Plan 3: 15% Cost-share (per-day room rent 35000)"],["Health Infinity Plan 3: 15% Cost-share (per-day room rent 40000)"],["Health Infinity Plan 3: 15% Cost-share (per-day room rent 50000)"],["Extra Care Plus (super top-up)","topup",1]],
    tata: [["TATA AIG MediCare"],["TATA AIG MediCare Premier"],["TATA AIG MediCare Select"],["Tata AIG Elder Care"],["TATA AIG MediCare Select - SMART","",1],["TATA AIG MediCare Select - ELITE","",1]],
    sbi: [["Arogya Supreme - Pro"],["Arogya Supreme - Plus"],["Arogya Supreme - Premium"],["Super Health Insurance - Prime"],["Super Health Insurance - Elite"],["Super Health Insurance - Premier"],["Super Health Insurance - Platinum"],["Super Health Insurance - Platinum Infinite"],["Health Alpha - Hospitalization Cover (per person)"],["Arogya Top Up (per member, deductible 100000)","topup"],["Arogya Top Up (per member, deductible 200000)","topup"],["Arogya Top Up (per member, deductible 300000)","topup"],["Arogya Top Up (per member, deductible 400000)","topup"],["Arogya Top Up (per member, deductible 500000)","topup"],["Arogya Top Up (per member, deductible 600000)","topup"],["Arogya Top Up (per member, deductible 700000)","topup"],["Arogya Top Up (per member, deductible 800000)","topup"],["Arogya Top Up (per member, deductible 900000)","topup"],["Arogya Top Up (per member, deductible 1000000)","topup"]],
    indusind: [["IndusInd HealthGain Policy - Plus","",1],["IndusInd HealthGain Policy - Power","",1],["IndusInd HealthGain Policy - Prime","",1],["IndusInd Health Infinity Insurance","",1],["IndusInd HealthWise Policy","",1],["Arogya Sanjeevani Policy, IndusInd General","",1],["IndusInd Health Super Top Up","topup",1]],
    digit: [["Digit Health Insurance Policy - Double Wallet Plan"],["Digit Health Insurance Policy - Infinity Wallet Plan"],["Digit Health Insurance Policy - Carry Forward Sum Insured Plan"],["Digit Health Insurance Policy - Worldwide Treatment Plan"],["Digit Health Insurance Policy - Early Start Plan"],["Digit Health Insurance Policy - Senior Priority Plan"],["Digit Health Insurance Policy - Even Protect Plan"],["Digit Health Care Plus Policy","",1],["Arogya Sanjeevani Policy, Go Digit","",1]],
    acko: [["ACKO Health III - Platinum","",1],["ACKO Health III - Platinum Lite","",1],["ACKO Health III - Platinum Super Top-up","topup",1],["Arogya Sanjeevani Policy","",1],["Acko Specially Abled Health Cover","special",1]],
    newindia: [["New India Mediclaim Policy"],["New India Floater Mediclaim Policy (per-member rate)"],["New India Mediclaim Policy - Uplift Plan (Rs 25L-5Cr)","",1],["New India Premier Mediclaim - Plan A"],["New India Premier Mediclaim - Plan B"],["Arogya Sanjeevani Policy (per-member; same chart Individual & Floater)"],["Arogya Sanjeevani Policy (SI Rs 5.5L-10L)","",1],["New India Sixty Plus Mediclaim - Fresh"],["New India Sixty Plus Mediclaim - Renewal"],["New India Sixty Plus Mediclaim - Fresh, extra 10% co-pay (total 20%)"],["New India Sixty Plus Mediclaim - Renewal, extra 10% co-pay (total 20%)"],["New India Top Up Mediclaim - Threshold Rs 500000","topup"],["New India Top Up Mediclaim - Threshold Rs 800000","topup"],["Senior Citizen Mediclaim Policy","",1]],
    national: [["National Mediclaim Policy - per individual"],["New National Parivar Mediclaim Policy"],["National Senior Citizen Mediclaim Policy Plan A"],["National Senior Citizen Mediclaim Policy Plan B"],["Arogya Sanjeevani Policy - National"],["National Super Top Up Mediclaim Policy - threshold 200000","topup"],["National Super Top Up Mediclaim Policy - threshold 300000","topup"],["National Super Top Up Mediclaim Policy - threshold 500000","topup"],["National Super Top Up Mediclaim Policy - threshold 800000","topup"],["National Super Top Up Mediclaim Policy - threshold 1000000","topup"],["National Parivar Mediclaim Plus Policy","",1],["National Mediclaim Plus Policy","",1],["National Health - Make Your Own Policy","",1]],
    oriental: [["Happy Family Floater 2024 - Silver"],["Happy Family Floater 2024 - Gold"],["Happy Family Floater 2024 - Diamond"],["Happy Family Floater 2024 - Platinum"],["Oriental Mediclaim Insurance Policy (Individual) 2026","",1],["Arogya Sanjeevani Policy - Oriental 2026","",1],["Happy Family Floater 2026","",1]],
    united: [["Family Medicare Policy"],["Individual Health Insurance Policy"],["Yuvaan Health Insurance Policy"],["Arogya Sanjeevani Policy"]]
  };
  // </generated>

  return { LOGO_FILES, LOGO_DARK, PLAN_INDEX, INSURERS, BUNDLE, PLANS, ALL, insurerOf, planConfig, zoneFor, keralaZones, chartZones };
});
