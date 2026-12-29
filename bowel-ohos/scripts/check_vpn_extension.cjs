// node scripts/check_vpn_extension.cjs <TypeScript module>. Run the real extension against a virtual clock and OS/NAPI boundaries.
const assert = require('node:assert/strict');
const fs = require('node:fs');
const path = require('node:path');
const vm = require('node:vm');
const ts = require(process.argv[2]);
const ets = path.join(__dirname, '../ohos/entry/src/main/ets');
const health = 'BOWEL_VPN_PLANE_HEALTH';
const sid = 'extension-test';
const plain = value => JSON.parse(JSON.stringify(value));
const asDefault = value => ({ __esModule: true, default: value });
const flush = async () => { for (let i = 0; i < 40; ++i) await Promise.resolve(); };
function deferred() {
  let resolve;
  const promise = new Promise(done => { resolve = done; });
  return { promise, resolve };
}
function compile(name) {
  return new vm.Script(ts.transpileModule(fs.readFileSync(path.join(ets, name), 'utf8'), {
    compilerOptions: { target: ts.ScriptTarget.ES2020, module: ts.ModuleKind.CommonJS },
    fileName: name.replace(/\.ets$/, '.ts'),
  }).outputText, { filename: name });
}
const events = {};
compile('plugins/VpnEvents.ets').runInNewContext({ exports: events });
const bundle = events.EVENT_VPN_TUN_CREATED.split('.VPN_TUN_CREATED')[0];
const production = compile('vpnability/BowelVpnAbility.ets');
const wifi = { netId: 11, interfaceName: 'wlan0', dnses: ['192.0.2.1', '2001:db8::1', '192.0.2.1'] };
const cell = { netId: 22, interfaceName: 'rmnet0', dnses: ['198.51.100.1'] };
const offline = { netId: 0 };
const noNet = { interface: '', servers: [], netId: 0 };
const wifiPayload = { interface: 'wlan0', servers: ['192.0.2.1:53'], netId: 11 };

