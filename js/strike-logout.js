// Strike history, dashboard warmth, caller logout summary, and same-day re-login lock.
let strikeEvents = [];
let dayLocks = [];
let signOutTimer = null;
let signOutLeft = 0;

function strikeHistoryKey() { return me ? 'fs_strikes_' + me.id : ''; }
function dayLockKey(userId) { return 'fs_day_lock_' + (userId || (me && me.id) || ''); }
function monthKey(date = todayStr()) { return String(date || '').slice(0, 7); }

function readLocalStrikes() {
  try { return JSON.parse(localStorage.getItem(strikeHistoryKey()) || '[]'); } catch (e) { return []; }
}
function writeLocalStrikes(rows) {
  if (!me) return;
  try { localStorage.setItem(strikeHistoryKey(), JSON.stringify(rows.slice(-200))); } catch (e) {}
}
function readLocalDayLock(userId) {
  try {
    const saved = JSON.parse(localStorage.getItem(dayLockKey(userId)) || 'null');
    return saved && saved.date === todayStr() ? saved : null;
  } catch (e) { return null; }
}
function writeLocalDayLock(userId, locked) {
  try {
    if (locked) localStorage.setItem(dayLockKey(userId), JSON.stringify({ date: todayStr(), locked: true }));
    else localStorage.removeItem(dayLockKey(userId));
  } catch (e) {}
}

function persistLocalStrike(dailyCount, reason) {
  if (!me || !isCaller()) return;
  const rows = readLocalStrikes();
  const daily = Number(dailyCount) || 0;
  if (rows.some((r) => r.work_date === todayStr() && Number(r.daily_count) === daily)) return;
  const monthly = monthlyStrikeCount(me.id, true) + 1;
  rows.push({
    user_id: me.id,
    work_date: todayStr(),
    month_key: monthKey(),
    daily_count: daily,
    monthly_count: monthly,
    reason: reason || ('Strike ' + daily + ' · inactive during working hours'),
    created_at: new Date().toISOString()
  });
  writeLocalStrikes(rows);
  strikeEvents = rows.concat(strikeEvents.filter((r) => r.user_id !== me.id || r.work_date !== todayStr() || Number(r.daily_count) !== daily));
}

function storedStrikeRows(userId) {
  const remote = strikeEvents.filter((e) => e.user_id === userId);
  if (remote.length) return remote;
  return me && userId === me.id ? readLocalStrikes() : [];
}
function strikeEventsFor(userId) {
  const stored = storedStrikeRows(userId);
  if (stored.length) return stored.slice().sort((a, b) => String(b.created_at || '').localeCompare(String(a.created_at || '')) || Number(b.daily_count || 0) - Number(a.daily_count || 0));
  const monthTotal = (attendance || []).filter((a) => a.user_id === userId && String(a.work_date || '').startsWith(monthKey()))
    .reduce((s, a) => s + Math.max(Number(a.idle_strike_count || 0), Number(a.idle_warnings || 0)), 0);
  return (attendance || []).filter((a) => a.user_id === userId && Math.max(Number(a.idle_strike_count || 0), Number(a.idle_warnings || 0)) > 0)
    .sort((a, b) => String(b.work_date || '').localeCompare(String(a.work_date || '')))
    .map((a) => ({
      user_id: a.user_id,
      work_date: a.work_date,
      month_key: monthKey(a.work_date),
      daily_count: Math.max(Number(a.idle_strike_count || 0), Number(a.idle_warnings || 0)),
      monthly_count: monthTotal,
      reason: 'Inactive during working hours',
      created_at: a.last_active_at || a.login_at || null
    }));
}
function dailyStrikeCount(userId) {
  return typeof strikeCountFor === 'function' ? strikeCountFor(userId) : 0;
}
function monthlyStrikeCount(userId, localOnly) {
  const month = monthKey();
  const fromEvents = storedStrikeRows(userId).filter((e) => String(e.month_key || e.work_date || '').startsWith(month)).length;
  const fromAtt = (attendance || []).filter((a) => a.user_id === userId && String(a.work_date || '').startsWith(month))
    .reduce((s, a) => s + Math.max(Number(a.idle_strike_count || 0), Number(a.idle_warnings || 0)), 0);
  const local = localOnly && me && userId === me.id
    ? readLocalStrikes().filter((e) => String(e.month_key || e.work_date || '').startsWith(month)).length
    : 0;
  return Math.max(fromEvents, fromAtt, local, userId === me?.id ? dailyStrikeCount(userId) : 0);
}
function strikeHistoryHtml(userId, limit = 8) {
  const rows = strikeEventsFor(userId).slice(0, limit);
  if (!rows.length) return '<p class="text-sm text-slate-500">No strike history recorded yet.</p>';
  return rows.map((r) => `<div class="text-sm py-1.5 border-b border-slate-100">
    <b>Strike ${esc(r.daily_count)}</b> · ${esc(r.work_date)} · ${esc(r.reason || 'Inactive during working hours')}
    <div class="text-xs text-slate-500">${esc(r.created_at ? new Date(r.created_at).toLocaleString('en-IN', { timeZone: 'Asia/Kolkata' }) : '')} · Month ${esc(r.monthly_count || monthlyStrikeCount(userId))}</div>
  </div>`).join('');
}
function profileStrikePanelHtml() {
  if (!isCaller()) return '';
  const daily = dailyStrikeCount(me.id);
  const monthly = monthlyStrikeCount(me.id);
  return `<div class="panel p-4 lg:col-span-2">
    <h3 class="font-semibold mb-3">Strike history</h3>
    <div class="grid grid-cols-2 gap-3 mb-3">
      <div class="rounded-xl bg-slate-50 p-3"><div class="text-xs uppercase tracking-wide text-slate-500">Today</div><div class="mt-1 text-2xl font-extrabold">${daily}</div></div>
      <div class="rounded-xl bg-slate-50 p-3"><div class="text-xs uppercase tracking-wide text-slate-500">This month</div><div class="mt-1 text-2xl font-extrabold">${monthly}</div></div>
    </div>
    ${strikeHistoryHtml(me.id, 10)}
  </div>`;
}

