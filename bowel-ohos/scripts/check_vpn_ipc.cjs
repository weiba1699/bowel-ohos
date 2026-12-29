// Execute the real production ArkTS with SDK boundaries mocked; no HAP build.
// node scripts/check_vpn_ipc.cjs <path-to-typescript-module>
const assert = require('node:assert/strict');
const fs = require('node:fs');
const path = require('node:path');
const vm = require('node:vm');
const ts = require(process.argv[2] || 'D:/homs/DevEcoStudio/tools/ohpm/node_modules/typescript');
const sourcePath = path.join(__dirname, '../ohos/entry/src/main/ets/plugins/VpnIpc.ets');
const source = ts.transpileModule(fs.readFileSync(sourcePath, 'utf8'), {
  compilerOptions: { target: ts.ScriptTarget.ES2020, module: ts.ModuleKind.CommonJS },
  fileName: 'VpnIpc.ts', reportDiagnostics: true,
});
assert.equal((source.diagnostics || []).filter(d => d.category === ts.DiagnosticCategory.Error).length, 0);
const plain = value => JSON.parse(JSON.stringify(value));
const unknown = { known: false, sessionId: '', runTime: 0, tunnelReady: false, tunnelAlive: false, smartStopped: false };
const alive = { known: true, sessionId: 'session-a', runTime: 42, tunnelReady: true, tunnelAlive: true, smartStopped: false };

function deferred() {
  let resolve;
  let reject;
  const promise = new Promise((yes, no) => { resolve = yes; reject = no; });
  return { promise, resolve, reject };
}

async function flush() {
  for (let i = 0; i < 24; i++) await Promise.resolve();
}

function harness() {
  let now = 0;
  let nextTimer = 0;
  const timers = new Map();
  const parcels = [];
  class MessageSequence {
    constructor() { this.values = []; this.offset = 0; this.reclaimed = false; parcels.push(this); }
    static create() { return new MessageSequence(); }
    check() { assert.equal(this.reclaimed, false, 'parcel used after reclaim'); }
    writeInterfaceToken(value) { this.check(); this.values.push(value); }
    readInterfaceToken() { this.check(); return this.values[this.offset++]; }
    writeString(value) { this.check(); this.values.push(value); }
    readString() { this.check(); return this.values[this.offset++]; }
    writeLong(value) { this.check(); this.values.push(value); }
    readLong() { this.check(); return this.values[this.offset++]; }
    writeBoolean(value) { this.check(); this.values.push(value); }
    readBoolean() { this.check(); return this.values[this.offset++]; }
    reclaim() { this.check(); this.reclaimed = true; }
  }
  class MessageOption {
    static TF_SYNC = 0;
    constructor(flags) { assert.equal(flags, MessageOption.TF_SYNC); }
  }
  class RemoteObject { constructor(descriptor) { this.descriptor = descriptor; } }
  const module = { exports: {} };
  vm.runInNewContext(source.outputText, {
    module, exports: module.exports,
    setTimeout(callback, delay) {
      assert.equal(delay, 1200, 'connection + RPC deadline must remain 1200ms');
      const id = ++nextTimer;
      timers.set(id, { callback, due: now + delay });
      return id;
    },
    clearTimeout(id) { timers.delete(id); },
    require(name) {
      if (name === '@kit.IPCKit') return { rpc: { MessageSequence, MessageOption, RemoteObject } };
      if (name === '@kit.PerformanceAnalysisKit') return { hilog: { debug() {} } };
      throw new Error(`unexpected runtime import ${name}`);
    },
  }, { filename: sourcePath });
  const api = module.exports;
  const connects = [];
  const disconnects = [];
  let nextConnection = 0;
  function context(name = 'UI', hooks = {}) {
    return {
      connectServiceExtensionAbility(want, callbacks) {
        assert.deepEqual(plain(want), {
          bundleName: 'com.oboo.bowel.ohos', abilityName: 'BowelVpnAbility', parameters: { bowel_probe: true },
        }, 'cold probes must keep bowel_probe guard and never request a VPN start');
        const call = { id: ++nextConnection, name, callbacks };
        connects.push(call);
        if (hooks.connect) hooks.connect(call);
        return call.id;
      },
      disconnectServiceExtensionAbility(id) {
        disconnects.push({ id, name });
        if (hooks.disconnect) return hooks.disconnect(id);
        return Promise.resolve();
      },
    };
  }
  function remote(options = {}) {
    const host = {
      getSessionId: () => options.session === undefined ? 'session-a' : options.session,
      getRunTime: () => options.runTime === undefined ? 42 : options.runTime,
      getTunnelReady: () => options.ready === undefined ? true : options.ready,
      isSmartStopped: () => options.smartStopped || false,
    };
    const stub = new api.VpnServiceStub(host);
    assert.equal(stub.descriptor, 'com.oboo.bowel.ohos.VpnProbe');
    const calls = [];
    return {
      calls,
      isObjectDead() { return options.dead === true; },
      registerDeathRecipient(recipient, flags) { assert.equal(flags, 0); this.recipient = recipient; },
      unregisterDeathRecipient(recipient, flags) {
        assert.equal(flags, 0); assert.equal(this.recipient, recipient); this.recipient = null;
      },
      sendMessageRequest(code, data, reply, flags) {
        const call = { code, data, reply };
        calls.push(call);
        if (options.throwSync) throw new Error('sync RPC failure');
        if (options.reject) return Promise.reject(new Error('RPC rejected'));
        return (options.gate ? options.gate.promise : Promise.resolve()).then(() => {
          assert.equal(stub.onRemoteMessageRequest(code, data, reply, flags), true);
          if (options.mixed && code === 1002) reply.values[0] = 'another-session';
          return { errCode: options.errCode || 0, reply };
        });
      },
    };
  }
  return {
    api, context, remote, connects, disconnects, parcels, timers,
    connect(remote, index = connects.length - 1) { connects[index].callbacks.onConnect({}, remote); },
    async advance(ms) {
      now += ms;
      for (const [id, timer] of [...timers]) {
        if (timer.due <= now) { timers.delete(id); timer.callback(); }
      }
      await flush();
    },
    assertReclaimed() { assert.ok(parcels.every(p => p.reclaimed), 'completed RPC parcels must be reclaimed'); },
  };
}

