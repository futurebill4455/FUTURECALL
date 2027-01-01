// Telecaller login window, minimum call task, work session, and dual timers.
// Uses the shared globals declared in index.html. All schedules are Asia/Kolkata.
const LOGIN_EARLY_MIN = 5;
let workState = null;
let workServer = false;
let clockSkew = 0;
let workBusy = false;
let endingShift = false;
let followQueueOpen = false;
let deferredReminders = new Set();
let teamWork = [];
let lastWorkSync = 0;
let lastActivitySave = 0;
let idleStrike = 0;
let idleCounted = false;
let workBannerKey = '';
let lastEndCheck = 0;

const isManagerRole = (role) => ['admin', 'manager'].includes(String(role || '').trim().toLowerCase());
const isManager = (u = me) => isManagerRole(u?.role);
// Map every Admin/Manager spelling onto the backend 'admin' role used across the UI.
function normalizeProfile(u) {
  if (!u) return u;
  return { ...u, role: isManagerRole(u.role) ? 'admin' : 'caller' };
}
const isCaller = (u = me) => !!u && !isManager(u);
const nowMs = () => Date.now() + clockSkew;
const nowDate = () => new Date(nowMs());
const istStamp = (date, time) => Date.parse(date + 'T' + (hhmm(time) || '00:00') + ':00+05:30');
const shiftDate = (date, n) => {
  const [y, m, d] = date.split('-').map(Number);
  return new Date(Date.UTC(y, m - 1, d + n)).toISOString().slice(0, 10);
};
const dowOf = (date) => new Date(date + 'T00:00:00Z').getUTCDay();
const missingRpc = (err) => !!err && (err.code === 'PGRST202' || err.code === '42883' || /could not find the function|schema cache/i.test(err.message || ''));

function istClock(ms) {
  return new Date(ms).toLocaleTimeString('en-IN', { timeZone: 'Asia/Kolkata', hour: 'numeric', minute: '2-digit', hour12: true }).toUpperCase() + ' IST';
}
function istDayClock(ms) {
  const day = istParts(new Date(ms)).date;
  const today = todayStr();
  const label = day === today ? 'today' : day === shiftDate(today, 1) ? 'tomorrow'
    : 'on ' + new Date(ms).toLocaleDateString('en-IN', { timeZone: 'Asia/Kolkata', weekday: 'long', day: 'numeric', month: 'short' });
  return label + ' at ' + istClock(ms);
}
function minCallsRequired() {
  const n = Number(settings.min_calls_required);
  return Number.isFinite(n) && n > 0 ? Math.floor(n) : 0;
}

function localWorkKey() { return 'fs_work_' + me.id; }
function readLocalWork() {
  try {
    const saved = JSON.parse(localStorage.getItem(localWorkKey()) || 'null');
    return saved && saved.date === todayStr() ? saved : { date: todayStr() };
  } catch (e) { return { date: todayStr() }; }
}
function writeLocalWork(patch) {
  if (!me) return {};
  const next = { ...readLocalWork(), ...patch, date: todayStr() };
  try { localStorage.setItem(localWorkKey(), JSON.stringify(next)); } catch (e) {}
  return next;
}

