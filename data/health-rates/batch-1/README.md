# Batch 1 — Star Health, Niva Bupa, Aditya Birla: health premium rate charts

Consolidated 2026-12-28 from per-insurer extractions in `../work/{star-health,niva-bupa,aditya-birla}/`
(official insurer prospectus/rate-card PDFs only, archived in `../sources/`; no aggregator numbers).
Missing/unpublished values are `NOT_FOUND`, never estimated.

## Files
- `health_premium_rates.csv` / `.json` — **65,743 rows** (Star 15,481; Niva Bupa 43,822; Aditya Birla 6,440).
  Columns: insurer, plan_name, plan_code, uin_number, policy_type, family_composition, sum_insured,
  eldest_age_band, zone, base_premium_inr, effective_from, document_version, source_url.
  In JSON, numeric sum_insured/base_premium_inr are numbers; `UNLIMITED`/`NOT_FOUND` stay strings.
- `health_rider_rates.csv` / `.json` — **79 rows** (Star 29; Niva Bupa 21; Aditya Birla 29).
- `health_rate_rules.md` / `.json` — 27 rules: instalment loadings, multi-year discounts, zone/floater
  rules, age co-pay, Kerala zone per plan.
- Validation: no duplicate full rows or natural keys; all premiums numeric except 2 intentional
  Platinum `NOT_FOUND` placeholders; 15 spot-check cells (5/insurer) re-verified against source PDF text.

## Star Health and Allied Insurance Company Limited — 15,481 base / 29 rider rows
Premiums annual, **excluding tax/GST**. plan_code and effective_from `NOT_FOUND` (not printed).

| Plan | Document | Version | UIN | Rows | Kerala zone |
|---|---|---|---|---|---|
| Star Comprehensive (Fresh + Other Customers) | Prospectus | PROS / COMP / V.16 / 2026 | SHAHLIP27044V102627 | 7,200 | Ernakulam/Kollam/Wayanad/Thiruvananthapuram = Zone B; rest of Kerala = Zone D |
| Family Health Optima (Fresh + Other) | Prospectus | PROS / FHO / V.17 / 2026 | SHAHLIP27046V102627 | 4,744 | Ernakulam/Thiruvananthapuram/Kollam/Wayanad = Zone C; rest = Zone D |
| Super Star | Prospectus | PROS / SS / V.3 / 2026 | SHAHLIP27049V022627 | 3,537 | Same 4 districts = Zone B; rest = Zone C |

Sources: Comprehensive https://cdn.starhealth.in/assets/uploads/website-v5/Prospectus%20-%20Star%20Comprehensive%20Insurance%20Policy_20261211151832.pdf ·
FHO https://cdn.starhealth.in/assets/uploads/website-v5/prospectus-family-health-optima-insurance-plan_20261209112151.pdf ·
Super Star https://d28c6jni2fmamz.cloudfront.net/Prospectus_Super_Star_V_1_without_Premium_Chart_Single_Page_25b70db850.pdf
(linked from starhealth.in; filename misleadingly says "without_Premium_Chart" but it is the full
68-page prospectus with base-premium tables).

Caveats: Fresh vs Other Customers encoded as plan_name suffix — do not merge. Super Star
`2A (per adult)` and `Per child (floater)`, and FHO `For each parent/parent-in-law`, are per-member
components to sum, not total premiums. Super Star Unlimited SI: sum_insured=`UNLIMITED` (393 rows).
Age band "60" is cheaper than "56-59" as printed. Rider prices mostly `NOT_FOUND` (prospectus says
additional premium per policy schedule); priced exceptions are % discounts (Smart Network −15%,
NRI Advantage −10%, FHO voluntary co-pay −10%/−20%, Extra Protect base discount −0.25%/−1%).

## Niva Bupa Health Insurance Company Limited — 43,822 base / 21 rider rows
Premiums annual, **excluding GST/taxes**. effective_from `NOT_FOUND` (no printed date on rate cards).
plan_code = variant name (no other code printed).