async function harness(options = {}) {
  const timers = new Map();
  let id = 0;
  const h = { now: 1800000000000, current: wifi, snapshot: {}, networks: [], watches: [],
    registered: 0, released: 0, logs: [], order: [], publishes: [], reads: [], finalBodies: [], starts: [], stops: 0,
    creates: [], destroys: [], exits: [], caps: { bearerTypes: [1], networkCap: [12, 16] }, ...options };
  function timer(fn, ms, repeat = false) {
    timers.set(++id, { fn, ms, repeat, due: h.now + ms });
    return id;
  }
  h.advance = async ms => {
    const target = h.now + ms;
    await flush();
    for (let n = 0; ; ++n) {
      const next = [...timers].sort((a, b) => a[1].due - b[1].due || a[0] - b[0])[0];
      if (!next || next[1].due > target) break;
      assert.ok(n < 2000, 'timer loop');
      const [key, job] = next;
      h.now = job.due;
      if (job.repeat) job.due += job.ms;
      else timers.delete(key);
      job.fn();
      await flush();
    }
    h.now = target;
    await flush();
  };
  h.report = (seq, state, action = '', events = [], ts = h.now) => {
    h.snapshot = { seq, state, action, events, ts, healthy: state === 'healthy', reason: 'test',
      txBytes: 1, rxBytes: 2, connCount: 3, probeMs: 4 };
  };
  h.change = (net, event = 'netAvailable') => {
    h.current = net;
    h.watches.at(-1)[event]({ netId: 500, netHandle: { netId: 500 } });
  };
  h.messages = (name = health) => h.publishes.filter(item => item.name === name);
  const connection = {
    NetBearType: { BEARER_VPN: 4 },
    NetCap: { NET_CAPABILITY_VALIDATED: 16, NET_CAPABILITY_PORTAL: 17, NET_CAPABILITY_CHECKING_CONNECTIVITY: 31 },
    createNetConnection() {
      const handlers = {};
      h.watches.push(handlers);
      return {
        on(name, fn) { handlers[name] = fn; },
        register(cb) {
          ++h.registered;
          if (h.registerGate) h.registerGate.promise.then(cb);
          else cb(h.registerError);
        },
        unregister(cb) { ++h.released; cb(); },
      };
    },
    async getDefaultNet() { return { netId: h.current.netId }; },
    async getConnectionProperties() {
      const { interfaceName, dnses } = h.current;
      if (h.propsGate) await h.propsGate.promise;
      return { interfaceName, dnses: dnses.map(address => ({ address })) };
    },
    async getNetCapabilities() {
      if (h.capsGate) await h.capsGate.promise;
      return h.caps;
    },
  };
  const native = {
    setAppDir() { h.order.push('dir'); return 0; },
    startTunnel(...args) { h.starts.push(args); h.order.push(`start${args[0]}`); return h.startCode ?? 0; },
    tunnelRunning() { return !h.notReady; },
    stopTunnel() {
      ++h.stops;
      h.order.push('stop');
      if (h.stopError === 'stopTunnel') throw Error('stop failed');
    },
    tunnelStopping() {
      if (h.stopError === 'tunnelStopping') throw Error('stop check failed');
      return !!h.stopping;
    },
    callBridge(name, body) {
      if (name === 'planeFinal') {
        h.finalBodies.push(body);
        h.order.push(h.stopping ? 'early final' : 'final');
        if (h.finalError) throw Error('diagnostics unavailable');
        const result = h.finalSnapshot;
        h.finalSnapshot = undefined;
        return typeof result === 'string' ? result : JSON.stringify(result ?? {});
      }
      if (name === 'planeNetwork') {
        if (h.networkFail) throw Error('bridge unavailable');
        h.networks.push(JSON.parse(body));
        return '{}';
      }
      h.reads.push([name, body]);
      if (h.snapshot instanceof Error) throw h.snapshot;
      return typeof h.snapshot === 'string' ? h.snapshot : JSON.stringify(h.snapshot);
    },
  };
  const imports = {
    '@ohos.app.ability.VpnExtensionAbility': asDefault(class { context = { filesDir: '/test' }; }),
    '@ohos.net.vpnExtension': asDefault({ createVpnConnection() {
      const fd = 70 + h.creates.length;
      return {
        async protectProcessNet() { if (h.protectGate) await h.protectGate.promise; },
        async create(config) {
          h.creates.push(plain(config));
          h.order.push(`create${fd}`);
          if (h.createGate) await h.createGate.promise;
          if (h.failCreate) throw undefined;
          return fd;
        },
        async destroy() {
          h.destroys.push(fd);
          if (h.destroyGate) await h.destroyGate.promise;
          if (h.failDestroy) throw Error('destroy failed');
          h.order.push(`destroy${fd}`);
        },
      };
    } }),
    '@ohos.net.connection': asDefault(connection),
    '@ohos.commonEventManager': asDefault({ publish(name, data, callback) {
      h.publishes.push({ name, ...plain(data) });
      h.order.push(data.parameters.rebuilding ? 'rebuilding' : name);
      callback(null);
    } }),
    '@ohos.process': asDefault({ pid: 120, exit(code) { h.exits.push(code); } }),
    '@kit.CoreFileKit': { fileIo: {
      OpenMode: { CREATE: 1, WRITE_ONLY: 2, TRUNC: 4, APPEND: 8 },
      accessSync(fd) { return fd.endsWith('/vpn-events.log') && h.logs.length > 0; },
      statSync() { return { size: Buffer.byteLength(h.logs.join('')) }; },
      readTextSync(fd, { offset, length }) {
        h.tailReads = (h.tailReads ?? 0) + 1;
        return Buffer.from(h.logs.join('')).subarray(offset, offset + length).toString();
      },
      openSync(fd, mode) {
        if (fd.endsWith('/vpn-events.log') && (mode & 4)) h.logs.length = 0;
        return { fd };
      },
      closeSync() {},
      writeSync(fd, line) { if (fd.endsWith('/vpn-events.log')) h.logs.push(line); },
    } },
    '@ohos.hilog': asDefault({ info() {}, warn() {}, error() {} }),
    '@kit.IPCKit': { rpc: {} },
    'libentry.so': asDefault(native),
    '../plugins/VpnEvents': events,
    '../plugins/VpnIpc': { VpnServiceStub: class {} },
  };
  const exports = {};
  production.runInNewContext({ exports, Date: class extends Date { static now() { return h.now; } },
    setTimeout: timer, setInterval: (fn, ms) => timer(fn, ms, true),
    clearTimeout: n => timers.delete(n), clearInterval: n => timers.delete(n),
    require(name) { assert.ok(Object.hasOwn(imports, name), `unexpected import ${name}`); return imports[name]; },
  });
  h.ability = new exports.default();
  await h.ability.onCreate({ parameters: { sessionId: sid, vpnConfig: JSON.stringify({ mtu: 1400 }) } });
  await flush();
  h.finish = async () => {
    h.ability.onDestroy();
    await h.advance(1000);
    assert.deepEqual(h.exits, [0]);
    assert.equal(timers.size, 0, 'monitor, notification and watchdog timers must drain');
    assert.ok(h.reads.every(([name, body]) => name === 'planeHealth' && body === '{}'));
  };
  return h;
}