// Mirrors work_policy_for() in work_rules.sql so the UI reacts on time between syncs.
function computeWorkPolicy(base = workState || {}) {
  const now = nowMs();
  const today = istParts(new Date(now)).date;
  const days = workingDays();
  const startAt = istStamp(today, settings.shift_start);
  const endAt = istStamp(today, settings.shift_end);
  const openAt = startAt - LOGIN_EARLY_MIN * 60000;
  const phase = !days.includes(dowOf(today)) ? 'off_day' : now < openAt ? 'too_early' : now < startAt ? 'pre_shift' : now < endAt ? 'in_shift' : 'after_shift';
  let nextAt = null;
  for (let i = 0; i <= 7; i++) {
    const d = shiftDate(today, i);
    const at = istStamp(d, settings.shift_start) - LOGIN_EARLY_MIN * 60000;
    if (days.includes(dowOf(d)) && at > now) { nextAt = at; break; }
  }
  const sameDay = !base.work_date || base.work_date === today;
  const b = sameDay ? base : {};
  const done = Number(b.completed_calls || 0);
  const need = !isCaller() ? 0 : workServer && b.min_calls_required != null ? Number(b.min_calls_required) : minCallsRequired();
  const enforced = isCaller() && settings.enforce_calling_hours !== false;
  const started = !!b.started_at;
  const pending = enforced && phase === 'after_shift' && started && done < need && !b.override_at;
  const allowed = !enforced || phase === 'pre_shift' || phase === 'in_shift' || pending;
  return {
    ...b,
    work_date: today,
    phase,
    enforced,
    allowed,
    can_call: !enforced || phase === 'in_shift' || pending,
    reason: !isCaller() ? 'exempt' : !enforced ? 'disabled' : pending ? 'task_pending' : allowed ? 'ok' : phase,
    login_opens_at: new Date(openAt).toISOString(),
    shift_starts_at: new Date(startAt).toISOString(),
    shift_ends_at: new Date(endAt).toISOString(),
    next_login_at: nextAt ? new Date(nextAt).toISOString() : null,
    completed_calls: done,
    min_calls_required: need,
    remaining_calls: Math.max(0, need - done),
    task_pending: pending,
    should_logout: enforced && phase === 'after_shift' && !pending,
    session_open: started && !b.ended_at
  };
}
function localWorkPolicy(done) {
  const l = readLocalWork();
  return computeWorkPolicy({
    work_date: l.date,
    started_at: l.started_at || null,
    ended_at: l.ended_at || null,
    idle_paused_at: l.idle_paused_at || null,
    completed_calls: done != null ? done : Number(workState?.completed_calls || 0)
  });
}
function applyWorkState(state) {
  if (!state || !isCaller()) return;
  if (state.server_now) clockSkew = Date.parse(state.server_now) - Date.now();
  workState = state;
  lastWorkSync = Date.now();
}
async function fetchWorkState() {
  if (!isCaller()) return computeWorkPolicy({});
  const res = await db.rpc('get_work_state');
  if (!res.error && res.data) {
    workServer = true;
    applyWorkState(res.data);
    return workState;
  }
  if (res.error && !missingRpc(res.error)) throw res.error;
  workServer = false;
  const count = await db.from('calls').select('id', { count: 'exact', head: true }).eq('caller', me.id).gte('at', todayStr() + 'T00:00:00+05:30');
  applyWorkState(localWorkPolicy(count.error ? Number(workState?.completed_calls || 0) : Number(count.count || 0)));
  return workState;
}
const workNow = () => computeWorkPolicy(workState || {});
const workStarted = () => isCaller() && !!workState?.session_open && workState.work_date === todayStr();

function loginBlockMessage(p) {
  const next = p.next_login_at ? istDayClock(Date.parse(p.next_login_at)) : '';
  const opens = istClock(Date.parse(p.login_opens_at));
  const starts = istClock(Date.parse(p.shift_starts_at));
  const ends = istClock(Date.parse(p.shift_ends_at));
  if (p.reason === 'too_early') return `It's too early to sign in. You can sign in from ${opens} today, ${LOGIN_EARLY_MIN} minutes before your shift starts at ${starts}.`;
  const tail = next ? ` You can sign in again ${next}.` : ' No working days are configured. Contact your manager.';
  if (p.reason === 'off_day') return 'Today is not a working day.' + tail;
  return `Today's shift ended at ${ends}.` + tail;
}
// Returns an error message when this user may not enter, otherwise ''.
async function checkLoginWindow(profile) {
  if (!isCaller(profile)) return '';
  const previous = me;
  me = profile;
  try {
    const res = await db.from('crm_settings').select().eq('id', 1).maybeSingle();
    if (res.error) throw res.error;
    if (res.data) settings = { ...DEFAULT_SETTINGS, ...res.data };
    const state = await fetchWorkState();
    if (!state.allowed) return loginBlockMessage(state);
    if (typeof checkCallerDayLock === 'function') return await checkCallerDayLock(profile);
    return '';
  } catch (e) {
    return 'Could not check your shift timings. Check your internet connection and try again.';
  } finally {
    me = previous;
  }
}

