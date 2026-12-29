// Actual TempAbility -> VpnHeadless -> shared BowelPlugin headless bridge lifecycle.
// The OHOS/native boundary is mocked; no Flutter engine or VPN extension process runs.
const assert = require('node:assert/strict');
const fs = require('node:fs');
const path = require('node:path');
const vm = require('node:vm');
const ts = require(process.argv[2]);
const root = path.join(__dirname, '../ohos/entry/src/main/ets');
const asDefault = value => ({ __esModule: true, default: value });
const flush = async () => { for (let n = 0; n < 80; n++) await Promise.resolve(); };

function harness() {
  let now = 1800000000000, timerId = 0, emit = null, monitor = false, nextJob = 0;
  const timers = new Map(), subscribers = new Map(), cache = new Map();
  const world = { channel: 'absent', session: '', ready: false, autoReady: true,
    startCode: 0, config: true, nextProbe: null, stopError: false };
  const calls = { callbacks: [], registrations: 0, statuses: [], starts: [], stops: 0,
    events: [], logs: [], jobs: [], pages: 0, detaches: 0 };
  const events = { EVENT_VPN_TUN_CREATED: 'BOWEL_VPN_TUN_CREATED',
    EVENT_VPN_START_FAILED: 'BOWEL_VPN_START_FAILED', EVENT_VPN_STOPPED: 'BOWEL_VPN_STOPPED' };
  const broadcast = (event, session = world.session, data = '', parameters = {}) => {
    for (const [sub, callback] of [...subscribers]) {
      if (sub.events.includes(event)) callback(null, { event, data, bundleName: 'com.oboo.bowel.ohos',
        parameters: { sessionId: session, ts: ++now, ...parameters } });
    }
  };
  const ready = (session = calls.starts.at(-1)) => {
    world.session = session; world.ready = true; world.channel = 'owned';
    broadcast(events.EVENT_VPN_TUN_CREATED, session);
  };
  const native = {
    startBridge(dir, callback) {
      assert.equal(dir, '/sandbox');
      calls.callbacks.push(callback);
      if (world.startCode !== 0) return world.startCode;
      if (emit === null) { emit = callback; calls.registrations++; }
      else assert.equal(callback, emit, 'same-env start must reuse the original static callback');
      return 0;
    },
    setAppRules(on) { assert.equal(on, false); },
    setVpnStatus(status, detail) {
      calls.statuses.push([status, detail]);
      monitor = ['on', 'verifying', 'degraded', 'target_missing'].includes(status);
    },
    detachBridge() { calls.detaches++; emit = null; },
    callBridge(method, payload) {
      assert.equal(method, 'background');
      const id = ++nextJob;
      calls.jobs.push({ id, ...JSON.parse(payload) });
      return String(id);
    },
  };
  const bus = {
    async createSubscriber(sub) { return sub; },
    subscribe(sub, callback) { subscribers.set(sub, callback); },
    unsubscribe(sub, callback) { subscribers.delete(sub); callback?.(null); },
  };
  const keep = {
    active: false,
    async start() { keep.active = true; return true; },
    async stopOwner() { keep.active = false; },
    async stop() { return keep.stopOwner(); },
    status: () => ({ owner: 'TempAbility', state: keep.active ? 'active' : 'off', taskId: 1, notificationId: 2 }),
    isPending: () => false, ownsTask: () => keep.active, vpnConnected() {}, vpnRecovering() {},
  };
  const probe = () => ({ known: world.session.length > 0, sessionId: world.session, runTime: world.ready ? 100 : 0,
    tunnelReady: world.ready, tunnelAlive: world.ready, smartStopped: false });
  const system = {
    VPN_BUNDLE: 'com.oboo.bowel.ohos',
    async probeVpnChannel() { return { state: world.channel, netId: 1 }; },
    vpnWant: parameters => ({ parameters }),
    async startVpnExtension(want) {
      const session = want.parameters.sessionId;
      calls.starts.push(session);
      if (world.autoReady) ready(session);
    },
    async stopVpnExtension() {
      calls.stops++;
      if (world.stopError) throw new Error('stop failed');
      world.ready = false; world.channel = 'absent';
      broadcast(events.EVENT_VPN_STOPPED);
    },
    async waitVpn() { return true; }, watchVpnNetLost: () => () => {},
  };
  class Controller {
    state = 'off'; control = 'off'; session = ''; recovering = false;
    setOnChange(callback) { this.changed = callback; }
    dispose() {} cancel() {}
    async adopt() {
      if (!world.ready) return false;
      this.session = world.session; this.control = this.state = 'on';
      this.changed('on', ''); return true;
    }
  }
  const log = { info() {}, warn() {}, error() {}, debug() {} };
  const mocks = {
    'libentry.so': asDefault(native),
    '@kit.AbilityKit': { UIAbility: class {} },
    '@kit.FormKit': { formProvider: { openFormManager() {} } },
    '@kit.IPCKit': { rpc: {} },
    '@kit.PerformanceAnalysisKit': { hilog: log },
    '@ohos.hilog': asDefault(log),
    '@ohos.commonEventManager': asDefault(bus),
    '@kit.CoreFileKit': { fileIo: { accessSync: () => true, readTextSync: () => world.config ? 'config' : '' } },
    '@ohos/flutter_ohos': { MethodChannel: class {
      invokeMethod(name, args) { calls.events.push({ name, args }); }
      setMethodCallHandler() {}
    } },
    'plugins/BowelShellPlugin.ets': { BowelShellPlugin: class {} },
    'plugins/VpnSystem.ets': system,
    'plugins/VpnIpc.ets': {
      async probeVpnExtension() { return world.nextProbe ? await world.nextProbe : probe(); },
      vpnExtensionBound: () => world.ready, boundVpnSession: () => world.ready ? world.session : '',
      releaseVpnExtension() {}, vpnExtensionDied: () => false,
    },
    'plugins/VpnEvents.ets': events,
    'plugins/BowelKeepAlive.ets': asDefault(keep),
    'plugins/VpnController.ets': { VpnController: Controller,
      VpnState: { off: 'off', starting: 'starting', on: 'on', stopping: 'stopping' } },
    'plugins/VpnNet.ets': asDefault(class { setContext() {} cancelPreparation() {} }),
    'plugins/DiagLog.ets': asDefault(class {
      setContext() {} recordLaunch() {} append(text) { calls.logs.push(text); }
      vpn(session, text) { calls.logs.push(`${session} ${text}`); }
    }),
    'plugins/SystemFaultLog.ets': asDefault({}),
    'plugins/AppSplitStore.ets': { AppSplitStore: { async load() { return { mode: 'all', include: [], exclude: [] }; } } },
    'form/CardState.ets': { publishCard() {} },
  };
  function load(file) {
    if (mocks[file]) return mocks[file];
    if (cache.has(file)) return cache.get(file).exports;
    const module = { exports: {} }; cache.set(file, module);
    const code = ts.transpileModule(fs.readFileSync(path.join(root, file), 'utf8'), {
      compilerOptions: { target: ts.ScriptTarget.ES2020, module: ts.ModuleKind.CommonJS },
      fileName: file.replace(/\.ets$/, '.ts'),
    }).outputText;
    vm.runInNewContext(code, {
      module, exports: module.exports,
      require(name) {
        if (name.startsWith('.')) return load(path.posix.normalize(path.posix.join(path.posix.dirname(file), `${name}.ets`)));
        if (mocks[name]) return mocks[name];
        throw new Error(`Unexpected import ${name} in ${file}`);
      },
      Date: class extends Date { static now() { return now; } },
      setTimeout(callback, delay) { const id = ++timerId; timers.set(id, { callback, delay }); return id; },
      clearTimeout(id) { timers.delete(id); },
      setInterval(callback, delay) { const id = ++timerId; timers.set(id, { callback, delay }); return id; },
      clearInterval(id) { timers.delete(id); },
    }, { filename: file });
    return module.exports;
  }
  const Plugin = load('plugins/BowelPlugin.ets').default;
  const Watchdog = load('plugins/TempWatchdog.ets').default;
  const Temp = load('entryability/TempAbility.ets').default;
  const context = { filesDir: '/sandbox', abilityInfo: { name: 'TempAbility' },
    async terminateSelf() {}, async startAbility() { calls.pages++; } };
  const temp = new Temp(); temp.context = context; temp.callee = { on() {}, off() {} };
  return {
    world, calls, Plugin, Watchdog, temp, context, native, broadcast, ready,
    async cold() { temp.onCreate({ parameters: { method: 'call' } }, {}); await flush(); },
    async sample() {
      assert.equal(typeof emit, 'function', 'cold start must register a native sink');
      assert.equal(monitor, true, 'a confirmed on status must connect the Go monitor');
      emit('tick', JSON.stringify({ down: 1234, up: 567, sentMs: now }));
      await flush(); now += 5001;
    },
    async ui() {
      const ui = new Plugin(context);
      ui.onAttachedToEngine({ getBinaryMessenger() {} });
      let success;
      await ui.onMethodCall({ method: 'start' }, { success(value) { success = value; }, error(code, message) { throw new Error(`${code}: ${message}`); } });
      assert.equal(success, true); await flush(); return ui;
    },
    job(payload) { emit('job', JSON.stringify(payload)); },
  };
}