const tests = [];
const test = (name, run) => tests.push({ name, run });
async function establish(h, context = h.context(), remote = h.remote(), expected = 'session-a') {
  const result = h.api.probeVpnExtension(context, expected);
  h.connect(remote);
  assert.deepEqual(plain(await result), alive);
  return remote;
}


test('successful probe retains one validated connection and reuses it across UI/Temp contexts', async () => {
  const h = harness();
  const remote = await establish(h);
  for (let i = 0; i < 4; i++) {
    assert.deepEqual(plain(await h.api.probeVpnExtension(h.context('Temp'), 'session-a')), alive);
  }
  assert.equal(h.connects.length, 1);
  assert.equal(h.disconnects.length, 0);
  assert.equal(remote.calls.length, 15, 'each probe must refresh all three RPC values');
  assert.equal(h.timers.size, 0);
  h.assertReclaimed();
  h.api.releaseVpnExtension();
  h.api.releaseVpnExtension();
  assert.deepEqual(h.disconnects, [{ id: 1, name: 'UI' }]);
});

test('make-before-break: a Temp binding replaces Entry only after same-session RPC validation', async () => {
  const h = harness();
  await establish(h);
  const temp = h.context('Temp');
  const wrong = h.api.probeVpnExtension(temp, 'session-a', true);
  h.connect(h.remote({ session: 'different' }));
  assert.deepEqual(plain(await wrong), unknown);
  assert.deepEqual(h.disconnects, [{ id: 2, name: 'Temp' }]);
  assert.equal(h.api.vpnExtensionBound(), true);
  const transfer = h.api.probeVpnExtension(temp, 'session-a', true);
  assert.equal(h.disconnects.length, 1);
  const state = {};
  h.connect(h.remote(state));
  assert.deepEqual(plain(await transfer), alive);
  assert.deepEqual(h.disconnects[1], { id: 1, name: 'UI' });
  h.connects[0].callbacks.onDisconnect({});
  assert.equal(h.api.vpnExtensionBound(), true);
  assert.deepEqual(plain(await h.api.probeVpnExtension(temp, '', true)), alive);
  assert.equal(h.connects.length, 3);
  h.connects[2].callbacks.onDisconnect({});
  assert.equal(h.api.vpnExtensionDied('session-a'), false);
  state.dead = true;
  assert.equal(h.api.vpnExtensionDied('different'), false);
  assert.equal(h.api.vpnExtensionDied('session-a'), true);
  h.api.releaseVpnExtension();
  assert.equal(h.api.vpnExtensionDied('session-a'), false);
});