function shiftSecondsNow() {
  if (!workState?.started_at || workState.work_date !== todayStr()) return 0;
  const end = workState.ended_at ? Date.parse(workState.ended_at) : nowMs();
  return Math.max(0, Math.floor((end - Date.parse(workState.started_at)) / 1000));
}
function activeTimerState() {
  if (onBreak) return 'Paused · on break';
  if (idleOpen) return 'Paused · inactive';
  return presenceOnline() ? 'Running' : 'Paused';
}
function taskProgressLabel() {
  const p = workNow();
  return p.min_calls_required ? `${p.completed_calls} / ${p.min_calls_required} calls` : `${p.completed_calls} calls`;
}
function taskRemainingLabel(p = workNow()) {
  return !p.min_calls_required ? 'No minimum set' : p.remaining_calls ? p.remaining_calls + ' remaining' : 'Target met';
}
function workTimersHtml(compact) {
  if (!workStarted()) return '';
  const size = compact ? 'text-lg' : 'text-2xl sm:text-3xl';
  const cell = (label, attr, value, subAttr, sub) => `<div class="work-timer-cell ${compact ? 'p-2' : 'p-3 sm:p-4'}">
      <div class="text-[10px] sm:text-xs font-semibold uppercase tracking-wide text-slate-500">${label}</div>
      <div ${attr} class="mt-1 ${size} font-extrabold tabular text-ink">${value}</div>
      <div ${subAttr} class="text-[11px] text-slate-500">${esc(sub)}</div>
    </div>`;
  return `<div class="work-timers grid grid-cols-2 gap-2 sm:gap-3 ${compact ? 'mb-3' : 'mb-4'}">
    ${cell('Work Time', 'data-shift-clock', formatDuration(shiftSecondsNow()), '', 'Started ' + istClock(Date.parse(workState.started_at)))}
    ${cell('Active Worked Time', 'data-active-clock', formatDuration(workingSecondsNow()), 'data-active-state', activeTimerState())}
  </div>`;
}
function paintWorkTimers() {
  if (!isCaller()) return;
  const shift = formatDuration(shiftSecondsNow());
  const active = formatDuration(workingSecondsNow());
  document.querySelectorAll('[data-shift-clock]').forEach((el) => { el.textContent = shift; });
  document.querySelectorAll('[data-active-clock]').forEach((el) => { el.textContent = active; });
  document.querySelectorAll('[data-active-state]').forEach((el) => { el.textContent = activeTimerState(); });
  document.querySelectorAll('[data-task-progress]').forEach((el) => { el.textContent = taskProgressLabel(); });
  const card = $('task-progress');
  if (card) {
    const p = workNow();
    card.textContent = p.completed_calls + (p.min_calls_required ? ' / ' + p.min_calls_required : '');
    const sub = $('task-remaining');
    if (sub) sub.textContent = taskRemainingLabel(p);
  }
}
function taskPendingHtml() {
  if (!isCaller() || !workState) return '';
  const p = workNow();
  if (!p.task_pending) return '';
  return `<div class="task-lock-banner" role="status">
    <div class="min-w-0 flex-1">
      <div class="font-extrabold">Minimum task pending · ${p.remaining_calls} call${p.remaining_calls === 1 ? '' : 's'} remaining</div>
      <div class="text-xs sm:text-sm mt-0.5">Your shift ended at ${istClock(Date.parse(p.shift_ends_at))}. You have completed ${p.completed_calls} of ${p.min_calls_required} calls. You will be signed out automatically once the minimum is met, or when a manager overrides it.</div>
    </div>
    <button onclick="startWork()" class="rounded-xl bg-white text-amber-900 px-3 py-2 text-sm font-semibold">${workStarted() ? 'Continue calling' : 'Start Work'}</button>
  </div>`;
}
function paintWorkBanner(force) {
  const box = $('work-banner');
  if (!box || !isCaller()) return;
  const p = workNow();
  const key = [p.task_pending, p.remaining_calls, workStarted(), view].join('|');
  if (!force && key === workBannerKey) return;
  workBannerKey = key;
  const strip = workStarted() && view !== 'dashboard'
    ? `<div class="flex flex-wrap items-center gap-x-4 gap-y-1 rounded-xl bg-white ring-1 ring-slate-200 px-3 py-2 text-xs text-slate-600 mb-2">
        <span>Work Time <b data-shift-clock class="tabular text-ink">${formatDuration(shiftSecondsNow())}</b></span>
        <span>Active Worked Time <b data-active-clock class="tabular text-ink">${formatDuration(workingSecondsNow())}</b></span>
        <span data-active-state>${esc(activeTimerState())}</span>
        <span>Task <b data-task-progress class="tabular text-ink">${esc(taskProgressLabel())}</b></span>
      </div>` : '';
  const pending = taskPendingHtml();
  box.className = strip || pending ? 'px-3 sm:px-5 pt-3' : '';
  box.innerHTML = pending + strip;
  const slot = $('queue-task-lock');
  if (slot) slot.innerHTML = pending ? `<div class="task-lock-banner mb-3 text-sm font-semibold">Minimum task pending · ${p.remaining_calls} call${p.remaining_calls === 1 ? '' : 's'} remaining (${p.completed_calls}/${p.min_calls_required})</div>` : '';
}

