// Execute production ArkTS with mocked platform boundaries; no build or real timer waits.
// Usage: node scripts/check_vpn_recovery.cjs <path to TypeScript module>
const assert = require('node:assert/strict');
const fs = require('node:fs');
const path = require('node:path');
const vm = require('node:vm');
const ts = require(process.argv[2]);
const ets = path.join(__dirname, '../ohos/entry/src/main/ets/plugins');
const asDefault = value => ({ __esModule: true, default: value });
const hilog = { info() {}, warn() {}, error() {}, debug() {} };
const ready = {
  known: true, sessionId: 'recovery-session', runTime: 100,
  tunnelReady: true, tunnelAlive: true, smartStopped: false,
};
const unknown = {
  known: false, sessionId: '', runTime: 0,
  tunnelReady: false, tunnelAlive: false, smartStopped: false,
};
const context = { filesDir: '/virtual/bowel' };

async function flush() {
  for (let i = 0; i < 40; i++) await Promise.resolve();
}
function deferred() {
  let resolve;
  let reject;
  const promise = new Promise((yes, no) => { resolve = yes; reject = no; });
  return { promise, resolve, reject };
}
function fakeClock() {
  let now = 1000000;
  let nextId = 0;
  const pending = new Map();
  function schedule(callback, delay, interval, args) {
    const id = ++nextId;
    pending.set(id, { callback, delay, interval, args, due: now + delay });
    return id;
  }
  return {
    pending,
    api: {
      Date: class extends Date { static now() { return now; } },
      setTimeout(callback, delay, ...args) { return schedule(callback, delay, false, args); },
      clearTimeout(id) { pending.delete(id); },
      setInterval(callback, delay, ...args) { return schedule(callback, delay, true, args); },
      clearInterval(id) { pending.delete(id); },
    },
    get now() { return now; },
    timeouts() { return [...pending.values()].filter(timer => !timer.interval); },
    intervals() { return [...pending.values()].filter(timer => timer.interval); },
    async advance(ms) {
      const target = now + ms;
      await flush();
      for (let fired = 0; ; fired++) {
        const next = [...pending].filter(([, timer]) => timer.due <= target)
          .sort((a, b) => a[1].due - b[1].due || a[0] - b[0])[0];
        if (!next) break;
        assert.ok(fired < 1000, 'fake clock must not spin indefinitely');
        const [id, timer] = next;
        now = timer.due;
        if (timer.interval) timer.due += timer.delay;
        else pending.delete(id);
        timer.callback(...timer.args);
        await flush();
      }
      now = target;
      await flush();
    },
  };
}
function load(file, imports, clock) {
  const module = { exports: {} };
  const code = ts.transpileModule(fs.readFileSync(path.join(ets, file), 'utf8'), {
    compilerOptions: { target: ts.ScriptTarget.ES2020, module: ts.ModuleKind.CommonJS },
    fileName: file.replace(/\.ets$/, '.ts'),
  }).outputText;
  vm.runInNewContext(code, {
    module, exports: module.exports, ...clock.api,
    require(name) {
      if (Object.hasOwn(imports, name)) return imports[name];
      if (name === '@ohos.hilog') return asDefault(hilog);
      throw new Error(`unexpected import ${name} in ${file}`);
    },
  }, { filename: file });
  return module.exports;
}
function controllerHarness() {
  const clock = fakeClock();
  const world = { channel: 'owned', rpc: { ...ready }, prepareError: null, startReply: null,
    probeReply: null, channelReply: null, prepareReply: null };
  const calls = { starts: [], stops: 0, prepares: 0, probes: [], channels: 0, unregisters: 0, log: [] };
  const observerCalls = { created: 0, on: 0, off: 0 };
  const authorizationCallbacks = [];
  let authorizationCallback = null;
  const states = [];
  let controller;
  const exports = load('VpnController.ets', {
    './PlaneReportTimer': load('PlaneReportTimer.ets', {}, clock),
    '@ohos.net.connection': asDefault({
      NetBearType: { BEARER_VPN: 4 },
      createNetConnection() { return {
        on() {}, register() {}, unregister() { calls.unregisters++; },
      }; },
    }),
    '@ohos.net.vpnExtension': asDefault({
      createVpnObserver() {
        observerCalls.created++;
        return {
          onAuthorizationResult(callback) {
            observerCalls.on++;
            authorizationCallback = callback;
            authorizationCallbacks.push(callback);
          },
          offAuthorizationResult() { observerCalls.off++; authorizationCallback = null; },
        };
      },
    }),
    './VpnSystem': {
      async probeVpnChannel() {
        calls.channels++;
        return world.channelReply ? world.channelReply.promise : { state: world.channel, netId: 100 };
      },
      vpnWant(parameters) { return { parameters }; },
      startVpnExtension(want) {
        calls.starts.push(want);
        if (world.dispatch) return world.dispatch(want);
        if (world.noTun) return Promise.resolve();
        const created = () => {
          world.channel = 'owned';
          world.rpc = { ...ready, sessionId: want.parameters.sessionId };
          controller.onTunCreated(want.parameters.sessionId);
        };
        if (world.startReply) return world.startReply.promise.then(created);
        created();
        return Promise.resolve();
      },
      async stopVpnExtension(_want, timeout) {
        calls.stops++;
        if (world.stop) await world.stop(timeout);
        if (world.stopReply) await world.stopReply.promise;
        world.channel = 'absent';
        world.rpc = { ...unknown };
      },
      async waitVpn() { return true; },
    },
  }, clock);
  function newController() {
    controller = new exports.VpnController(async () => {
      calls.prepares++;
      if (world.prepareError) throw world.prepareError;
      if (world.prepareReply) await world.prepareReply.promise;
      return '{}';
    }, async (expected, boundOnly) => {
      if (boundOnly) calls.boundChecks = (calls.boundChecks || 0) + 1;
      calls.probes.push(expected);
      return world.probeReply ? world.probeReply.promise : world.rpc;
    }, (session, message) => calls.log.push({ session, message, at: clock.now }));
    controller.setOnChange((state, detail) => states.push({ state, detail, recovering: controller.recovering }));
    return controller;
  }
  newController();
  return { get controller() { return controller; }, newController, clock, world, calls, observerCalls,
    authorizationCallbacks, authorize(granted) { authorizationCallback?.(granted); }, states, exports };
}
async function adopt(h) {
  assert.equal(await h.controller.adopt(), true);
  assert.equal(h.controller.control, 'on');
}
async function lose(h) {
  h.world.channel = 'absent';
  h.world.rpc = { ...unknown };
  await h.controller.verifyAlive();
  assert.equal(h.controller.state, 'off');
}
function retryDelay(h, expected) {
  assert.equal(h.controller.recovering, true, 'off must expose recovery before notifying the plugin');
  assert.deepEqual(h.clock.timeouts().map(timer => timer.due - h.clock.now), [expected]);
}
function pluginHarness() {
  const h = controllerHarness();
  const net = asDefault(class { setContext() {} cancelPreparation() {} });
  const calls = { statuses: [], cards: [], tempStops: 0, taskStops: 0, taskStarts: 0, recovering: 0 };
  const temp = {
    wanted: true, reply: null,
    session() { return ''; },
    isUiAlive() { return true; },
    bindingContext() { return null; },
    isWanted() { return this.wanted; },
    async arm() { this.wanted = true; return this.reply ? this.reply.promise : true; },
    pausePreview() {},
    stop() { this.wanted = false; calls.tempStops++; },
  };
  const { default: BowelPlugin } = load('BowelPlugin.ets', {
    '@ohos/flutter_ohos': {},
    '@ohos.commonEventManager': asDefault({}),
    '@kit.CoreFileKit': { fileIo: {} },
    'libentry.so': asDefault({ setVpnStatus(status, detail) { calls.statuses.push({ status, detail }); } }),
    './BowelShellPlugin': { BowelShellPlugin: class {} },
    './VpnSystem': { VPN_BUNDLE: 'com.oboo.bowel.ohos' },
    './VpnController': h.exports,
    './VpnIpc': { async probeVpnExtension() { return ready; }, vpnExtensionBound() { return true; } },
    './DiagLog': asDefault(class { setContext() {} append() {} vpn() {} }),
    './SystemFaultLog': asDefault({ start() {}, async report() { return '{}'; }, async clear() {} }),
    './VpnNet': net,
    './BowelKeepAlive': asDefault({
      vpnConnected() {}, vpnRecovering() { calls.recovering++; },
      async stop() { calls.taskStops++; },
      async start() { calls.taskStarts++; return true; },
      status() { return { state: 'off' }; },
    }),
    './TempWatchdog': asDefault(temp),
    './VpnEvents': {},
    '../form/CardState': { publishCard(ctx, confirmed, detail) { calls.cards.push([confirmed, detail]); } },
  }, h.clock);
  const plugin = new BowelPlugin(context);
  plugin.vpn.dispose();
  plugin.vpn = h.controller;
  h.controller.setOnChange((state, detail) => {
    h.states.push({ state, detail, recovering: h.controller.recovering });
    plugin.onVpnState(state, detail);
  });
  return { ...h, plugin, temp, pluginCalls: calls };
}