function applyStrikeWarmth() {
  const shell = document.getElementById('app-shell');
  const warm = isCaller() && view === 'dashboard' ? dailyStrikeCount(me.id) : 0;
  document.body.classList.toggle('strike-warm', warm === 2);
  document.body.classList.toggle('strike-warm-hot', warm >= 3);
  if (shell) {
    shell.classList.toggle('strike-warm', warm === 2);
    shell.classList.toggle('strike-warm-hot', warm >= 3);
  }
}

async function loadStrikeHistory() {
  if (!me || typeof db === 'undefined') return;
  const res = await db.from('strike_events').select().order('created_at', { ascending: false }).limit(400);
  if (!res.error) strikeEvents = res.data || [];
  else if (isCaller()) strikeEvents = readLocalStrikes();
  if (isManager()) {
    const locks = await db.from('caller_day_locks').select().eq('work_date', todayStr());
    dayLocks = locks.error ? [] : (locks.data || []);
  }
}
function callerLockedToday(userId) {
  const row = dayLocks.find((r) => r.user_id === userId && r.work_date === todayStr());
  if (row) return !row.unlocked_at;
  return !!(readLocalDayLock(userId) || {}).locked;
}
async function checkCallerDayLock(profile) {
  if (!profile || isManager(profile)) return '';
  const previous = me;
  me = profile;
  try {
    const res = await db.rpc('caller_day_lock_status');
    if (!res.error && res.data) {
      writeLocalDayLock(profile.id, !!res.data.locked);
      if (res.data.locked) return 'You already signed out for today. Ask a manager to unlock your re-login, or sign in on the next working day.';
      return '';
    }
    if (readLocalDayLock(profile.id)?.locked) return 'You already signed out for today. Ask a manager to unlock your re-login, or sign in on the next working day.';
    return '';
  } catch (e) {
    return readLocalDayLock(profile.id)?.locked ? 'You already signed out for today. Ask a manager to unlock your re-login, or sign in on the next working day.' : '';
  } finally {
    me = previous;
  }
}
async function lockCallerDay() {
  if (!me || !isCaller()) return;
  writeLocalDayLock(me.id, true);
  try { await db.rpc('lock_caller_day'); } catch (e) {}
}
async function unlockCallerDay(userId) {
  if (!isManager() || !userId) return;
  const res = await db.rpc('unlock_caller_day', { p_user: userId });
  if (res.error) return toast(missingRpc(res.error) ? 'Run supabase/strike_logout.sql to enable re-login unlock.' : res.error.message, 'error');
  writeLocalDayLock(userId, false);
  dayLocks = dayLocks.map((r) => r.user_id === userId ? { ...r, unlocked_at: new Date().toISOString() } : r);
  toast('Re-login unlocked for ' + userName(userId), 'success');
  if (view === 'team') renderMain();
  if (view === 'users') renderMain();
}

