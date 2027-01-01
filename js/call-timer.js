// Live call duration timer and active-call session persistence.
(function (root) {
  const TIMER_KEY = 'fs_call_timer';

  function istDate() {
    if (typeof todayStr === 'function') return todayStr();
    try {
      return new Intl.DateTimeFormat('en-CA', { timeZone: 'Asia/Kolkata', year: 'numeric', month: '2-digit', day: '2-digit' }).format(new Date());
    } catch (e) {
      return new Date().toISOString().slice(0, 10);
    }
  }
  function currentUserId() {
    return typeof me !== 'undefined' && me ? me.id : '';
  }
  function sessionKey(userId, date) {
    const uid = userId || currentUserId();
    if (!uid) return '';
    return 'fs_call_session_' + uid + '_' + (date || istDate());
  }
  function storeOf(kind) {
    try { return kind === 'session' ? sessionStorage : localStorage; } catch (e) { return null; }
  }
  function readJson(store, key) {
    if (!store || !key) return null;
    try { return JSON.parse(store.getItem(key) || 'null'); } catch (e) { return null; }
  }
  function writeJson(store, key, value) {
    if (!store || !key) return;
    try {
      if (!value) store.removeItem(key);
      else store.setItem(key, JSON.stringify(value));
    } catch (e) {}
  }
  function readTimer() {
    return readJson(storeOf('local'), TIMER_KEY);
  }
  function writeTimer(value) {
    writeJson(storeOf('local'), TIMER_KEY, value);
  }
  function validSession(row) {
    if (!row || !row.activeLeadId || row.feedbackSubmitted) return null;
    const uid = currentUserId();
    if (uid && row.userId && row.userId !== uid) return null;
    if (row.date && row.date !== istDate()) return null;
    return row;
  }
  function readActiveCallSession() {
    const key = sessionKey();
    return validSession(readJson(storeOf('session'), key)) || validSession(readJson(storeOf('local'), key));
  }
  function writeActiveCallSession(row) {
    const key = sessionKey(row && row.userId, row && row.date);
    if (!key) return null;
    writeJson(storeOf('local'), key, row);
    writeJson(storeOf('session'), key, row);
    syncCallSessionRemote(row);
    return row;
  }
  function syncCallSessionRemote(row) {
    if (typeof db === 'undefined' || !db || !currentUserId()) return;
    const leadId = row && !row.feedbackSubmitted ? Number(row.activeLeadId) || null : null;
    Promise.resolve()
      .then(() => db.from('work_sessions').update({ current_lead_id: leadId }).eq('user_id', currentUserId()).eq('work_date', istDate()))
      .catch(() => {});
  }
  function readRawCallSession() {
    const key = sessionKey();
    return readJson(storeOf('session'), key) || readJson(storeOf('local'), key);
  }
  async function hydrateCallSessionFromServer() {
    const raw = readRawCallSession();
    if ((raw && raw.feedbackSubmitted) || readActiveCallSession() || typeof db === 'undefined' || !db || !currentUserId()) return readActiveCallSession();
    try {
      const res = await db.from('work_sessions').select('current_lead_id').eq('user_id', currentUserId()).eq('work_date', istDate()).maybeSingle();
      if (!res.error && res.data && res.data.current_lead_id) {
        persistActiveCallSession(res.data.current_lead_id, 'pending_feedback');
      }
    } catch (e) {}
    return readActiveCallSession();
  }
  function persistActiveCallSession(leadId, status) {
    const uid = currentUserId();
    if (!uid || !leadId) return null;
    const current = readActiveCallSession();
    const timer = activeCallTimer();
    const sameLead = current && Number(current.activeLeadId) === Number(leadId);
    const startedAt = (timer && Number(timer.leadId) === Number(leadId) && timer.startedAt)
      || (sameLead && current.callStartedAt)
      || null;
    const nextStatus = status || (startedAt ? 'in_call' : 'pending_feedback');
    return writeActiveCallSession({
      userId: uid,
      date: istDate(),
      activeLeadId: Number(leadId),
      callStartedAt: startedAt,
      callStatus: nextStatus === 'in_call' ? 'in_call' : 'pending_feedback',
      feedbackSubmitted: false
    });
  }
  function snapshotActiveCallSession() {
    const session = readActiveCallSession();
    if (session) return writeActiveCallSession(session);
    const timer = activeCallTimer();
    if (timer) return persistActiveCallSession(timer.leadId, 'in_call');
    return null;
  }
  function completeActiveCallSession(leadId) {
    const session = readActiveCallSession();
    if (leadId && session && Number(session.activeLeadId) !== Number(leadId)) return;
    const key = sessionKey();
    const done = {
      userId: currentUserId(),
      date: istDate(),
      activeLeadId: session ? session.activeLeadId : Number(leadId) || null,
      callStartedAt: session ? session.callStartedAt : null,
      callStatus: session ? session.callStatus : 'pending_feedback',
      feedbackSubmitted: true
    };
    writeJson(storeOf('local'), key, done);
    writeJson(storeOf('session'), key, done);
    syncCallSessionRemote(done);
    writeTimer(null);
    paintCallTimerBar();
  }
  function clearActiveCallSession() {
    const key = sessionKey();
    writeJson(storeOf('local'), key, null);
    writeJson(storeOf('session'), key, null);
    syncCallSessionRemote(null);
  }
  function feedbackPending() {
    return !!readActiveCallSession();
  }
  function formatCallDuration(total) {
    const s = Math.max(0, Math.floor(Number(total) || 0));
    const m = Math.floor(s / 60);
    return String(m).padStart(2, '0') + ':' + String(s % 60).padStart(2, '0');
  }
  function activeCallTimer() {
    const row = readTimer();
    if (!row || !row.startedAt || !row.leadId) return null;
    if (typeof me !== 'undefined' && me && row.userId && row.userId !== me.id) return null;
    return row;
  }
  function callElapsedSeconds(row = activeCallTimer()) {
    if (!row) return 0;
    return Math.max(0, Math.floor((Date.now() - new Date(row.startedAt).getTime()) / 1000));
  }
  function restoreCallTimer(session = readActiveCallSession()) {
    if (!session || !session.callStartedAt || !session.activeLeadId || typeof me === 'undefined' || !me) return;
    writeTimer({ userId: me.id, leadId: Number(session.activeLeadId), startedAt: session.callStartedAt });
    paintCallTimerBar();
  }
  function startCallTimer(leadId) {
    if (!leadId || typeof me === 'undefined' || !me) return;
    const current = activeCallTimer();
    if (current && Number(current.leadId) === Number(leadId)) {
      persistActiveCallSession(leadId, 'in_call');
      paintCallTimerBar();
      return;
    }
    const startedAt = new Date().toISOString();
    writeTimer({ userId: me.id, leadId: Number(leadId), startedAt });
    persistActiveCallSession(leadId, 'in_call');
    paintCallTimerBar();
  }
  function callDurationPayload(leadId) {
    const row = activeCallTimer();
    if (!row || (leadId && Number(row.leadId) !== Number(leadId))) {
      return { p_call_started_at: null, p_call_ended_at: new Date().toISOString(), p_duration_seconds: 0 };
    }
    const ended = new Date();
    return {
      p_call_started_at: row.startedAt,
      p_call_ended_at: ended.toISOString(),
      p_duration_seconds: Math.max(0, Math.floor((ended.getTime() - new Date(row.startedAt).getTime()) / 1000))
    };
  }
  function stopCallTimer(leadId) {
    const row = activeCallTimer();
    if (!row) return;
    if (leadId && Number(row.leadId) !== Number(leadId)) return;
    writeTimer(null);
    const session = readActiveCallSession();
    if (session && (!leadId || Number(session.activeLeadId) === Number(leadId))) {
      persistActiveCallSession(session.activeLeadId, 'pending_feedback');
    }
    paintCallTimerBar();
  }
  function clearCallTimer() {
    writeTimer(null);
    paintCallTimerBar();
  }
  function paintCallTimerBar() {
    const bar = document.getElementById('call-timer-bar');
    if (!bar) return;
    const row = activeCallTimer();
    if (!row || typeof me === 'undefined' || !me || me.role === 'admin') {
      bar.className = 'hidden';
      bar.innerHTML = '';
      return;
    }
    const lead = (typeof leads !== 'undefined' ? leads : []).find((l) => Number(l.id) === Number(row.leadId)) || {};
    bar.className = 'call-timer-bar';
    bar.innerHTML = `<div class="call-timer-copy"><span class="call-timer-kicker">LIVE CALL</span><b>${lead.name || 'Lead'}</b><span>${lead.phone || ''}</span></div><div class="call-timer-clock" data-live-call-clock>${formatCallDuration(callElapsedSeconds(row))}</div>`;
    document.querySelectorAll('[data-call-clock]').forEach((el) => {
      el.textContent = formatCallDuration(callElapsedSeconds(row));
    });
  }
  function tickCallTimer() {
    const row = activeCallTimer();
    if (!row) return;
    const text = formatCallDuration(callElapsedSeconds(row));
    document.querySelectorAll('[data-live-call-clock], [data-call-clock]').forEach((el) => { el.textContent = text; });
  }

  root.CallTimer = {
    startCallTimer, stopCallTimer, clearCallTimer, activeCallTimer, callElapsedSeconds,
    callDurationPayload, formatCallDuration, paintCallTimerBar, tickCallTimer,
    readActiveCallSession, persistActiveCallSession, snapshotActiveCallSession,
    completeActiveCallSession, clearActiveCallSession, feedbackPending,
    restoreCallTimer, hydrateCallSessionFromServer
  };
  root.startCallTimer = startCallTimer;
})(window);