const tests = [];
function test(name, run) { tests.push({ name, run }); }

test('A missing system callback starts one fresh session on the 9s deadline, without an off transition', async () => {
  const h = controllerHarness();
  try {
    h.world.channel = 'absent';
    const lost = deferred();
    h.world.startReply = lost;
    const started = h.controller.start();
    await h.clock.advance(8999);
    const first = h.calls.starts[0].parameters.sessionId;
    assert.equal(h.calls.stops, 0);
    await h.clock.advance(1);
    assert.equal(h.calls.stops, 1);
    assert.equal(h.calls.prepares, 2, 'second preparation begins at the deadline');
    assert.equal(h.controller.state, 'starting');
    assert.ok(h.calls.log.some(line => line.session === first && line.message.includes('deadline callback=false')));
    h.world.startReply = null;
    await h.clock.advance(2000);
    assert.equal(await started, true);
    assert.equal(h.calls.prepares, 2);
    assert.equal(h.calls.starts.length, 2);
    assert.notEqual(first, h.controller.session);
    h.controller.onStartFailed(first, 'late failure');
    lost.reject(new Error('late reject'));
    await flush();
    assert.deepEqual(h.states.map(item => item.state), ['starting', 'verifying']);
    assert.deepEqual(h.clock.timeouts().map(t=>t.delay), [4001]);
  } finally { h.controller.dispose(); }
});

test('Undefined stop and RPC errors cannot break the 9s deadline or its fresh retry', async () => {
  const h = controllerHarness();
  try {
    h.world.channel = 'absent';
    h.world.startReply = deferred();
    h.world.stop = () => Promise.reject(undefined);
    const start = h.controller.start();
    await flush();
    h.world.channel = 'owned';
    h.controller.prober = () => Promise.reject(undefined);
    await h.clock.advance(300);
    assert.ok(h.calls.log.some(row => row.message.includes('RPC unavailable establish failed')));
    h.world.channel = 'absent';
    await h.clock.advance(8700);
    assert.equal(h.calls.stops, 1);
    assert.ok(h.calls.log.some(row => row.session === h.calls.starts[0].parameters.sessionId &&
      row.message.includes('stopVpnExtensionAbility failed')));
    h.world.startReply = null;
    await h.clock.advance(350);
    assert.equal(await start, true);
    assert.deepEqual(h.states.map(s => s.state), ['starting', 'verifying']);
  } finally { h.controller.dispose(); }
});

for (const dispatch of ['throw null', 'reject undefined', 'empty message']) {
  test(`A system ${dispatch} produces one explicit failure, without falsely reporting ready`, async () => {
    const h = controllerHarness();
    try {
      h.world.channel = 'absent';
      h.world.dispatch = () => {
        if (dispatch === 'throw null') throw null;
        return Promise.reject(dispatch === 'empty message' ? new Error('') : undefined);
      };
      const start = h.controller.start();
      await flush();
      assert.equal(h.controller.state, 'off');
      assert.equal(await start, false);
      assert.equal(h.states.at(-1).detail, 'establish failed');
      assert.equal(h.calls.stops, 1);
      assert.equal(h.clock.timeouts().length, 0);
    } finally { h.controller.dispose(); }
  });
}

