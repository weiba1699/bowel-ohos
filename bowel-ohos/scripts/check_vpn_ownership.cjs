// Run production ArkTS with HarmonyOS/native APIs mocked at the boundary; never build a HAP.
const assert = require('node:assert/strict');
const fs = require('node:fs');
const path = require('node:path');
const vm = require('node:vm');
const ts = require(process.argv[2]);
const ets = path.join(__dirname, '../ohos/entry/src/main/ets/plugins');
const asDefault = value => ({ __esModule: true, default: value });
const hilog = { info() {}, warn() {}, error() {}, debug() {} };

function fakeTimers() {
  let nextId = 0;
  const pending = new Map();
  return {
    pending,
    setTimeout(callback, delay, ...args) {
      const id = ++nextId;
      pending.set(id, { callback, delay, args });
      return id;
    },
    clearTimeout(id) { pending.delete(id); },
    fireAll() {
      for (const [id, timer] of [...pending]) {
        pending.delete(id);
        timer.callback(...timer.args);
      }
    },
  };
}

function load(file, imports = {}, extra = {}) {
  const module = { exports: {} };
  const code = ts.transpileModule(fs.readFileSync(path.join(ets, file), 'utf8'), {
    compilerOptions: { target: ts.ScriptTarget.ES2020, module: ts.ModuleKind.CommonJS },
    fileName: file.replace(/\.ets$/, '.ts'),
  }).outputText;
  vm.runInNewContext(code, {
    module, exports: module.exports, setInterval() { return 1; }, clearInterval() {}, ...fakeTimers(), ...extra,
    require(name) {
      if (Object.hasOwn(imports, name)) return imports[name];
      if (name === '@ohos.hilog') return asDefault(hilog);
      throw new Error(`unexpected import ${name} in ${file}`);
    },
  }, { filename: file });
  return module.exports;
}

// Values made in a vm have different prototypes; compare their public data only.
const plain = value => JSON.parse(JSON.stringify(value));
const events = load('VpnEvents.ets');
const unknown = {
  known: false, sessionId: '', runTime: 0,
  tunnelReady: false, tunnelAlive: false, smartStopped: false,
};
const ready = {
  known: true, sessionId: 'bowel-session', runTime: 100,
  tunnelReady: true, tunnelAlive: true, smartStopped: false,
};
const context = { filesDir: '/virtual/bowel' };
const VPN = 4;
const WIFI = 1;
function net(netId, bearer, address) {
  return {
    netId,
    caps: { bearerTypes: [bearer] },
    props: { linkAddresses: [{ address: { address } }] },
  };
}
const matchingNet = () => net(100, VPN, '172.19.0.1/30');
const foreignNet = () => net(200, VPN, '10.8.0.1');

function networkMock(nets, failures = {}) {
  const calls = { query: 0, capabilities: 0, properties: 0 };
  function read(kind, value) {
    calls[kind]++;
    if (failures[kind]) throw failures[kind];
    return value;
  }
  const api = {
    NetBearType: { BEARER_VPN: VPN },
    getAllNetsSync() { return read('query', nets.map(({ netId }) => ({ netId }))); },
    getNetCapabilitiesSync(handle) {
      return read('capabilities', nets.find(n => n.netId === handle.netId).caps);
    },
    getConnectionPropertiesSync(handle) {
      return read('properties', nets.find(n => n.netId === handle.netId).props);
    },
    async getAllNets() { return api.getAllNetsSync(); },
    async getNetCapabilities(handle) { return api.getNetCapabilitiesSync(handle); },
    async getConnectionProperties(handle) { return api.getConnectionPropertiesSync(handle); },
  };
  return { api, calls };
}

