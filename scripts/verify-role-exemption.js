// Verifies Admin/Manager 24/7 exemption and telecaller shift rules.
// Runs the real app scripts against an in-memory Supabase mock. Usage: node scripts/verify-role-exemption.js
const fs = require('fs');
const path = require('path');
const vm = require('vm');
const assert = require('assert');

const root = path.join(__dirname, '..');
const html = fs.readFileSync(path.join(root, 'index.html'), 'utf8');
const appJs = html.slice(html.lastIndexOf('<script>') + 8, html.lastIndexOf('</script>'));
const rulesJs = fs.readFileSync(path.join(root, 'js', 'work-rules.js'), 'utf8');
const breakJs = fs.readFileSync(path.join(root, 'js', 'break-lock.js'), 'utf8');
const timerJs = fs.readFileSync(path.join(root, 'js', 'call-timer.js'), 'utf8');
const strikeJs = fs.readFileSync(path.join(root, 'js', 'strike-logout.js'), 'utf8');

const DAY = '2026-12-30'; // Wednesday
const at = (t, day = DAY) => Date.parse(day + 'T' + t + ':00+05:30');

function el() {
  const store = { value: '', checked: false, disabled: false, innerHTML: '', textContent: '', className: '', dataset: {}, style: { setProperty() {} } };
  const cls = { add() {}, remove() {}, toggle() {}, contains: () => false };
  return new Proxy(store, {
    get(t, k) {
      if (k in t) return t[k];
      if (k === 'classList') return cls;
      if (k === 'querySelectorAll') return () => [];
      if (k === 'querySelector' || k === 'closest') return () => null;
      if (k === 'contains') return () => false;
      if (k === 'then' || typeof k === 'symbol') return undefined;
      return () => {};
    }
  });
}

function boot({ role, time, day = DAY, server = false, session = false, minCalls = 3 }) {
  const env = { now: at(time, day), rpcs: [], intervals: 0, calls: 0, work: {}, signedOut: 0 };
  const profile = { id: 'u1', username: 'tester', full_name: 'Tester', role, active: true };
  const sess = { user: { id: 'u1', email: 'tester@mock' } };
  env.session = session ? sess : null;
  const settings = { id: 1, shift_start: '09:30:00', shift_end: '18:30:00', working_days: [1, 2, 3, 4, 5, 6], idle_timeout_min: 15, grace_min: 15, enforce_calling_hours: true, min_calls_required: minCalls };
  const tables = { profiles: [profile], crm_settings: [settings], leads: [], calls: [], attendance: [] };

  const from = (t) => {
    let single = false, head = false;
    const q = new Proxy({}, {
      get(_, k) {
        if (k === 'then') {
          const rows = (tables[t] || []).map((r) => ({ ...r }));
          const res = { data: head ? null : single ? rows[0] || null : rows, count: t === 'calls' ? env.calls : rows.length, error: null };
          return (a, b) => Promise.resolve(res).then(a, b);
        }
        if (k === 'single' || k === 'maybeSingle') return () => { single = true; return q; };
        if (k === 'select') return (c, o) => { if (o && o.head) head = true; return q; };
        return () => q;
      }
    });
    return q;
  };
  const serverState = () => {
    const st = ctx.__run('computeWorkPolicy')({ work_date: DAY, ...env.work, completed_calls: env.calls, min_calls_required: minCalls });
    return { ...st, server_now: new Date(env.now).toISOString() };
  };
  const presence = (online) => ({ online, working_seconds: 0, on_break: false, break_seconds: 0, ...(server ? { work: serverState() } : {}) });
  const rpc = async (name, args) => {
    env.rpcs.push(name);
    const ok = (data = null) => ({ data, error: null });
    if (name === 'heartbeat_presence') return ok(presence(args.p_active));
    if (name === 'get_caller_queue') return ok([]);
    if (name === 'mark_login_attendance') return ok({ status: 'Late' });
    if (name === 'record_idle_warning') return ok({ strike: 3, counted: true });
    if (['get_work_state', 'start_work_session', 'resume_work_session', 'end_work_session'].includes(name)) {
      if (!server) return { data: null, error: { code: 'PGRST202', message: 'Could not find the function' } };
      if (name === 'get_work_state') return ok(serverState());
      if (name === 'start_work_session') { env.work = { started_at: new Date(env.now).toISOString() }; return ok(presence(true)); }
      if (name === 'resume_work_session') return ok(presence(true));
      if (serverState().task_pending) return { data: null, error: { message: 'Minimum task pending' } };
      return ok({ ended: true });
    }
    return ok();
  };
  const chan = { on: () => chan, subscribe: () => chan };
  const client = {
    from, rpc: (n, a) => ({ then: (x, y) => rpc(n, a).then(x, y) }), channel: () => chan, removeChannel() {},
    auth: {
      getSession: async () => ({ data: { session: env.session } }),
      signInWithPassword: async () => { env.session = sess; return { data: { session: sess, user: sess.user }, error: null }; },
      signOut: async () => { env.session = null; env.signedOut++; return {}; }
    }
  };

  const els = {};
  const getEl = (id) => els[id] || (els[id] = el());
  const mem = {};
  const RealDate = Date;
  class FakeDate extends RealDate {
    constructor(...a) { if (a.length) super(...a); else super(env.now); }
    static now() { return env.now; }
  }
  const ctx = {
    console, Intl, Promise, Date: FakeDate, Math, JSON, URL, crypto,
    supabase: { createClient: () => client },
    document: { getElementById: getEl, querySelector: () => null, querySelectorAll: () => [], createElement: el, addEventListener() {}, removeEventListener() {}, documentElement: el(), body: el(), visibilityState: 'visible', activeElement: null },
    localStorage: { getItem: (k) => mem[k] ?? null, setItem: (k, v) => { mem[k] = v; }, removeItem: (k) => { delete mem[k]; } },
    setTimeout: (fn) => { return 0; }, clearTimeout() {},
    setInterval: () => ++env.intervals, clearInterval() {},
    addEventListener() {}, removeEventListener() {},
    matchMedia: () => ({ matches: true })
  };
  ctx.window = ctx;
  vm.createContext(ctx);
  env.toasts = [];
  env.loginErrors = [];
  env.modals = [];
  ctx.__env = env;
  vm.runInContext(rulesJs + '\n' + breakJs + '\n' + timerJs + '\n' + strikeJs + '\n' + appJs + `
    ;toast = (m) => __env.toasts.push(m);
    showLoginError = (m) => __env.loginErrors.push(m);
    const __lv = loginView;
    loginView = (m) => { if (m) __env.loginErrors.push(m); return __lv(m); };
    openModal = (h) => __env.modals.push(h);
    renderShell = () => {}; renderMain = () => {};
    __run = (code) => eval(code);`, ctx);

  env.run = (code) => ctx.__run(code);
  env.tick = () => new Promise((r) => setImmediate(r));
  env.settle = async () => { for (let i = 0; i < 20; i++) await env.tick(); };
  env.login = async (mode) => {
    await env.settle();
    env.run(`setLoginMode('${mode}')`);
    getEl('login-user').value = 'tester';
    getEl('login-pass').value = 'mock-only';
    await getEl('login-form').onsubmit({ preventDefault() {} });
    await env.settle();
  };
  env.signedIn = () => !!env.run('me') && !!env.session;
  return env;
}