test('bound-only reprobe never connects, transfers or resumes after death during RPC', async () => {
  const h = harness();
  const temp = h.context('Temp');
  const check = expected => h.api.probeVpnExtension(temp, expected, true, true);
  assert.deepEqual(plain(await check('session-a')), unknown);
  assert.equal(h.connects.length, 0);
  const options = {};
  const remote = await establish(h, h.context('Entry'), h.remote(options));
  assert.equal(h.api.boundVpnSession(), 'session-a');
  assert.deepEqual(plain(await check('')), unknown);
  assert.deepEqual(plain(await check('other')), unknown);
  assert.deepEqual(plain(await check('session-a')), alive);
  assert.equal(remote.calls.length, 6);
  assert.equal(h.connects.length, 1);
  assert.equal(h.disconnects.length, 0);
  options.gate = deferred();
  const pending = check('session-a');
  await flush();
  remote.recipient.onRemoteDied();
  assert.equal(h.api.vpnExtensionDied('session-a'), true);
  assert.equal(h.api.boundVpnSession(), '');
  options.gate.resolve();
  assert.deepEqual(plain(await pending), unknown);
  assert.deepEqual(plain(await check('session-a')), unknown);
  assert.equal(h.connects.length, 1);
  h.assertReclaimed();
});

test('death callbacks are scoped to a validated remote and cleared on smart or explicit stop', async () => {
  const h = harness();
  const first = await establish(h);
  const stale = first.recipient;
  h.connects[0].callbacks.onDisconnect({});
  assert.equal(h.api.boundVpnSession(), '');
  assert.equal(h.api.vpnExtensionDied('session-a'), false);
  const options = {};
  const ctx = h.context('Temp');
  const next = await establish(h, ctx, h.remote(options));
  assert.equal(first.recipient, null);
  stale.onRemoteDied();
  assert.equal(h.api.vpnExtensionDied('session-a'), false);
  assert.equal(h.api.boundVpnSession(), 'session-a');
  options.smartStopped = true;
  const old = next.recipient;
  assert.equal((await h.api.probeVpnExtension(ctx, 'session-a')).smartStopped, true);
  assert.equal(next.recipient, null);
  old.onRemoteDied();
  assert.equal(h.api.boundVpnSession(), '');
  assert.equal(h.api.vpnExtensionDied('session-a'), false);
  options.smartStopped = false;
  assert.deepEqual(plain(await h.api.probeVpnExtension(ctx, 'session-a')), alive);
  const stopped = next.recipient;
  h.api.releaseVpnExtension();
  assert.equal(next.recipient, null);
  stopped.onRemoteDied();
  assert.equal(h.api.vpnExtensionDied('session-a'), false);
});

test('explicit stop closes both sides of an unfinished handoff', async () => {
  const h = harness();
  await establish(h);
  const transfer = h.api.probeVpnExtension(h.context('Temp'), 'session-a', true);
  h.api.releaseVpnExtension();
  h.connect(h.remote());
  assert.deepEqual(plain(await transfer), unknown);
  assert.equal(h.disconnects.length, 2);
  assert.equal(h.api.vpnExtensionBound(), false);
});

test('concurrent establishment shares a single connection and keeps per-caller session validation', async () => {
  const h = harness();
  const a = h.api.probeVpnExtension(h.context(), 'session-a');
  const b = h.api.probeVpnExtension(h.context('Temp'), 'old-session');
  const c = h.api.probeVpnExtension(h.context('Temp'), '');
  assert.equal(h.connects.length, 1);
  h.connect(h.remote());
  assert.deepEqual(plain(await a), alive);
  assert.deepEqual(plain(await b), unknown);
  assert.deepEqual(plain(await c), alive);
  assert.equal(h.disconnects.length, 0);
  h.assertReclaimed();
});