function systemHarness(nets, failures = {}, onStart) {
  const network = networkMock(nets, failures);
  const calls = { starts: [], stops: [] };
  const system = load('VpnSystem.ets', {
    '@ohos.net.connection': asDefault(network.api),
    './VpnIpc': { releaseVpnExtension() {} },
    '@ohos.net.vpnExtension': asDefault({
      async startVpnExtensionAbility(want) {
        calls.starts.push(want);
        if (onStart) onStart(want);
      },
      async stopVpnExtensionAbility(want) { calls.stops.push(want); },
    }),
  });
  return { system, network, calls };
}

function controllerHarness(channel, probe = unknown) {
  const states = [];
  let starts = 0;
  let stops = 0;
  let prepares = 0;
  const { VpnController } = load('VpnController.ets', {
    './PlaneReportTimer': load('PlaneReportTimer.ets'),
    '@ohos.net.connection': asDefault({
      createNetConnection() { return { on() {}, register() {}, unregister() {} }; },
      NetBearType: { BEARER_VPN: VPN },
    }),
    '@ohos.net.vpnExtension': asDefault({}),
    './VpnSystem': {
      async probeVpnChannel() { return { state: channel, netId: 100 }; },
      async startVpnExtension() { starts++; },
      async stopVpnExtension() { stops++; },
      vpnWant(parameters) { return { parameters }; },
      async waitVpn() { return true; },
    },
  });
  const controller = new VpnController(async () => { prepares++; return '{}'; }, async () => probe, () => {});
  controller.setOnChange((state, detail) => states.push({ state, detail }));
  return {
    controller, states,
    get starts() { return starts; }, get stops() { return stops; },
    get prepares() { return prepares; },
  };
}

function headlessHarness(nets, probe = unknown, failures = {}) {
  const h = systemHarness(nets, failures);
  const probes = [];
  const { ensureConnectedHeadless } = load('VpnHeadless.ets', {
    './VpnSystem': h.system,
    './VpnIpc': { async probeVpnExtension(...args) { probes.push(args); return probe; } },
    './VpnEvents': events,
    './AppSplitStore': { AppSplitStore: {
      async load() { throw new Error('an occupied slot must not prepare a new configuration'); },
    } },
    '@kit.CoreFileKit': { fileIo: {
      readTextSync() { throw new Error('an occupied slot must not read config.yaml'); },
    } },
    '@ohos.commonEventManager': asDefault({
      createSubscriber() { throw new Error('an occupied slot must not subscribe for a new tunnel'); },
    }),
  });
  return { ...h, probes, connect: () => ensureConnectedHeadless(context) };
}

function deferred() {
  let resolve;
  let reject;
  const promise = new Promise((yes, no) => { resolve = yes; reject = no; });
  return { promise, resolve, reject };
}