const results = [];
async function test(name, fn) {
  try { await fn(); results.push('PASS ' + name); }
  catch (e) { results.push('FAIL ' + name + ' :: ' + (e.stack || e)); process.exitCode = 1; }
}
const WORK_RPCS = ['get_work_state', 'heartbeat_presence', 'start_work_session', 'start_break', 'end_break', 'record_idle_warning', 'resume_work_session', 'end_work_session'];
const noWorkRpcs = (env) => assert.deepStrictEqual(env.rpcs.filter((r) => WORK_RPCS.includes(r)), []);

(async () => {
  const roles = ['admin', 'ADMIN', 'Admin', 'manager', 'MANAGER', 'Manager', ' manager '];
  const times = [['03:00', DAY], ['09:24', DAY], ['18:30', DAY], ['23:59', DAY], ['11:00', '2027-01-03']];

  for (const role of roles) {
    await test(`role "${role}" signs in 24/7 from either tab and survives reload`, async () => {
      for (const [time, day] of times) {
        for (const mode of ['admin', 'manager', 'user']) {
          const env = boot({ role, time, day });
          await env.login(mode);
          assert(env.signedIn(), `${time} ${mode}: ${env.loginErrors}`);
          assert.strictEqual(env.run('view'), 'leads');
          assert(!env.toasts.some((t) => /Late/.test(t)));
          noWorkRpcs(env);
        }
        const again = boot({ role, time, day, session: true });
        await again.settle();
        assert(again.signedIn(), 'reload ' + time);
        noWorkRpcs(again);
      }
    });

    await test(`role "${role}" is never locked, idled, put on break, or auto signed out`, async () => {
      const env = boot({ role, time: '18:00', server: true, minCalls: 50 });
      await env.login('admin');
      env.now = at('19:00');
      env.run(`workState = { work_date: '${DAY}', started_at: '${DAY}T04:00:00Z', session_open: true, completed_calls: 0, min_calls_required: 50, task_pending: true, should_logout: true, idle_paused_at: '${DAY}T05:00:00Z' }; lastActivity = 0;`);
      const p = env.run('workNow()');
      assert(p.allowed && p.can_call && !p.task_pending && !p.should_logout && !p.enforced);
      assert.strictEqual(p.min_calls_required, 0);
      assert.strictEqual(env.run('callingBlockReason()'), '');
      assert.strictEqual(env.run('taskPendingHtml()'), '');
      assert.strictEqual(env.run('workClockTimer || presenceTimer'), null);
      env.run('checkIdle(); tickWork(); paintIdle(3, true);');
      await env.run('showIdleWarning()');
      await env.run('toggleBreak()');
      await env.run('startWork()');
      assert.strictEqual(await env.run('enforceShiftEnd()'), false);
      assert.strictEqual(await env.run('afterCallLogged()'), false);
      await env.run("endSession('auto', 'x')");
      await env.settle();
      assert(env.signedIn());
      assert(!env.run('idleOpen') && !env.run('onBreak'));
      assert.strictEqual(env.modals.length, 0);
      noWorkRpcs(env);
      await env.run('logout()');
      assert(!env.signedIn(), 'manual logout works');
      noWorkRpcs(env);
    });
  }

  await test('logout clears work-session leftovers before the next sign-in', async () => {
    const env = boot({ role: 'caller', time: '11:00', server: true, minCalls: 0 });
    await env.login('user');
    await env.run('startWork()');
    env.run('workServer = true; clockSkew = 45000; idleCounted = true; lastWorkSync = 9; lastActivitySave = 9; lastEndCheck = 9;');
    await env.run('logout()');
    await env.settle();
    assert(env.signedIn());
    assert(env.modals.some((m) => m.includes('Are you completed work')));
    await env.run('confirmCallerLogout()');
    await env.settle();
    assert(env.modals.some((m) => m.includes('SIGN-OUT SUMMARY')));
    await env.run('finishCallerSignOut()');
    await env.settle();
    assert(!env.signedIn());
    assert.strictEqual(env.run('workState'), null);
    assert.strictEqual(env.run('workServer'), false);
    assert.strictEqual(env.run('clockSkew'), 0);
    assert.strictEqual(env.run('idleCounted'), false);
    assert.strictEqual(env.run('lastWorkSync'), 0);
    assert.strictEqual(env.run('lastActivitySave'), 0);
    assert.strictEqual(env.run('lastEndCheck'), 0);
  });

  for (const server of [false, true]) {
    const tag = server ? '[server]' : '[fallback]';
    for (const role of ['caller', 'USER']) {
      await test(`${tag} ${role}: blocked before work_start - 5m, allowed at 09:25`, async () => {
        const early = boot({ role, time: '09:24', server });
        await early.login('user');
        assert(!early.signedIn());
        assert(/9:25 AM IST/.test(early.loginErrors[0] || ''), early.loginErrors[0]);
        const ok = boot({ role, time: '09:25', server });
        await ok.login('user');
        assert(ok.signedIn(), ok.loginErrors[0]);
        assert.strictEqual(ok.run('view'), 'dashboard');
      });
      await test(`${tag} ${role}: Manager tab and reload do not bypass the window`, async () => {
        const tab = boot({ role, time: '07:00', server });
        await tab.login('admin');
        assert(!tab.signedIn());
        const reload = boot({ role, time: '07:00', server, session: true });
        await reload.settle();
        assert(!reload.signedIn());
        const late = boot({ role, time: '19:00', server });
        await late.login('user');
        assert(!late.signedIn());
      });
      await test(`${tag} ${role}: minimum-call gate holds logout, then auto signs out`, async () => {
        const env = boot({ role, time: '17:00', server });
        await env.login('user');
        await env.run('startWork()');
        assert(env.run('workStarted()'));
        env.calls = 1;
        env.now = at('18:31');
        await env.run('fetchWorkState()');
        assert(env.run('workNow().task_pending'));
        assert.strictEqual(env.run('workNow().remaining_calls'), 2);
        assert.strictEqual(await env.run('enforceShiftEnd()'), false);
        await env.run('logout()');
        assert(env.signedIn());
        assert(env.modals.some((m) => m.includes('Minimum task pending')));
        env.calls = 3;
        assert.strictEqual(await env.run('afterCallLogged()'), true);
        assert(!env.signedIn());
        assert(/Shift complete/.test(env.loginErrors.pop() || ''));
      });
    }
  }

  await test('SQL guards exempt admin and manager roles', async () => {
    const sql = fs.readFileSync(path.join(root, 'work_rules.sql'), 'utf8').replace(/\r\n/g, '\n');
    const mig = fs.readFileSync(path.join(root, 'migration.sql'), 'utf8').replace(/\r\n/g, '\n');
    assert(mig.includes(sql.trim()), 'migration.sql contains work_rules.sql');
    assert(sql.includes("lower(btrim(coalesce(p_role, ''))) in ('admin', 'manager')"));
    assert(sql.includes('is_manager_role(role) and active'));
    assert(sql.includes('exempt := is_manager_role(v_role);'));
    const edge = fs.readFileSync(path.join(root, 'supabase', 'functions', 'admin-users', 'index.ts'), 'utf8');
    assert(edge.includes("normalizeRole(p.role) === 'admin'"), 'last-admin check is case-insensitive');
    for (const fn of ['in_calling_hours', 'mark_login_attendance', 'heartbeat_presence', 'start_work_session', 'start_break', 'end_break', 'record_idle_warning', 'resume_work_session', 'end_work_session']) {
      const i = sql.indexOf('function ' + fn + '(');
      const body = sql.slice(i, sql.indexOf('$$;', sql.indexOf('as $$', i)));
      assert(i >= 0 && body.includes('if is_admin() then'), fn);
    }
  });

  console.log(results.join('\n'));
})();