function applyPresence(data) {
  if (!data || !isCaller()) return;
  presence = data;
  presenceTick = Date.now();
  if (typeof presence.on_break === 'boolean') onBreak = presence.on_break;
  if (data.work) { workServer = true; applyWorkState(data.work); }
  else if (!workServer && isCaller()) applyWorkState(localWorkPolicy());
}

function callingBlockReason() {
  if (!isCaller()) return '';
  const p = workNow();
  if (!p.can_call) {
    return p.phase === 'pre_shift' || p.phase === 'too_early'
      ? 'Calling opens when your shift starts at ' + istClock(Date.parse(p.shift_starts_at)) + '.'
      : 'Calling is allowed only during working hours';
  }
  if (!workStarted()) return 'Click Start Work on your dashboard before logging calls.';
  if (onBreak) return 'Resume from your break before logging calls.';
  return '';
}

async function afterCallLogged() {
  if (!isCaller()) { await db.rpc('bump_attendance_calls'); return false; }
  if (workState) workState = { ...workState, completed_calls: Number(workState.completed_calls || 0) + 1 };
  await db.rpc('bump_attendance_calls');
  markActive(true);
  await heartbeat(true);
  if (!workServer && isCaller()) {
    try { await fetchWorkState(); } catch (e) {}
  }
  paintWorkTimers();
  paintWorkBanner();
  return enforceShiftEnd();
}

async function enforceShiftEnd() {
  if (!isCaller() || !workState || endingShift) return endingShift;
  const p = workNow();
  if (!p.enforced) return false;
  const stale = workState.work_date !== p.work_date;
  if (!p.should_logout && !(stale && !p.allowed)) return false;
  endingShift = true;
  lastEndCheck = Date.now();
  try {
    const fresh = await fetchWorkState();
    if (!me) return true;
    if (!isCaller()) { endingShift = false; return false; }
    if (fresh.allowed) { endingShift = false; paintWorkBanner(true); return false; }
    const done = Number(fresh.completed_calls || 0);
    const need = Number(fresh.min_calls_required || 0);
    let message;
    if (fresh.phase !== 'after_shift') message = loginBlockMessage(fresh);
    else if (fresh.override_at) message = 'A manager released you from today\'s minimum task. You have been signed out.';
    else if (need && done >= need) message = `Shift complete. You finished ${done} of ${need} required calls and were signed out automatically.`;
    else message = 'Your shift has ended and you were signed out automatically.';
    await endSession('auto', message);
    return true;
  } catch (e) {
    endingShift = false;
    return false;
  }
}

function tickWork() {
  if (!isCaller() || !workState || endingShift) return;
  const p = workNow();
  if (p.should_logout || (p.enforced && !p.allowed && workState.work_date !== p.work_date)) {
    if (!savingCall && Date.now() - lastEndCheck > 5000) enforceShiftEnd();
    return;
  }
  if (p.task_pending && Date.now() - lastWorkSync > 15000) {
    lastWorkSync = Date.now();
    syncWorkSettings();
  }
  paintWorkBanner();
}
async function syncWorkSettings() {
  if (!isCaller()) return;
  const uid = me.id;
  const res = await db.from('crm_settings').select().eq('id', 1).maybeSingle();
  if (!me || me.id !== uid) return;
  if (!res.error && res.data) settings = { ...DEFAULT_SETTINGS, ...res.data };
  try { await fetchWorkState(); } catch (e) {}
  paintWorkBanner();
}

function rememberActivity() {
  if (!isCaller() || Date.now() - lastActivitySave < 5000) return;
  lastActivitySave = Date.now();
  writeLocalWork({ last_activity: lastActivity });
}
function restoreActivity() {
  const saved = Number(readLocalWork().last_activity || 0);
  lastActivity = saved && saved <= Date.now() ? saved : Date.now();
}

async function beginWorkSession() {
  if (!isCaller()) return false;
  if (workServer) {
    const res = await db.rpc('start_work_session');
    if (res.error) { toast(res.error.message, 'error'); return false; }
    applyPresence(res.data);
  } else {
    const p = workNow();
    if (!p.allowed) { toast(loginBlockMessage(p), 'error'); return false; }
    const l = readLocalWork();
    writeLocalWork({ started_at: l.started_at || new Date().toISOString(), ended_at: null, idle_paused_at: null });
    applyWorkState(localWorkPolicy());
    await heartbeat(true);
  }
  lastActivity = Date.now();
  writeLocalWork({ last_activity: lastActivity });
  if (typeof armStrikeTimer === 'function') armStrikeTimer();
  return true;
}