test('A second missing system callback triggers one full rebuild and a 4min late reply is trace-only', async () => {
  const h = controllerHarness();
  try {
    h.world.channel = 'absent';
    const first = deferred(), second = deferred();
    const stopLimits = [];
    h.world.stop = timeout => stopLimits.push(timeout);
    h.world.dispatch = () => h.calls.starts.length === 1 ? first.promise : second.promise;
    const startedAt = h.clock.now;
    const start = h.controller.start();
    await h.clock.advance(9000 + 350 + 9000);
    assert.deepEqual(stopLimits, [350, 8000]);
    assert.equal(h.controller.state, 'starting');
    assert.ok(h.calls.log.some(row => row.message.includes('rebuild') && row.message.includes('callback=false')));
    await h.clock.advance(1499);
    assert.equal(h.calls.starts.length, 2);
    h.world.dispatch = null;
    await h.clock.advance(1);
    assert.equal(h.calls.starts.length, 3);
    assert.equal(await start, true);
    const params = h.calls.starts.map(want => want.parameters);
    assert.equal(new Set(params.map(p => p.sessionId)).size, 3);
    assert.deepEqual(params.map(p => p.startCallTs - startedAt), [0, 9350, 19850]);
    assert.equal(h.calls.prepares, 3);
    assert.ok(h.calls.log.some(row => row.session === params[2].sessionId &&
      row.message.includes('system callback elapsedMs=0 late=false')), 'ready before callback is normal');
    assert.deepEqual(h.observerCalls, { created: 1, on: 3, off: 2 });
    await h.clock.advance(240000 - 19850);
    first.resolve();
    second.reject(undefined);
    await flush();
    const callback = h.calls.log.find(row => row.session === params[0].sessionId && row.message.includes('system callback'));
    assert.match(callback.message, /elapsedMs=240000 late=true/);
    assert.ok(h.calls.log.some(row => row.session === params[1].sessionId && /system rejected.*late=true/.test(row.message)));
    assert.equal(h.controller.session, params[2].sessionId);
    assert.deepEqual(h.states.map(s => s.state), ['starting', 'verifying', 'degraded']);
    assert.equal(h.clock.timeouts().length, 0);
    console.log('simulated establish:', JSON.stringify(h.calls.log));
  } finally { h.controller.dispose(); }
});

test('A rebuild with no callback stops with a reason and cannot repeat forever', async () => {
  const h = controllerHarness();
  try {
    h.world.channel = 'absent';
    h.world.startReply = deferred();
    const start = h.controller.start();
    await h.clock.advance(150000);
    assert.equal(await start, false);
    assert.equal(h.calls.starts.length, 3);
    assert.equal(h.calls.stops, 3);
    assert.deepEqual(h.states.map(s => s.state), ['starting', 'off']);
    assert.match(h.states.at(-1).detail, /重建.*未回调/);
    assert.equal(h.clock.pending.size, 0);
  } finally { h.controller.dispose(); }
});

for (const interrupt of ['stop', 'foreign']) {
  test(`A ${interrupt} during the full rebuild gap prevents a third dispatch`, async () => {
    const h = controllerHarness();
    try {
      h.world.channel = 'absent';
      h.world.startReply = deferred();
      const start = h.controller.start();
      await h.clock.advance(9000 + 350 + 9000 + 1);
      assert.equal(h.controller.state, 'starting');
      if (interrupt === 'stop') h.controller.stop();
      else h.world.channel = 'foreign';
      await h.clock.advance(30000);
      assert.equal(await start, false);
      assert.equal(h.calls.starts.length, 2);
      assert.equal(h.controller.state, 'off');
      if (interrupt === 'foreign') assert.equal(h.states.at(-1).detail, 'vpn_slot_busy');
    } finally { h.controller.dispose(); }
  });
}

test('Two missing TUN events expire once and do not enter automatic recovery', async () => {
  const h = controllerHarness();
  try {
    await adopt(h);
    await lose(h);
    h.world.noTun = true;
    await h.clock.advance(5000 + 9000 + 350);
    assert.equal(h.calls.starts.length, 2);
    h.controller.onTunCreated(h.calls.starts[0].parameters.sessionId);
    await h.clock.advance(8999);
    assert.equal(h.controller.state, 'starting');
    await h.clock.advance(1);
    assert.equal(h.controller.state, 'off');
    assert.equal(h.states.filter(s => s.detail === '等待 VPN 隧道创建超时').length, 1);
    assert.equal(h.controller.recovering, false);
    assert.equal(h.calls.log.filter(line => line.message.includes('deadline callback=true')).length, 2);
    await h.clock.advance(90000);
    assert.equal(h.calls.starts.length, 2);
  } finally { h.controller.dispose(); }
});

test('A stalled network enumeration cannot postpone the deadline or block an explicit stop', async () => {
  const h = controllerHarness();
  try {
    h.world.channel = 'absent';
    h.world.noTun = true;
    const start = h.controller.start();
    await flush();
    const lookup = deferred();
    h.world.channelReply = lookup;
    await h.clock.advance(9000);
    assert.equal(h.calls.stops, 1);
    const stop = h.controller.stop();
    lookup.resolve({ state: 'owned', netId: 13 });
    await h.clock.advance(30000);
    assert.equal(await start, false);
    assert.equal(await stop, true);
    assert.equal(h.controller.state, 'off');
    assert.equal(h.calls.starts.length, 1);
  } finally { h.controller.dispose(); }
});

