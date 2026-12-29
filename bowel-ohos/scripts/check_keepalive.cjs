// Run the production task owner with a simulated HarmonyOS boundary.
const assert = require('node:assert/strict');
const fs = require('node:fs');
const path = require('node:path');
const vm = require('node:vm');
const ts = require(process.argv[2]);
const processIdentity = { pid: 7421, uid: 1 };
const source = fs.readFileSync(path.join(__dirname, '../ohos/entry/src/main/ets/plugins/BowelKeepAlive.ets'), 'utf8');
const code = ts.transpileModule(source, {
  compilerOptions: { target: ts.ScriptTarget.ES2020, module: ts.ModuleKind.CommonJS },
  fileName: 'BowelKeepAlive.ts',
}).outputText;
const entry = { abilityInfo: { name: 'EntryAbility' }, applicationInfo: { uid: processIdentity.uid } };
const card = { abilityInfo: { name: 'TempAbility' }, applicationInfo: { uid: processIdentity.uid } };
function harness() {
  const tasks = new Map();
  const events = new Map();
  const requests = [];
  const stops = [];
  const stopCalls = [];
  let pending = null;
  let deferred = false;
  let queryPending = null;
  let queryDeferred = false;
  let queryTransform = rows => rows;
  let queryCount = 0;
  let failQuery = false;
  let stopPending = null;
  let deferredStopId = -1;
  let fail = false;
  let failStop = false;
  let cancelBeforeReply = false;
  let omitId = false;
  let vpnUp = true;
  let nextId = 0;
  let stopSubscriber = null;
  function seedTask(id, overrides = {}) {
    const { owner: taskOwner, ...fields } = overrides;
    const abilityName = fields.abilityName ?? 'EntryAbility';
    const notificationId = fields.notificationId ?? id + 100;
    const owner = taskOwner ?? (abilityName === 'TempAbility' ? card : entry);
    const info = {
      uid: processIdentity.uid,
      pid: processIdentity.pid,
      isFromWebView: false,
      backgroundModes: ['taskKeeping'],
      backgroundSubModes: ['normalNotification'],
      notificationId,
      continuousTaskId: id,
      abilityId: id,
      abilityName,
      wantAgentBundleName: 'com.oboo.bowel.ohos',
      wantAgentAbilityName: 'EntryAbility',
      suspendState: false,
      ...fields,
      notificationId,
      continuousTaskId: id,
    };
    tasks.set(id, { owner, info });
    nextId = Math.max(nextId, id);
    return info;
  }
  const sdk = {
    ContinuousTaskRequest: class {},
    BackgroundTaskMode: { MODE_TASK_KEEPING: 9 },
    BackgroundTaskSubmode: { SUBMODE_NORMAL_NOTIFICATION: 2 },
    on(name, callback) { events.set(name, callback); },
    async startBackgroundRunning(owner, request) {
      requests.push({ owner, request });
      assert.deepEqual(Array.from(request.backgroundTaskModes), [9]);
      assert.deepEqual(Array.from(request.backgroundTaskSubmodes), [2]);
      if (fail) throw new Error('ACL denied');
      if (deferred) await new Promise(resolve => { pending = resolve; });
      const id = ++nextId;
      const notificationId = id + 100;
      const agent = request.wantAgent;
      seedTask(id, {
        owner,
        abilityName: owner.abilityInfo.name,
        notificationId,
        wantAgentBundleName: agent.bundleName,
        wantAgentAbilityName: agent.abilityName,
        backgroundModes: request.backgroundTaskModes.map(mode => mode === 9 ? 'taskKeeping' : `${mode}`),
      });
      if (cancelBeforeReply) {
        tasks.delete(id);
        events.get('continuousTaskCancel')({ id, reason: 2, detailedReason: 11 });
      }
      return omitId ? { notificationId } : { continuousTaskId: id, notificationId };
    },
    async getAllContinuousTasks(owner, includeSuspended) {
      assert.equal(includeSuspended, true);
      const rows = [...tasks.values()].map(task => ({ ...task.info }));
      const currentQuery = ++queryCount;
      if (queryDeferred) await new Promise(resolve => { queryPending = resolve; });
      if (failQuery) throw new Error('task query failed');
      return queryTransform(rows, currentQuery);
    },
    async stopBackgroundRunning(owner, id) {
      stopCalls.push({ owner, id });
      if (failStop) throw new Error('stop failed');
      const ids = id === undefined
        ? [...tasks].filter(([, task]) => task.owner === owner).map(([taskId]) => taskId)
        : [id];
      for (const taskId of ids) {
        const task = tasks.get(taskId);
        if (!task) continue;
        if (id === undefined) assert.equal(owner, task.owner, 'context-only stop must use the actual owner');
        else assert.equal(owner.applicationInfo.uid, task.info.uid, 'ID stop must stay within this app');
        if (taskId === deferredStopId) await new Promise(resolve => { stopPending = resolve; });
        tasks.delete(taskId);
        stops.push(taskId);
        events.get('continuousTaskCancel')({ id: taskId, reason: 2 });
      }
    },
  };
  const module = { exports: {} };
  const log = { info() {}, warn() {} };
  vm.runInNewContext(code, {
    exports: module.exports, module,
    require(name) {
      if (name === '@kit.BackgroundTasksKit') return { backgroundTaskManager: sdk };
      if (name === './VpnSystem') return { async vpnActive() { return vpnUp; } };
      if (name === '@ohos.commonEventManager') return { __esModule: true, default: {
        async createSubscriber() { return {}; },
        subscribe(_subscriber, callback) { stopSubscriber = callback; },
        unsubscribe(_subscriber, callback) { stopSubscriber = null; callback(null); },
      } };
      if (name === '@kit.PerformanceAnalysisKit') return { hilog: log };
      if (name === '@kit.AbilityKit') return { wantAgent: {
        OperationType: { START_ABILITY: 1 },
        WantAgentFlags: { UPDATE_PRESENT_FLAG: 1 },
        async getWantAgent(options) {
          return { bundleName: options.wants[0].bundleName, abilityName: options.wants[0].abilityName };
        },
      } };
      if (name === '@ohos.process') return { __esModule: true, default: processIdentity };
      throw new Error(`unexpected import ${name}`);
    },
  }, { filename: 'BowelKeepAlive.js' });
  return {
    service: module.exports.default, tasks, events, requests, stops, stopCalls,
    seedTask,
    defer() { deferred = true; },
    ready: () => pending !== null,
    resolve() { deferred = false; pending(); pending = null; },
    deferQuery() { queryDeferred = true; },
    mapQuery(transform) { queryTransform = transform; },
    failQuery(value) { failQuery = value; },
    queryReady: () => queryPending !== null,
    resolveQuery() { queryDeferred = false; queryPending(); queryPending = null; },
    deferStop(id) { deferredStopId = id; },
    stopReady: () => stopPending !== null,
    resolveStop() { deferredStopId = -1; stopPending(); stopPending = null; },
    fail(value) { fail = value; },
    failStop(value) { failStop = value; },
    cancelBeforeReply() { cancelBeforeReply = true; },
    omitId() { omitId = true; },
    vpnUp(value) { vpnUp = value; },
    stopped() { if (stopSubscriber) stopSubscriber(null, { event: 'com.oboo.bowel.ohos.VPN_STOPPED' }); },
    subscribed() { return stopSubscriber !== null; },
    cancel(id) {
      tasks.delete(id);
      events.get('continuousTaskCancel')({ id, reason: 1, detailedReason: 3 });
    },
  };
}
async function flushUntil(check) {
  for (let i = 0; i < 30 && !check(); i++) await Promise.resolve();
  assert.ok(check(), 'operation did not reach the simulated boundary');
}
let count = 0;
async function test(name, run) {
  await run();
  count++;
  console.log(`PASS: ${name}`);
}
(async () => {
  await test('concurrent Entry/card starts create only one system task', async () => {
    const h = harness();
    const result = await Promise.all([h.service.start(entry, true), h.service.start(card, true)]);
    assert.deepEqual(result, [true, true]);
    assert.equal(h.requests.length, 1);
    assert.equal(h.tasks.size, 1);
    await h.service.stopOwner(card);
    assert.equal(h.tasks.size, 1);
    await h.service.stop();
    assert.equal(h.tasks.size, 0);
  });
  await test('late Temp takes one task before removal and retains its notification across UI reattach', async () => {
    const h = harness();
    await h.service.start(entry, true);
    await h.service.start(card, true, true);
    assert.equal(h.service.ownsTask(card), true);
    const notice = h.service.status().notificationId;
    await h.service.start(entry, true);
    await h.service.start(card, true, true);
    assert.equal(h.service.status().notificationId, notice);
    assert.equal(h.tasks.size, 1);
    assert.deepEqual(h.stops, [1]);
    await h.service.stop();
    assert.deepEqual(h.stops, [1, 2]);
  });
  await test('late start is released after user stop', async () => {
    const h = harness(); h.defer();
    const start = h.service.start(entry, true);
    await flushUntil(h.ready);
    const stop = h.service.stop();
    h.resolve();
    assert.equal(await start, false);
    await stop;
    assert.equal(h.tasks.size, 0);
    assert.equal(h.stops.length, 1);
  });
  await test('stop followed by a new start preserves the new task', async () => {
    const h = harness(); h.defer();
    const old = h.service.start(entry, true);
    await flushUntil(h.ready);
    const stop = h.service.stop();
    const next = h.service.start(card, true);
    h.resolve();
    assert.equal(await old, false); await stop;
    assert.equal(await next, true);
    assert.equal(h.tasks.size, 1);
    assert.equal(h.service.ownsTask(card), true);
  });
  await test('system cancellation does not silently reapply', async () => {
    const h = harness(); await h.service.start(entry, true);
    h.cancel(1);
    assert.equal(await h.service.start(card), false);
    assert.equal(h.requests.length, 1);
    assert.equal(await h.service.start(card, true), true);
    h.events.get('continuousTaskCancel')({ id: 1, reason: 2 });
    assert.equal(h.service.hasTask(), true);
  });
  await test('suspension and activation reuse the existing task', async () => {
    const h = harness(); await h.service.start(entry, true);
    h.events.get('continuousTaskSuspend')({ continuousTaskId: 1, suspendState: true, suspendReason: 12 });
    assert.equal(h.service.status().state, 'suspended');
    assert.equal(await h.service.start(card, true), false);
    assert.equal(h.requests.length, 1);
    h.events.get('continuousTaskActive')({ id: 1 });
    assert.equal(h.service.status().state, 'active');
  });
  await test('ACL failure does not claim task ownership or loop', async () => {
    const h = harness(); h.fail(true);
    assert.equal(await h.service.start(entry, true), false);
    assert.equal(h.service.hasTask(), false);
    assert.match(h.service.status().error, /ACL denied/);
    assert.equal(await h.service.start(entry), false);
    assert.equal(h.requests.length, 1);
    h.fail(false);
    assert.equal(await h.service.start(entry, true), true);
  });
  await test('cancel before the platform reply is not reported active', async () => {
    const h = harness(); h.cancelBeforeReply();
    assert.equal(await h.service.start(entry, true), false);
    assert.equal(h.service.hasTask(), false);
    assert.equal(h.tasks.size, 0);
  });
  await test('failed stop keeps ownership and cannot create a duplicate', async () => {
    const h = harness(); await h.service.start(entry, true); h.failStop(true);
    await assert.rejects(h.service.stop(), /stop failed/);
    assert.equal(await h.service.start(card, true), true);
    assert.equal(h.requests.length, 1);
    assert.equal(h.tasks.size, 1);
  });
  await test('pending card owner destruction releases only its own late task', async () => {
    const h = harness(); h.defer();
    const start = h.service.start(card, true);
    await flushUntil(h.ready);
    const destroyed = h.service.stopOwner(card);
    h.resolve();
    await start; await destroyed;
    assert.equal(h.tasks.size, 0);
    assert.equal(h.service.hasTask(), false);
  });
  await test('optional task ID is recovered by notification ID', async () => {
    const h = harness(); h.omitId();
    assert.equal(await h.service.start(entry, true), true);
    assert.equal(h.service.status().taskId, 1);
    h.cancel(1);
    assert.equal(h.service.hasTask(), false);
    assert.equal(await h.service.start(card), false);
  });
  await test('missing optional ID and canceled task never leave a fake owner', async () => {
    const h = harness(); h.omitId(); h.cancelBeforeReply();
    assert.equal(await h.service.start(entry, true), false);
    assert.equal(h.service.hasTask(), false);
    assert.equal(h.subscribed(), false);
  });
  await test('VPN stop subscription survives UI detachment and releases the task', async () => {
    const h = harness(); await h.service.start(entry, true); h.service.vpnConnected();
    h.stopped(); await flushUntil(() => h.service.hasTask());
    assert.equal(h.tasks.size, 1, 'stale stop with a live VPN must be ignored');
    h.vpnUp(false); h.stopped();
    await flushUntil(() => !h.service.hasTask());
    assert.equal(h.tasks.size, 0);
    assert.equal(h.subscribed(), false);
  });
  await test('VPN stop while starting does not cancel the new task', async () => {
    const h = harness(); await h.service.start(entry, true); h.vpnUp(false); h.stopped();
    for (let i = 0; i < 10; i++) await Promise.resolve();
    assert.equal(h.tasks.size, 1);
    assert.equal(h.stops.length, 0);
  });
  await test('existing same-ability task reuses its active notification and releases only known duplicates by ID', async () => {
    const h = harness();
    h.seedTask(1, { suspendState: true });
    h.seedTask(2);
    assert.equal(await h.service.start(entry, true), true);
    assert.equal(h.service.status().taskId, 2);
    assert.equal(h.service.status().notificationId, 102);
    assert.equal(h.service.ownsTask(entry), true);
    assert.equal(h.requests.length, 0);
    assert.deepEqual(h.stops, [1]);
    assert.ok(h.stopCalls.every(call => call.id !== undefined));
  });
  await test('Entry never adopts a Temp task and the actual Temp context reuses it without a second task', async () => {
    const h = harness();
    h.seedTask(1);
    h.seedTask(2, { owner: card, abilityName: 'TempAbility' });
    assert.equal(await h.service.start(entry, true), false);
    assert.equal(h.service.ownsTask(entry), false);
    assert.equal(h.service.status().owner, '');
    assert.deepEqual(h.stops, [1]);
    assert.equal(h.tasks.has(2), true);
    assert.equal(await h.service.start(card, true, true), true);
    assert.equal(h.service.ownsTask(card), true);
    assert.equal(h.service.status().taskId, 2);
    assert.equal(await h.service.start(entry, true), true);
    assert.equal(h.service.ownsTask(entry), false);
    assert.equal(h.service.ownsTask(card), true);
    await h.service.stopOwner(entry);
    assert.equal(h.tasks.has(2), true);
    assert.equal(h.requests.length, 0);
  });
  await test('reuse filters PID, UID, mode, ability and self WantAgent without stopping unrelated tasks', async () => {
    const h = harness();
    const mismatches = [
      { pid: processIdentity.pid - 1 },
      { uid: processIdentity.uid + 1 },
      { backgroundModes: ['dataTransfer'] },
      { abilityName: 'OtherAbility' },
      { wantAgentBundleName: 'other.bundle' },
      { wantAgentAbilityName: 'OtherAbility' },
      { isFromWebView: true },
    ];
    mismatches.forEach((value, index) => h.seedTask(index + 1, value));
    h.seedTask(8);
    assert.equal(await h.service.start(entry, true), true);
    assert.equal(h.service.status().taskId, 8);
    assert.equal(h.requests.length, 0);
    assert.deepEqual(h.stops, []);
    await h.service.stop();
    assert.deepEqual(h.stops, [8]);
    assert.equal(h.tasks.size, mismatches.length);
  });
  await test('a previous PID is not the same instance and is never adopted or stopped', async () => {
    for (const abilityName of ['EntryAbility', 'TempAbility']) {
      const h = harness();
      h.seedTask(1, { pid: processIdentity.pid - 1, abilityName });
      assert.equal(await h.service.start(entry, true), false);
      assert.equal(h.service.hasTask(), false);
      assert.equal(h.service.status().owner, '');
      assert.equal(h.requests.length, 0);
      await h.service.stop();
      assert.deepEqual(h.stops, []);
      assert.equal(h.tasks.size, 1);
    }
  });
  await test('new registration does not reuse non-taskKeeping or foreign notification tasks', async () => {
    const h = harness();
    h.seedTask(1, { backgroundModes: ['audioPlayback'] });
    h.seedTask(2, { wantAgentBundleName: 'other.bundle' });
    assert.equal(await h.service.start(entry, true), true);
    assert.equal(h.service.status().taskId, 3);
    assert.equal(h.requests.length, 1);
    assert.deepEqual(h.stops, []);
  });
  await test('Temp serializes an enumerated Entry handoff before creating its own task', async () => {
    const h = harness(); h.seedTask(1); h.deferStop(1);
    const start = h.service.start(card, true, true);
    await flushUntil(h.stopReady);
    assert.equal(h.service.hasTask(), false);
    assert.equal(h.requests.length, 0);
    h.resolveStop();
    assert.equal(await start, true);
    assert.equal(h.service.ownsTask(card), true);
    assert.deepEqual(h.stops, [1]);
    assert.equal(h.tasks.size, 1);
  });
  await test('failed cross-ability handoff does not create a duplicate and reports the failure', async () => {
    const h = harness(); h.seedTask(1); h.failStop(true);
    assert.equal(await h.service.start(card, true, true), false);
    assert.match(h.service.status().error, /handoff failed/);
    assert.equal(h.requests.length, 0);
    assert.equal(h.tasks.size, 1);
    assert.equal(h.service.hasTask(), false);
  });
  await test('failed duplicate release keeps real Temp ownership and reports incomplete cleanup', async () => {
    const h = harness(); h.seedTask(1); h.seedTask(2, { abilityName: 'TempAbility' }); h.failStop(true);
    assert.equal(await h.service.start(card, true, true), true);
    assert.equal(h.service.ownsTask(card), true);
    assert.equal(h.service.status().taskId, 2);
    assert.match(h.service.status().error, /cleanup incomplete/);
    assert.equal(h.requests.length, 0);
    assert.equal(h.tasks.size, 2, 'stop failure must not be reported as removed');
    assert.deepEqual(h.stops, []);
  });
  await test('stop while the reuse query is pending prevents a late claim and releases only current-process tasks', async () => {
    const h = harness(); h.seedTask(1); h.seedTask(2, { pid: processIdentity.pid - 1 }); h.deferQuery();
    const start = h.service.start(entry, true);
    await flushUntil(h.queryReady);
    const stop = h.service.stop();
    h.resolveQuery();
    assert.equal(await start, false);
    await stop;
    assert.equal(h.service.hasTask(), false);
    assert.deepEqual(h.stops, [1]);
    assert.equal(h.tasks.has(2), true);
    assert.equal(h.requests.length, 0);
    assert.equal(h.subscribed(), false);
  });
  await test('stop/new start during reuse keeps the replacement owner after old-task cleanup', async () => {
    const h = harness(); h.seedTask(1); h.deferQuery();
    const old = h.service.start(entry, true);
    await flushUntil(h.queryReady);
    const stop = h.service.stop();
    const next = h.service.start(card, true, true);
    h.resolveQuery();
    assert.equal(await old, false); await stop;
    assert.equal(await next, true);
    assert.equal(h.service.ownsTask(card), true);
    assert.equal(h.tasks.size, 1);
    assert.deepEqual(h.stops, [1]);
  });
  await test('a failed reuse query after stop cannot fall through to a new platform start', async () => {
    const h = harness(); h.deferQuery();
    const start = h.service.start(entry, true);
    await flushUntil(h.queryReady);
    const stop = h.service.stop(); h.failQuery(true); h.resolveQuery();
    assert.equal(await start, false);
    h.failQuery(false);
    await stop;
    assert.equal(h.requests.length, 0);
    assert.equal(h.service.hasTask(), false);
  });
  await test('cancellation during the reuse query suppresses stale snapshots and silent reapplication', async () => {
    const h = harness(); h.seedTask(1); h.deferQuery();
    const start = h.service.start(entry, true);
    await flushUntil(h.queryReady);
    h.cancel(1); h.resolveQuery();
    assert.equal(await start, false);
    assert.equal(h.service.hasTask(), false);
    assert.equal(h.requests.length, 0);
    assert.equal(await h.service.start(entry), false);
    assert.equal(await h.service.start(entry, true), true);
  });
  await test('stop during duplicate release cannot return active or strand known duplicates', async () => {
    const h = harness(); h.seedTask(1); h.seedTask(2); h.seedTask(3); h.deferStop(2);
    const start = h.service.start(entry, true);
    await flushUntil(h.stopReady);
    const stop = h.service.stop(); h.resolveStop();
    assert.equal(await start, false); await stop;
    assert.equal(h.service.hasTask(), false);
    assert.equal(h.tasks.size, 0);
    assert.deepEqual(h.stops, [2, 1, 3]);
    assert.equal(h.requests.length, 0);
  });
  await test('canceling the kept task during duplicate release cannot resurrect ownership or erase the next task', async () => {
    const h = harness(); h.seedTask(1); h.seedTask(2); h.seedTask(3); h.deferStop(2);
    const start = h.service.start(entry, true);
    await flushUntil(h.stopReady);
    h.cancel(1);
    h.resolveStop();
    assert.equal(await start, false);
    assert.equal(h.service.hasTask(), false);
    assert.equal(await h.service.start(entry), false);
    assert.deepEqual(h.stops, [2], 'cleanup stops immediately when the kept task is cleared');
    assert.equal(await h.service.start(entry, true), true);
    assert.equal(h.service.status().taskId, 3);
    assert.equal(h.requests.length, 0);
  });
  await test('owner destruction during reuse invalidates the claim and releases only that ability', async () => {
    const h = harness(); h.seedTask(1, { abilityName: 'TempAbility' }); h.deferQuery();
    const start = h.service.start(card, true, true);
    await flushUntil(h.queryReady);
    const destroyed = h.service.stopOwner(card); h.resolveQuery();
    assert.equal(await start, false); await destroyed;
    assert.equal(h.tasks.size, 0);
    assert.equal(h.service.hasTask(), false);
    assert.equal(h.requests.length, 0);
  });
  await test('stop during Entry-to-Temp handoff prevents the queued Temp registration', async () => {
    const h = harness(); await h.service.start(entry, true); h.deferStop(1);
    const takeover = h.service.start(card, true, true);
    await flushUntil(h.stopReady);
    const stop = h.service.stop(); h.resolveStop();
    assert.equal(await takeover, false); await stop;
    assert.equal(h.tasks.size, 0);
    assert.equal(h.requests.length, 1);
  });
  await test('optional-ID lookup uses PID, mode and real ability even when notification IDs collide', async () => {
    const h = harness(); h.omitId();
    h.mapQuery((rows, count) => count === 1 ? rows : [
      { ...rows[0], pid: processIdentity.pid - 1, continuousTaskId: 90 },
      { ...rows[0], backgroundModes: ['dataTransfer'], continuousTaskId: 91 },
      { ...rows[0], abilityName: 'TempAbility', continuousTaskId: 92 },
      ...rows,
    ]);
    assert.equal(await h.service.start(entry, true), true);
    assert.equal(h.service.status().taskId, 1);
    await h.service.stop();
    assert.deepEqual(h.stops, [1]);
  });
  await test('task state follows VPN, suspension and stop intent without waiting for platform stop reply', async () => {
    const h = harness(); assert.equal(await h.service.start(entry, true), true);
    h.service.vpnConnected(); assert.equal(h.service.status().state, 'active');
    h.events.get('continuousTaskSuspend')({ continuousTaskId: 1, suspendState: true, suspendReason: 12 });
    assert.equal(h.service.status().state, 'suspended');
    h.events.get('continuousTaskActive')({ id: 1 });
    assert.equal(h.service.status().state, 'active');
    h.service.vpnRecovering(); h.service.vpnConnected();
    assert.equal(h.service.status().state, 'active');
    h.deferStop(1);
    const stop = h.service.stop();
    await flushUntil(h.stopReady); h.resolveStop(); await stop;
    assert.equal(h.service.status().state, 'off');
    assert.equal(h.service.hasTask(), false);
  });
  await test('reused suspended task becomes active without claiming another owner and cancel releases it', async () => {
    const h = harness(); h.seedTask(1, { abilityName: 'TempAbility', suspendState: true }); h.service.vpnConnected();
    assert.equal(await h.service.start(card, true, true), false);
    assert.equal(h.service.ownsTask(card), true);
    assert.equal(h.service.status().state, 'suspended');
    h.events.get('continuousTaskActive')({ id: 1 });
    assert.equal(h.service.status().state, 'active');
    h.cancel(1);
    assert.equal(h.service.hasTask(), false);
    assert.equal(h.service.status().state, 'off');
  });
  await test('a status listener stop invalidates the active result before start returns', async () => {
    const h = harness(); h.seedTask(1);
    let stop;
    h.service.addListener(() => { if (h.service.hasTask() && !stop) stop = h.service.stop(); });
    assert.equal(await h.service.start(entry, true), false);
    await stop;
    assert.equal(h.tasks.size, 0);
    assert.equal(h.service.hasTask(), false);
  });
  console.log(`PASS: ${count} official taskKeeping lifecycle regressions; no timers or notification publisher`);
})().catch(error => { console.error(error); process.exitCode = 1; });