| Plan | Document | Version | UIN | Rows | Kerala zone |
|---|---|---|---|---|---|
| ReAssure 2.0 (9 variants: Bronze+/Silver+/Gold+/Diamond+/Platinum+/Titanium+/Bronze/Silver/Gold) | Rate Card | v1.1 (sales UIN NB/SS/CA/2026-27/179) | NBHHLIP27054V032627 | 24,462 | Zone 2 (Rest of India) |
| Aspire (Gold+/Diamond+/Platinum+/Titanium+) | Rate Card | v1.0 (sales UIN NB/SS/CA/2026-27/007) | NBHHLIP26049V022526 | 19,360 | Zone 4 (Rest of India) |

Sources: https://transactions.nivabupa.com/pages/doc/premium_chart/ReAssure2-0-Combined.pdf?v=1.1 ·
https://transactions.nivabupa.com/pages/doc/premium_chart/Aspire-Rate-Card_revised-merged_with-UIN.pdf?v=1.0

Caveats: **Aspire chart premiums already include the First Step new-business discount** (4.5% on
1-year term) — renewal/port premiums will be higher; ReAssure chart is before all discounts.
Aspire Sapphire/Sapphire+ and non-"+" variants have no rate tables in the official rate card
(`NOT_FOUND`, not in CSV). All 21 rider/optional-benefit rows are rate `NOT_FOUND` — no rider
premium is stated in prospectus, wording or rate card. Aspire rate-card last page carries an
"internal circulation" disclaimer, yet it is the file the public downloads page links.

## Aditya Birla Health Insurance Co. Limited — 6,440 base / 29 rider rows
effective_from and document_version `NOT_FOUND` for all charts (not printed).

| Plan | Document | UIN | Rows | Kerala zone | GST |
|---|---|---|---|---|---|
| Activ One NXT | Rate Charts Zone 1/2/3 | ADIHLIP24097V012324 | 3,219 | Zone 3 (Rest of India) | Excluding GST (as headed) |
| Activ One MAX | Rate Chart Zones 1–3 | ADIHLIP27048V022627 | 3,219 | Zone 3 (Rest of India) | **NOT_FOUND** — headed "Gross Premium", no GST statement; do not assume GST-exclusive |
| Activ Health Platinum Essential / Enhanced | Brochures only | ADIHLIP26042V062526 (brochure); prospectus ADIHLIP24102V052324 | 1 + 1 `NOT_FOUND` placeholder | NOT_FOUND | NOT_FOUND |

Sources: NXT http://www.adityabirlacapital.com/healthinsurance/assets/pdf/active-one/NXT/other-documents/zone1.pdf
(zone2.pdf same path; zone3 on adityabirlahealthinsurance.com) ·
MAX https://www.adityabirlahealthinsurance.com/assets/pdf/ActivOneDocs/ActivOneMAX/ProductInformation/RateChart.pdf ·
Platinum Essential https://www.adityabirlacapital.com/healthinsurance/assets/PDF/20260529T063303.pdf ·
Enhanced https://www.adityabirlacapital.com/healthinsurance/assets/PDF/20240930T171008.pdf

Caveats: **No official Platinum rate chart exists** in the documents found (calculator/quote-only);
the 2 placeholder rows carry `NOT_FOUND` rate fields. Activ One other variants
(MAX+/VYTL/VIP/VIP+/SAVR) also have no published RateChart (`NOT_FOUND`, no rows). NXT chart is an
older filing (2023 metadata) than MAX — not necessarily same-vintage tables. Zone 1 charts have no
₹5 lakh SI column (starts ₹7 lakh). Rider prices `NOT_FOUND` except PPN discount −10%.
Rider uin_number for Activ One uses prospectus UIN ADIHLIP24097V012324; Platinum riders use
prospectus UIN ADIHLIP24102V052324 (their source document), while base placeholders carry the newer
brochure UIN ADIHLIP26042V062526.

## General
Validate against `source_url` before customer-facing quoting. Instalment loadings, multi-year
discounts, co-pay and Kerala zones are in `health_rate_rules.md`. Per-insurer extraction detail,
searches performed and anomalies: `../work/<insurer>/notes.md` and `multipliers.md`.