test('TUN readiness waits for data health; stale or missing reports cannot produce on', async () => {
  const h=pluginHarness();
  try {
    await adopt(h);
    const vpn=h.controller, id=vpn.session;
    const report=(state,ts=h.clock.now,session=id,rebuild=false)=>vpn.onPlaneReport(session,state,ts,rebuild);
    assert.equal(vpn.state,'verifying');
    report('healthy',h.clock.now,'retired');
    assert.equal(vpn.state,'verifying');
    report('healthy');
    assert.equal(vpn.state,'on');
    await h.clock.advance(4001);
    assert.equal(vpn.state,'on');
    report('healthy',h.clock.now-4001);
    await h.clock.advance(2000);
    assert.equal(vpn.state,'on');
    report('healthy',h.clock.now,'retired');
    await h.clock.advance(1999);
    assert.equal(vpn.state,'on');
    await h.clock.advance(1);
    assert.equal(vpn.state,'degraded');
    assert.equal(vpn.control,'on');
    report('healthy',h.clock.now-4001);
    assert.equal(vpn.state,'degraded');
    report('healthy');
    assert.equal(vpn.state,'on');
    await h.clock.advance(1);
    report('degraded',h.clock.now,id,true);
    report('healthy',h.clock.now,id);
    h.world.channel='absent'; h.world.rpc=unknown;
    await vpn.verifyAlive();
    assert.equal(vpn.state,'degraded');
    assert.equal(h.calls.stops,0);
    assert.equal(h.calls.starts.length,0);
    assert.deepEqual(h.pluginCalls.statuses.map(x=>x.status),['verifying','on','degraded','on','rebuilding']);
    vpn.onTunCreated(id);
    assert.equal(vpn.state,'verifying');
    assert.equal(h.pluginCalls.statuses.at(-1).status,'verifying');
    await vpn.stop();
    report('healthy');
    assert.equal(vpn.state,'off');
    assert.equal(h.clock.pending.size,0);
  } finally {h.controller.dispose();}
});

test('replay the 15 short timeout intervals from the 17:01 export without suppressing the three core failures', async () => {
  const h = pluginHarness();
  try {
    await adopt(h);
    const vpn = h.controller;
    const send = state => vpn.onPlaneReport(vpn.session, state, h.clock.now, false);
    // Synthetic heartbeats using only the elapsed milliseconds between timeout and recovery.
    const delays = [1298, 185, 164, 255, 240, 839, 1702, 1571, 1013, 479, 157, 975, 810, 647, 284];
    send('healthy');
    for (const delay of delays) {
      await h.clock.advance(4001 + delay);
      assert.equal(vpn.state, 'on');
      send('healthy');
    }
    assert.equal(h.calls.log.filter(line => line.message.includes('missed report count=1')).length, 15);
    for (const delay of [4094, 2010, 5020]) {
      await h.clock.advance(1); send('degraded');
      assert.equal(vpn.state, 'degraded');
      await h.clock.advance(delay); send('healthy');
      assert.equal(vpn.state, 'on');
    }
    assert.deepEqual(h.states.filter(item => item.state === 'degraded').map(item => item.detail), ['core', 'core', 'core']);
    assert.equal(h.calls.stops + h.calls.starts.length, 0);
  } finally { h.controller.dispose(); }
});

test('30min simulated heartbeat jitter resets consecutive misses and leaves real failures immediate', async () => {
  const h = pluginHarness();
  try {
    await adopt(h);
    const vpn = h.controller, id = vpn.session;
    const send = state => vpn.onPlaneReport(id, state, h.clock.now, false);
    send('healthy');
    const started = h.clock.now;
    for (let i = 0; i < 180; i++) {
      const gap = i % 2 ? 7000 : 4500;
      await h.clock.advance(gap);
      assert.equal(vpn.state, 'on');
      send('healthy');
      await h.clock.advance(10000 - gap);
      send('healthy');
    }
    assert.equal(h.clock.now - started, 1800000);
    assert.deepEqual(h.pluginCalls.statuses.map(x => x.status), ['verifying', 'on']);
    assert.equal(h.calls.log.filter(x => x.message.includes('missed report count=2')).length, 90);
    assert.equal(h.calls.starts.length + h.calls.stops, 0);
    await h.clock.advance(6001);
    send('degraded');
    assert.equal(vpn.state, 'degraded');
    assert.equal(h.states.at(-1).detail, 'core');
    await h.clock.advance(1); send('healthy');
    await h.clock.advance(8000); assert.equal(vpn.state, 'on');
    await h.clock.advance(1); assert.equal(vpn.state, 'degraded');
    assert.equal(h.states.at(-1).detail, 'report_timeout');
    assert.equal(h.calls.starts.length + h.calls.stops, 0);
  } finally { h.controller.dispose(); }
});

test('reopen publishes on immediately for fresh Temp health confirmed by the same live RPC session', async () => {
  for (const age of [1600, 4001]) {
    const h = pluginHarness();
    try {
      h.temp.healthyTs = id => id === ready.sessionId ? h.clock.now - age : 0;
      h.plugin.startBridge = async () => {};
      await h.plugin.onMethodCall({ method: 'start' }, {
        success(value) { assert.equal(value, true); }, error(code, text) { throw Error(`${code} ${text}`); },
      });
      assert.equal(h.controller.session, ready.sessionId);
      assert.deepEqual(h.pluginCalls.statuses.map(item => item.status), [age < 4001 ? 'on' : 'verifying']);
      assert.equal(h.calls.starts.length + h.calls.stops + h.calls.prepares, 0);
    } finally { h.controller.dispose(); }
  }
});

test('reopen during a network enumeration gap needs an existing matching live remote, never a cold probe', async () => {
  for (const sample of ['absent', 'unknown', 'foreign']) {
    for (const saved of ['', ready.sessionId, 'other']) {
      const h = controllerHarness();
      try {
        h.world.channel = sample;
        const ok = await h.controller.adopt('', () => h.clock.now - 600, () => saved);
        const expected = sample !== 'foreign' && saved === ready.sessionId;
        assert.equal(ok, expected);
        assert.equal(h.controller.state, expected ? 'on' : 'off');
        assert.deepEqual(h.calls.probes, sample === 'foreign' || !saved ? [] : [saved]);
        assert.equal(h.calls.boundChecks || 0, h.calls.probes.length);
        assert.equal(h.calls.starts.length + h.calls.stops + h.calls.prepares, 0);
      } finally { h.controller.dispose(); }
    }
  }
});