function abilityHarness(visibleForeign = false) {
  const network = networkMock(visibleForeign ? [foreignNet()] : []);
  const timers = fakeTimers();
  const creating = deferred();
  const reply = deferred();
  const published = [];
  const trace = [];
  const calls = { connections: 0, creates: 0, destroys: 0, dataPlanes: 0, stops: 0, exits: [] };
  const slot = { owner: 'foreign' };
  const native = { stopping: false };
  const conn = {
    async protectProcessNet() {},
    async create(config) {
      calls.creates++;
      trace.push('create');
      creating.resolve(config);
      const fd = await reply.promise;
      slot.owner = 'bowel';
      trace.push('created');
      return fd;
    },
    async destroy() {
      calls.destroys++;
      trace.push('destroy');
      slot.owner = null;
    },
  };
  const { default: BowelVpnAbility } = load('../vpnability/BowelVpnAbility.ets', {
    '@ohos.app.ability.VpnExtensionAbility': asDefault(class {
      constructor() { this.context = context; }
    }),
    '@ohos.net.vpnExtension': asDefault({ createVpnConnection() { calls.connections++; return conn; } }),
    '@ohos.net.connection': asDefault(network.api),
    '@ohos.commonEventManager': asDefault({
      publish(event, options, callback) {
        trace.push(event);
        published.push({ event, ...plain(options) });
        callback(null);
      },
    }),
    '@ohos.process': asDefault({ pid: 1234, exit(code) { calls.exits.push(code); } }),
    '@kit.CoreFileKit': { fileIo: {
      OpenMode: { CREATE: 1, WRITE_ONLY: 2, TRUNC: 4 },
      accessSync() { return false; },
      openSync(file) { return { fd: file }; },
      writeSync(fd, value) { if (fd.endsWith('vpn-events.log')) trace.push(value); }, closeSync() {},
    } },
    'libentry.so': asDefault({
      setAppDir() { return 0; },
      startTunnel(fd, session) {
        assert.equal(fd, 77);
        calls.dataPlanes++;
        trace.push(`native startTunnel session=${session}`);
        return 0;
      },
      stopTunnel() { calls.stops++; trace.push('stopTunnel'); },
      tunnelRunning() { return slot.owner === 'bowel'; },
      tunnelStopping() { return native.stopping; },
    }),
    '@kit.IPCKit': { rpc: {} },
    '../plugins/VpnIpc': { VpnServiceStub: class {} },
    '../plugins/VpnEvents': events,
  }, timers);
  const ability = new BowelVpnAbility();
  // Exercise the production startDataPlane path up to the native boundary.
  return {
    ability, network, timers, creating, reply, published, trace, calls, slot, native,
    start() {
      return ability.onCreate({ parameters: {
        sessionId: 'ownership-test', startCallTs: Date.now() - 25,
        vpnConfig: JSON.stringify({ ipv4Address: '172.19.0.1/30', routeAddress: ['0.0.0.0/0'] }),
      } });
    },
  };
}

async function flushMicrotasks() {
  for (let i = 0; i < 24; i++) await Promise.resolve();
}

async function checkCreateFailure(visibleForeign, failure, expected) {
  const h = abilityHarness(visibleForeign);
  const starting = h.start();
  await h.creating.promise;
  assert.equal(h.calls.creates, 1);
  assert.equal(h.calls.destroys, 0, 'must not destroy an existing VPN before conn.create settles');
  assert.equal(h.slot.owner, 'foreign');
  assert.equal(h.published.length, 0);
  h.reply.reject(failure);
  await starting;
  assert.equal(h.calls.destroys, 0, 'failed create never acquired the connection being destroyed');
  assert.equal(h.calls.dataPlanes, 0);
  assert.equal(h.slot.owner, 'foreign', 'the other VPN must retain the system slot');
  assert.deepEqual(h.published, [{
    event: events.EVENT_VPN_START_FAILED,
    code: -1, data: expected, parameters: { sessionId: 'ownership-test' },
  }]);
  h.ability.onDestroy();
  await flushMicrotasks();
  h.timers.fireAll();
  assert.equal(h.calls.destroys, 0, 'late onDestroy/exit must not destroy the other VPN either');
  assert.equal(h.slot.owner, 'foreign');
  assert.deepEqual(h.calls.exits, [0]);
}

function cardHarness(nets) {
  const network = networkMock(nets);
  const { readCardData } = load('../form/CardState.ets', {
    '@ohos.net.connection': asDefault(network.api),
    '@kit.CoreFileKit': { fileIo: {} },
    '@kit.FormKit': { formBindingData: {}, formInfo: {}, formProvider: {} },
    '@kit.PerformanceAnalysisKit': { hilog },
  });
  return (confirmed, detail) => plain(readCardData(context, confirmed, detail));
}

const tests = [];
function test(name, run) { tests.push({ name, run }); }

