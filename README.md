# Future Shield

Premium telecalling workspace with admin user management, working hours, inactivity warnings, and automatic attendance. Single `index.html`, no build step. Auth stays on `<username>@crm.local`. Existing RLS and `log_call` are unchanged.

## 1. Database
1. New project on supabase.com.
2. SQL Editor: paste `setup.sql`, Run.
3. Back up the database first. SQL Editor: paste `migration.sql`, Run. Safe to re-run on an existing database. Phase 1 adds columns and tables only. Then run `health_rates.sql` if the Health estimator tables are not already in `migration.sql`.
4. Authentication: turn OFF "Allow new users to sign up".
5. Authentication > Users > Add user. Email: `admin@crm.local`, password: `Temp@1234`, tick Auto Confirm.
6. SQL Editor: `update profiles set role='admin', active=true, full_name='Admin' where username='admin';`
7. Optional caller: add `anu@crm.local` with the same temporary password `Temp@1234`, then activate that user.

Temporary login (change after first use):
- Admin: username `admin`, password `Temp@1234`
- User: username `anu`, password `Temp@1234`

If this project is already live, back up first, then run only `migration.sql`. Do not re-run `setup.sql`.

If a table is not visible in the app, re-run `migration.sql`. Newer projects need the GRANT statements in that file for `profiles`, `leads`, `calls`, `crm_settings`, `attendance`, `activity_logs`, `qup_quarter_targets`, `qup_slabs`, and `qup_audit`. The `admin-users` Edge Function also needs those tables granted to `service_role`.

QVP (Quarterly Variable Pay) uses sold premium (`Closed - Sold`) as collected amount. Existing `qup_*` tables and RPCs stay in place, with `get_qvp` / `save_qvp_*` aliases. Admin sets monthly targets, optional quarterly override, and incentive slabs per quarter. Telecallers open **My QVP**. Year options start at 2026 and advance automatically. History starts from the telecaller's `joined_at` month. Default quarter calendar is Q1 = Jan–Mar; Admin can switch Q1 to April for India FY.

Telecaller panel: **My Dashboard**, **My Leads**, **My Call History**, **My QVP**, **My Profile**, **Logout**. Start Work follows today's follow-ups, then yesterday's unanswered leads, then fresh leads. Reference leads stay locked to the telecaller who added them. Breaks pause working time and count against `allowed_break_minutes` (default 90, per-user override allowed). Admin Settings includes `idle_timeout_min`, break allowance, WhatsApp templates, and the official contact number.

If login says **Invalid login credentials**, the Auth user does not exist yet, or the email/password does not match. In Authentication > Users, add `admin@crm.local` with password `Temp@1234` and tick Auto Confirm. The app login box uses username `admin`, not the full email.

## 2. Admin user Edge Function
The browser never receives the service role key. Deploy `supabase/functions/admin-users/index.ts` so Admin can add, edit, reset passwords, and delete users.

Dashboard:
1. Edge Functions > Create function named `admin-users`.
2. Paste the contents of `supabase/functions/admin-users/index.ts`.
3. Deploy. JWT verification should stay enabled.

CLI:
```bash
supabase functions deploy admin-users
```

The function reads `SUPABASE_URL` plus the project secret/service role key from the Edge Function environment. It checks that the caller is an active admin before creating or deleting Auth users.

Until this function is deployed, create callers in Authentication > Users as before (`anu@crm.local`), then activate them in the app.

## 3. Code
In `index.html`, set `URL_` (Project URL) and `KEY` (anon / publishable key). Never paste the `service_role` key.

## 4. Deploy the web app
1. GitHub: upload `index.html`, the `js/` folder, the `css/` folder, `assets/`, `scripts/`, and the small tracked files under `data/health-rates/`.
2. Netlify, Cloudflare Pages, or Vercel: import the repository. No build command. The site needs `index.html`, the whole `js/` folder, the `css/` folder, and `assets/`.

## 4a. Health Insurance Quick Premium Estimator
Health-only quotes for the 17 insurers in Batches 1–6. Term and Life are not included.

1. Keep the large CSV/JSON dumps in `data/health-rates/final-bundle/`. They are excluded from Git and deployments.
2. Run `health_rates.sql`, then `health_rates_v2.sql`.
3. Put `SUPABASE_SERVICE_ROLE_KEY` in `.env` and run `node scripts/import-health-batch.mjs`. Add `--dry-run` to validate first. Re-running updates the same rows.
4. Open **Premium** in the CRM. Cards show the yearly premium, GST basis, cover, age band, the plan's own Kerala zone, and key features. Managers can open **Policy info** for the UIN, source, and calculation.
5. Locally, `node _serve.js` serves rates straight from the bundle until Supabase is loaded.