test('enumeration gap drops late, unknown, stopped and unready replies without scheduling a restart', async () => {
  for (const result of ['unbind', 'switched', 'dispose', 'unknown', 'smartStop', 'unready']) {
    const h = controllerHarness();
    try {
      h.world.channel = 'absent';
      h.world.probeReply = deferred();
      let saved = ready.sessionId;
      const pending = h.controller.adopt('', () => h.clock.now - 400, () => saved);
      await flush();
      assert.equal(h.calls.boundChecks, 1);
      if (result === 'unbind') saved = '';
      if (result === 'switched') saved = 'replacement';
      if (result === 'dispose') h.controller.dispose();
      h.world.probeReply.resolve(result === 'unknown' ? unknown : {
        ...ready, smartStopped: result === 'smartStop', tunnelAlive: result !== 'unready',
      });
      assert.equal(await pending, false);
      assert.equal(h.controller.state, 'off');
      assert.equal(h.controller.recovering, false);
      assert.equal(h.calls.starts.length + h.calls.stops + h.calls.prepares, 0);
    } finally { h.controller.dispose(); }
  }
});

test('plugin reopens from the Temp binding during a missing listing with no transient off', async () => {
  const h = pluginHarness();
  try {
    h.world.channel = 'absent';
    h.temp.boundSession = () => ready.sessionId;
    h.temp.healthyTs = id => id === ready.sessionId ? h.clock.now - 1000 : 0;
    h.plugin.startBridge = async () => {};
    await h.plugin.onMethodCall({ method: 'start' }, {
      success(value) { assert.equal(value, true); }, error(code, message) { throw Error(`${code} ${message}`); },
    });
    assert.deepEqual(h.pluginCalls.statuses.map(item => item.status), ['on']);
    assert.equal(h.controller.session, ready.sessionId);
    assert.equal(h.calls.boundChecks, 1);
    assert.equal(h.calls.starts.length + h.calls.stops + h.calls.prepares, 0);
  } finally { h.controller.dispose(); }
});

test('foreground adopt keeps a dead Bowel data plane in recovery instead of forcing off', async () => {
  const h = pluginHarness();
  try {
    h.world.channel = 'owned';
    h.world.rpc = { ...ready, tunnelReady: false, tunnelAlive: false };
    h.plugin.startBridge = async () => {};
    let started;
    await h.plugin.onMethodCall({ method: 'start', argument: () => undefined }, {
      success(value) { started = value; }, error(code, message) { throw Error(`${code}: ${message}`); },
    });
    assert.equal(started, true);
    assert.equal(h.controller.control, 'off');
    assert.equal(h.controller.recovering, true);
    retryDelay(h, 5000);
    assert.equal(h.pluginCalls.statuses.at(-1).status, 'connecting');
    assert.match(h.pluginCalls.statuses.at(-1).detail, /^vpn_recovering:/);
    assert.equal(h.pluginCalls.tempStops, 0);
    assert.equal(h.pluginCalls.taskStops, 0);
    await h.clock.advance(6000);
    assert.equal(h.controller.control, 'on');
    assert.equal(h.calls.starts.length, 1);
  } finally { h.controller.dispose(); }
});

test('missing target keeps control, card and manual stop while fresh heartbeats arrive', async () => {
  const h = pluginHarness();
  try {
    await adopt(h);
    const vpn = h.controller;
    const session = vpn.session;
    const send = state => vpn.onPlaneReport(session, state, h.clock.now, false);
    const tasks = h.pluginCalls.taskStarts;
    send('target_missing');
    assert.equal(vpn.control, 'on');
    assert.deepEqual(h.pluginCalls.cards.at(-1), [false, 'target_missing']);
    await h.clock.advance(2000);
    send('target_missing');
    await h.clock.advance(8000);
    assert.equal(vpn.state, 'target_missing');
    await h.clock.advance(1);
    assert.equal(vpn.state, 'degraded');
    send('healthy');
    assert.equal(vpn.state, 'on');
    await h.clock.advance(1);
    send('target_missing');
    assert.deepEqual(h.pluginCalls.statuses.map(x => x.status), ['verifying', 'target_missing', 'degraded', 'on', 'target_missing']);
    assert.equal(h.pluginCalls.taskStarts, tasks);
    assert.equal(h.pluginCalls.taskStops + h.calls.stops + h.calls.starts.length, 0);
    assert.equal(await vpn.stop(), true);
    send('healthy');
    assert.equal(vpn.state, 'off');
    assert.equal(h.calls.stops, 1);
    assert.equal(h.clock.pending.size, 0);
  } finally { h.controller.dispose(); }
});

test('A live L3 handoff remains stoppable even with no current carrier', async () => {
  const h=pluginHarness();
  try {
    h.world.channel='absent'; h.world.rpc=unknown;
    assert.equal(await h.controller.adopt('owned-session'),true);
    assert.equal(h.controller.state,'degraded');
    await h.controller.verifyAlive();
    assert.equal(h.calls.stops,0);
    assert.equal(h.pluginCalls.statuses.at(-1).status,'rebuilding');
    await h.controller.stop();
    h.controller.onTunCreated('owned-session');
    assert.equal(h.controller.state,'off');
    assert.equal(h.calls.stops,1);
  } finally { h.controller.dispose(); }
});

test('UI disposal while the extension is creating does not stop its TUN', async () => {
  const h=controllerHarness();
  h.world.channel='absent'; h.world.noTun=true;
  const starting=h.controller.start();
  await h.clock.advance(1);
  assert.equal(h.calls.starts.length,1);
  h.controller.dispose();
  assert.equal(await starting,false);
  assert.equal(h.calls.stops,0);
});

test('Plugin resumes optional work once after establish and does not defer an active session', async () => {
  const h = pluginHarness();
  let trims = 0;
  const trim = () => { trims++; };
  try {
    h.world.channel = 'absent';
    h.world.startReply = deferred();
    const starting = h.controller.start();
    await h.clock.advance(10);
    assert.equal(h.controller.state, 'starting');
    assert.equal(h.plugin.deferTrimUntilEstablished(trim), true);
    assert.equal(h.plugin.deferTrimUntilEstablished(trim), true);
    await h.clock.advance(100);
    assert.equal(trims, 0);
    h.world.startReply.resolve();
    await h.clock.advance(2000);
    assert.equal(await starting, true);
    assert.equal(trims, 1);
    assert.equal(h.plugin.deferTrimUntilEstablished(trim), false);
  } finally { h.controller.dispose(); }
});