test('Controller: shared TUN address without Bowel RPC is not adopted', async () => {
  const h = controllerHarness('owned');
  assert.equal(await h.controller.adopt(), false);
  assert.equal(h.controller.state, 'off');
});
test('Controller: unverified VPN is neither started, stopped nor shown as connected', async () => {
  const h = controllerHarness('owned');
  assert.equal(await h.controller.start(), false);
  assert.equal(h.controller.state, 'off');
  assert.equal(h.starts, 0);
  assert.equal(h.stops, 0);
  assert.equal(h.prepares, 0);
  assert.ok(h.states.at(-1).detail.length > 0, 'refusal must carry a visible reason');
});
test('Controller: foreign VPN refuses connection without changing its system slot', async () => {
  const h = controllerHarness('foreign');
  assert.equal(await h.controller.start(), false);
  assert.equal(h.states.at(-1).detail, 'vpn_slot_busy');
  assert.equal(h.starts, 0);
  assert.equal(h.stops, 0);
});
test('Controller: unreadable VPN state cannot fall through to system start', async () => {
  const h = controllerHarness('unknown');
  assert.equal(await h.controller.start(), false);
  assert.equal(h.starts, 0);
  assert.equal(h.stops, 0);
});
test('Controller: running Bowel RPC session can be adopted without rebuilding', async () => {
  const h = controllerHarness('owned', ready);
  try {
    assert.equal(await h.controller.adopt(), true);
    assert.equal(h.controller.control, 'on');
    assert.equal(h.starts, 0);
    assert.equal(h.stops, 0);
  } finally {
    h.controller.dispose();
  }
});

for (const kind of ['query', 'capabilities', 'properties']) {
  test(`VpnSystem: ${kind} failure is unknown, never absent`, async () => {
    const h = systemHarness([matchingNet()], { [kind]: new Error(`${kind} unavailable`) });
    assert.deepEqual(plain(await h.system.probeVpnChannel()), { state: 'unknown', netId: -1 });
    assert.equal(h.network.calls[kind], 1, 'the failing production query must actually be exercised');
  });
}
test('VpnSystem: ordinary network remains absent even with the shared TUN address', async () => {
  const h = systemHarness([net(100, WIFI, '172.19.0.1')]);
  assert.deepEqual(plain(await h.system.probeVpnChannel()), { state: 'absent', netId: -1 });
});
test('VpnSystem: VPN with a different address is foreign', async () => {
  const h = systemHarness([foreignNet()]);
  assert.deepEqual(plain(await h.system.probeVpnChannel()), { state: 'foreign', netId: -1 });
});
for (const address of ['172.19.0.1/30', 'FDFE:DCBA:9876::1%vpn-tun/126']) {
  test(`VpnSystem: ${address} is an owned candidate requiring RPC confirmation`, async () => {
    const h = systemHarness([net(100, VPN, address)]);
    assert.deepEqual(plain(await h.system.probeVpnChannel()), { state: 'owned', netId: 100 });
  });
}

for (const scenario of [
  { name: 'owned + RPC unknown', nets: [matchingNet()], error: 'vpn_slot_unverified', probes: 1 },
  { name: 'foreign', nets: [foreignNet()], error: 'vpn_slot_busy', probes: 0 },
  { name: 'unknown', nets: [matchingNet()], failures: { query: new Error('query unavailable') },
    error: 'vpn_state_unknown', probes: 0 },
  { name: 'owned + live Bowel RPC', nets: [matchingNet()], probe: ready, error: '', probes: 1 },
]) {
  test(`Headless: ${scenario.name} preserves the existing slot and returns its public result`, async () => {
    const h = headlessHarness(scenario.nets, scenario.probe, scenario.failures);
    const result = await h.connect();
    assert.deepEqual(plain(result), {
      ok: scenario.error === '', running: scenario.error === '', error: scenario.error, needsUi: false,
    });
    assert.equal(h.calls.starts.length, 0);
    assert.equal(h.calls.stops.length, 0);
    assert.equal(h.probes.length, scenario.probes);
  });
}