const tests = [];
const test = (name, run) => tests.push({ name, run });
for (const terminal of ['probe ok level=periodic reason=verified elapsed=5ms', 'probe fail level=periodic reason=stopped']) {
  test(`shutdown saves one unread ${terminal} without publishing it`, async () => {
    const h = await harness();
    const first = '1 probe ok level=initial reason=verified elapsed=6ms';
    h.report(2, 'healthy', '', [first]);
    await h.advance(1250);
    const broadcasts = h.messages().length;
    h.finalSnapshot = { seq: 4, events: [first, `2 ${terminal}`], action: 'L3', state: 'degraded' };
    h.stopping = true;
    h.ability.onDestroy();
    h.ability.onDestroy();
    await h.advance(200);
    assert.equal(h.order.includes('early final'), false);
    assert.deepEqual(h.finalBodies, []);
    assert.equal(h.destroys.length, 0);
    h.stopping = false;
    await h.advance(1000);
    const journal = h.logs.join(' ');
    assert.deepEqual(h.finalBodies, ['{}']);
    assert.equal(h.messages(events.EVENT_VPN_STOPPED).length, 1);
    assert.equal(journal.split(first).length - 1, 1);
    assert.equal(journal.split(`2 ${terminal}`).length - 1, 1, 'unread terminal missing from vpn-events.log');
    assert.ok(journal.indexOf(`2 ${terminal}`) < journal.indexOf('stopTunnel: end'));
    assert.deepEqual(h.order.filter(x => ['stop', 'final', 'destroy70'].includes(x)), ['stop', 'final', 'destroy70']);
    assert.equal(h.messages().length, broadcasts);
    assert.equal(h.stops, 1);
    assert.equal(h.creates.length, 1);
    assert.deepEqual(h.exits, [0]);
  });
}
test('rotation after the final write retains both recent probe terminals exactly once', async () => {
  const h = await harness();
  const first = '1 probe ok level=initial reason=verified elapsed=6ms';
  const last = '2 probe fail level=periodic reason=stopped';
  h.report(2, 'healthy', '', [first]);
  await h.advance(1000);
  h.finalSnapshot = { seq: 3, events: [first, last] };
  h.stopping = true;
  h.ability.onDestroy();
  await h.advance(100);
  const limit = 128 * 1024;
  h.logs.unshift('old prefix'.padEnd(limit - Buffer.byteLength(h.logs.join('')) - 17, 'x') + '\n');
  assert.equal(h.tailReads, undefined);
  h.stopping = false;
  await h.advance(1000);
  assert.deepEqual(h.exits, [0]);
  const log = h.logs.join('');
  assert.equal(log.split(last).length - 1, 1, 'rotation discarded the final probe');
  assert.equal(log.split(first).length - 1, 1);
  assert.equal(h.tailReads, 1);
  assert.ok(!log.includes('old prefix') && !log.includes('xxxx') && Buffer.byteLength(log) < limit);
  assert.ok(log.indexOf(last) < log.indexOf('stopTunnel: end'));
  assert.deepEqual(h.destroys, [70]);
});
for (const [reason, options] of [
  ['failed final read', { finalError: true }],
  ['invalid final JSON', { finalSnapshot: 'not JSON' }],
  ['empty final snapshot', { finalSnapshot: {} }],
  ['missing final seq', { finalSnapshot: { events: ['1 invalid'] } }],
]) {
  test(`${reason} still releases the VPN exactly once`, async () => {
    const h = await harness(options);
    await h.finish();
    assert.deepEqual(h.finalBodies, ['{}']);
    assert.deepEqual(h.order.slice(-4), ['stop', 'final', 'destroy70', events.EVENT_VPN_STOPPED]);
    assert.match(h.logs.join(' '), /stopTunnel: end/);
    assert.doesNotMatch(h.logs.join(' '), /plane seq=/);
    assert.deepEqual(h.destroys, [70]);
    assert.equal(h.stops, 1);
    assert.equal(h.messages(events.EVENT_VPN_STOPPED).length, 1);
  });
}
for (const stopError of ['stopTunnel', 'tunnelStopping']) {
  test(`${stopError} exception skips final diagnostics and stop completion`, async () => {
    const h = await harness({ stopError });
    h.ability.onDestroy();
    await h.advance(1000);
    assert.equal(h.stops, 1);
    assert.deepEqual(h.finalBodies, []);
    assert.doesNotMatch(h.logs.join(' '), /stopTunnel: end/);
    assert.deepEqual(h.destroys, []);
    assert.equal(h.messages(events.EVENT_VPN_STOPPED).length, 0);
    assert.deepEqual(h.exits, [0]);
  });
}
for (const stalled of ['native stop', 'destroy after failed final read']) {
  test(`5s watchdog still fires during ${stalled}`, async () => {
    const native = stalled === 'native stop';
    const h = await harness(native ? { stopping: true } : { finalError: true, destroyGate: deferred() });
    h.ability.onDestroy();
    await h.advance(4999);
    assert.deepEqual(h.exits, []);
    await h.advance(1);
    assert.deepEqual(h.exits, [0]);
    assert.match(h.logs.join(' '), /destroy: watchdog exit/);
    assert.equal(h.logs.some(line => line.includes('stopTunnel: end')), !native);
    assert.deepEqual(h.finalBodies, native ? [] : ['{}']);
    assert.deepEqual(h.destroys, native ? [] : [70]);
    assert.equal(h.messages(events.EVENT_VPN_STOPPED).length, 0);
  });
}
test('first sync, 1s reads, 2s heartbeat, stale only after two missed periods and no idle log writes', async () => {
  const h = await harness();
  assert.deepEqual(h.networks, [wifiPayload]);
  const start = h.now;
  const writes = h.logs.length;
  await h.advance(4000);
  assert.deepEqual(h.messages().map(x => x.data), ['verifying', 'verifying']);
  await h.advance(1000);
  assert.equal(h.messages().at(-1).data, 'degraded');
  h.report(1, 'healthy');
  const ts = h.now;
  await h.advance(4000);
  assert.deepEqual(h.messages().at(-1), { name: health, bundleName: bundle, data: 'healthy', parameters: { sessionId: sid, ts, vpnPid: 120, tunFd: 70 } });
  h.snapshot = new Error('no response');
  await h.advance(1000);
  assert.equal(h.messages().at(-1).data, 'degraded');
  assert.equal(h.messages().at(-1).parameters.ts, ts);
  h.snapshot = 'not JSON';
  await h.advance(2000);
  assert.deepEqual(h.messages().map(x => x.data), ['verifying', 'verifying', 'degraded', 'healthy', 'healthy', 'degraded', 'degraded']);
  assert.equal(h.reads.length, (h.now - start) / 1000);
  assert.equal(h.logs.length, writes);
  assert.equal(h.stops, 0);
  await h.finish();
});
test('rolling event window deduplicates numbers and ignores old seq, malformed and future actions', async () => {
  const h = await harness();
  h.report(4, 'healthy', '', ['7 probe ok', '8 L1']);
  await h.advance(2000);
  h.report(5, 'degraded', 'L2', ['8 L1', '9 probe failed', '10 L2', 'bad']);
  await h.advance(1000);
  for (const [seq, ts] of [[5, h.now], [3, h.now], [6, h.now + 99000], [7, h.now - 20000]]) {
    h.report(seq, 'degraded', 'L3', ['999 invalid'], ts);
    await h.advance(1000);
  }
  const logs = h.logs.filter(line => line.includes('plane seq='));
  assert.equal(logs.length, 2);
  assert.match(logs[0], /7 probe ok .*8 L1/);
  assert.match(logs[1], /9 probe failed .*10 L2/);
  assert.doesNotMatch(logs[1], /8 L1|bad|invalid/);
  assert.equal(h.stops, 0);
  await h.finish();
});
test('default net lost and restored, DNS-only updates, 3s trailing debounce and 5s cap', async () => {
  const h = await harness();
  h.change(offline, 'netLost');
  await h.advance(1500);
  h.change(offline, 'netUnavailable');
  await h.advance(2999);
  assert.equal(h.networks.length, 1);
  await h.advance(1);
  assert.deepEqual(h.networks.at(-1), noNet);
  h.change(wifi);
  await h.advance(3000);
  assert.deepEqual(h.networks.at(-1), wifiPayload);
  for (let i = 0; i < 50; i++) {
    h.change({ ...wifi, dnses: ['192.0.2.2'] }, 'netConnectionPropertiesChange');
    await h.advance(100);
  }
  assert.equal(h.networks.length, 4);
  assert.deepEqual(h.networks[3], { ...wifiPayload, servers: ['192.0.2.2:53'] });
  h.change(h.current, 'netCapabilitiesChange');
  await h.advance(3000);
  assert.equal(h.networks.length, 4);
  await h.finish();
  assert.equal(h.released, 1);
});
test('rapid Wi-Fi/cellular reversals wait for the actual final network and suppress storm L3', async () => {
  const h = await harness();
  h.change(cell);
  await h.advance(3000);
  assert.deepEqual(h.networks.at(-1), { interface: 'rmnet0', servers: ['198.51.100.1:53'], netId: 22 });
  h.change(wifi);
  await h.advance(3000);
  h.report(1, 'degraded', 'L3');
  await h.advance(6999);
  assert.equal(h.networks.length, 2);
  assert.equal(h.stops, 0);
  await h.advance(1);
  assert.deepEqual(h.networks[2], wifiPayload);
  await h.finish();
});
test('missing target stays unverified, ignores L3 and expires like any other report', async () => {
  const h = await harness();
  h.report(1, 'target_missing');
  await h.advance(1000);
  h.report(2, 'healthy');
  await h.advance(1000);
  h.report(3, 'target_missing', 'L3');
  await h.advance(4000);
  assert.deepEqual(h.messages().map(m => m.data), ['target_missing', 'healthy', 'target_missing', 'target_missing']);
  await h.advance(1000);
  assert.equal(h.messages().at(-1).data, 'degraded');
  assert.equal(h.stops, 0);
  assert.equal(h.creates.length, 1);
  await h.finish();
});
test('a real TUN outage followed by a missing target preserves one degraded edge', async () => {
  const h = await harness();
  h.report(1, 'target_missing');
  await h.advance(1000);
  const edge = h.now + 150;
  await h.advance(350);
  h.report(5, 'target_missing');
  h.snapshot.degradedAt = edge;
  await h.advance(1650);
  assert.deepEqual(h.messages().map(m => [m.data, m.parameters.ts]),
    [['target_missing', edge - 1150], ['degraded', edge], ['target_missing', edge + 200]]);
  assert.equal(h.stops, 0);
  await h.finish();
});
test('a short outage has one actual degraded timestamp, then a newer healthy report', async () => {
  const h = await harness();
  h.report(1, 'healthy');
  await h.advance(1000);
  const edge = h.now + 150;
  await h.advance(350);
  h.report(4, 'healthy');
  h.snapshot.degradedAt = edge;
  const restored = h.now;
  await h.advance(1650);
  assert.deepEqual(h.messages().map(x => [x.data, x.parameters.ts]),
    [['healthy', edge - 1150], ['degraded', edge], ['healthy', restored]]);
  h.report(5, 'healthy');
  h.snapshot.degradedAt = edge;
  await h.advance(2000);
  assert.equal(h.messages().filter(x => x.data === 'degraded').length, 1);
  assert.equal(h.stops, 0);
  await h.finish();
});