test('explicit release while connecting rejects late onConnect and permits a fresh connection', async () => {
  const h = harness();
  const pending = h.api.probeVpnExtension(h.context(), 'session-a');
  h.api.releaseVpnExtension();
  assert.deepEqual(plain(await pending), unknown);
  const remote = h.remote();
  const next = h.api.probeVpnExtension(h.context('Temp'), 'session-a');
  h.connect(remote, 0);
  await flush();
  assert.equal(remote.calls.length, 0, 'released callback cannot send RPC or reclaim ownership');
  h.connect(remote, 1);
  assert.deepEqual(plain(await next), alive);
  h.connects[0].callbacks.onDisconnect({});
  assert.deepEqual(plain(await h.api.probeVpnExtension(h.context(), 'session-a')), alive);
  assert.equal(h.connects.length, 2);
  h.api.releaseVpnExtension();
  assert.deepEqual(h.disconnects, [{ id: 1, name: 'UI' }, { id: 2, name: 'Temp' }]);
});

test('release during in-flight RPC never retains a late success or reclaims in-flight parcels', async () => {
  const h = harness();
  const gate = deferred();
  const result = h.api.probeVpnExtension(h.context(), 'session-a');
  h.connect(h.remote({ gate }));
  await flush();
  assert.equal(h.parcels.length, 6);
  h.api.releaseVpnExtension();
  assert.ok(h.parcels.every(p => !p.reclaimed));
  gate.resolve();
  assert.deepEqual(plain(await result), unknown);
  h.assertReclaimed();
  await establish(h);
  assert.equal(h.connects.length, 2);
});

test('synchronous onConnect before connectionId return retains and later releases correct ID', async () => {
  const h = harness();
  const remote = h.remote();
  const ctx = h.context('UI', { connect: call => call.callbacks.onConnect({}, remote) });
  assert.deepEqual(plain(await h.api.probeVpnExtension(ctx, 'session-a')), alive);
  assert.equal(h.disconnects.length, 0);
  h.api.releaseVpnExtension();
  assert.deepEqual(h.disconnects, [{ id: 1, name: 'UI' }]);
});

test('synchronous release inside connect cannot be undone by a subsequent onConnect', async () => {
  const h = harness();
  const remote = h.remote();
  const ctx = h.context('UI', { connect: call => {
    h.api.releaseVpnExtension();
    call.callbacks.onConnect({}, remote);
  } });
  assert.deepEqual(plain(await h.api.probeVpnExtension(ctx, 'session-a')), unknown);
  assert.equal(remote.calls.length, 0);
  assert.deepEqual(h.disconnects, [{ id: 1, name: 'UI' }]);
  await establish(h);
});

for (const callback of ['onFailed', 'onDisconnect']) {
  test(`${callback} before connectionId return clears state and allows reconnection`, async () => {
    const h = harness();
    const ctx = h.context('UI', { connect: call => call.callbacks[callback](1) });
    assert.deepEqual(plain(await h.api.probeVpnExtension(ctx, 'session-a')), unknown);
    if (callback === 'onFailed') assert.deepEqual(h.disconnects, [{ id: 1, name: 'UI' }]);
    await establish(h);
    assert.equal(h.connects.length, 2);
  });
  test(`${callback} after success invalidates cached remote without disturbing the next binding`, async () => {
    const h = harness();
    await establish(h);
    h.connects[0].callbacks[callback](1);
    await establish(h, h.context('Temp'));
    h.connects[0].callbacks[callback](1);
    assert.deepEqual(plain(await h.api.probeVpnExtension(h.context(), 'session-a')), alive);
    assert.equal(h.connects.length, 2);
  });
}

for (const afterConnect of [false, true]) {
  test(`connect sync throw ${afterConnect ? 'after' : 'before'} onConnect returns unknown and allows retry`, async () => {
    const h = harness();
    const remote = h.remote();
    const ctx = h.context('UI', { connect: call => {
      if (afterConnect) call.callbacks.onConnect({}, remote);
      throw new Error('connect threw');
    } });
    assert.deepEqual(plain(await h.api.probeVpnExtension(ctx, 'session-a')), unknown);
    assert.equal(remote.calls.length, 0);
    await establish(h);
  });
}