test('Headless: deferred subscription catches synchronous START_FAILED and preserves vpn_slot_busy', async () => {
  const subscriber = {};
  const subscriptionRequested = deferred();
  const subscriptionReady = deferred();
  const timers = fakeTimers();
  let receiver;
  let probes = 0;
  let unsubscribed = 0;
  const h = systemHarness([], {}, want => {
    assert.equal(typeof receiver, 'function', 'subscribe before starting the extension');
    receiver(null, {
      event: events.EVENT_VPN_START_FAILED,
      data: 'vpn_slot_busy', parameters: { sessionId: want.parameters.sessionId },
    });
  });
  const { ensureConnectedHeadless } = load('VpnHeadless.ets', {
    './VpnSystem': h.system,
    './VpnEvents': events,
    './VpnIpc': { async probeVpnExtension() { probes++; return unknown; } },
    './AppSplitStore': { AppSplitStore: {
      async load() { return { mode: 'all', include: [], exclude: [] }; },
    } },
    '@kit.CoreFileKit': { fileIo: { readTextSync() { return 'mode: rule'; } } },
    '@ohos.commonEventManager': asDefault({
      createSubscriber() { subscriptionRequested.resolve(); return subscriptionReady.promise; },
      subscribe(sub, callback) { assert.equal(sub, subscriber); receiver = callback; },
      unsubscribe(sub, callback) { assert.equal(sub, subscriber); unsubscribed++; callback(null); },
    }),
  }, timers);
  const connecting = ensureConnectedHeadless(context);
  await subscriptionRequested.promise;
  await flushMicrotasks();
  assert.equal(h.calls.starts.length, 0, 'deferred subscriber must prevent an early extension start');
  subscriptionReady.resolve(subscriber);
  assert.deepEqual(plain(await connecting), {
    ok: false, running: false, error: 'vpn_slot_busy', needsUi: false,
  });
  assert.equal(h.calls.starts.length, 1);
  assert.equal(h.calls.stops.length, 0, 'an explicit occupied-slot failure must not stop the other VPN');
  assert.equal(probes, 0, 'explicit failure must retain its reason without a fallback RPC');
  assert.equal(unsubscribed, 1);
  assert.equal(timers.pending.size, 0);
});

test('Ability: a parameterless cold connection never creates or stops a VPN', async () => {
  const h = abilityHarness();
  await h.ability.onCreate({});
  h.ability.onDestroy();
  await flushMicrotasks();
  h.timers.fireAll();
  assert.equal(h.calls.connections, 0);
  assert.equal(h.calls.creates, 0);
  assert.equal(h.calls.destroys, 0);
  assert.equal(h.calls.stops, 0);
  assert.deepEqual(h.published, []);
  assert.deepEqual(h.calls.exits, [0]);
});
for (const vpnConfig of [undefined, 'not-json']) {
  test(`Ability: invalid start configuration ${vpnConfig} fails before acquiring native resources`, async () => {
    const h = abilityHarness();
    await h.ability.onCreate({ parameters: { sessionId: 'bad-config', vpnConfig } });
    h.ability.onDestroy();
    await flushMicrotasks();
    h.timers.fireAll();
    assert.equal(h.calls.connections, 0);
    assert.equal(h.calls.creates, 0);
    assert.equal(h.calls.destroys, 0);
    assert.equal(h.calls.stops, 0);
    assert.equal(h.published.length, 1);
    assert.equal(h.published[0].event, events.EVENT_VPN_START_FAILED);
    assert.equal(h.published[0].parameters.sessionId, 'bad-config');
    assert.deepEqual(h.calls.exits, [0]);
  });
}
test('Ability: a stuck create records the call and releases the old extension on destroy', async () => {
  const h = abilityHarness();
  h.start();
  await h.creating.promise;
  const log = h.trace.join(' ');
  assert.match(log, /ts=\d+ pid=1234 session=ownership-test onCreate: begin/);
  assert.match(log, /ts=\d+ pid=1234 session=ownership-test establish: call/);
  assert.doesNotMatch(log, /establish: callback|stage=ready/);
  h.ability.onDestroy();
  assert.ok([...h.timers.pending.values()].some(timer => timer.delay < 350));
  h.timers.fireAll();
  assert.deepEqual(h.calls.exits, [0]);
  assert.equal(h.calls.destroys, 0);
});

