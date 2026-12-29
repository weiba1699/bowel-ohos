// Only first-start configuration belongs in the UI process.
const assert = require('node:assert/strict');
const fs = require('node:fs');
const path = require('node:path');
const vm = require('node:vm');
const ts = require(process.argv[2]);
const source = fs.readFileSync(path.join(__dirname, '../ohos/entry/src/main/ets/plugins/VpnNet.ets'), 'utf8');
const code = ts.transpileModule(source, {
  compilerOptions: { target: ts.ScriptTarget.ES2020, module: ts.ModuleKind.CommonJS },
  fileName: 'VpnNet.ts',
}).outputText;
const moduleObject = { exports: {} };
const events = new Map();
const timers = new Map();
let nextTimer = 0;
let now = 10000;
const connectionMock = {
  async getDefaultNet() { return { netId: 20 }; },
  async getConnectionProperties() { return { interfaceName: 'rmnet0', dnses: [] }; },
  async getAllNets() { assert.fail('physical selection must not guess from all networks'); },
  createNetConnection() { return {
    on(name, callback) { events.set(name, callback); },
    register(callback) { callback(null); },
    unregister(callback) { callback(null); },
  }; },
};
vm.runInNewContext(code, {
  module: moduleObject, exports: moduleObject.exports,
  Date: class extends Date { static now() { return now; } },
  setTimeout(callback, ms) { const id = ++nextTimer; callback.due = now + ms; timers.set(id, callback); return id; },
  clearTimeout(id) { timers.delete(id); },
  require(name) {
    if (name === '@ohos.hilog') return { __esModule: true, default: { info() {}, warn() {}, error() {} } };
    if (name === '@ohos.net.connection') return { __esModule: true, default: connectionMock };
    return {};
  },
});
const VpnNet = moduleObject.exports.default;
function harness() {
  const calls = [];
  const network = new VpnNet({}, { append() {} }, async (method, payload) => {
    calls.push({ method, payload: JSON.parse(payload) });
    return 'null';
  });
  network.readAppSelection = async () => ({mode:'all',list:[]});
  return { network, calls };
}
(async () => {
  function deferred() {
    let resolve;
    const promise = new Promise(done => { resolve = done; });
    return { promise, resolve };
  }
  const flush = async () => { for (let i = 0; i < 80; i++) await Promise.resolve(); };
  const {network, calls}=harness();
  const config=JSON.parse(await network.prepare());
  assert.equal(config.ipv4Address,'172.19.0.1/30');
  assert.deepEqual(calls.map(c=>c.method), ['setInterface','prepareTunnel']);
  assert.equal(events.size,0);
  assert.equal(timers.size,0);
  assert.equal(network.watch, undefined);
  const gate=deferred();
  network.detectPhysicalNetwork=()=>gate.promise;
  const work=network.prepare();
  await flush();
  network.cancelPreparation();
  gate.resolve({netId:3,ifname:'wlan0',dnses:[]});
  await assert.rejects(work,/superseded/);
  assert.equal(calls.length,2);
  console.log('PASS: prepare only, no UI network timers or runtime reload, cancellation before dispatch');
  const actual = harness('');
  actual.network.detectPhysicalNetwork = VpnNet.prototype.detectPhysicalNetwork;
  const properties = deferred();
  let reads = 0;
  connectionMock.getDefaultNet = async () => ({ netId: ++reads === 1 ? 17 : 18 });
  connectionMock.getConnectionProperties = async net => net.netId === 17 ? properties.promise
    : { interfaceName: 'rmnet0', dnses: [{ address: '198.51.100.53' }] };
  const detected = actual.network.detectPhysicalNetwork();
  await flush();
  properties.resolve({ interfaceName: 'wlan0', dnses: [{ address: '192.0.2.53' }] });
  await flush();
  const retry = [...timers.entries()].find(([, callback]) => callback.due === now + 200);
  assert.ok(retry, 'a changed default network must be re-read');
  timers.delete(retry[0]); retry[1]();
  const physical = await detected;
  assert.equal(physical.netId, 18);
  assert.equal(physical.ifname, 'rmnet0');
  assert.equal(physical.dnses[0], '198.51.100.53:53');
  console.log('PASS: a changed system default is rechecked instead of accepting old interface properties');

  const offline = harness('');
  offline.network.ctx = {};
  offline.network.detectPhysicalNetwork = async () => ({ netId: 0, ifname: '', dnses: [] });
  await assert.rejects(offline.network.prepare(), /physical_network_unavailable/);
  assert.equal(offline.calls.length, 0);
  console.log('PASS: startup without a default physical network never binds a stale cached interface');
})().catch(error => { console.error(error); process.exitCode = 1; });
