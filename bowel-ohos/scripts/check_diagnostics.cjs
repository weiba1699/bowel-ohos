// Exercise production diagnostics with a core response longer than the old preview limit.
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
const moduleObject = { exports: {} };
let faultClearError = false;
let keepAliveState = 'active';
const captureCalls = [];
const faults = { state: 'watching', error: '', events: [{ event: 'APP_CRASH', logs: [{ status: 'collected', text: '#00 pc 0000 libentry.so' }] }] };
class DiagLogMock {
  lines = [];
  clearResult = true;
  clear() {
    if (this.clearResult) this.lines = [];
    return this.clearResult;
  }
  setContext() {}
  append(text) { this.lines.push(text); }
  read() { captureCalls.push('app log'); return this.lines.join('\n'); }
  readTiny(name) {
    captureCalls.push(`file:${name}`);
    return name.endsWith('-launch.json') ? JSON.stringify({ ability: name, lastExitReason: 5, lastExitMessage: 'APP_FREEZE' }) : '';
  }
}
vm.runInNewContext(code, {
  exports: moduleObject.exports, module: moduleObject,
  require(name) {
    if (name === './VpnController') return {
      VpnController: class { state = 'on'; control = 'on'; recovering = false; auth = 'unknown'; setOnChange() {} releaseObserverForExport() {} },
      VpnState: { on: 'on', off: 'off', starting: 'starting', stopping: 'stopping', degraded: 'degraded', verifying: 'verifying', targetMissing: 'target_missing' },
    };
    if (name === './DiagLog') return { __esModule: true, default: DiagLogMock };
    if (name === './SystemFaultLog') return { __esModule: true, default: {
      async report() { captureCalls.push('system faults'); return JSON.stringify(faults); },
      async clear() { if (faultClearError) throw new Error('fault clear failed'); faults.events = []; },
    } };
    if (name === './VpnNet') return { __esModule: true, default: class { setContext() {} } };
    if (name === './VpnIpc') return { vpnExtensionBound() { captureCalls.push('vpn binding'); return true; } };
    if (name === './BowelKeepAlive') return { __esModule: true, default: {
      status() { return { state: keepAliveState }; },
    } };
    return {};
  },
});
(async () => {
  const plugin = new moduleObject.exports.default();
  const logs = JSON.stringify([
    { time: 1, level: 'info', text: 'x'.repeat(600) },
    { time: 2, level: 'warning', text: '[TCP] dial DIRECT example.test:443 error: network is unreachable' },
  ]);
  plugin.bridgeOrError = async method => {
    captureCalls.push(`core:${method}`);
    return method === 'logs' ? logs : method === 'view'
      ? JSON.stringify({ nodes: [], providers: [], routes: [], core: 'mihomo', ruleCount: 1 }) : 'null';
  };
  const diagnosticBuild = plugin.diagnosticBuild.bind(plugin);
  plugin.diagnosticBuild = () => { captureCalls.push('build metadata'); return diagnosticBuild(); };
  const pendingJobs = plugin.coreJobs.values.bind(plugin.coreJobs);
  plugin.coreJobs.values = () => { captureCalls.push('pending jobs'); return pendingJobs(); };
  const diagCall = summary => ({ method: 'diagReport', argument(key) { return key === 'summary' ? summary : undefined; } });
  for (const [state, recovering, task, expectedState, bgTask] of [
    ['on', false, 'active', 'on', 'running'],
    ['verifying', false, 'active', 'verifying', 'running'],
    ['target_missing', false, 'active', 'target_missing', 'running'],
    ['degraded', false, 'active', 'degraded', 'running'],
    ['off', false, 'off', 'off', 'off'],
    ['starting', false, 'suspended', 'starting', 'suspended'],
    ['stopping', false, 'active', 'stopping', 'running'],
    ['starting', true, 'active', 'recovering', 'running'],
  ]) {
    plugin.vpn.state = state;
    plugin.vpn.control = ['verifying', 'degraded', 'target_missing'].includes(state) ? 'on' : state;
    plugin.vpn.recovering = recovering;
    keepAliveState = task;
    captureCalls.length = 0;
    const reply = result();
    await plugin.onMethodCall(diagCall(true), reply);
    assert.equal(reply.failure, '');
    assert.deepEqual(JSON.parse(reply.value), {
      state: expectedState, recovering: recovering || state === 'degraded', bgTask,
      planeState: state === 'on' ? 'healthy' : state, controlState: plugin.vpn.control,
      entryLaunch: JSON.stringify({ ability: 'EntryAbility-launch.json', lastExitReason: 5, lastExitMessage: 'APP_FREEZE' }),
    });
    assert.deepEqual(captureCalls, ['file:EntryAbility-launch.json']);
  }
  console.log('PASS: summary reflects current state, recovery, background task and exit record without full capture');
  plugin.vpn.state = 'target_missing';
  plugin.vpn.control = 'on';
  plugin.vpn.recovering = false;
  const missing = JSON.parse(await plugin.diagReport());
  assert.equal(missing.status, 'target_missing');
  assert.equal(missing.controlState, 'on');
  assert.equal(missing.isRunning, false);
  assert.equal(missing.recovering, false);
  plugin.vpn.state = 'on';
  keepAliveState = 'active';
  const report = JSON.parse(await plugin.diagReport());
  for (const summary of [undefined, false, 'true', 1]) {
    captureCalls.length = 0;
    const reply = result();
    await plugin.onMethodCall(diagCall(summary), reply);
    assert.equal(reply.failure, '');
    assert.deepEqual(JSON.parse(reply.value), report);
    for (const call of ['system faults', 'core:view', 'core:logs', 'app log', 'build metadata', 'pending jobs']) {
      assert.ok(captureCalls.includes(call), `non-summary request must retain ${call}`);
    }
  }
  console.log('PASS: omitted, false and non-boolean summary arguments retain the complete report');
  assert.equal(report.logs, 2);
  assert.ok(JSON.parse(report.systemFaults).events[0].logs[0].text.includes('libentry.so'));
  assert.deepEqual(report.pendingCoreJobs, []);
  assert.ok(report.diagnosticBuild.includes('unavailable'));
  assert.equal(JSON.parse(report.entryLaunch).lastExitReason, 5);
  assert.equal(JSON.parse(report.tempLaunch).lastExitMessage, 'APP_FREEZE');
  console.log('PASS: diagnostics includes platform exit reasons for both UI abilities');
  assert.equal(report.coreLogs, logs);
  assert.ok(report.coreLogs.indexOf('network is unreachable') > 400);
  console.log('PASS: structured diagnostics retains complete core errors beyond 400 characters');
  const selfCheck = await plugin.runSelfCheck();
  assert.ok(selfCheck.includes(`logs=${logs}`));
  assert.ok(plugin.diagLog.read().includes('network is unreachable'));
  console.log('PASS: self check records complete core log replies');
  plugin.bridgeOrError = async method => method === 'logs' ? 'error: control unavailable' : '{}';
  const failed = JSON.parse(await plugin.diagReport());
  assert.equal(failed.logs, -1);
  assert.equal(failed.coreLogs, 'error: control unavailable');
  console.log('PASS: core log collection failure remains visible instead of becoming an empty list');

  const clearCalls = [];
  plugin.callCoreAsync = async (method, payload) => { clearCalls.push({ method, payload }); return 'true'; };
  function result() {
    return { value: null, failure: '', success(value) { this.value = value; }, error(code) { this.failure = code; } };
  }
  plugin.diagLog.append('old app log');
  let reply = result();
  await plugin.onMethodCall({ method: 'diagClear' }, reply);
  assert.equal(reply.value, true);
  assert.equal(reply.failure, '');
  assert.deepEqual(clearCalls, [{ method: 'clearLogs', payload: '{}' }]);
  assert.equal(plugin.diagLog.read(), '');
  assert.equal(faults.events.length, 0);
  console.log('PASS: clear request clears the core, system fault cache and app log before reporting success');

  faultClearError = true;
  plugin.diagLog.append('preserve after fault-clear failure');
  reply = result();
  await plugin.onMethodCall({ method: 'diagClear' }, reply);
  assert.equal(reply.failure, 'DIAG_CLEAR_FAILED');
  assert.ok(plugin.diagLog.read().includes('preserve after fault-clear failure'));
  faultClearError = false;
  console.log('PASS: system-fault clear failure is never reported as success');

  for (const coreReply of ['false', 'null']) {
    plugin.diagLog.append('preserve on failure');
    plugin.callCoreAsync = async () => coreReply;
    reply = result();
    await plugin.onMethodCall({ method: 'diagClear' }, reply);
    assert.equal(reply.value, null);
    assert.equal(reply.failure, 'DIAG_CLEAR_FAILED');
    assert.ok(plugin.diagLog.read().includes('preserve on failure'));
  }
  plugin.callCoreAsync = async () => { throw new Error('core unavailable'); };
  reply = result();
  await plugin.onMethodCall({ method: 'diagClear' }, reply);
  assert.equal(reply.failure, 'DIAG_CLEAR_FAILED');
  plugin.callCoreAsync = async () => 'true';
  plugin.diagLog.clearResult = false;
  reply = result();
  await plugin.onMethodCall({ method: 'diagClear' }, reply);
  assert.equal(reply.failure, 'DIAG_CLEAR_FAILED');
  console.log('PASS: false, unavailable core and failed app-log clear never report success');

  plugin.maybeDetectLoss = () => {};
  plugin.diagLog.lines = [];
  for (const method of ['logs', 'logsDelta', 'view', 'conns', 'viewing']) {
    reply = result();
    await plugin.onMethodCall({ method: 'call', argument(key) { return key === 'method' ? method : '{}'; } }, reply);
  }
  assert.equal(plugin.diagLog.read(), '');
  console.log('PASS: read-only polling does not repopulate app diagnostics after clearing');
})().catch(error => { console.error(error); process.exitCode = 1; });