for (const mode of ['throw', 'reject']) {
  test(`disconnect ${mode} stays contained and clears binding for retry`, async () => {
    const h = harness();
    const ctx = h.context('UI', { disconnect() {
      if (mode === 'throw') throw new Error('sync disconnect failed');
      return Promise.reject(new Error('async disconnect failed'));
    } });
    await establish(h, ctx);
    assert.doesNotThrow(() => h.api.releaseVpnExtension());
    await flush();
    await establish(h);
    assert.equal(h.connects.length, 2);
  });
}

test('connection timeout clears pending binding, rejects late callbacks, and allows retry', async () => {
  const h = harness();
  const a = h.api.probeVpnExtension(h.context(), 'session-a');
  const b = h.api.probeVpnExtension(h.context('Temp'), 'session-a');
  await h.advance(1199);
  assert.equal(h.disconnects.length, 0);
  await h.advance(1);
  assert.deepEqual(plain(await a), unknown);
  assert.deepEqual(plain(await b), unknown);
  assert.deepEqual(h.disconnects, [{ id: 1, name: 'UI' }]);
  const remote = h.remote();
  h.connect(remote, 0);
  await flush();
  assert.equal(remote.calls.length, 0);
  await establish(h);
});

test('RPC timeout includes connection time and preserves parcels until the real RPC settles', async () => {
  const h = harness();
  const gate = deferred();
  const result = h.api.probeVpnExtension(h.context(), 'session-a');
  await h.advance(900);
  h.connect(h.remote({ gate }));
  await flush();
  await h.advance(299);
  assert.equal(h.disconnects.length, 0);
  await h.advance(1);
  assert.deepEqual(plain(await result), unknown);
  assert.equal(h.disconnects.length, 1);
  assert.ok(h.parcels.every(p => !p.reclaimed), 'deadline must not reclaim parcels still owned by IPC');
  await establish(h, h.context('Temp'));
  gate.resolve();
  await flush();
  h.assertReclaimed();
  assert.deepEqual(plain(await h.api.probeVpnExtension(h.context(), 'session-a')), alive);
  assert.equal(h.connects.length, 2, 'late timed-out results cannot clear or replace new binding');
});

for (const options of [{ throwSync: true }, { reject: true }, { errCode: 7 }, { mixed: true }, { session: '' }]) {
  test(`RPC failure ${JSON.stringify(options)} returns unknown, releases connection, and permits retry`, async () => {
    const h = harness();
    const result = h.api.probeVpnExtension(h.context(), '');
    h.connect(h.remote(options));
    assert.deepEqual(plain(await result), unknown);
    assert.equal(h.disconnects.length, 1);
    h.assertReclaimed();
    await establish(h);
  });
}

test('expectedSession mismatch cannot report alive, but does not destroy a validated shared remote', async () => {
  const h = harness();
  const pending = h.api.probeVpnExtension(h.context(), 'wrong-session');
  h.connect(h.remote());
  assert.deepEqual(plain(await pending), unknown);
  assert.deepEqual(plain(await h.api.probeVpnExtension(h.context('Temp'), 'session-a')), alive);
  assert.equal(h.connects.length, 1);
  assert.equal(h.disconnects.length, 0);
});

test('confirmed RPC state still requires runtime and tunnelReady to report tunnelAlive', async () => {
  for (const options of [{ runTime: 0 }, { ready: false }, { runTime: 0, ready: false, smartStopped: true }]) {
    const h = harness();
    const result = h.api.probeVpnExtension(h.context(), '');
    h.connect(h.remote(options));
    const value = await result;
    assert.equal(value.known, true);
    assert.equal(value.tunnelAlive, false);
    assert.equal(value.smartStopped, options.smartStopped || false);
    assert.equal(h.disconnects.length, 0, 'a confirmed extension remains bound even while tunnel is stopped');
  }
});

(async () => {
  for (const { name, run } of tests) {
    let timer;
    try {
      await Promise.race([
        run(),
        new Promise((_, reject) => { timer = setTimeout(() => reject(new Error(`test hung: ${name}`)), 3000); }),
      ]);
      console.log(`PASS ${name}`);
    } finally {
      clearTimeout(timer);
    }
  }
  console.log(`${tests.length} VPN IPC production-code checks passed (no build, no device claim).`);
})().catch(err => { console.error(err); process.exitCode = 1; });