const tests = [];
const test = (name, run) => tests.push({ name, run });

test('cold Temp starts the main-process bridge without opening UI', async () => {
  const h = harness(); await h.cold();
  assert.equal(h.calls.starts.length, 1);
  assert.equal(h.calls.registrations, 1);
  assert.equal(h.Plugin.owner, null);
  assert.equal(h.calls.statuses.at(-1)[0], 'on');
  await h.sample();
  assert.equal(h.calls.pages, 0);
});

test('an existing native bridge is reused with the identical static callback', async () => {
  const h = harness(); h.Plugin.startHeadlessBridge(h.context); await h.cold();
  assert.equal(h.calls.callbacks.length, 2);
  assert.equal(h.calls.registrations, 1);
  await h.sample();
});

test('UI adoption, jobs and UI detach preserve the cold callback and bridge', async () => {
  const h = harness(); await h.cold(); const ui = await h.ui();
  assert.equal(h.calls.registrations, 1);
  assert.equal(h.Plugin.owner, ui);
  const pending = ui.callCoreAsync('view', '{}');
  h.job({ id: h.calls.jobs.at(-1).id, result: { adopted: true } });
  assert.equal(JSON.parse(await pending).adopted, true);
  assert.equal(h.Plugin.syncHeadlessVpnStatus(h.world.session, 'off'), false);
  await h.sample();
  assert.equal(ui.prepareUiRemoval(), true); ui.onDetachedFromEngine({}); await flush();
  assert.equal(h.Plugin.owner, null); assert.equal(h.calls.detaches, 0);
  await h.sample();
});