// ---------- Start Work follow-up queue ----------
function pendingFollowUps() {
  if (!isCaller()) return [];
  const today = todayStr();
  return leads.filter((l) => {
    if (l.assigned_to !== me.id || closed(l) || !l.follow_up || l.follow_up > today) return false;
    if (l.snoozed_until && Date.parse(l.snoozed_until) > nowMs()) return false;
    // Already worked today after its slot passed.
    if (l.last_called && leadDay(l.last_called) === today && followUpIsDue(l)) {
      const c = istParts(new Date(l.last_called));
      if (c.date + 'T' + c.time >= followUpDueAt(l)) return false;
    }
    return true;
  }).sort((a, b) => followUpDueAt(a).localeCompare(followUpDueAt(b)));
}
function showStartFollowUps() {
  const rows = pendingFollowUps();
  if (!rows.length) return false;
  followQueueOpen = true;
  const today = todayStr();
  openModal(`<div id="start-followups" class="followup-start">
    <div class="followup-start-head">
      <div class="text-[11px] font-bold tracking-[0.16em] uppercase opacity-90">Follow-ups first</div>
      <h2 class="text-xl sm:text-2xl font-extrabold mt-1">${rows.length} pending follow-up${rows.length === 1 ? '' : 's'}</h2>
      <p class="text-sm mt-1 opacity-95">Handle these overdue and due follow-ups before your regular calls.</p>
    </div>
    <div class="p-4 space-y-2 max-h-[50vh] overflow-y-auto">
      ${rows.map((l) => `<div class="followup-start-row">
        <div class="min-w-0 flex-1">
          <div class="flex flex-wrap items-center gap-2"><b class="truncate">${esc(l.name || 'Lead')}</b>
            <span class="rounded-full px-2 py-0.5 text-[11px] font-bold ${l.follow_up < today ? 'bg-rose-600 text-white' : followUpIsDue(l) ? 'bg-emerald-700 text-white' : 'bg-white text-emerald-800 ring-1 ring-emerald-300'}">${l.follow_up < today ? 'Overdue' : followUpIsDue(l) ? 'Due now' : 'Later today'}</span></div>
          <div class="text-xs text-emerald-950 mt-1">${esc(l.phone)} · ${esc(l.product || '—')} · ${esc(l.follow_up)} ${esc(istClock(istStamp(l.follow_up, hhmm(l.follow_up_time) || defaultFollowUpTime())))}</div>
          ${l.remarks ? `<div class="text-xs text-slate-600 mt-0.5 break-words">${esc(l.remarks)}</div>` : ''}
        </div>
        <button onclick="continueToQueue(${l.id})" class="rounded-xl bg-emerald-700 text-white px-3 py-2 text-sm font-semibold">Call now</button>
      </div>`).join('')}
    </div>
    <div class="p-4 pt-0 flex flex-col sm:flex-row gap-2">
      <button onclick="continueToQueue()" class="flex-1 rounded-xl bg-emerald-700 hover:bg-emerald-800 text-white py-2.5 font-semibold">Start with follow-ups</button>
      <button onclick="continueToQueue(null, true)" class="btn-ghost flex-1">Skip to regular calls</button>
    </div>
  </div>`, true);
  return true;
}
function continueToQueue(firstId, skip) {
  const pending = pendingFollowUps().map((l) => ({ ...l, lead_type: 'Follow-up', queue_rank: 1 }));
  const ids = new Set(pending.map((l) => l.id));
  const rest = queueRows.filter((l) => !ids.has(l.id) && !(skip && l.lead_type === 'Follow-up'));
  if (skip) {
    queueRows = typeof orderQueueRows === 'function' ? orderQueueRows(rest) : rest;
  } else {
    pending.forEach((l) => { if (followUpIsDue(l)) deferredReminders.add(followUpSlotKey(l)); });
    queueRows = typeof orderQueueRows === 'function' ? orderQueueRows([...pending, ...rest]) : [...pending, ...rest];
    if (firstId) queueRows.sort((a, b) => (b.id === firstId) - (a.id === firstId));
  }
  followQueueOpen = false;
  openQueueFromStart();
}
function openQueueFromStart() {
  if (!queueRows.length) {
    queueOpen = false;
    closeModal(true);
    toast('Work started. No leads in your queue right now.', 'info');
    renderMain();
  } else if (typeof restoreActiveCallSession === 'function' && restoreActiveCallSession()) {
    /* keep the in-progress lead instead of jumping to a fresh queue card */
  } else {
    queueIndex = 0;
    queueOpen = true;
    openQueueCard();
  }
  checkFollowUpReminders();
}
function leaveQueue() {
  if (typeof feedbackGateActive === 'function' && feedbackGateActive()) {
    toast('Submit call feedback before leaving this lead', 'warn');
    return;
  }
  queueOpen = false;
  deferredReminders.clear();
  closeModal(true);
  renderShell();
  checkFollowUpReminders();
}