function todayClosedLeads() {
  if (!me) return [];
  const today = todayStr();
  const soldIds = new Set(todayCalls().filter((c) => c.status === 'Closed - Sold').map((c) => c.lead_id));
  return (leads || []).filter((l) => l.assigned_to === me.id && l.status === 'Closed - Sold' && (
    soldIds.has(l.id) || (l.sold_at && istParts(new Date(l.sold_at)).date === today)
  ));
}
function signOutSummary() {
  const calls = typeof todayCalls === 'function' ? todayCalls() : [];
  const missedSet = typeof MISSED_STATUSES !== 'undefined' ? MISSED_STATUSES : new Set(['No Answer', 'Busy', 'Switched Off']);
  const missed = calls.filter((c) => missedSet.has(c.status)).length;
  const attended = Math.max(0, calls.length - missed);
  const positive = calls.filter((c) => c.status === 'Interested').length;
  const closedLeads = todayClosedLeads();
  const converted = closedLeads.length || calls.filter((c) => c.status === 'Closed - Sold').length;
  const amount = closedLeads.reduce((sum, l) => sum + Number(l.premium || 0), 0);
  const strikes = me ? dailyStrikeCount(me.id) : 0;
  const strong = converted > 0 || positive > 0 || attended > 0;
  return {
    calls: calls.length,
    attended,
    missed,
    positive,
    converted,
    amount,
    strikes,
    warn: strikes >= 3,
    good: strikes < 3 && strong
  };
}
function signOutTile(label, value) {
  return `<div class="signout-tile"><span>${label}</span><b>${value}</b></div>`;
}
function clearSignOutTimer() {
  if (signOutTimer) clearInterval(signOutTimer);
  signOutTimer = null;
}
function paintSignOutCountdown() {
  const el = document.getElementById('signout-count');
  if (el) el.textContent = String(Math.max(0, signOutLeft));
}
function showSignOutSummary() {
  const s = signOutSummary();
  signOutLeft = 30;
  const tone = s.warn ? 'signout-card is-warn' : 'signout-card is-good';
  const amount = typeof inr === 'function' ? inr(s.amount) : ('₹' + Number(s.amount || 0));
  openModal(`<div id="signout-summary" class="${tone}">
    <div class="signout-kicker">SIGN-OUT SUMMARY</div>
    <h2 class="signout-title">Today's work summary</h2>
    <p class="signout-copy">You will be redirected to sign in after <b id="signout-count">30</b> seconds.</p>
    <div class="signout-grid">
      ${signOutTile('Total Calls Made', s.calls)}
      ${signOutTile('Attended / Connected Calls', s.attended)}
      ${signOutTile('Not Attended / Missed Calls', s.missed)}
      ${signOutTile('Positive / Interested Calls', s.positive)}
      ${signOutTile('Conversions (Closed Count)', s.converted)}
      ${signOutTile('Business Amount Closed (₹)', amount)}
      ${signOutTile('Strikes Received Today', s.strikes)}
    </div>
    <button type="button" onclick="finishCallerSignOut()" class="signout-exit">Sign out now</button>
  </div>`, true);
  clearSignOutTimer();
  signOutTimer = setInterval(() => {
    signOutLeft -= 1;
    paintSignOutCountdown();
    if (signOutLeft <= 0) finishCallerSignOut();
  }, 1000);
}
function openLogoutConfirm() {
  openModal(`<div id="logout-confirm" class="p-5">
    <h2 class="text-lg font-extrabold">Are you completed work? Confirm to logout.</h2>
    <p class="mt-2 text-sm text-slate-600">Confirming will close today's session and lock telecaller sign-in until the next working day, unless a manager unlocks it.</p>
    <div class="mt-4 flex gap-2">
      <button type="button" onclick="closeModal()" class="btn-ghost flex-1">Cancel</button>
      <button type="button" onclick="confirmCallerLogout()" class="btn-primary flex-1">Confirm</button>
    </div>
  </div>`);
}
async function confirmCallerLogout() {
  if (!me || !isCaller()) return endSession('manual');
  closeModal();
  endingShift = true;
  try {
    if (workServer) {
      const res = await db.rpc('end_work_session', { p_reason: 'manual' });
      if (res.error && /minimum task pending/i.test(res.error.message)) {
        endingShift = false;
        try { await fetchWorkState(); } catch (e) {}
        toast(res.error.message, 'warn');
        renderShell();
        return;
      }
      if (res.error) await db.rpc('mark_logout_attendance');
    } else {
      if (onBreak) await db.rpc('end_break');
      await db.rpc('heartbeat_presence', { p_active: false });
      if (readLocalWork().started_at) writeLocalWork({ ended_at: new Date().toISOString(), idle_paused_at: null });
      await db.rpc('mark_logout_attendance');
    }
  } catch (e) {}
  await lockCallerDay();
  stopTrackers();
  showSignOutSummary();
}
async function finishCallerSignOut() {
  clearSignOutTimer();
  closeModal(true);
  try { await db.auth.signOut({ scope: 'local' }); } catch (e) {}
  resetSessionState();
  loginView('');
}

async function callerLogout() {
  if (!me) return loginView();
  if (!isCaller()) return endSession('manual');
  try { await fetchWorkState(); } catch (e) {}
  const p = workNow();
  if (p.task_pending) {
    paintWorkBanner(true);
    openModal(`<div class="p-5"><div class="rounded-xl bg-amber-50 text-amber-900 ring-1 ring-amber-200 p-4"><h2 class="font-semibold">Minimum task pending</h2><p class="mt-2 text-sm">Complete ${p.remaining_calls} more call${p.remaining_calls === 1 ? '' : 's'} (${p.completed_calls} of ${p.min_calls_required} done) to sign out. If you need to leave now, ask a manager to override today's minimum task.</p></div><button onclick="closeModal()" class="btn-primary mt-4 w-full">Keep working</button></div>`);
    return;
  }
  openLogoutConfirm();
}