test('No provider is terminal, with no keepalive, establish, or retry', async () => {
  for (const message of ['还没有 Provider', '還沒有 Provider', 'まだ Provider がありません', 'No Provider yet']) {
    const h = pluginHarness();
    try {
      h.world.channel = 'absent';
      h.world.prepareError = new Error(message);
      let armed = 0;
      h.temp.arm = async () => { armed++; return true; };
      let result;
      await h.plugin.onMethodCall({ method: 'setVPN', argument: () => true }, { success(ok) { result = ok; } });
      await h.clock.advance(300000);
      assert.equal(result, false);
      assert.equal(armed, 0);
      assert.equal(h.calls.prepares, 1);
      assert.equal(h.calls.starts.length, 0);
      assert.deepEqual(h.states, [{ state: 'off', detail: message, recovering: false }]);
      h.world.channel = 'owned';
      await adopt(h);
      await lose(h);
      await h.clock.advance(300000);
      assert.equal(h.calls.prepares, 2);
      assert.equal(h.controller.recovering, false);
    } finally { h.controller.dispose(); }
  }
});

test('One authorization observer is reused across repeated starts', async () => {
  const h = controllerHarness();
  h.world.channel = 'absent';
  h.world.rpc = { ...unknown };
  try {
    for (let i = 0; i < 20; i++) {
      const starting = h.controller.start();
      await h.clock.advance(2000);
      assert.equal(await starting, true);
      const stopping = h.controller.stop();
      await h.clock.advance(2000);
      assert.equal(await stopping, true);
    }
    assert.equal(h.observerCalls.created, 1, 'native observer must not be recreated per switch');
    assert.equal(h.observerCalls.on, 20);
    assert.equal(h.observerCalls.off, 20);
    h.controller.releaseObserverForExport();
    assert.equal(h.observerCalls.off, 20, 'an already detached callback does not need another off');
  } finally { h.controller.dispose(); }
});

test('UI controller recreation reuses one process authorization observer', async () => {
  const h = controllerHarness();
  h.world.channel = 'absent';
  h.world.rpc = { ...unknown };
  try {
    for (let i = 0; i < 20; i++) {
      const starting = h.controller.start();
      await h.clock.advance(2000);
      assert.equal(await starting, true);
      h.controller.dispose();
      h.newController();
      await adopt(h);
      const stopping = h.controller.stop();
      await h.clock.advance(2000);
      assert.equal(await stopping, true);
    }
    assert.equal(h.observerCalls.created, 1, 'UI removal must not abandon a native observer on every reopen');
    assert.equal(h.calls.starts.length, 20);
    assert.equal(h.calls.stops, 20, 'dispose and adopt must leave the running tunnel alone');
  } finally { h.controller.dispose(); }
});

test('An old controller cannot handle or unregister the new authorization callback', async () => {
  const h = controllerHarness();
  h.world.channel = 'absent';
  h.world.rpc = { ...unknown };
  h.world.noTun = true;
  let old;
  try {
    old = h.controller;
    const first = old.start();
    await flush();
    assert.equal(h.authorizationCallbacks.length, 1);
    const stale = h.authorizationCallbacks[0];
    h.newController();
    const second = h.controller.start();
    await flush();
    assert.equal(h.authorizationCallbacks.length, 2);
    stale(false);
    assert.equal(old.auth, 'unknown', 'a superseded callback must not mutate the old controller');
    assert.equal(h.controller.auth, 'unknown');
    old.dispose();
    old.releaseObserverForExport();
    await flush();
    h.authorize(true);
    assert.equal(h.controller.auth, 'granted', 'old cleanup must not unregister the replacement callback');
    h.controller.onTunCreated(h.controller.session);
    assert.equal(await second, true);
    assert.equal(await first, false);
    assert.equal(h.calls.stops, 0, 'old disposal cannot stop the replacement tunnel');
    assert.equal(h.observerCalls.created, 1);
  } finally { old?.dispose(); h.controller.dispose(); }
});

test('Repeated on requests preserve a live session without preparing or querying again', async () => {
  const h = controllerHarness();
  try {
    await adopt(h);
    h.world.channel = 'absent';
    const checks = h.calls.channels;
    for (let i = 0; i < 50; i++) assert.equal(await h.controller.start(), true);
    assert.equal(h.calls.prepares, 0);
    assert.equal(h.calls.starts.length, 0);
    assert.equal(h.calls.stops, 0);
    assert.equal(h.calls.channels, checks);
  } finally { h.controller.dispose(); }
});

test('Concurrent liveness triggers share one check', async () => {
  const h = controllerHarness();
  try {
    await adopt(h);
    h.world.channel = 'absent';
    const reply = deferred();
    h.world.probeReply = reply;
    const checks = Array.from({ length: 50 }, () => h.controller.verifyAlive());
    await flush();
    assert.equal(h.calls.probes.length, 2, 'one adopt and one in-flight health probe');
    reply.resolve({ ...ready });
    await Promise.all(checks);
    assert.equal(h.controller.control, 'on');
    assert.equal(h.calls.stops, 0);
  } finally { h.controller.dispose(); }
});

test('A stale health probe cannot stop a replacement session', async () => {
  const h = controllerHarness();
  try {
    await adopt(h);
    await h.clock.advance(15000);
    const reply = deferred();
    h.world.channel = 'absent';
    h.world.probeReply = reply;
    const checking = h.controller.verifyAlive();
    await flush();
    h.controller.onStopped(ready.sessionId);
    h.world.probeReply = null;
    await h.clock.advance(5000);
    assert.equal(h.controller.control, 'on');
    const stops = h.calls.stops;
    reply.resolve({ ...ready, tunnelAlive: false, tunnelReady: false });
    await checking;
    assert.equal(h.controller.control, 'on');
    assert.equal(h.calls.stops, stops);
    assert.equal(h.controller.recovering, false);
  } finally { h.controller.dispose(); }
});

test('Detached controller ignores a late health probe', async () => {
  const h = controllerHarness();
  await adopt(h);
  h.world.channel = 'absent';
  const reply = deferred();
  h.world.probeReply = reply;
  const checking = h.controller.verifyAlive();
  await flush();
  h.controller.dispose();
  reply.resolve({ ...unknown });
  await checking;
  assert.equal(h.calls.stops, 0);
  assert.equal(h.states.length, 1);
  assert.equal(h.clock.pending.size, 0);
});