6. Run `branding_public.sql` (included in `migration.sql`) so the login screen can show the logo uploaded in Admin > Settings. Until then the login screen uses the last logo saved on that device, or the Future Shield logo.
7. Run `health_settings.sql` (included in `migration.sql`). Admin > Settings > **Health Insurer & Plan Management** then controls which insurers and plans telecallers see, and the agency details printed on shared quote images. Until that SQL is run, these settings stay on the admin's device.
8. Run `phone_dedupe.sql` (included in `migration.sql`) so bulk upload and **Find & Remove Duplicates** can match phones after stripping `+91`, spaces, and a leading `0`. Until then, duplicate checks still run in the browser, and removal needs that SQL.
9. Run `chat_calls.sql` (included in `migration.sql`) to create the internal `messages` table, broadcast/direct chat rules, Realtime, and call start/end times plus duration on `calls`. Until then the chat widget and duration save stay inactive.
10. Run `campaign_leads.sql` (included in `migration.sql`) to add Campaign / Hot lead flags, queue priority, and the bulk-upload duplicate choice. Until then Campaign Leads import stays inactive.
11. Run `break_lock.sql` (included in `migration.sql`) so a resume from break cannot raise an idle strike until the idle timeout has passed. Break start/end times already persist on `caller_presence` and `break_sessions`.
12. Run `supabase/strike_logout.sql` (included in `migration.sql`) so strike history and the same-day telecaller re-login lock stay in the database. Admin/Manager 24/7 access stays exempt.

The WhatsApp button on each card creates a PNG quote and a text summary of the plan. Phones open the share sheet with both. Desktops and unsupported browsers download the image, copy the summary, and show a preview with buttons to copy, download again, or open WhatsApp Web.

Plan mapping lives in `js/health-catalog.js`, key features and their sources in `js/health-plan-features.js`, and logos in `assets/logos/`. Run `node scripts/verify-health-rates.js` to check the importer and estimator.

Do not attach the multi-MB dumps in chat or the browser. Never put the secret key in `index.html`.

## 5. How to test
1. Sign in with the temporary password `Temp@1234`. Admin username `admin`, user username `anu`. The app appends `@crm.local` and redirects by role. Change this password after first use.
2. Check Remember username, password show/hide, Enter to submit, and inline errors.
3. Admin > Settings: set shift start/end, working days, idle timeout, grace period, official number, and WhatsApp templates.
4. Admin > Users: add a caller, edit, reset password, and delete with lead reassignment.
5. Caller: log in during shift hours. Attendance should auto-approve as Present, or Late after the grace period.
6. Leave the caller idle past the timeout during working hours. Confirm the warning banner/modal, Resume Working, and the admin idle count.
7. Caller: use Today, Call / WhatsApp / templates, No Answer, Follow Up Tomorrow, and Log call. Clicking **Call** starts a live MM:SS timer that stops only after **Submit Feedback**. Chat opens from the header or sidebar and shows Admin/Manager **[Direct]** messages and **[Broadcast]** announcements. **Go to Break** opens a countdown popup; during break only Chat, MVP, and Profile stay available. **Resume from Break** returns to work immediately, and idle strikes stay paused until the idle timeout after resume.
8. Admin: add a lead to the unassigned pool, bulk upload Excel/CSV, assign by range/checkbox/equal split, reclaim or reassign, export CSV, attendance date/month filters, Approve/override, and attendance CSV export. Bulk upload defaults to **Regular Leads** and skips duplicate phones inside the file and against existing leads, with an optional update-existing toggle and a skipped-row CSV. **Campaign Leads (Hot / High Priority)** asks before removing duplicates, then tags imported rows for the top of the caller queue. **Find & Remove Duplicates** keeps the lead with call history, otherwise the most recently updated row. Unattended assigned leads recycle after `unattended_recycle_days` (3–5, default 3) if there is no call, feedback, follow-up, or conversion. Admin **Call History** can be filtered by date, caller, and Connected vs Missed. The header/sidebar Chat button opens a caller thread, or **Send Message / Announcement** for All Callers (Broadcast) vs Individual / Selected Callers.
9. Click Logout and confirm `logout_at` is stored on today's attendance row.
10. Admin > QVP: pick a caller and quarter, set monthly targets and slab incentive %, Save. Caller > My QVP: check monthly/quarterly cards, gap, achievement %, estimated incentive, slab states, and that months before joining are hidden. Admin Team / QVP: open Incentive Achieved. Admin Reports: weekly range, break overtime, CSV/XLSX export.
11. Caller > My Dashboard: check Total Calls, Connected, Converted, Working Time, Today's Follow-ups, Add Lead, and Start Work. Save & Next stays disabled until status, required follow-up date, and note are filled.
12. Caller > My Profile: username is read-only; photo upload and password change with current password work.
