# Health rate batches

`final-bundle/` holds Batches 1–6 for 17 insurers. Every row carries its own `batch_id`. A later batch can go in its own folder, such as `batch-7/`.

Each folder can contain:

- `README.md`
- `health_rate_rules.json` and/or `health_rate_rules.md`
- `health_premium_rates.csv` and/or `.json`
- `health_rider_rates.csv` and/or `.json`

Large CSV/JSON dumps stay on disk. `.gitignore`, `.vercelignore`, and `.cursorignore` keep them out of Git, deployments, and chat. Only `README.md`, `health_rate_rules.md`, and `batch-manifest.json` are tracked.

## Import

1. Run `health_rates.sql` and then `health_rates_v2.sql` in the Supabase SQL editor. Both are also part of `migration.sql`.
2. Copy `.env.example` to `.env` in the project root and fill in `SUPABASE_SERVICE_ROLE_KEY`.
3. Validate and import:

```bash
node scripts/import-health-batch.mjs --dry-run
node scripts/import-health-batch.mjs
```

The importer reads files in 64 KB pieces and uploads 500 rows at a time. Before uploading, it checks that each file is readable and that row counts match the README or `batch-manifest.json`. If the CSV is damaged, it tries the JSON copy. Upserts use the natural key + `batch_id`, so re-running updates the same rows. Source rows that share a key but have different values are kept apart with a `variant` number.

Use `--format json` to read the JSON files, or `--batch-dir data/health-rates/batch-7` for another folder. After uploading, the importer prints the Supabase row count for each insurer.

Never put the secret key in `index.html`.

## Estimator

The estimator reads Supabase first. When the app runs locally with `node _serve.js` and Supabase has no catalog yet, it uses a Kerala-only extract built in `.cache/` by `scripts/build-health-pack.mjs`. The small `js/health-sample-fixture.json` sample is the last resort.

Zones, pricing rules, GST flags, and card features for each plan live in `js/health-catalog.js`.