test('Twenty explicit VPN cycles prepare exactly once per requested start', async () => {
  const h = controllerHarness();
  h.world.channel = 'absent';
  h.world.rpc = { ...unknown };
  try {
    for (let i = 0; i < 20; i++) {
      const starting = h.controller.start();
      const duplicate = h.controller.start();
      assert.equal(starting, duplicate, 'same-direction starts share their result');
      await h.clock.advance(2000);
      assert.equal(await starting, true);
      assert.equal(h.controller.control, 'on');
      assert.equal(await h.controller.stop(), true);
      assert.equal(h.controller.state, 'off');
    }
    assert.equal(h.calls.prepares, 20);
    assert.equal(h.calls.starts.length, 20);
    assert.equal(h.calls.stops, 20);
  } finally { h.controller.dispose(); }
});

test('A canceled preparation cannot revive after off then on', async () => {
  const h = controllerHarness();
  h.world.channel = 'absent';
  const reply = deferred();
  h.world.prepareReply = reply;
  try {
    const first = h.controller.start();
    await flush();
    assert.equal(h.calls.prepares, 1);
    const stopping = h.controller.stop();
    const latest = h.controller.start();
    h.world.prepareReply = null;
    reply.resolve();
    await flush();
    assert.equal(await first, false);
    assert.equal(await stopping, false);
    assert.equal(await latest, true);
    assert.equal(h.calls.starts.length, 1);
    assert.equal(h.calls.stops, 0);
    assert.equal(h.controller.control, 'on');
  } finally { h.controller.dispose(); }
});

test('An old automatic failure cannot publish off over a new explicit request', async () => {
  const h = controllerHarness();
  try {
    await adopt(h);
    await lose(h);
    const reply = deferred();
    h.world.prepareReply = reply;
    await h.clock.advance(5000);
    const stopping = h.controller.stop();
    const latest = h.controller.start();
    h.world.prepareReply = null;
    reply.reject(new Error('old automatic prepare failed'));
    await flush();
    assert.equal(await stopping, false);
    assert.equal(await latest, true);
    assert.equal(h.controller.control, 'on');
    assert.equal(h.controller.recovering, false);
    assert.equal(h.calls.starts.length, 1);
  } finally { h.controller.dispose(); }
});

test('Repeated drops within five minutes recover with 5/15/60/60s backoff', async () => {
  const h = controllerHarness();
  try {
    await adopt(h);
    const began = h.clock.now;
    for (const delay of [5000, 15000, 60000, 60000]) {
      await lose(h);
      retryDelay(h, delay);
      assert.equal(h.states.at(-1).recovering, true);
      await h.clock.advance(delay - 1);
      assert.equal(h.controller.state, 'off');
      await h.clock.advance(1);
      assert.equal(h.controller.control, 'on');
      assert.equal(h.controller.recovering, false);
    }
    assert.equal(h.calls.starts.length, 4);
    assert.ok(h.clock.now - began < 300000, 'all drops must occur inside the old five-minute limit');
  } finally { h.controller.dispose(); }
});

test('Automatic startup failures keep queuing retries beyond the first failure', async () => {
  const h = controllerHarness();
  try {
    await adopt(h);
    await lose(h);
    h.world.prepareError = new Error('temporary configuration failure');
    for (const [wait, next] of [[5000, 15000], [15000, 60000], [60000, 60000]]) {
      await h.clock.advance(wait);
      assert.equal(h.controller.state, 'off');
      retryDelay(h, next);
      assert.equal(h.states.at(-1).recovering, true);
    }
    assert.equal(h.calls.prepares, 3);
    h.world.prepareError = null;
    await h.clock.advance(60000);
    assert.equal(h.controller.control, 'on');
    assert.equal(h.calls.starts.length, 1);
  } finally { h.controller.dispose(); }
});

test('Explicit stop cancels queued recovery and late startup failure cannot requeue', async () => {
  const h = controllerHarness();
  try {
    await adopt(h);
    await lose(h);
    assert.equal(await h.controller.stop(), true);
    assert.equal(h.controller.recovering, false);
    assert.equal(h.clock.pending.size, 0);
    await h.clock.advance(60000);
    assert.equal(h.calls.starts.length, 0);
    h.world.channel = 'owned';
    h.world.rpc = { ...ready };
    await adopt(h);
    await lose(h);
    const reply = deferred();
    h.world.startReply = reply;
    const wait = h.clock.timeouts()[0].due - h.clock.now;
    await h.clock.advance(wait);
    assert.equal(h.controller.state, 'starting');
    const stopping = h.controller.stop();
    assert.equal(h.controller.recovering, false);
    reply.reject(new Error('late platform start failure'));
    assert.equal(await stopping, true);
    await flush();
    assert.equal(h.controller.state, 'off');
    assert.equal(h.clock.pending.size, 0);
    await h.clock.advance(300000);
    assert.equal(h.calls.starts.length, 1);
    assert.equal(h.controller.recovering, false);
  } finally { h.controller.dispose(); }
});

test('Dispose closes independent interval, network watcher and pending recovery for Temp handoff', async () => {
  const h = controllerHarness();
  await adopt(h);
  assert.deepEqual(h.clock.intervals().map(timer => timer.delay), [15000]);
  h.controller.dispose();
  assert.equal(h.clock.pending.size, 0);
  assert.equal(h.calls.unregisters, 1);
  const probes = h.calls.channels;
  h.world.channel = 'absent';
  h.world.rpc = { ...unknown };
  await h.clock.advance(300000);
  assert.equal(h.calls.channels, probes, 'detached UI must not compete with Temp watchdog');
  assert.equal(h.calls.starts.length, 0);
  const queued = controllerHarness();
  await adopt(queued);
  await lose(queued);
  queued.controller.dispose();
  assert.equal(queued.controller.recovering, false);
  assert.equal(queued.clock.pending.size, 0);
  await queued.clock.advance(300000);
  assert.equal(queued.calls.starts.length, 0);
});

