// Renders one quote as a PNG with the agency footer and shares it with a text summary.
(function (root, factory) {
  if (typeof module === 'object' && module.exports) module.exports = factory();
  else root.HealthShare = factory();
})(typeof self !== 'undefined' ? self : this, function () {
  const W = 720, PAD = 44, SCALE = 2;
  const FONT = 'Manrope, "Segoe UI", Roboto, Arial, sans-serif';
  const TONE = { good: ['#DCFCE7', '#15803D', 'M5 12.5l4.5 4.5L19 7.5'], plus: ['#EAF0FF', '#1E5EFF', 'M12 6v12M6 12h12'], warn: ['#FEF3C7', '#B45309', 'M12 6v8M12 18h.01'], muted: ['#E2E8F0', '#64748B', 'M7 12h10'] };
  const cache = new Map();

  function loadImage(src, cors) {
    if (!src) return Promise.resolve(null);
    if (cache.has(src)) return cache.get(src);
    const p = new Promise((done) => {
      const img = new Image();
      const t = setTimeout(() => done(null), 4000);
      if (cors) img.crossOrigin = 'anonymous';
      img.onload = () => { clearTimeout(t); done(img.naturalWidth ? img : null); };
      img.onerror = () => { clearTimeout(t); cache.delete(src); done(null); };
      img.src = src;
    });
    cache.set(src, p);
    return p;
  }
  const svgSrc = (svg) => 'data:image/svg+xml;charset=utf-8,' + encodeURIComponent(svg.replace('<svg ', '<svg xmlns="http://www.w3.org/2000/svg" width="96" height="96" '));

  function rr(c, x, y, w, h, r) {
    c.beginPath(); c.moveTo(x + r, y); c.arcTo(x + w, y, x + w, y + h, r); c.arcTo(x + w, y + h, x, y + h, r);
    c.arcTo(x, y + h, x, y, r); c.arcTo(x, y, x + w, y, r); c.closePath();
  }
  const font = (c, size, weight) => { c.font = (weight || 500) + ' ' + size + 'px ' + FONT; };
  function wrap(c, text, max) {
    const lines = []; let line = '';
    String(text || '').split(/\s+/).filter(Boolean).forEach((w) => {
      const t = line ? line + ' ' + w : w;
      if (line && c.measureText(t).width > max) { lines.push(line); line = w; } else line = t;
    });
    if (line) lines.push(line);
    return lines;
  }
  function fit(c, text, max, size, weight) {
    font(c, size, weight);
    while (size > 12 && c.measureText(text).width > max) font(c, --size, weight);
    return size;
  }
  function contain(c, img, x, y, w, h, align) {
    const s = Math.min(w / img.naturalWidth, h / img.naturalHeight), iw = img.naturalWidth * s, ih = img.naturalHeight * s;
    c.drawImage(img, align === 'left' ? x : x + (w - iw) / 2, y + (h - ih) / 2, iw, ih);
  }
  function phoneText(p) {
    const d = String(p || '').replace(/\D/g, '');
    const n = d.length === 12 && d.startsWith('91') ? d.slice(2) : d;
    return n.length === 10 ? '+91 ' + n.slice(0, 5) + ' ' + n.slice(5) : String(p || '');
  }

  // Draws the card and returns its height. With draw=false it only measures.
  function paint(c, m, img, H, draw) {
    const inner = W - PAD * 2;
    const text = (t, x, y, color) => { if (draw) { c.fillStyle = color; c.fillText(t, x, y); } };
    const box = (x, y, w, h, r, fill, stroke) => { if (!draw) return; rr(c, x, y, w, h, r); c.fillStyle = fill; c.fill(); if (stroke) { c.strokeStyle = stroke; c.lineWidth = 1.5; c.stroke(); } };
    c.textBaseline = 'alphabetic'; c.textAlign = 'left';
    if (draw) {
      c.fillStyle = '#fff'; c.fillRect(0, 0, W, H);
      const g = c.createLinearGradient(0, 0, 0, 340); g.addColorStop(0, m.tint); g.addColorStop(1, '#fff');
      c.fillStyle = g; c.fillRect(0, 0, W, 340);
      c.fillStyle = m.accent; c.fillRect(0, 0, W, 8);
    }
    let y = PAD;
    if (img.logo) {
      const lw = Math.min(220, Math.max(64, 56 * img.logo.naturalWidth / img.logo.naturalHeight));
      box(PAD, y, lw + 28, 80, 16, m.logoBg || '#fff', '#E2E8F0');
      if (draw) contain(c, img.logo, PAD + 14, y + 12, lw, 56);
    } else {
      box(PAD, y, 80, 80, 16, '#EAF0FF');
      font(c, 28, 800); c.textAlign = 'center'; text(m.insurer.slice(0, 2).toUpperCase(), PAD + 40, y + 50, '#1E5EFF'); c.textAlign = 'left';
    }
    font(c, 14, 700); c.textAlign = 'right';
    text('HEALTH INSURANCE QUOTE', W - PAD, y + 34, '#475569');
    font(c, 14, 500); text(m.date, W - PAD, y + 56, '#64748B'); c.textAlign = 'left';
    y += 80 + 40;
    font(c, 19, 700); text(m.insurer + (m.tag ? '  ·  ' + m.tag : ''), PAD, y, '#1E5EFF');
    y += 40; font(c, 32, 800);
    wrap(c, m.plan, inner).forEach((l, i) => { if (i) y += 40; text(l, PAD, y, '#0F172A'); });
    y += 26;

    const notes = []; font(c, 15, 600); if (m.note) notes.push(...wrap(c, m.note, inner - 48));
    const ph = 156 + notes.length * 22;
    box(PAD, y, inner, ph, 20, '#F8FAFC', '#E2E8F0');
    font(c, 15, 700); text('ANNUAL PREMIUM', PAD + 24, y + 38, '#64748B');
    if (m.amount) {
      font(c, 54, 800); const aw = c.measureText(m.amount).width; text(m.amount, PAD + 24, y + 98, '#0F172A');
      font(c, 22, 600); text('/ yr', PAD + 34 + aw, y + 98, '#64748B');
      font(c, 14, 700); const gw = c.measureText(m.gst).width + 24;
      box(PAD + 24, y + 112, gw, 26, 13, m.gstWarn ? '#FEF3C7' : '#E2E8F0'); text(m.gst, PAD + 36, y + 130, m.gstWarn ? '#92400E' : '#475569');
    } else { font(c, 40, 800); text(m.alt, PAD + 24, y + 94, '#334155'); font(c, 17, 500); text(m.altNote, PAD + 24, y + 128, '#64748B'); }
    font(c, 15, 600); notes.forEach((l, i) => text(l, PAD + 24, y + 162 + i * 22, '#92400E'));
    y += ph + 22;

    font(c, 16, 600); let x = PAD;
    m.chips.forEach((t) => {
      const w = c.measureText(t).width + 30;
      if (x > PAD && x + w > W - PAD) { x = PAD; y += 44; }
      box(x, y, w, 34, 17, '#EEF3FF'); text(t, x + 15, y + 23, '#1E3A8A'); x += w + 10;
    });
    y += 34 + 30;
    if (draw) { c.fillStyle = '#E2E8F0'; c.fillRect(PAD, y, inner, 1.5); }
    y += 40; font(c, 20, 800); text('Key features', PAD, y, '#0F172A'); y += 22;
    m.features.forEach((f) => {
      const [bg, fg, path] = TONE[f.tone] || TONE.muted;
      if (draw) {
        c.fillStyle = bg; c.beginPath(); c.arc(PAD + 13, y + 13, 13, 0, Math.PI * 2); c.fill();
        c.save(); c.translate(PAD + 4, y + 4); c.scale(0.75, 0.75); c.strokeStyle = fg; c.lineWidth = 3.2; c.lineCap = c.lineJoin = 'round'; c.stroke(new Path2D(path)); c.restore();
      }
      font(c, 18, 500);
      const lines = wrap(c, f.text, inner - 42);
      lines.forEach((l, i) => text(l, PAD + 42, y + 19 + i * 26, '#334155'));
      y += lines.length * 26 + 14;
    });
    y += 10; font(c, 13, 500);
    wrap(c, DISCLAIMER, inner).forEach((l) => { y += 19; text(l, PAD, y, '#94A3B8'); });
    y += 30;

    // Agency footer, drawn only on the exported image.
    const b = m.brand;
    const agent = [b.agentName, phoneText(b.agentPhone)].filter(Boolean).join('  ·  ');
    const fh = agent ? 150 : 116;
    if (draw) {
      const g = c.createLinearGradient(0, y, W, y + fh); g.addColorStop(0, '#12307F'); g.addColorStop(1, '#1E5EFF');
      c.fillStyle = g; c.fillRect(0, y, W, fh);
      box(PAD, y + 28, 60, 60, 16, img.agency ? '#fff' : 'rgba(255,255,255,.16)');
      if (img.agency) contain(c, img.agency, PAD + 8, y + 36, 44, 44);
      else {
        c.save(); c.translate(PAD + 6, y + 34); c.scale(0.75, 0.75); c.strokeStyle = '#fff'; c.lineWidth = 3.4; c.lineCap = c.lineJoin = 'round';
        c.stroke(new Path2D('M32 8.5l17.5 7v14.2c0 11.4-7.2 19.8-17.5 24.6C21.7 49.5 14.5 41.1 14.5 29.7V15.5L32 8.5z')); c.stroke(new Path2D('M24 31.5l5.2 5.2L41 25.4')); c.restore();
      }
    }
    const phone = phoneText(b.phone);
    font(c, 24, 800); const pw = phone ? c.measureText(phone).width : 0;
    fit(c, b.name, inner - 80 - (pw ? pw + 24 : 0), 28, 800); text(b.name, PAD + 78, y + 56, '#fff');
    font(c, 14, 500); text('Your insurance partner', PAD + 78, y + 80, '#C7D7FF');
    if (phone) {
      c.textAlign = 'right';
      font(c, 13, 600); text('CALL / WHATSAPP', W - PAD, y + 48, '#C7D7FF');
      font(c, 24, 800); text(phone, W - PAD, y + 78, '#fff'); c.textAlign = 'left';
    }
    if (agent) {
      if (draw) { c.fillStyle = 'rgba(255,255,255,.2)'; c.fillRect(PAD, y + 106, inner, 1); }
      const line = 'Your advisor: ' + agent; fit(c, line, inner, 16, 600); text(line, PAD, y + 134, '#fff');
    }
    return y + fh;
  }

  async function render(m) {
    // Load in parallel: phones only allow sharing shortly after the tap.
    const fonts = document.fonts && document.fonts.load ? Promise.all([500, 600, 700, 800].map((w) => document.fonts.load(w + ' 20px Manrope', '₹'))).catch(() => {}) : null;
    let [, logo, agency] = await Promise.all([fonts, loadImage(m.logo), loadImage(m.brand.logo, true)]);
    if (!logo && /^<svg/.test(m.fallback || '')) logo = await loadImage(svgSrc(m.fallback));
    const img = { logo, agency };
    const cv = document.createElement('canvas');
    const c = cv.getContext('2d');
    const H = Math.ceil(paint(c, m, img, 0, false));
    cv.width = W * SCALE; cv.height = H * SCALE;
    c.scale(SCALE, SCALE);
    paint(c, m, img, H, true);
    return new Promise((ok, no) => cv.toBlob((b) => (b ? ok(b) : no(new Error('Could not create image'))), 'image/png'));
  }

  const slug = (s) => String(s || '').toLowerCase().replace(/\+/g, ' plus ').replace(/[^a-z0-9]+/g, '-').replace(/^-|-$/g, '');
  const fileName = (m) => ['quote', slug(m.insurer), slug(m.plan).slice(0, 80).replace(/-$/, '')].filter(Boolean).join('-') + '.png';
  const titleOf = (m) => m.insurer + ' – ' + m.plan + ' quote';
  // WhatsApp reads * _ ~ as formatting marks.
  const clean = (s) => String(s == null ? '' : s).replace(/[*_~`]/g, ' ').replace(/\s+/g, ' ').trim();
  const DISCLAIMER = 'Indicative premium. Final premium and benefits are subject to the insurer\'s underwriting and policy terms.';

  // Full quote summary sent alongside the image.
  function message(m) {
    const b = m.brand || {};
    const gst = m.gst && !/not stated/i.test(m.gst) ? ' (' + clean(m.gst) + ')' : '';
    const cover = (m.summary || m.chips || []).map(clean).filter(Boolean).join(' · ');
    const features = (m.features || []).map((f) => clean(f.text)).filter(Boolean);
    const phone = phoneText(b.phone);
    const agent = [clean(b.agentName), phoneText(b.agentPhone)].filter(Boolean).join(' · ');
    const block = (lines) => lines.filter(Boolean).join('\n');
    return [
      block([
        '*Health Insurance Quote*',
        '*Insurer:* ' + clean(m.insurer),
        '*Plan:* ' + clean(m.plan) + (m.tag ? ' (' + clean(m.tag) + ')' : ''),
        '*Annual premium:* ' + (m.amount ? m.amount + gst : clean(m.alt || 'Rate on quote')),
        m.amount ? (m.note ? '_' + clean(m.note) + '_' : '') : clean(m.altNote),
        cover ? '*Cover:* ' + cover : ''
      ]),
      features.length ? block(['*Key features*'].concat(features.map((f) => '• ' + f))) : '',
      m.amount ? '_' + DISCLAIMER + '_' : '',
      block(['*' + (clean(b.name) || 'Future Shield') + '*', phone ? 'Call / WhatsApp: ' + phone : '', agent ? 'Your advisor: ' + agent : ''])
    ].filter(Boolean).join('\n\n');
  }

  function download(blob, name) {
    const a = document.createElement('a');
    a.href = URL.createObjectURL(blob); a.download = name;
    document.body.appendChild(a); a.click(); a.remove();
    setTimeout(() => URL.revokeObjectURL(a.href), 10000);
  }
  async function copy(text) {
    try {
      if (navigator.clipboard && navigator.clipboard.writeText) { await navigator.clipboard.writeText(text); return true; }
    } catch (e) {}
    const prev = document.activeElement, ta = document.createElement('textarea');
    ta.value = text; ta.setAttribute('readonly', ''); ta.style.cssText = 'position:fixed;top:0;left:0;opacity:0';
    document.body.appendChild(ta); ta.select();
    let ok = false;
    try { ok = document.execCommand('copy'); } catch (e) {}
    ta.remove();
    if (prev && prev.focus) prev.focus({ preventScroll: true });
    return ok;
  }

  function isMobile() {
    const ua = navigator.userAgent || '';
    if ((navigator.userAgentData && navigator.userAgentData.mobile) || /Android|iPhone|iPad|iPod/i.test(ua)) return true;
    if (navigator.maxTouchPoints > 1 && /Macintosh/.test(ua)) return true;
    // Tablets in desktop mode report a desktop browser but have only a touch screen.
    return !!(window.matchMedia && window.matchMedia('(pointer: coarse) and (hover: none)').matches);
  }
  function canShareFile(file) {
    try { return !!file && typeof navigator.share === 'function' && !!navigator.canShare?.({ files: [file] }); } catch (e) { return false; }
  }
  const cancelled = (e) => !!e && e.name === 'AbortError';
  // Returns 'shared', 'cancelled' or 'failed'.
  async function nativeShare(file, caption, title) {
    try { await navigator.share({ files: [file], text: caption, title }); return 'shared'; }
    catch (e) { return cancelled(e) ? 'cancelled' : 'failed'; }
  }
  const whatsappUrl = (caption) => (isMobile() ? 'https://wa.me/?text=' : 'https://web.whatsapp.com/send?text=') + encodeURIComponent(caption);

  let preview = null;
  function closePreview() {
    if (!preview) return;
    const p = preview; preview = null;
    document.removeEventListener('keydown', p.onKey, true);
    if (p.watch) p.watch.disconnect();
    p.el.remove();
    document.body.style.overflow = p.overflow;
    URL.revokeObjectURL(p.url);
    if (p.opener && p.opener.isConnected) p.opener.focus({ preventScroll: true });
  }
  function el(tag, cls, text) {
    const n = document.createElement(tag);
    if (cls) n.className = cls;
    if (text != null) n.textContent = text;
    return n;
  }

  function openPreview(o) {
    closePreview();
    const url = URL.createObjectURL(o.blob);
    const root = el('div', 'hqs');
    root.id = 'hqs-preview';
    root.innerHTML = `<div class="hqs-veil" data-hqs="close"></div>
      <div class="hqs-box" role="dialog" aria-modal="true" aria-labelledby="hqs-title" aria-describedby="hqs-status" tabindex="-1">
        <div class="hqs-head"><div><h2 id="hqs-title">Share quote on WhatsApp</h2><p class="hqs-sub"></p></div>
          <button type="button" class="hqs-x" data-hqs="close" aria-label="Close">&times;</button></div>
        <p id="hqs-status" class="hqs-status" role="status"></p>
        <div class="hqs-body">
          <div class="hqs-img" tabindex="0" aria-label="Quote image preview"><img alt=""></div>
          <div class="hqs-text" tabindex="0" aria-label="Quote message"></div>
        </div>
        <p class="hqs-hint"></p>
        <div class="hqs-actions">
          <button type="button" class="btn-ghost" data-hqs="copy">Copy Text</button>
          <button type="button" class="btn-ghost" data-hqs="download">Download PNG</button>
          <a class="btn-primary hqs-wa" data-hqs="wa" target="_blank" rel="noopener noreferrer">Open WhatsApp Web</a>
        </div>
      </div>`;
    const q = (s) => root.querySelector(s);
    const status = q('#hqs-status'), textBox = q('.hqs-text');
    const say = (t, warn) => { status.textContent = t; status.classList.toggle('hqs-warn', !!warn); };
    q('.hqs-sub').textContent = o.subtitle;
    q('img').src = url; q('img').alt = o.title;
    // Show WhatsApp's bold and italic marks the way the customer will see them.
    o.caption.split('\n').forEach((line, i) => {
      if (i) textBox.append('\n');
      const b = line.match(/^\*([^*]+)\*(.*)$/), it = line.match(/^_([^_]+)_$/);
      if (b) textBox.append(el('b', '', b[1]), b[2]);
      else if (it) textBox.append(el('i', '', it[1]));
      else textBox.append(line);
    });
    q('.hqs-hint').textContent = 'In WhatsApp, choose a chat and attach the downloaded image ' + o.name + '.';
    q('[data-hqs="wa"]').href = whatsappUrl(o.caption);
    if (isMobile()) q('[data-hqs="wa"]').textContent = 'Open WhatsApp';
    if (o.copied) say('Quote image downloaded and message copied.');
    else say('Quote image downloaded. The message was not copied, so use Copy Text.', true);
    if (o.retry) {
      const b = el('button', 'btn-ghost', 'Share Image + Text');
      b.type = 'button'; b.dataset.hqs = 'share';
      q('.hqs-actions').prepend(b);
    }
    const selectText = () => { const r = document.createRange(); r.selectNodeContents(textBox); const s = getSelection(); s.removeAllRanges(); s.addRange(r); };
    root.addEventListener('click', async (e) => {
      const t = e.target.closest('[data-hqs]');
      if (!t) return;
      const act = t.dataset.hqs;
      if (act === 'close') closePreview();
      else if (act === 'copy') {
        if (await copy(o.caption)) say('Message copied.');
        else { selectText(); say('Copying is blocked in this browser. The message is selected, so copy it manually.', true); }
      } else if (act === 'download') { download(o.blob, o.name); say('Quote image downloaded again.'); }
      else if (act === 'share') {
        const r = await nativeShare(o.file, o.caption, o.title);
        if (r === 'shared') closePreview();
        else if (r === 'failed') say('Sharing is not available here. Use the downloaded image and copied message.', true);
      }
    });
    const onKey = (e) => {
      // App dialogs such as the idle prompt sit above this one.
      const top = document.getElementById('modal-root');
      if (top && top.firstElementChild) return;
      if (e.key === 'Escape') { e.preventDefault(); closePreview(); return; }
      if (e.key !== 'Tab') return;
      const items = [...root.querySelectorAll('.hqs-box button, .hqs-box a, .hqs-box [tabindex="0"]')];
      const i = items.indexOf(document.activeElement);
      if (i < 0 || (e.shiftKey ? i === 0 : i === items.length - 1)) { e.preventDefault(); items[e.shiftKey ? items.length - 1 : 0].focus(); }
    };
    // Leave with the page that opened it.
    const watch = o.host && o.host.parentNode && typeof MutationObserver === 'function' ? new MutationObserver(() => { if (!o.host.isConnected) closePreview(); }) : null;
    if (watch) for (let n = o.host.parentNode; n && n !== document; n = n.parentNode) watch.observe(n, { childList: true });
    preview = { el: root, url, onKey, watch, opener: o.opener || document.activeElement, overflow: document.body.style.overflow };
    document.body.style.overflow = 'hidden';
    document.body.appendChild(root);
    document.addEventListener('keydown', onKey, true);
    q('.hqs-box').focus({ preventScroll: true });
  }

  // Returns 'shared', 'cancelled' or 'preview'.
  async function share(m, opts) {
    const o = opts || {};
    const name = fileName(m), caption = message(m), title = titleOf(m);
    const mobile = isMobile() && typeof navigator.share === 'function' && typeof navigator.canShare === 'function';
    // Copy while the click still counts as a user gesture.
    let copying = mobile ? null : copy(caption);
    let blob;
    try { blob = await render(m); } catch (e) { if (cancelled(e)) return 'cancelled'; throw e; }
    if (o.stale && o.stale()) return 'cancelled';
    let file = null;
    try { file = new File([blob], name, { type: 'image/png' }); } catch (e) {}
    const native = mobile && canShareFile(file);
    if (native) {
      const r = await nativeShare(file, caption, title);
      if (r !== 'failed') return r;
    }
    if (!copying) copying = copy(caption);
    const copied = await copying;
    if (o.stale && o.stale()) return 'cancelled';
    download(blob, name);
    openPreview({ blob, file, name, caption, title, copied, retry: native, opener: o.opener, host: o.host, subtitle: m.insurer + ' · ' + m.plan });
    return 'preview';
  }

  return { render, share, message, fileName, phoneText, whatsappUrl, closePreview };
});