// ---------- Manager override ----------
function teamWorkPanelHtml() {
  return `<div class="panel p-4 lg:col-span-2">
    <div class="flex flex-wrap items-center justify-between gap-2 mb-1">
      <h2 class="font-semibold">Today's minimum task &amp; override</h2>
      <button onclick="loadTeamWork()" class="btn-ghost text-sm">Refresh</button>
    </div>
    <p class="text-xs text-slate-500 mb-3">Override releases a telecaller from today's minimum. After shift end they are signed out automatically.</p>
    <div id="team-work" class="text-sm text-slate-500">Loading…</div>
  </div>`;
}
async function loadTeamWork() {
  if (!isManager() || !$('team-work')) return;
  const res = await db.rpc('get_team_work_state');
  const box = $('team-work');
  if (!box) return;
  if (res.error) {
    box.textContent = missingRpc(res.error) ? 'Run work_rules.sql in the Supabase SQL editor to enable the minimum task and overrides.' : res.error.message;
    return;
  }
  teamWork = res.data || [];
  box.innerHTML = teamWork.length ? `<div class="table-wrap"><table class="data-table"><thead><tr><th>Telecaller</th><th>Started</th><th>Calls</th><th>Status</th><th></th></tr></thead><tbody>
    ${teamWork.map((w) => {
      const status = w.override_at ? 'Overridden' : w.task_pending ? 'Minimum task pending' : w.session_open ? (w.idle_paused_at ? 'Idle' : 'Working') : w.ended_at ? 'Signed out' : 'Not started';
      const tone = w.task_pending ? 'bg-amber-100 text-amber-900' : w.session_open ? 'bg-emerald-50 text-emerald-700' : 'bg-slate-100 text-slate-600';
      return `<tr><td class="font-medium">${esc(userName(w.user_id))}</td><td>${w.started_at ? esc(istClock(Date.parse(w.started_at))) : '—'}</td>
        <td class="tabular">${Number(w.completed_calls || 0)} / ${Number(w.min_calls_required || 0)}</td>
        <td><span class="rounded-full px-2 py-0.5 text-xs font-semibold ${tone}">${status}</span>${w.override_reason ? ` <span class="text-xs text-slate-500">${esc(w.override_reason)}</span>` : ''}</td>
        <td>${w.override_at ? '' : `<button onclick="confirmTaskOverride('${esc(w.user_id)}')" class="text-brand font-semibold">Override</button>`}</td></tr>`;
    }).join('')}</tbody></table></div>` : 'No active telecallers.';
}
function confirmTaskOverride(id) {
  if (!isManager()) return;
  openModal(`<div class="p-5">
    <h2 class="text-lg font-semibold">Override minimum task?</h2>
    <p class="mt-2 text-sm text-slate-600">${esc(userName(id))} will be released from today's minimum call task and signed out after shift end.</p>
    <input id="override-reason" class="field mt-3" placeholder="Reason (optional)">
    <div class="mt-4 flex gap-2">
      <button onclick="closeModal()" class="btn-ghost flex-1">Cancel</button>
      <button onclick="saveTaskOverride('${esc(id)}')" class="btn-primary flex-1">Override</button>
    </div>
  </div>`);
}
async function saveTaskOverride(id) {
  const res = await db.rpc('override_min_task', { p_user: id, p_reason: $('override-reason')?.value.trim() || null });
  if (res.error) return toast(res.error.message, 'error');
  closeModal();
  toast('Minimum task overridden for ' + userName(id), 'success');
  loadTeamWork();
}

function resetWorkState() {
  workState = null;
  workServer = false;
  clockSkew = 0;
  workBusy = false;
  endingShift = false;
  followQueueOpen = false;
  deferredReminders = new Set();
  teamWork = [];
  workBannerKey = '';
  idleStrike = 0;
  idleCounted = false;
  lastWorkSync = 0;
  lastActivitySave = 0;
  lastEndCheck = 0;
}
