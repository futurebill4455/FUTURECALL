// Floating internal chat for telecallers and managers.
(function (root) {
  const state = {
    open: false,
    view: 'thread',
    peerId: '',
    sendMode: 'broadcast',
    selectedIds: [],
    draft: '',
    messages: [],
    reads: new Set(),
    directory: [],
    unread: 0,
    channel: null,
    beat: null,
    ready: false,
    isSending: false
  };

  function host() {
    let el = document.getElementById('chat-root');
    if (!el) {
      el = document.createElement('div');
      el.id = 'chat-root';
      document.body.appendChild(el);
    }
    return el;
  }
  function isManagerUser() {
    return typeof isManager === 'function' ? isManager() : ['admin', 'manager'].includes(String((typeof me !== 'undefined' && me?.role) || '').toLowerCase());
  }
  function escHtml(value) {
    return typeof esc === 'function' ? esc(value) : String(value || '').replace(/[&<>"']/g, (ch) => ({ '&': '&amp;', '<': '&lt;', '>': '&gt;', '"': '&quot;', "'": '&#39;' }[ch]));
  }
  function preview(text) {
    const s = String(text || '').replace(/\s+/g, ' ').trim();
    return s.length > 72 ? s.slice(0, 69) + '…' : s;
  }
  function when(iso) {
    if (!iso) return '';
    return new Date(iso).toLocaleString('en-IN', { timeZone: 'Asia/Kolkata', hour: '2-digit', minute: '2-digit', day: '2-digit', month: 'short' });
  }
  function nameOf(id) {
    if (typeof userName === 'function') return userName(id);
    const row = state.directory.find((x) => x.id === id);
    return row?.name || 'User';
  }
  function kindLabel(row) {
    return row?.is_broadcast ? '[Broadcast]' : '[Direct]';
  }
  function visibleToMe(row) {
    if (!row || typeof me === 'undefined' || !me) return false;
    if (isManagerUser()) return true;
    if (row.sender_id === me.id || row.receiver_id === me.id) return true;
    return !!(row.is_broadcast && (row.receiver_id == null || row.receiver_id === me.id));
  }
  function isUnread(row) {
    if (!row || typeof me === 'undefined' || !me || row.sender_id === me.id) return false;
    if (row.is_broadcast && row.receiver_id == null) return !state.reads.has(row.id);
    return row.receiver_id === me.id && !row.is_read;
  }
  function recountUnread() {
    state.unread = state.messages.filter((m) => visibleToMe(m) && isUnread(m)).length;
  }
  function captureDraft() {
    if (state.isSending) return;
    const input = document.getElementById('chat-input');
    if (input) state.draft = input.value;
  }
  function sendButton() {
    return document.getElementById('chat-send');
  }
  function setSending(on) {
    state.isSending = !!on;
    const btn = sendButton();
    if (btn) btn.disabled = !!on;
    const input = document.getElementById('chat-input');
    if (input) input.disabled = !!on;
  }
  function clearCompose() {
    state.draft = '';
    const input = document.getElementById('chat-input');
    if (!input) return;
    input.value = '';
    input.style.height = '';
    if (input.tagName === 'TEXTAREA') input.style.height = 'auto';
    try { input.focus(); } catch (e) {}
  }
  async function loadDirectory() {
    if (typeof db === 'undefined' || typeof me === 'undefined' || !me) return;
    const res = await db.rpc('chat_directory');
    if (res.error) {
      state.directory = (typeof users !== 'undefined' ? users : []).filter((u) => u.active && (isManagerUser() ? u.role === 'caller' : (typeof isManagerRole === 'function' ? isManagerRole(u.role) : ['admin', 'manager'].includes(String(u.role || '').toLowerCase())))).map((u) => ({
        id: u.id, name: typeof displayName === 'function' ? displayName(u) : (u.full_name || u.username), role: u.role, online: false, unread: 0
      }));
      return;
    }
    state.directory = res.data || [];
  }
  async function loadMessages() {
    if (typeof db === 'undefined' || typeof me === 'undefined' || !me) return;
    const res = await db.from('messages').select().order('created_at', { ascending: true }).limit(400);
    state.messages = res.error ? [] : (res.data || []).filter(visibleToMe);
    const reads = await db.from('message_reads').select('message_id').eq('user_id', me.id);
    state.reads = new Set((reads.error ? [] : (reads.data || [])).map((r) => r.message_id));
    recountUnread();
  }
  function threadMessages() {
    if (typeof me === 'undefined' || !me) return [];
    if (isManagerUser() && state.peerId) {
      return state.messages.filter((m) =>
        !m.is_broadcast && (
          (m.sender_id === me.id && m.receiver_id === state.peerId) ||
          (m.sender_id === state.peerId && m.receiver_id === me.id)
        )
      );
    }
    const seen = new Set();
    return state.messages.filter((m) => {
      if (!(m.sender_id === me.id || m.receiver_id === me.id || (m.is_broadcast && (m.receiver_id == null || m.receiver_id === me.id)))) return false;
      if (m.sender_id === me.id && !m.is_broadcast) {
        const key = [m.message, String(m.created_at || '').slice(0, 19)].join('|');
        if (seen.has(key)) return false;
        seen.add(key);
      }
      return true;
    });
  }
  function announceHistory() {
    if (typeof me === 'undefined' || !me) return [];
    return state.messages.filter((m) => m.sender_id === me.id);
  }
  function bubbleHtml(m) {
    if (!m || typeof me === 'undefined' || !me) return '';
    const mine = m.sender_id === me.id;
    const readLabel = mine
      ? (m.is_broadcast && m.receiver_id == null ? ' · Sent' : (m.is_read ? ' · Read' : ' · Sent'))
      : (isUnread(m) ? ' · Unread' : ' · Read');
    const target = mine && !m.is_broadcast && m.receiver_id ? ' → ' + escHtml(nameOf(m.receiver_id)) : '';
    return `<article class="chat-bubble ${mine ? 'is-mine' : ''}">
      <div class="chat-meta"><span class="chat-tag ${m.is_broadcast ? 'is-broadcast' : 'is-direct'}">${kindLabel(m)}</span> ${mine ? 'You' : escHtml(nameOf(m.sender_id))}${target} · ${when(m.created_at)}${readLabel}</div>
      <div>${escHtml(m.message)}</div>
    </article>`;
  }
  const ADMIN_TEMPLATES = [
    { group: 'Warnings', text: "Why haven't you started working yet? Please resume active calling immediately." },
    { group: 'Warnings', text: 'You have received 2 strikes today. Please stay active and follow your shift schedule properly.' },
    { group: 'Warnings', text: 'Please keep your break within the allotted time and resume work.' },
    { group: 'Appreciation', text: 'Great job today! Keep up the consistent effort and energy.' },
    { group: 'Appreciation', text: 'Congratulations on your closing / strong performance!' },
    { group: 'Closing', text: "Please share today's closing update: Follow-ups scheduled | Interested leads | Closings completed." },
    { group: 'Closing', text: 'End-of-day reminder: Please submit your pending call feedbacks and closing summary before logging out.' }
  ];
  function templatesHtml() {
    if (!isManagerUser()) return '';
    return `<div class="chat-templates">
      <div class="chat-templates-label">QUICK TEMPLATES</div>
      <div class="chat-template-row">
        ${ADMIN_TEMPLATES.map((t, i) => `<button type="button" title="${escHtml(t.text)}" onclick="ChatWidget.insertTemplate(${i})">${escHtml(t.group)}: ${escHtml(t.text.length > 42 ? t.text.slice(0, 39) + '…' : t.text)}</button>`).join('')}
      </div>
    </div>`;
  }
  function announcePanelHtml() {
    const selected = state.sendMode === 'selected';
    return `<div class="chat-announce">
      <div class="chat-announce-title">Send Message / Announcement</div>
      <div class="chat-toggle" role="tablist" aria-label="Recipient selector">
        <button type="button" class="${state.sendMode === 'broadcast' ? 'is-on' : ''}" onclick="ChatWidget.setMode('broadcast')">All Callers (Broadcast)</button>
        <button type="button" class="${selected ? 'is-on' : ''}" onclick="ChatWidget.setMode('selected')">Individual / Selected Callers</button>
      </div>
      ${selected ? `<div class="chat-checks">${state.directory.map((p) => `
        <label class="chat-check">
          <input type="checkbox" ${state.selectedIds.includes(p.id) ? 'checked' : ''} onchange="ChatWidget.toggleSelect('${p.id}')">
          <span>${escHtml(p.name)}</span>
        </label>`).join('') || '<p class="chat-empty">No active telecallers.</p>'}</div>` : '<p class="chat-hint">This announcement pops up for every telecaller.</p>'}
    </div>`;
  }
  function render() {
    captureDraft();
    const box = host();
    if (typeof me === 'undefined' || !me) {
      box.innerHTML = '';
      return;
    }
    const unread = state.unread;
    const manager = isManagerUser();
    const thread = threadMessages();
    const peer = state.directory.find((x) => x.id === state.peerId);
    const listView = manager && state.view === 'list';
    const title = manager
      ? (state.view === 'thread' && peer ? peer.name : 'Team messages')
      : 'Message Admin';
    document.querySelectorAll('[data-chat-launch]').forEach((btn) => {
      btn.classList.toggle('is-on', !!state.open);
    });
    document.querySelectorAll('[data-chat-unread]').forEach((badge) => {
      badge.textContent = unread > 99 ? '99+' : String(unread || '');
      badge.classList.toggle('hidden', !unread);
    });
    box.innerHTML = `
      ${state.open ? `<section class="chat-drawer" role="dialog" aria-label="Internal chat">
        <header class="chat-head">
          <div>
            <div class="chat-kicker">INTERNAL CHAT</div>
            <div class="chat-title">${escHtml(title)}</div>
          </div>
          <button type="button" class="chat-close" onclick="ChatWidget.toggle()">Close</button>
        </header>
        ${listView ? `${announcePanelHtml()}
        <div class="chat-list">
          ${state.directory.map((p) => `<button type="button" class="chat-person" onclick="ChatWidget.openPeer('${p.id}')">
            <span class="chat-dot ${p.online ? 'is-on' : ''}"></span>
            <span><b>${escHtml(p.name)}</b><small>${p.online ? 'Online' : 'Offline'}</small></span>
            ${p.unread ? `<em>${p.unread}</em>` : ''}
          </button>`).join('') || '<p class="chat-empty">No active telecallers.</p>'}
          <div class="chat-history-label">Sent history</div>
          <div class="chat-mini-history">${announceHistory().slice(-8).map(bubbleHtml).join('') || '<p class="chat-empty">No announcements yet.</p>'}</div>
        </div>
        ${templatesHtml()}
        <form class="chat-compose" onsubmit="ChatWidget.send(event)">
          <input id="chat-input" class="field" maxlength="2000" placeholder="${state.sendMode === 'broadcast' ? 'Announcement for every caller' : 'Message for selected callers'}" autocomplete="off" value="${escHtml(state.draft)}" ${state.isSending ? 'disabled' : ''}>
          <button id="chat-send" class="btn-primary text-sm" type="submit" ${state.isSending ? 'disabled' : ''}>Send</button>
        </form>` : `<div class="chat-body" id="chat-body">
          ${manager ? `<button type="button" class="chat-back" onclick="ChatWidget.showList()">Back to callers</button>` : ''}
          ${thread.map(bubbleHtml).join('') || '<p class="chat-empty">No messages yet.</p>'}
        </div>
        ${templatesHtml()}
        <form class="chat-compose" onsubmit="ChatWidget.send(event)">
          <input id="chat-input" class="field" maxlength="2000" placeholder="Type a message" autocomplete="off" value="${escHtml(state.draft)}" ${state.isSending ? 'disabled' : ''}>
          <button id="chat-send" class="btn-primary text-sm" type="submit" ${state.isSending ? 'disabled' : ''}>Send</button>
        </form>`}
      </section>` : ''}`;
    const body = document.getElementById('chat-body');
    if (body) body.scrollTop = body.scrollHeight;
  }
  async function markOpenRead() {
    if (typeof db === 'undefined' || typeof me === 'undefined' || !me || !state.open) return;
    if (isManagerUser() && state.view === 'list') return;
    const sender = isManagerUser() && state.peerId ? state.peerId : null;
    await db.rpc('mark_chat_read', { p_sender: sender });
    state.messages.forEach((m) => {
      if (m.receiver_id === me.id && (!sender || m.sender_id === sender)) m.is_read = true;
    });
    if (!sender) {
      state.messages.forEach((m) => {
        if (m.is_broadcast && m.receiver_id == null && m.sender_id !== me.id) state.reads.add(m.id);
      });
    }
    recountUnread();
    state.directory.forEach((p) => {
      if (!sender || p.id === sender) p.unread = state.messages.filter((m) => m.receiver_id === me.id && m.sender_id === p.id && !m.is_read && !m.is_broadcast).length;
    });
  }
  async function refresh() {
    await Promise.all([loadDirectory(), loadMessages()]);
    if (state.open) await markOpenRead();
    render();
  }
  function forMe(row) {
    if (!row || typeof me === 'undefined' || !me || row.sender_id === me.id) return false;
    if (row.receiver_id === me.id) return true;
    return !isManagerUser() && !!row.is_broadcast && (row.receiver_id == null || row.receiver_id === me.id);
  }
  function notifyIncoming(row) {
    if (!forMe(row)) return;
    if (typeof unlockReminderAudio === 'function') unlockReminderAudio();
    if (typeof beep === 'function') beep(740, 0.05, 0.16);
    if (typeof toast === 'function') toast(nameOf(row.sender_id) + ': ' + preview(row.message), 'info');
    state.open = true;
    if (isManagerUser()) {
      state.view = 'thread';
      state.peerId = row.sender_id;
    } else {
      state.view = 'thread';
    }
    render();
    markOpenRead().then(render);
  }
  function subscribe() {
    if (typeof db === 'undefined' || typeof me === 'undefined' || !me) return;
    if (state.channel) db.removeChannel(state.channel);
    state.channel = db
      .channel('crm-messages-' + me.id)
      .on('postgres_changes', { event: '*', schema: 'public', table: 'messages' }, async (payload) => {
        const row = payload.new || payload.old;
        if (!row) return;
        if (payload.new && !visibleToMe(payload.new) && payload.eventType !== 'DELETE') return;
        const idx = state.messages.findIndex((m) => m.id === row.id);
        if (payload.eventType === 'DELETE') {
          if (idx >= 0) state.messages.splice(idx, 1);
        } else if (idx >= 0) state.messages[idx] = { ...state.messages[idx], ...payload.new };
        else if (payload.new) state.messages.push(payload.new);
        recountUnread();
        if (payload.eventType === 'INSERT') notifyIncoming(payload.new);
        else render();
        loadDirectory().then(render);
      })
      .on('postgres_changes', { event: '*', schema: 'public', table: 'message_reads' }, async (payload) => {
        const row = payload.new;
        if (row && row.user_id === me.id) state.reads.add(row.message_id);
        recountUnread();
        render();
      })
      .subscribe();
  }
  async function start() {
    if (typeof me === 'undefined' || !me || typeof db === 'undefined') return;
    state.ready = true;
    await db.rpc('touch_chat_presence');
    await refresh();
    subscribe();
    if (state.beat) clearInterval(state.beat);
    state.beat = setInterval(() => {
      if (typeof me === 'undefined' || !me) return;
      db.rpc('touch_chat_presence');
      loadDirectory().then(render);
    }, 30000);
  }
  function stop() {
    state.open = false;
    state.messages = [];
    state.reads = new Set();
    state.directory = [];
    state.unread = 0;
    state.peerId = '';
    state.view = 'thread';
    state.sendMode = 'broadcast';
    state.selectedIds = [];
    state.draft = '';
    state.isSending = false;
    if (state.beat) clearInterval(state.beat);
    state.beat = null;
    if (state.channel && typeof db !== 'undefined') db.removeChannel(state.channel);
    state.channel = null;
    render();
  }
  async function toggle() {
    state.open = !state.open;
    if (state.open) {
      if (isManagerUser() && !state.peerId) state.view = 'list';
      await refresh();
    } else render();
  }
  async function open() {
    state.open = true;
    if (isManagerUser() && !state.peerId) state.view = 'list';
    await refresh();
  }
  function isOpen() { return !!state.open; }
  function unreadCount() { return Number(state.unread) || 0; }
  function showList() {
    state.view = 'list';
    state.peerId = '';
    state.draft = '';
    render();
  }
  async function openPeer(id) {
    state.peerId = id;
    state.view = 'thread';
    state.draft = '';
    await markOpenRead();
    render();
  }
  function setMode(mode) {
    state.sendMode = mode === 'selected' ? 'selected' : 'broadcast';
    render();
  }
  function toggleSelect(id) {
    if (state.selectedIds.includes(id)) state.selectedIds = state.selectedIds.filter((x) => x !== id);
    else state.selectedIds = state.selectedIds.concat(id);
    render();
  }
  function insertTemplate(index) {
    if (!isManagerUser() || state.isSending) return;
    const row = ADMIN_TEMPLATES[Number(index)];
    if (!row) return;
    state.draft = row.text;
    const current = document.getElementById('chat-input');
    if (current) current.value = row.text;
    render();
    const input = document.getElementById('chat-input');
    if (input) {
      input.focus();
      try { input.setSelectionRange(input.value.length, input.value.length); } catch (e) {}
    }
  }
  async function send(ev) {
    ev.preventDefault();
    if (state.isSending) return;
    captureDraft();
    const text = String(state.draft || '').trim();
    if (!text) return;
    const manager = isManagerUser();
    const payload = { p_message: text, p_receiver: null, p_broadcast: false, p_receivers: null };
    if (manager && state.view === 'list') {
      if (state.sendMode === 'broadcast') payload.p_broadcast = true;
      else {
        if (!state.selectedIds.length) {
          if (typeof toast === 'function') toast('Select at least one telecaller', 'error');
          return;
        }
        payload.p_receivers = state.selectedIds;
        if (state.selectedIds.length === 1) payload.p_receiver = state.selectedIds[0];
      }
    } else if (manager && state.view === 'thread') {
      if (!state.peerId) {
        if (typeof toast === 'function') toast('Choose a telecaller first', 'error');
        return;
      }
      payload.p_receiver = state.peerId;
    }
    setSending(true);
    try {
      const res = await db.rpc('send_chat_message', payload);
      if (res.error) {
        if (typeof toast === 'function') toast(res.error.message + ' Run chat_calls.sql in Supabase, then try again.', 'error');
        return;
      }
      clearCompose();
      await refresh();
      clearCompose();
    } finally {
      setSending(false);
      const input = document.getElementById('chat-input');
      if (input) {
        input.disabled = false;
        try { input.focus(); } catch (e) {}
      }
    }
  }

  root.ChatWidget = { start, stop, toggle, open, isOpen, unreadCount, render, showList, openPeer, setMode, toggleSelect, insertTemplate, send, refresh };
})(window);