test('Foreign VPN terminates recovery without starting or stopping its connection', async () => {
  const h = controllerHarness();
  try {
    await adopt(h);
    h.world.channel = 'foreign';
    await h.controller.verifyAlive();
    assert.equal(h.controller.state, 'off');
    assert.equal(h.controller.recovering, false);
    assert.equal(h.clock.pending.size, 0);
    await h.clock.advance(300000);
    assert.equal(h.calls.starts.length, 0);
    assert.equal(h.calls.stops, 0);
    h.world.channel = 'owned';
    h.world.rpc = { ...ready };
    await adopt(h);
    await lose(h);
    h.world.channel = 'foreign';
    await h.clock.advance(5000);
    assert.equal(h.states.at(-1).detail, 'vpn_slot_busy');
    assert.equal(h.controller.recovering, false);
    assert.equal(h.clock.pending.size, 0);
    assert.equal(h.calls.starts.length, 0);
    assert.equal(h.calls.stops, 0);
  } finally { h.controller.dispose(); }
});

test('Absent bearer with live expected-session RPC preserves the running VPN', async () => {
  const h = controllerHarness();
  try {
    await adopt(h);
    h.world.channel = 'absent';
    await h.controller.verifyAlive();
    assert.deepEqual(h.calls.probes, ['', ready.sessionId]);
    assert.equal(h.controller.control, 'on');
    assert.equal(h.controller.recovering, false);
    assert.equal(h.states.length, 1, 'network enumeration omission must not emit off');
    assert.equal(h.calls.stops, 0);
    assert.equal(h.calls.starts.length, 0);
    assert.deepEqual(h.clock.timeouts().map(t => t.delay), [4001]);
  } finally { h.controller.dispose(); }
});

test('15s interval independently checks RPC and schedules recovery without UI calls or netLost', async () => {
  const h = controllerHarness();
  try {
    await adopt(h);
    h.world.rpc = { ...ready, tunnelReady: false, tunnelAlive: false };
    await h.clock.advance(14999);
    assert.equal(h.controller.control, 'on');
    assert.equal(h.calls.probes.length, 1);
    await h.clock.advance(1);
    assert.deepEqual(h.calls.probes, ['', ready.sessionId]);
    assert.equal(h.calls.stops, 1, 'real verifyAlive must clean the stopped data plane');
    assert.equal(h.controller.state, 'off');
    retryDelay(h, 5000);
    assert.equal(h.clock.intervals().length, 0);
    await h.clock.advance(5000);
    assert.equal(h.controller.control, 'on');
    assert.equal(h.clock.intervals().length, 1, 'successful recovery rearms one interval');
  } finally { h.controller.dispose(); }
});

test('Plugin maps recovering off to connecting, retains tasks, and stops tasks at terminal off', async () => {
  const h = pluginHarness();
  try {
    await adopt(h);
    await flush();
    await lose(h);
    assert.equal(h.pluginCalls.statuses.at(-1).status, 'connecting');
    assert.match(h.pluginCalls.statuses.at(-1).detail, /^vpn_recovering:/);
    assert.equal(h.pluginCalls.recovering, 1);
    assert.equal(h.pluginCalls.tempStops, 0);
    assert.equal(h.pluginCalls.taskStops, 0);
    assert.equal(h.temp.isWanted(), true);
    const reply = deferred();
    h.world.startReply = reply;
    await h.clock.advance(5000);
    assert.equal(h.controller.state, 'starting');
    assert.equal(h.pluginCalls.statuses.at(-1).status, 'connecting');
    assert.match(h.pluginCalls.statuses.at(-1).detail, /^vpn_recovering:/);
    assert.equal(h.pluginCalls.tempStops, 0);
    assert.equal(h.pluginCalls.taskStops, 0);
    reply.resolve();
    await flush();
    assert.equal(h.controller.control, 'on');
    h.world.startReply = null;
    await lose(h);
    h.world.channel = 'foreign';
    await h.clock.advance(h.clock.timeouts()[0].due - h.clock.now);
    assert.equal(h.pluginCalls.statuses.at(-1).status, 'off');
    assert.doesNotMatch(h.pluginCalls.statuses.at(-1).detail, /^vpn_recovering:/);
    assert.ok(h.pluginCalls.tempStops > 0);
    assert.ok(h.pluginCalls.taskStops > 0);
    assert.equal(h.temp.isWanted(), false);
  } finally { h.controller.dispose(); }
});

test('Late arm fallback cannot restore a task after the keepalive intent changed', async () => {
  const h = pluginHarness();
  try {
    const reply = deferred();
    h.temp.reply = reply;
    const arming = h.plugin.armBgTask(context, h.plugin.keepAliveIntent);
    h.plugin.keepAliveIntent++;
    reply.resolve(false);
    await arming;
    assert.equal(h.temp.isWanted(), true, 'intent guard must work independently of wanted guard');
    assert.equal(h.pluginCalls.taskStarts, 0);
  } finally { h.controller.dispose(); }
});

test('Late arm fallback respects Temp wanted=false; current wanted intent still permits fallback', async () => {
  const h = pluginHarness();
  try {
    const reply = deferred();
    h.temp.reply = reply;
    const arming = h.plugin.armBgTask(context, h.plugin.keepAliveIntent);
    h.temp.stop();
    reply.resolve(false);
    await arming;
    assert.equal(h.pluginCalls.taskStarts, 0);
    h.temp.reply = deferred();
    const current = h.plugin.armBgTask(context, h.plugin.keepAliveIntent);
    h.temp.reply.resolve(false);
    await current;
    assert.equal(h.pluginCalls.taskStarts, 1, 'legitimate Temp failure still starts the fallback task');
  } finally { h.controller.dispose(); }
});

(async () => {
  let passed = 0;
  let failed = 0;
  for (const { name, run } of tests) {
    let watchdog;
    try {
      await Promise.race([
        Promise.resolve().then(run),
        new Promise((_, reject) => {
          watchdog = setTimeout(() => reject(new Error('test did not settle within 2s')), 2000);
        }),
      ]);
      passed++;
      console.log(`PASS: ${name}`);
    } catch (error) {
      failed++;
      console.error(`FAIL: ${name}`);
      console.error(error);
    } finally { clearTimeout(watchdog); }
  }
  console.log(`TOTAL: ${tests.length}; PASS: ${passed}; FAIL: ${failed}`);
  if (failed) process.exitCode = 1;
})().catch(error => { console.error(error); process.exitCode = 1; });
