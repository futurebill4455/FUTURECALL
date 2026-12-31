// Live call duration timer. Start timestamp is stored so refresh/tab switches stay accurate.
(function (root) {
  const KEY = 'fs_call_timer';

  function readTimer() {
    try { return JSON.parse(localStorage.getItem(KEY) || 'null'); } catch (e) { return null; }
  }
  function writeTimer(value) {
    if (!value) localStorage.removeItem(KEY);
    else localStorage.setItem(KEY, JSON.stringify(value));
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
  function startCallTimer(leadId) {
    if (!leadId || typeof me === 'undefined' || !me) return;
    const current = activeCallTimer();
    if (current && Number(current.leadId) === Number(leadId)) {
      paintCallTimerBar();
      return;
    }
    writeTimer({ userId: me.id, leadId: Number(leadId), startedAt: new Date().toISOString() });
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
    callDurationPayload, formatCallDuration, paintCallTimerBar, tickCallTimer
  };
  root.startCallTimer = startCallTimer;
})(window);
