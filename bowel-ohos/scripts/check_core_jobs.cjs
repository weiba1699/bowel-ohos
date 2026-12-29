// Run the actual ArkTS job handoff with a mocked native boundary.
const assert = require('node:assert/strict');
const fs = require('node:fs');
const path = require('node:path');
const vm = require('node:vm');
const ts = require(process.argv[2]);
const source = fs.readFileSync(path.join(__dirname, '../ohos/entry/src/main/ets/plugins/BowelPlugin.ets'), 'utf8');
const code = ts.transpileModule(source, {
  compilerOptions: { target: ts.ScriptTarget.ES2020, module: ts.ModuleKind.CommonJS },
  fileName: 'BowelPlugin.ts',
}).outputText;
let nextId = 0;
let plugin;
let emit;
let throwEnqueue = false;
let emptyId = false;
const requests = [];
const timers = new Map();
let nextTimer = 0;
const entry = {
  callBridge(method, payload) {
    assert.equal(method, 'background');
    if (throwEnqueue) throw new Error('enqueue failed');
    if (emptyId) return '';
    const id = String(++nextId);
    requests.push({ id, ...JSON.parse(payload) });
    return id;
  },
  detachBridge() { emit = null; },
  setAppRules() {},
  startBridge(_dir, callback) { emit ??= callback; return 0; },
};
const keep = { read() { return null; }, touchMain() {} };
const moduleObject = { exports: {} };
const context = {
  exports: moduleObject.exports,
  module: moduleObject,
  require(name) {
    if (name === 'libentry.so') return { __esModule: true, default: entry };
    if (name === '@kit.CoreFileKit') return { fileIo: { accessSync() { return true; } } };
    if (name === './KeepAliveStore') return { KeepAliveStore: keep };
    if (name === './DiagLog') return { __esModule: true, default: class {
      lines = []; setContext() {} append(text) { this.lines.push(text); } vpn() {}
    } };
    if (name === './VpnNet') return { __esModule: true, default: class { setContext() {} cancelPreparation() {} } };
    if (name === './TempWatchdog') return { __esModule: true, default: { setUiAlive() {}, isWanted() { return true; } } };
    if (name === './BowelKeepAlive') return { __esModule: true, default: { status: () => ({ owner: 'TempAbility', state: 'active' }) } };
    if (name === './VpnIpc') return { vpnExtensionBound() { return true; } };
    if (name === './VpnController') return {
      VpnController: class { setOnChange() {} dispose() {} },
      VpnState: { off: 'off', starting: 'starting', on: 'on', stopping: 'stopping' },
    };
    if (name === '@ohos.hilog') return { __esModule: true, default: { info() {}, warn() {}, error() {} } };
    return { __esModule: true, default: {}, KeepAliveStore: keep };
  },
  setTimeout(callback, ms) { const id = ++nextTimer; callback.delay = ms; timers.set(id, callback); return id; },
  clearTimeout(id) { timers.delete(id); },
  clearInterval() {},
};
vm.runInNewContext(code, context, { filename: 'BowelPlugin.js' });
const BowelPlugin = moduleObject.exports.default;