test('300s of alternating Wi-Fi/cellular and fresh L3 requests do not churn tunnels', async () => {
  const h = await harness();
  const start = h.now;
  let flips = 0, actions = 0;
  for (let n = 0; n < 300; ++n) {
    h.change(h.current === wifi ? cell : wifi);
    ++flips;
    const request = n % 15 === 0;
    if (request) ++actions;
    h.report(n + 1, request ? 'degraded' : 'healthy', request ? 'L3' : '');
    if (n % 2 === 0) {
      await h.advance(500);
      h.change(h.current === wifi ? cell : wifi);
      ++flips;
      await h.advance(500);
    } else await h.advance(1000);
  }
  const created = h.messages(events.EVENT_VPN_TUN_CREATED).length;
  const heartbeats = h.messages().length;
  assert.equal(h.now - start, 300000);
  assert.equal(actions, 20);
  assert.equal(flips, 450);
  assert.ok(heartbeats >= 140 && h.reads.length >= 290, 'monitor paused during the storm');
  assert.ok(created >= 1 && created <= 2 && h.stops <= 1);
  assert.equal(h.stops, created - 1);
  assert.equal(h.creates.length, created);
  assert.equal(h.messages(events.EVENT_VPN_STOPPED).length, 0);
  assert.equal(h.exits.length, 0);
  console.log(`${bundle} 300s flips=${flips} L3requests=${actions} health=${heartbeats} reads=${h.reads.length} rebuilds=${created - 1} stops=${h.stops}`);
  await h.finish();
});
test('network read, registration and local write races cannot resurrect an obsolete network', async () => {
  const h = await harness({ propsGate: deferred(), registerGate: deferred() });
  const pending = h.propsGate;
  h.propsGate = null;
  h.change(cell);
  await h.advance(3000);
  pending.resolve();
  await flush();
  assert.deepEqual(h.networks.map(x => x.interface), ['rmnet0']);
  h.networkFail = true;
  h.change(offline);
  await h.advance(3000);
  h.networkFail = false;
  await h.advance(3000);
  assert.deepEqual(h.networks.at(-1), noNet);
  h.propsGate = deferred();
  h.change(wifi);
  await h.advance(3000);
  await h.finish();
  h.propsGate.resolve();
  h.registerGate.resolve();
  h.change(cell);
  await h.advance(6000);
  assert.equal(h.released, 1);
  assert.equal(h.networks.length, 2);
});
test('registration failure retries and a changed default during lookup never gets committed', async () => {
  const h = await harness({ registerError: new Error('try again'), propsGate: deferred() });
  h.current = cell;
  h.propsGate.resolve();
  h.registerError = null;
  await h.advance(3000);
  assert.equal(h.registered, 2);
  assert.deepEqual(h.networks.map(x => x.interface), ['rmnet0']);
  await h.finish();
  assert.equal(h.released, 1);
});
for (const startCode of [0, 1]) {
  test(`L3 reuses event numbers independently when replacement ${startCode ? 'fails before monitoring' : 'runs'}`, async () => {
    const h = await harness();
    h.createGate = deferred();
    h.report(2, 'degraded', 'L3', ['1 old live']);
    h.finalSnapshot = { seq: 2, events: ['1 old duplicate', '2 old terminal'] };
    await h.advance(1000);
    assert.deepEqual(h.order.slice(-4), ['stop', 'final', 'destroy70', 'create71']);
    assert.equal(h.finalSnapshot, undefined);
    h.startCode = startCode;
    h.finalSnapshot = { seq: 2, events: ['1 new initial', '2 new terminal'] };
    h.createGate.resolve();
    await flush();
    if (!startCode) {
      h.report(2, 'healthy', '', ['1 new initial']);
      await h.advance(1000);
    }
    await h.finish();
    const lines = h.logs.flatMap(line => line.match(/plane seq=.*/g) ?? []);
    const replacement = startCode ? ['plane seq=2 1 new initial | 2 new terminal'] :
      ['plane seq=2 1 new initial', 'plane seq=2 2 new terminal'];
    assert.deepEqual(lines, ['plane seq=2 1 old live', 'plane seq=2 2 old terminal', ...replacement]);
    assert.deepEqual(h.finalBodies, ['{}', '{}']);
    assert.deepEqual(h.destroys, [70, 71]);
    assert.equal(h.stops, 2);
    assert.equal(h.registered, startCode ? 1 : 2);
    assert.deepEqual(h.messages().map(m => m.data), startCode ? ['degraded'] : ['degraded', 'healthy']);
    assert.equal(h.messages(events.EVENT_VPN_START_FAILED).length, startCode ? 1 : 0);
    assert.equal(h.messages(events.EVENT_VPN_STOPPED).length, startCode ? 0 : 1);
  });
}
for (const state of ['degraded', 'target_missing']) {
  test(`fresh core_dead with ${state} acts after target_missing was broadcast at the same timestamp`, async () => {
    const h = await harness({ current: offline });
    const ts = h.now;
    h.report(1, 'target_missing', '', [], ts);
    await h.advance(1000);
    assert.equal(h.messages().at(-1).parameters.ts, ts);
    // Seq orders reports; separate engine publications may share a UnixMilli timestamp.
    h.report(2, state, 'core_dead', [], ts);
    await h.advance(1000);
    assert.equal(h.stops, 1, 'a health broadcast is not an acknowledgement of core_dead');
    assert.deepEqual(h.destroys, [70]);
    assert.deepEqual(h.order.filter(x => ['stop', 'destroy70', 'create71', 'start71'].includes(x)),
      ['stop', 'destroy70', 'create71', 'start71']);
    assert.equal(h.creates.length, 2);
    assert.equal(h.messages().at(-1).parameters.rebuilding, true);
    await h.advance(3000);
    assert.equal(h.stops, 1, 'the old snapshot must not rebuild the replacement core');
    await h.finish();
  });
}
test('L3 validation completing after its ordinary health broadcast still executes once', async () => {
  const h = await harness({ capsGate: deferred() });
  h.report(1, 'degraded', 'L3');
  await h.advance(2000);
  assert.equal(h.messages().at(-1).parameters.rebuilding, undefined);
  assert.equal(h.messages().at(-1).parameters.ts, h.snapshot.ts);
  assert.equal(h.stops, 0);
  h.capsGate.resolve();
  await flush();
  assert.equal(h.stops, 1, 'broadcasting while validation is pending must not consume the action');
  assert.deepEqual(h.destroys, [70]);
  assert.equal(h.creates.length, 2);
  await h.finish();
});
test('core_dead supersedes pending L3, coalesces during teardown and bypasses replacement cooldown', async () => {
  const h = await harness({ capsGate: deferred() });
  h.report(1, 'degraded', 'L3');
  await h.advance(1000);
  h.stopping = true;
  h.report(2, 'degraded', 'core_dead');
  const oldTs = h.snapshot.ts;
  await h.advance(1000);
  assert.equal(h.stops, 1, 'core recovery must not wait for the pending physical network lookup');
  h.capsGate.resolve();
  await h.advance(2000);
  assert.equal(h.stops, 1);
  assert.equal(h.creates.length, 1);
  h.stopping = false;
  await h.advance(50);
  assert.deepEqual(h.destroys, [70]);
  assert.equal(h.creates.length, 2);
  assert.equal(h.starts.length, 2);
  // A numerically larger seq from the retired core is still outside the new core's epoch.
  h.report(999, 'degraded', 'core_dead', [], oldTs);
  await h.advance(1000);
  assert.equal(h.stops, 1);
  assert.equal(h.ability.report, null);
  h.change(offline, 'netLost');
  h.report(1, 'target_missing');
  await h.advance(1000);
  h.report(2, 'degraded', 'core_dead');
  await h.advance(1000);
  assert.equal(h.stops, 2, 'core_dead must bypass L3 cooldown and pending network debounce');
  assert.deepEqual(h.destroys, [70, 71]);
  assert.equal(h.creates.length, 3);
  assert.equal(h.messages(events.EVENT_VPN_TUN_CREATED).length, 3);
  assert.equal(h.logs.join(' ').split('core restart=core_api: begin').length - 1, 2);
  await h.finish();
});
test('core_dead cannot act after user stop or from repeated, expired or future reports', async () => {
  const h = await harness();
  h.report(5, 'target_missing');
  await h.advance(1000);
  for (const [seq, ts] of [[5, h.now], [4, h.now], [6, h.now + 99000], [7, h.now - 20000]]) {
    h.report(seq, 'degraded', 'core_dead', [], ts);
    await h.advance(1000);
  }
  h.report(8, 'degraded', 'core_dead', [], h.now - 2001);
  await h.advance(1000);
  assert.equal(h.stops, 0);
  h.report(9, 'degraded', 'core_dead');
  h.ability.onDestroy();
  h.ability.pollHealth();
  await h.advance(1000);
  assert.equal(h.stops, 1, 'only user teardown may stop the core');
  assert.deepEqual(h.destroys, [70]);
  assert.equal(h.creates.length, 1);
  assert.doesNotMatch(h.logs.join(' '), /core restart=/);
  assert.deepEqual(h.exits, [0]);
});
test('core API death rebuilds without waiting for carrier validation', async () => {
  const h = await harness({ current: offline });
  h.report(1, 'degraded', 'core_dead');
  await h.advance(1000);
  assert.equal(h.stops, 1);
  assert.deepEqual(h.destroys, [70]);
  assert.equal(h.creates.length, 2);
  assert.match(h.logs.join(' '), /core restart=core_api: begin/);
  assert.equal(h.messages().some(x => x.parameters.rebuilding), true);
  await h.finish();
  assert.deepEqual(h.destroys, [70, 71]);
});
test('fresh L3 marks the first broadcast, drains once, resyncs DNS, resets event/seq and cools down across setup', async () => {
  const h = await harness();
  h.report(99, 'degraded', 'L3', ['92 probe failed', '93 L3']);
  const ts = h.now;
  h.stopping = true;
  await h.advance(1000);
  assert.deepEqual(h.messages(), [{ name: health, bundleName: bundle, data: 'degraded', parameters: { sessionId: sid, ts, vpnPid: 120, tunFd: 70, rebuilding: true } }]);
  assert.ok(h.order.indexOf('rebuilding') < h.order.indexOf('stop'));
  assert.equal(h.ability.getTunnelReady(), false);
  assert.equal(h.stops, 1);
  assert.equal(h.destroys.length, 0);
  await h.advance(2000);
  assert.equal(h.messages().at(-1).parameters.rebuilding, true);
  assert.equal(h.reads.length, 1);
  assert.deepEqual(h.finalBodies, []);
  h.stopping = false;
  await h.advance(50);
  assert.deepEqual(h.finalBodies, ['{}']);
  assert.ok(h.order.indexOf('destroy70') < h.order.indexOf('create71'));
  assert.equal(h.creates.length, 2);
  assert.deepEqual(h.creates[0], h.creates[1]);
  assert.equal(h.creates[0].mtu, 1400);
  assert.equal(h.order.filter(x => x === 'dir').length, 1);
  assert.deepEqual(h.starts, bundle.endsWith('.mygo') ? [[70], [71]] : [[70, sid], [71, sid]]);
  assert.deepEqual(h.networks, [wifiPayload, wifiPayload]);
  assert.match(h.logs.join(' '), /L3: begin elapsedMs=0 seq=99/);
  assert.match(h.logs.join(' '), /L3: ready elapsedMs=20[0-9]{2} seq=99/);
  assert.equal(h.registered, 2);
  assert.equal(h.released, 1);
  assert.deepEqual(h.messages(events.EVENT_VPN_TUN_CREATED).map(x => x.parameters.sessionId), [sid, sid]);
  assert.equal(h.messages(events.EVENT_VPN_STOPPED).length, 0);
  await h.advance(1000);
  assert.equal(h.messages().at(-1).data, 'verifying');
  h.report(1, 'healthy', '', ['1 new probe ok']);
  await h.advance(1000);
  assert.match(h.logs.join(' '), /1 new probe ok/);
  h.report(2, 'degraded', 'L3');
  await h.advance(28000);
  assert.equal(h.stops, 1);
  await h.advance(2000);
  assert.equal(h.stops, 1, 'a denied seq must not be replayed after cooldown');
  h.report(3, 'degraded', 'L3');
  await h.advance(1000);
  assert.equal(h.stops, 2);
  assert.equal(h.networks.length, 3);
  await h.finish();
  assert.deepEqual(h.destroys, [70, 71, 72]);
  assert.equal(h.released, 3);
});
for (const reason of ['offline', 'VPN', 'portal', 'checking', 'unvalidated', 'changed silently', 'pending debounce', 'stale request']) {
  test(`L3 rejected on ${reason}`, async () => {
    const h = await harness({ current: reason === 'offline' ? offline : wifi });
    if (reason === 'VPN') h.caps.bearerTypes = [4];
    if (reason === 'portal') h.caps.networkCap.push(17);
    if (reason === 'checking') h.caps.networkCap.push(31);
    if (reason === 'unvalidated') h.caps.networkCap = [12];
    if (reason === 'changed silently') h.current = cell;
    if (reason === 'pending debounce') h.change(cell);
    h.report(1, 'degraded', 'L3');
    if (reason === 'stale request') h.capsGate = deferred();
    await h.advance(3000);
    if (h.capsGate) h.capsGate.resolve();
    await h.advance(4000);
    assert.equal(h.stops, 0);
    assert.equal(h.messages().at(-1).data, 'degraded');
    assert.ok(!h.messages().some(x => x.parameters.rebuilding));
    await h.finish();
  });
}
for (const reason of ['next seq', 'netLost', 'onDestroy']) {
  test(`L3 recheck is superseded by ${reason}`, async () => {
    const h = await harness({ capsGate: deferred() });
    h.report(1, 'degraded', 'L3');
    await h.advance(1000);
    if (reason === 'next seq') { h.report(2, 'healthy'); await h.advance(1000); }
    if (reason === 'netLost') h.change(offline, 'netLost');
    if (reason === 'onDestroy') await h.finish();
    h.capsGate.resolve();
    await h.advance(3000);
    assert.equal(h.creates.length, 1);
    assert.ok(!h.messages().some(x => x.parameters.rebuilding));
    if (reason !== 'onDestroy') await h.finish();
  });
}
for (const action of ['L3', 'core_dead']) for (const phase of ['native stop', 'destroy', 'protect', 'create', 'wait ready']) {
  test(`manual stop during ${action} ${phase} never revives the session`, async () => {
    const h = await harness();
    const gate = deferred();
    if (phase === 'native stop') h.stopping = true;
    if (phase === 'wait ready') h.notReady = true;
    h[phase + 'Gate'] = gate;
    h.report(1, 'degraded', action);
    await h.advance(1000);
    assert.equal(h.stops, 1);
    h.ability.onDestroy();
    h.ability.onDestroy();
    h.stopping = h.notReady = false;
    gate.resolve();
    await h.advance(1500);
    assert.equal(h.ability.getTunnelReady(), false);
    assert.equal(h.messages(events.EVENT_VPN_TUN_CREATED).length, 1);
    assert.equal(h.messages(events.EVENT_VPN_START_FAILED).length, 0);
    assert.equal(h.messages(events.EVENT_VPN_STOPPED).length, 1);
    assert.deepEqual(h.exits, [0]);
    assert.deepEqual(h.destroys, ['create', 'wait ready'].includes(phase) ? [70, 71] : [70]);
    assert.equal(h.starts.length, phase === 'wait ready' ? 2 : 1);
    assert.equal(h.stops, h.starts.length);
    assert.deepEqual(h.finalBodies, h.starts.map(() => '{}'));
    assert.equal(h.order.includes('early final'), false);
    assert.equal(h.registered, h.released);
  });
}
for (const failure of ['destroy rejected', 'create rejected', 'start rejected', 'stalled native', 'stalled destroy', 'stalled create']) {
  test(`L3 ${failure} cleans up or exits under the guard`, async () => {
    const h = await harness();
    if (failure === 'destroy rejected') h.failDestroy = true;
    if (failure === 'create rejected') h.failCreate = true;
    if (failure === 'start rejected') h.startCode = 1;
    if (failure === 'stalled native') h.stopping = true;
    if (failure === 'stalled destroy') h.destroyGate = deferred();
    if (failure === 'stalled create') h.createGate = deferred();
    h.report(1, 'degraded', 'L3');
    await h.advance(12000);
    assert.equal(h.messages(events.EVENT_VPN_TUN_CREATED).length, 1);
    assert.equal(h.registered, h.released);
    assert.equal(h.ability.getTunnelReady(), false);
    assert.deepEqual(h.exits, [0]);
    assert.deepEqual(h.destroys, failure === 'stalled native' ? [] : failure === 'start rejected' ? [70, 71] : [70]);
    if (failure === 'stalled create') {
      h.createGate.resolve();
      await flush();
      assert.deepEqual(h.destroys, [70, 71]);
      assert.equal(h.starts.length, 1);
    }
  });
}
(async () => {
  let failed = 0;
  for (const { name, run } of tests) {
    try { await run(); console.log('PASS', name); }
    catch (err) { ++failed; console.error('FAIL', name, err); }
  }
  console.log(`${bundle} TOTAL: ${tests.length}; PASS: ${tests.length - failed}; FAIL: ${failed}`);
  if (failed) process.exitCode = 1;
})();