test('Ability: ready diagnostics follow the native readiness check', async () => {
  const h = abilityHarness();
  const ready = deferred();
  h.ability.waitCoreRunning = () => ready.promise;
  const start = h.start();
  await h.creating.promise;
  h.reply.resolve(77);
  await flushMicrotasks();
  assert.match(h.trace.join(' '), /establish: callback/);
  assert.doesNotMatch(h.trace.join(' '), /stage=ready/);
  ready.resolve(true);
  await start;
  const log = h.trace.join(' ');
  assert.match(log, /ts=\d+ pid=1234 session=ownership-test onCreate: begin sinceCallMs=\d+/);
  assert.match(log, /ts=\d+ pid=1234 session=ownership-test startTunnel: begin sinceCallMs=\d+/);
  assert.match(log, /ts=\d+ pid=1234 session=ownership-test stage=ready .*sinceCallMs=\d+/);
  assert.ok(log.indexOf('startTunnel: begin') < log.indexOf('native startTunnel session=ownership-test'));
  assert.ok(log.indexOf('native startTunnel session=ownership-test') < log.indexOf('stage=ready'));
  assert.match(log, /stage=ready .*publish TUN_CREATED: begin .*publish TUN_CREATED: callback ok=true/s);
  console.log('simulated extension:', log);
});

for (const reason of [undefined, null]) {
  test(`Ability: create rejected with ${reason} reports failure once and leaves other VPN intact`, () =>
    checkCreateFailure(false, reason, 'establish failed'));
}

test('Ability: onDestroy during pending create waits for the acquired connection before exiting', async () => {
  const h = abilityHarness();
  const starting = h.start();
  await h.creating.promise;
  h.ability.onDestroy();
  await flushMicrotasks();
  assert.equal(h.published.length, 0, 'STOPPED cannot precede an in-flight successful create');
  assert.equal(h.calls.stops, 0, 'no data plane was acquired');
  assert.equal(h.calls.exits.length, 0);
  h.reply.resolve(77);
  await starting;
  await flushMicrotasks();
  assert.equal(h.calls.destroys, 1);
  assert.equal(h.calls.dataPlanes, 0);
  assert.equal(h.published.at(-1).event, events.EVENT_VPN_STOPPED);
  assert.ok(h.trace.indexOf('destroy') < h.trace.indexOf(events.EVENT_VPN_STOPPED));
  h.timers.fireAll();
  assert.deepEqual(h.calls.exits, [0]);
});

for (const visible of [true, false]) {
  for (const failure of [
    { code: 2203002, message: 'System internal error' },
    { code: 2200003, message: 'VPN exist already' },
  ]) {
    test(`Ability: create ${failure.code}/${failure.message}, other VPN ${visible ? 'visible' : 'hidden'}: no destroy and START_FAILED vpn_slot_busy`,
      () => checkCreateFailure(visible, failure, 'vpn_slot_busy'));
  }
}
test('Ability: unrelated create error retains its numeric code and message', () =>
  checkCreateFailure(false, { code: 2200003, message: 'permission denied' }, '2200003: permission denied'));
