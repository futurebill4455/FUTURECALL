// Break-mode popup, Chat/MVP/Profile allowlist, persisted break view, and strike arming.
const BREAK_ALLOW_VIEWS = ['qvp', 'profile'];
let breakPopupOpen = false;
let preBreakView = '';
let strikeArmedAt = 0;
let breakLockBound = false;

function isBreakLocked() {
  return typeof isCaller === 'function' && isCaller() && !!onBreak;
}
function breakViewKey() { return me ? 'fs_view_' + me.id : ''; }
function breakStateKey() { return me ? 'fs_break_' + me.id : ''; }
function istTodaySafe() {
  return typeof todayStr === 'function' ? todayStr() : new Date().toISOString().slice(0, 10);
}
function readBreakState() {
  try {
    const saved = JSON.parse(localStorage.getItem(breakStateKey()) || 'null');
    return saved && saved.date === istTodaySafe() ? saved : { date: istTodaySafe() };
  } catch (e) {
    return { date: istTodaySafe() };
  }
}
function writeBreakState(patch) {
  if (!me) return {};
  const next = { ...readBreakState(), ...patch, date: istTodaySafe() };
  try { localStorage.setItem(breakStateKey(), JSON.stringify(next)); } catch (e) {}
  return next;
}
function persistActiveView() {
  if (!me) return;
  try { localStorage.setItem(breakViewKey(), JSON.stringify({ date: istTodaySafe(), view })); } catch (e) {}
  if (isBreakLocked()) writeBreakState({ view, on_break: true });
}
function restoreActiveView() {
  if (!me) return me?.role === 'admin' ? 'leads' : 'dashboard';
  try {
    const saved = JSON.parse(localStorage.getItem(breakViewKey()) || 'null');
    if (saved && saved.date === istTodaySafe() && saved.view) return saved.view;
  } catch (e) {}
  return me.role === 'admin' ? 'leads' : 'dashboard';
}
function persistBreakSnapshot(extra) {
  if (!me || !isCaller()) return;
  writeBreakState({
    on_break: !!onBreak,
    break_started_at: presence?.break_started_at || readBreakState().break_started_at || null,
    break_ended_at: onBreak ? null : (extra?.break_ended_at || readBreakState().break_ended_at || null),
    break_seconds: typeof breakSecondsNow === 'function' ? breakSecondsNow() : Number(presence?.break_seconds || 0),
    remaining_break_seconds: typeof remainingBreakSeconds === 'function' ? remainingBreakSeconds() : 0,
    view,
    pre_break_view: preBreakView || readBreakState().pre_break_view || '',
    ...extra
  });
}
function restoreBreakSnapshot() {
  const saved = readBreakState();
  if (saved.pre_break_view) preBreakView = saved.pre_break_view;
  if (saved.on_break && saved.view && BREAK_ALLOW_VIEWS.includes(saved.view)) view = saved.view;
  return saved;
}
function armStrikeTimer() {
  lastActivity = Date.now();
  strikeArmedAt = lastActivity;
  if (typeof writeLocalWork === 'function') writeLocalWork({ last_activity: lastActivity, strike_armed_at: strikeArmedAt });
}
function disarmStrikeTimer() {
  strikeArmedAt = 0;
  if (typeof writeLocalWork === 'function') writeLocalWork({ strike_armed_at: 0 });
}
function restoreStrikeArm() {
  const saved = typeof readLocalWork === 'function' ? readLocalWork() : {};
  const armed = Number(saved.strike_armed_at || 0);
  strikeArmedAt = armed && armed <= Date.now() ? armed : 0;
}
function ensureStrikeArmed() {
  if (!me || me.role !== 'caller' || onBreak || !workStarted()) return;
  if (!strikeArmedAt) restoreStrikeArm();
  if (!strikeArmedAt) strikeArmedAt = Number(lastActivity) || Date.now();
}
function canFireIdleStrike() {
  if (!me || me.role !== 'caller' || idleOpen || onBreak || loading || !workStarted()) return false;
  ensureStrikeArmed();
  if (!strikeArmedAt) return false;
  const idleFrom = Math.max(Number(lastActivity) || 0, strikeArmedAt);
  return Date.now() - idleFrom >= idleTimeoutMs();
}
function breakBlocked(message) {
  if (!isBreakLocked()) return false;
  if (typeof toast === 'function') toast(message || 'Only Chat, MVP, and Profile are available during a break.', 'warn');
  showBreakLock(true);
  return true;
}
function callerNavItems() {
  if (isBreakLocked()) {
    return [
      ['chat', 'Chat', 'message-circle'],
      ['qvp', 'MVP', 'target'],
      ['profile', 'Profile', 'user']
    ];
  }
  return [
    ['dashboard', 'My Dashboard', 'layout-dashboard'],
    ['leads', 'My Leads', 'users'],
    ['premium', 'Premium', 'calculator'],
    ['history', 'My Call History', 'phone-call'],
    ['qvp', 'My QVP', 'target'],
    ['profile', 'My Profile', 'user']
  ];
}
function chatLaunchHtml(label) {
  const unread = window.ChatWidget && ChatWidget.unreadCount ? ChatWidget.unreadCount() : 0;
  const open = window.ChatWidget && ChatWidget.isOpen ? ChatWidget.isOpen() : false;
  return `<button type="button" data-chat-launch onclick="openAppChat()" class="chat-launch${open ? ' is-on' : ''}" title="Chat" aria-label="Open chat">
    <i data-lucide="message-circle" class="w-4 h-4"></i>${label ? `<span class="hidden sm:inline">${label}</span>` : ''}
    <span data-chat-unread class="chat-launch-badge${unread ? '' : ' hidden'}">${unread > 99 ? '99+' : unread || ''}</span>
  </button>`;
}
function openAppChat() {
  if (!window.ChatWidget) return toast('Chat is not available.', 'warn');
  ChatWidget.open();
  persistActiveView();
}
function breakAllowButtonsHtml(compact) {
  const chatOn = window.ChatWidget && ChatWidget.isOpen && ChatWidget.isOpen();
  const btn = (id, label, on) => compact
    ? `<button type="button" class="break-allow-btn${on ? ' is-on' : ''}" onclick="${id === 'chat' ? 'openAppChat()' : `setView('${id}')`}">${label}</button>`
    : `<button type="button" class="${on ? 'is-on' : ''}" onclick="${id === 'chat' ? 'openAppChat()' : `setView('${id}')`}">${label}</button>`;
  return `${btn('chat', 'Chat', chatOn)}${btn('qvp', 'MVP', view === 'qvp')}${btn('profile', 'Profile', view === 'profile')}`;
}
function breakBannerHtml() {
  if (!isBreakLocked()) return '';
  const excess = typeof excessBreakSeconds === 'function' ? excessBreakSeconds() : 0;
  return `<div id="break-banner" class="break-banner${excess ? ' is-over' : ''}" role="status">
    <div class="break-banner-stack">
      <div class="break-banner-meta-row">
        <span class="break-banner-kicker">ON BREAK</span>
        <div class="break-banner-meta">Elapsed <b data-break-clock class="tabular">${formatDuration(breakSecondsNow())}</b> · Allowance ${formatHoursMins(allowedBreakMinutes() * 60)}${excess ? ' · Overtime ' + formatDuration(excess) : ''}</div>
      </div>
      <div class="break-banner-countdown">
        <div class="break-banner-countdown-label">Break countdown</div>
        <div class="break-banner-remain"><span data-break-remain>${formatHoursMins(remainingBreakSeconds())}</span> remaining</div>
      </div>
      <div class="break-banner-actions">
        ${breakAllowButtonsHtml(true)}
        <button type="button" class="break-resume-btn" onclick="toggleBreak()">Resume from Break</button>
      </div>
    </div>
  </div>`;
}
function breakLockHtml() {
  const excess = typeof excessBreakSeconds === 'function' ? excessBreakSeconds() : 0;
  return `<div class="break-lock-card" role="dialog" aria-modal="true" aria-labelledby="break-lock-title">
    <div class="page-kicker">BREAK MODE</div>
    <h2 id="break-lock-title" class="text-2xl font-extrabold mt-1">You are on break</h2>
    <div class="break-lock-clock" data-break-clock>${formatDuration(breakSecondsNow())}</div>
    <div class="text-sm text-slate-500">Elapsed break time</div>
    <div class="break-lock-grid">
      <div class="break-lock-stat"><span class="text-xs uppercase tracking-wide text-slate-500">Remaining</span><b data-break-remain>${formatHoursMins(remainingBreakSeconds())}</b></div>
      <div class="break-lock-stat"><span class="text-xs uppercase tracking-wide text-slate-500">Allowance</span><b>${formatHoursMins(allowedBreakMinutes() * 60)}</b></div>
    </div>
    ${excess ? `<div class="mt-3 rounded-xl bg-rose-600 text-white px-3 py-2 text-sm font-semibold">Exceeding Limit Warning · overtime ${formatDuration(excess)}</div>` : ''}
    <div class="break-lock-note">Only <b>Chat</b>, <b>MVP</b>, and <b>Profile</b> are accessible during a break. Leads, calling, estimator, reports, and other modules stay locked until you resume.</div>
    <div class="break-lock-nav">${breakAllowButtonsHtml(false)}</div>
    <button type="button" class="btn-primary" onclick="toggleBreak()">Resume from Break</button>
  </div>`;
}
function paintBreakTimers() {
  if (!isBreakLocked()) return;
  const elapsed = formatDuration(breakSecondsNow());
  const remain = formatHoursMins(remainingBreakSeconds());
  document.querySelectorAll('[data-break-clock]').forEach((el) => { el.textContent = elapsed; });
  document.querySelectorAll('[data-break-remain]').forEach((el) => { el.textContent = remain; });
  persistBreakSnapshot();
}
function showBreakLock(forcePopup) {
  const host = document.getElementById('break-lock');
  if (!host) return;
  if (!isBreakLocked()) {
    host.className = 'hidden';
    host.innerHTML = '';
    if (document.body?.classList) document.body.classList.remove('is-on-break');
    breakPopupOpen = false;
    return;
  }
  if (document.body?.classList) document.body.classList.add('is-on-break');
  if (forcePopup) breakPopupOpen = true;
  if (!breakPopupOpen) {
    host.className = 'hidden';
    host.innerHTML = '';
    return;
  }
  host.className = 'break-lock';
  host.innerHTML = breakLockHtml();
  if (typeof icons === 'function') icons();
}
function hideBreakPopup() {
  breakPopupOpen = false;
  showBreakLock(false);
}
function enterBreakMode() {
  if (!isCaller()) return;
  preBreakView = BREAK_ALLOW_VIEWS.includes(view) ? (preBreakView || 'dashboard') : view;
  if (!BREAK_ALLOW_VIEWS.includes(view)) view = 'qvp';
  persistBreakSnapshot({
    on_break: true,
    break_started_at: presence?.break_started_at || new Date().toISOString(),
    break_ended_at: null,
    pre_break_view: preBreakView,
    view
  });
  persistActiveView();
  disarmStrikeTimer();
  if (window.CallTimer && CallTimer.snapshotActiveCallSession) CallTimer.snapshotActiveCallSession();
  queueOpen = false;
  queueDocked = false;
  if (typeof closeModal === 'function') closeModal(true);
  breakPopupOpen = true;
  showBreakLock(true);
}
function exitBreakMode() {
  const resumeView = preBreakView && !['chat'].includes(preBreakView) ? preBreakView : 'dashboard';
  persistBreakSnapshot({
    on_break: false,
    break_ended_at: new Date().toISOString(),
    remaining_break_seconds: typeof remainingBreakSeconds === 'function' ? remainingBreakSeconds() : 0
  });
  onBreak = false;
  breakPopupOpen = false;
  showBreakLock(false);
  view = resumeView;
  persistActiveView();
  armStrikeTimer();
  if (typeof restoreActiveCallSession === 'function') restoreActiveCallSession();
}
function syncBreakModeFromPresence() {
  if (!isCaller()) {
    showBreakLock(false);
    return;
  }
  restoreBreakSnapshot();
  const shellStale = isBreakLocked() !== !!document.getElementById('break-banner');
  if (onBreak) {
    if (!BREAK_ALLOW_VIEWS.includes(view)) view = 'qvp';
    disarmStrikeTimer();
    persistBreakSnapshot({ on_break: true, break_started_at: presence?.break_started_at || readBreakState().break_started_at });
    if (!document.getElementById('break-banner')) breakPopupOpen = true;
    showBreakLock(breakPopupOpen);
  } else {
    showBreakLock(false);
    if (workStarted() && !idleOpen) ensureStrikeArmed();
  }
  if (shellStale && typeof renderShell === 'function' && me && !loading) renderShell();
}
function guardBreakView(next) {
  if (!isBreakLocked()) return next;
  if (next === 'chat') {
    openAppChat();
    return view;
  }
  if (BREAK_ALLOW_VIEWS.includes(next)) {
    hideBreakPopup();
    return next;
  }
  breakBlocked();
  return BREAK_ALLOW_VIEWS.includes(view) ? view : 'qvp';
}
function bindBreakLock() {
  if (breakLockBound) return;
  breakLockBound = true;
  document.addEventListener('click', (ev) => {
    if (!isBreakLocked()) return;
    const hit = ev.target.closest('a, button, [onclick]');
    if (!hit) return;
    if (hit.closest('#break-lock, #break-banner, #chat-root, .chat-drawer, .chat-launch, [data-chat-launch]')) return;
    if (hit.closest('#main') && (view === 'profile' || view === 'qvp')) return;
    const action = String(hit.getAttribute('onclick') || '');
    if (/toggleBreak\(|logout\(|toggleSidebar\(|openAppChat\(|setView\('qvp'\)|setView\('profile'\)|setView\('chat'\)|ChatWidget\./.test(action)) return;
    if (hit.closest('nav') && /setView\('(qvp|profile|chat)'\)/.test(action)) return;
    ev.preventDefault();
    ev.stopPropagation();
    breakBlocked();
  }, true);
}