(async () => {
  plugin = new BowelPlugin();
  plugin.context = { filesDir: '/sandbox' };
  plugin.ensureFilesDir = () => '/sandbox';
  plugin.copyBundledGeo = () => {};
  plugin.diag = () => {};
  plugin.readVpnStatus = () => null;
  plugin.adoptLiveExtension = async () => true;
  plugin.subscribePowerEvents = () => {};
  await plugin.startBridge();
  let event;
  plugin.channel = { invokeMethod(name, args) { event = { name, args }; }, setMethodCallHandler() {} };
  emit('tick', '{"down":12}');
  assert.equal(event.name, 'emit');
  assert.equal(event.args.name, 'tick');

  const slow = plugin.callCoreAsync('routeOp', '{"op":"setStrategy"}');
  const view = plugin.callCoreAsync('view', '{}');
  assert.equal(requests[0].method, 'routeOp');
  assert.equal(requests[0].payload, '{"op":"setStrategy"}');
  assert.equal(plugin.coreJobs.size, 2);
  // A slow operation must not prevent a later read from completing.
  emit('job', JSON.stringify({ id: 2, result: { nodes: [{ name: 'test' }], count: 1 } }));
  assert.deepEqual(JSON.parse(await view), { nodes: [{ name: 'test' }], count: 1 });
  assert.equal(plugin.coreJobs.size, 1);
  emit('job', JSON.stringify({ id: 1 }));
  assert.equal(await slow, 'null');
  assert.equal(plugin.coreJobs.size, 0);
  assert.ok(plugin.diagLog.lines.some(line => line === 'core begin: routeOp'));
  assert.ok(plugin.diagLog.lines.some(line => line.startsWith('core end: routeOp elapsed=')));
  assert.equal(plugin.diagLog.lines.some(line => line.includes('core begin: view')), false);

  const failed = plugin.callCoreAsync('routeOp', '{}');
  const failCheck = assert.rejects(failed, /bad route/);
  emit('job', JSON.stringify({ id: 3, error: 'bad route' }));
  await failCheck;

  const timedOut = plugin.callCoreAsync('view', '{}');
  const timeoutCheck = assert.rejects(timedOut, /timed out/);
  const timeout = [...timers.values()][0];
  timeout();
  timers.clear();
  await timeoutCheck;
  emit('job', JSON.stringify({ id: 4, result: { late: true } }));
  assert.equal(plugin.coreJobs.size, 0);

  const read = plugin.callCoreAsync('view', '{}');
  const lateId = nextId;
  const limit = [...timers.values()][0];
  assert.equal(limit.delay, 3500);
  limit();
  timers.clear();
  await assert.rejects(read, /timed out/);
  const nextRead = plugin.callCoreAsync('view', '{}');
  emit('job', JSON.stringify({ id: lateId, result: { ok: false } }));
  emit('job', JSON.stringify({ id: nextId, result: { ok: true } }));
  assert.equal(JSON.parse(await nextRead).ok, true);
  assert.equal(plugin.coreJobs.size, 0);
  assert.equal(timers.size, 0);
  console.log('PASS: a lost view expires in 3500ms and its late reply cannot consume a new read');

  throwEnqueue = true;
  await assert.rejects(plugin.callCoreAsync('view', '{}'), /enqueue failed/);
  throwEnqueue = false;
  emptyId = true;
  await assert.rejects(plugin.callCoreAsync('view', '{}'), /did not start/);
  emptyId = false;

  const detached = plugin.callCoreAsync('exportBundle', '{}');
  const detachCheck = assert.rejects(detached, /detached/);
  plugin.clearSplitReconnect = () => {};
  plugin.stopHealthWatch = () => {};
  plugin.unwatchNetwork = () => {};
  plugin.onDetachedFromEngine({});
  await detachCheck;
  assert.equal(timers.size, 0);
  assert.equal(plugin.coreJobs.size, 0);
  console.log('PASS: native job enqueue, independent replies, structured results, null, errors, timeout and detach');

  const old = new BowelPlugin(), replacement = new BowelPlugin();
  for (const host of [old, replacement]) {
    host.context = { filesDir: '/sandbox' };
    host.ensureFilesDir = () => '/sandbox';
    host.copyBundledGeo = () => {};
  }
  await old.startBridge();
  const oldRead = assert.rejects(old.callCoreAsync('view','{}'), /detached/);
  const previousId = nextId;
  await replacement.startBridge();
  await oldRead;
  const current = replacement.callCoreAsync('view','{}');
  old.onDetachedFromEngine({});
  emit('job', JSON.stringify({ id: previousId, result: { obsolete: true } }));
  assert.equal(replacement.coreJobs.size, 1);
  emit('job', JSON.stringify({ id: nextId, result: { current: true } }));
  assert.equal(JSON.parse(await current).current, true);
  replacement.onDetachedFromEngine({});
  assert.equal(emit, null);
  assert.equal(timers.size, 0);
  console.log('PASS: same-env replacement owns the callback even when old detach is late');
  await replacement.startBridge();
  replacement.vpn.control = 'on';
  replacement.vpn.state = 'degraded';
  replacement.diagLog.vpn = () => {};
  assert.equal(replacement.prepareUiRemoval(), true);
  replacement.onDetachedFromEngine({});
  assert.equal(typeof emit, 'function');
  assert.equal(BowelPlugin.owner, null);
  emit('tick', '{}');
  await old.startBridge();
  const reopened = old.callCoreAsync('view', '{}');
  emit('job', JSON.stringify({ id: nextId, result: { resumed: true } }));
  assert.equal(JSON.parse(await reopened).resumed, true);
  old.vpn.control = 'stopping';
  assert.equal(old.prepareUiRemoval(), false);
  old.onDetachedFromEngine({});
  assert.equal(emit, null);
  console.log('PASS: a degraded live tunnel retains the native bridge, drops stale UI events and permits a real stop');

  const reader = new BowelPlugin();
  const delta = reader.callCoreAsync('logsDelta', '{}');
  const deltaId = Number(requests[requests.length - 1].id);
  assert.equal(reader.coreJobs.get(String(deltaId)).trace, false);
  reader.finishCoreJob(JSON.stringify({ id: deltaId, result: { entries: [] } }));
  assert.deepEqual(JSON.parse(await delta), { entries: [] });
  assert.deepEqual(reader.diagLog.lines, []);
  assert.equal(timers.size, 0);
  console.log('PASS: incremental log polling completes without creating diagnostic traces');
})().catch((error) => { console.error(error); process.exitCode = 1; });