test('Ability: successful create is announced and stop/onDestroy destroys its own connection', async () => {
  const h = abilityHarness();
  const starting = h.start();
  await h.creating.promise;
  assert.equal(h.calls.destroys, 0);
  h.reply.resolve(77);
  await starting;
  assert.equal(h.calls.creates, 1);
  assert.equal(h.calls.dataPlanes, 1);
  assert.equal(h.calls.destroys, 0, 'a successful live connection must be retained');
  assert.equal(h.ability.getTunnelReady(), true);
  assert.deepEqual(h.published, [{
    event: events.EVENT_VPN_TUN_CREATED,
    code: 77, data: '77', parameters: { sessionId: 'ownership-test' },
  }]);
  h.ability.onDestroy();
  await flushMicrotasks();
  assert.equal(h.calls.destroys, 1);
  assert.equal(h.slot.owner, null);
  assert.equal(h.ability.getTunnelReady(), false);
  assert.ok(h.trace.indexOf('stopTunnel') < h.trace.indexOf('destroy'), 'stop native data plane before destroy');
  assert.ok(h.trace.indexOf('destroy') < h.trace.indexOf(events.EVENT_VPN_STOPPED));
  assert.deepEqual(h.published.at(-1), {
    event: events.EVENT_VPN_STOPPED,
    code: 0, data: 'ownership-test', parameters: { sessionId: 'ownership-test' },
  });
  h.ability.onDestroy();
  h.timers.fireAll();
  assert.equal(h.calls.destroys, 1, 'repeated onDestroy must not destroy twice');
  assert.deepEqual(h.calls.exits, [0]);
});

test('Ability: asynchronous native stop settles before connection destroy and STOPPED', async () => {
  const h = abilityHarness();
  const starting = h.start();
  await h.creating.promise;
  h.reply.resolve(77);
  await starting;
  h.native.stopping = true;
  h.ability.onDestroy();
  await flushMicrotasks();
  assert.equal(h.calls.stops, 1);
  assert.equal(h.calls.destroys, 0, 'platform descriptor must outlive the Go shutdown');
  assert.equal(h.published.length, 1);
  assert.ok([...h.timers.pending.values()].some(timer => timer.delay === 50));
  h.ability.onDestroy();
  assert.equal(h.calls.stops, 1, 'repeated destroy cannot queue another native stop');
  h.native.stopping = false;
  for (const [id, timer] of [...h.timers.pending]) {
    if (timer.delay === 50) {
      h.timers.pending.delete(id);
      timer.callback(...timer.args);
    }
  }
  for (let i = 0; i < 24; i++) await Promise.resolve();
  assert.equal(h.calls.destroys, 1);
  assert.equal(h.published.at(-1).event, events.EVENT_VPN_STOPPED);
  h.timers.fireAll();
  assert.deepEqual(h.calls.exits, [0]);
});

test('CardState: shared address with default confirmed=false is pending, never connected', () => {
  const card = cardHarness([matchingNet()])();
  assert.equal(card.pill, '待确认');
  assert.equal(card.headline, 'VPN 归属待确认');
  assert.equal(card.statusText, 'VPN 归属待确认');
});
for (const detail of ['vpn_slot_busy', 'vpn_slot_unverified']) {
  test(`CardState: unconfirmed shared address with ${detail} displays the occupied-slot hint`, () => {
    const card = cardHarness([matchingNet()])(false, detail);
    assert.equal(card.pill, 'VPN 占用');
    assert.equal(card.headline, '请先关闭其他 VPN');
    assert.equal(card.statusText, '请先关闭其他 VPN');
  });
}
test('CardState: confirmed matching VPN carrier can display connected', () => {
  const card = cardHarness([matchingNet()])(true);
  assert.equal(card.pill, '已连接');
  assert.equal(card.headline, 'VPN 已连接');
  assert.equal(card.statusText, 'Bowel 已连接');
});
test('CardState: confirmed=true cannot turn an ordinary shared-address network into connected', () => {
  const card = cardHarness([net(100, WIFI, '172.19.0.1')])(true);
  assert.equal(card.pill, '未连接');
  assert.equal(card.headline, '尚未连接');
  assert.equal(card.statusText, 'Bowel 未连接');
});

(async () => {
  let passed = 0;
  let failed = 0;
  for (const { name, run } of tests) {
    let watchdog;
    try {
      // Only the runner has a real timer, to report an accidentally unresolved mocked wait.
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
    } finally {
      clearTimeout(watchdog);
    }
  }
  console.log(`TOTAL: ${tests.length}; PASS: ${passed}; FAIL: ${failed}`);
  if (failed > 0) process.exitCode = 1;
})().catch(error => { console.error(error); process.exitCode = 1; });