test('UI takeover during cold start discards the late headless result without stopping its tunnel', async () => {
  const h = harness(); h.world.autoReady = false; await h.cold();
  assert.equal(h.calls.registrations, 0);
  h.Watchdog.setUiAlive(true);
  h.temp.onUiChanged(true);
  h.ready();
  const ui = await h.ui(); await flush();
  assert.equal(h.calls.registrations, 1); assert.equal(h.calls.callbacks.length, 1);
  assert.equal(h.calls.stops, 0); assert.equal(h.Plugin.owner, ui);
  assert.equal(h.calls.statuses.some(([state]) => state === 'off'), false);
  await h.sample();
});

test('cancelling a dispatched cold start stops only its confirmed session and never starts a bridge', async () => {
  const h = harness(); h.world.autoReady = false; await h.cold();
  h.Watchdog.stop(); await flush(); h.ready(); await flush();
  assert.equal(h.calls.stops, 1); assert.equal(h.calls.registrations, 0);
  assert.equal(h.calls.statuses.length, 0); assert.equal(h.world.ready, false);
});

test('late cancel probes cannot stop a session adopted by the UI', async () => {
  const h = harness(); await h.cold();
  const old = h.world.session; h.Watchdog.stop(); await flush();
  let resolve; h.world.nextProbe = new Promise(done => { resolve = done; });
  const cancel = h.temp.cancelStart({ sessionId: old, dispatched: true, cancel() {} });
  const ui = new h.Plugin(h.context); await ui.startBridge(); h.Watchdog.markWanted(old);
  resolve({ known: true, sessionId: old, smartStopped: false }); await cancel;
  assert.equal(h.calls.stops, 0); assert.equal(h.calls.statuses.at(-1)[0], 'on');
});

test('a new headless session reconnects the monitor and rejects the old session stop', async () => {
  const h = harness(); await h.cold(); const old = h.world.session;
  h.world.channel = 'absent'; h.world.ready = false;
  await h.temp.connectHeadless();
  assert.notEqual(h.world.session, old);
  assert.deepEqual(h.calls.statuses.slice(-2).map(([state]) => state), ['rebuilding', 'on']);
  assert.equal(h.Plugin.syncHeadlessVpnStatus(old, 'off'), false);
  assert.equal(h.calls.registrations, 1); await h.sample();
});

test('same-session L3, ready and stopped events retire, reconnect and stop the monitor', async () => {
  const h = harness(); await h.cold();
  h.broadcast('BOWEL_VPN_PLANE_HEALTH', h.world.session, 'degraded', { rebuilding: true });
  assert.equal(h.calls.statuses.at(-1)[0], 'rebuilding');
  h.ready(h.world.session); assert.equal(h.calls.statuses.at(-1)[0], 'on');
  await h.sample();
  h.broadcast('BOWEL_VPN_STOPPED', 'obsolete'); assert.equal(h.calls.statuses.at(-1)[0], 'on');
  h.broadcast('BOWEL_VPN_STOPPED'); assert.equal(h.calls.statuses.at(-1)[0], 'off');
  assert.equal(h.calls.registrations, 1);
});

test('foreign VPN takeover clears monitoring without stopping another VPN', async () => {
  const h = harness(); await h.cold(); h.world.channel = 'foreign';
  await h.temp.tick(); await flush();
  assert.equal(h.calls.statuses.at(-1)[0], 'off'); assert.equal(h.calls.stops, 0);
});

test('missing config and failed bridge startup preserve the existing connection outcome', async () => {
  const missing = harness(); missing.world.config = false; await missing.cold();
  assert.equal(missing.calls.registrations, 0); assert.equal(missing.calls.starts.length, 0);
  assert.equal(missing.calls.pages, 1);
  const failed = harness(); failed.world.startCode = -1; await failed.cold();
  assert.equal(failed.world.ready, true); assert.equal(failed.calls.stops, 0);
  assert.equal(failed.calls.statuses.length, 0); assert.equal(failed.temp.keeping, true);
  assert.ok(failed.calls.logs.some(line => line.includes('headless bridge failed')));
});

(async () => {
  for (const { name, run } of tests) {
    await run(); console.log(`PASS: ${name}`);
  }
  console.log(`${tests.length}/${tests.length} headless bridge regressions passed`);
})().catch(error => { console.error(error); process.exitCode = 1; });
