// Exercise real UIAbility/plugin entry paths with system APIs replaced at the boundary.
const assert = require('node:assert/strict');
const fs = require('node:fs');
const path = require('node:path');
const vm = require('node:vm');
const ts = require(process.argv[2]);
const ets = path.join(__dirname, '../ohos/entry/src/main/ets');
const flush = async () => { for (let i = 0; i < 40; i++) await Promise.resolve(); };
function load(file, imports, extra = {}) {
  const module = { exports: {} };
  const code = ts.transpileModule(fs.readFileSync(path.join(ets, file), 'utf8'), {
    compilerOptions: { target: ts.ScriptTarget.ES2020, module: ts.ModuleKind.CommonJS },
    fileName: file.replace(/\.ets$/, '.ts'),
  }).outputText;
  vm.runInNewContext(code, {
    module, exports: module.exports,
    require(name) {
      if (name in imports) return imports[name];
      if (name.includes('PerformanceAnalysis') || name === '@ohos.hilog') {
        const log = { info() {}, warn() {}, error() {}, debug() {} };
        return { hilog: log, __esModule: true, default: log };
      }
      return {};
    },
    ...extra,
  });
  return module.exports.default ?? module.exports;
}
const bundle = 'com.oboo.bowel.ohos';
const healthEvent = 'BOWEL_VPN_PLANE_HEALTH';
const asDefault = value => ({ __esModule: true, default: value });
const cardWant = { parameters: { method: 'call' } };
function cardHarness(ownerIsCard, realHeadless = false, guidePrefs = new Map()) {
  const timers = new Map(); const subscribers = new Map(); const cards = []; const logs = [];
  const previews = []; let previewDispatch = () => {}; let previewError = null;
  let guideFlushes = 0;
  const ownerReleases = []; const listeners = new Set();
  let nextTimer = 0; let globalStops = 0; let terminated = 0;
  let hasTask = true; let connectingReply = null;
  let channel = 'owned'; let now = Date.now(); let lost;
  let probes = 0; let connects = 0; let stops = 0; let channelChecks = 0;
  let sessionId = 'card-session'; const starts = [];
  let pendingSub;
  const clock = {
    Date: { now: () => now },
    setTimeout(callback, ms) { const id = ++nextTimer; timers.set(id, { callback, at: now + ms }); return id; },
    clearTimeout(id) { timers.delete(id); },
    setInterval(callback, ms) {
      const id = ++nextTimer;
      timers.set(id, { callback, at: now + ms, interval: ms });
      return id;
    },
    clearInterval(id) { timers.delete(id); },
  };
  const events = {
    async createSubscriber(options) {
      assert.equal(options.publisherBundleName, bundle);
      if (pendingSub) await pendingSub;
      return options;
    },
    subscribe(sub, callback) { subscribers.set(sub, callback); },
    unsubscribe(sub) { subscribers.delete(sub); },
  };
  function emit(data) {
    for (const [sub, callback] of subscribers) {
      if (sub.events.includes(data.event)) callback(null, data);
    }
  }
  let probe = { known: true, sessionId: 'card-session', tunnelAlive: true, smartStopped: false };
  let outcome = { ok: true, needsUi: false, running: true, error: '' };
  const keep = {
    addListener(callback) { listeners.add(callback); },
    removeListener(callback) { listeners.delete(callback); },
    hasTask() { return hasTask; },
    isPending() { return false; },
    status() { return { mode: 'taskKeeping', state: hasTask ? 'active' : 'off', owner: ownerIsCard ? 'TempAbility' : 'EntryAbility', taskId: hasTask ? 1 : -1, notificationId: hasTask ? 101 : -1, error: '' }; },
    vpnConnected() {}, vpnRecovering() {},
    ownsTask() { return hasTask && ownerIsCard; },
    async start() { hasTask = true; return true; },
    async stopOwner(context) {
      ownerReleases.push(context);
      if (ownerIsCard) {
        hasTask = false;
        for (const listener of listeners) listener();
      }
    },
    async stop() { globalStops++; hasTask = false; for (const listener of listeners) listener(); },
  };
  const system = {
    VPN_BUNDLE: bundle,
    async probeVpnChannel() { channelChecks++; return { state: await channel, netId: 1 }; },
    watchVpnNetLost(cb) { lost = cb; return () => { lost = null; }; },
    vpnWant(parameters) { return { parameters }; },
    async startVpnExtension(want) { starts.push(want.parameters.sessionId); },
    async stopVpnExtension() { stops++; }, async waitVpn() { return true; },
  };
  let deadSession = '';
  const ipc = { async probeVpnExtension() { probes++; return probe; }, releaseVpnExtension() { deadSession = ''; },
    boundVpnSession() { return probe.known && probe.tunnelAlive && !probe.smartStopped ? probe.sessionId : ''; },
    vpnExtensionDied(id) { return id !== '' && id === deadSession; } };
  const watchdog = load('plugins/TempWatchdog.ets', {
    './BowelKeepAlive': asDefault(keep), './VpnIpc': ipc,
    '@ohos.data.preferences': asDefault({ getPreferencesSync(_context, options) {
      assert.equal(options.name, 'bowel');
      return {
        getSync(key, fallback) { return guidePrefs.has(key) ? guidePrefs.get(key) : fallback; },
        putSync(key, value) { guidePrefs.set(key, value); },
        flushSync() { guideFlushes++; },
      };
    } }),
    '@kit.FormKit': { formProvider: {
      openFormManager(want) {
        previews.push(want);
        if (previewError !== null) throw previewError;
        previewDispatch();
      },
    } },
  }, clock);
  const vpnEvents = load('plugins/VpnEvents.ets', {});
  const headless = realHeadless ? load('plugins/VpnHeadless.ets', {
    './VpnSystem': system, './VpnIpc': ipc, './VpnEvents': vpnEvents,
    './AppSplitStore': { AppSplitStore: { async load() { return { mode: 'all', include: [], exclude: [] }; } } },
    '@kit.CoreFileKit': { fileIo: { readTextSync() { return 'mode: rule'; } } },
    '@ohos.commonEventManager': asDefault(events),
  }, clock) : { async ensureConnectedHeadless(_context, request) {
    connects++;
    request.sessionId = sessionId;
    if (connectingReply) return await connectingReply;
    return outcome;
  } };
  const Temp = load('entryability/TempAbility.ets', {
    '@kit.AbilityKit': { UIAbility: class {} },
    '@ohos.commonEventManager': asDefault(events),
    '../plugins/DiagLog': asDefault(class { setContext() {} recordLaunch() {} append(message) { logs.push(message); } vpn(_session, message) { logs.push(message); } }),
    '../plugins/BowelKeepAlive': asDefault(keep),
    '../plugins/BowelPlugin': asDefault(class {
      static async startHeadlessBridge(_context) { return true; }
      static syncHeadlessVpnStatus(_session, _status) { return true; }
    }),
    '../plugins/VpnHeadless': headless,
    '../plugins/VpnSystem': system, '../plugins/VpnIpc': ipc,
    '../plugins/TempWatchdog': { ...asDefault(watchdog), KeepAliveParcel: class {} },
    '../plugins/PlaneReportTimer': load('plugins/PlaneReportTimer.ets', {}, clock),
    '../form/CardState': { publishCard(_context, confirmed, detail = '') { cards.push({ confirmed, detail }); } },
  }, clock);
  const ability = new Temp();
  const context = {
    async terminateSelf() { terminated++; },
    async startAbility() { assert.equal(hasTask, !ownerIsCard, 'card task released before opening the UI'); },
  };
  ability.context = context;
  const callees = new Map();
  ability.callee = {
    on(name, callback) { callees.set(name, callback); },
    off(name) { callees.delete(name); },
    invoke(name, data) { assert.ok(callees.has(name)); return callees.get(name)(data); },
  };
  previewDispatch = () => ability.onCreate({ parameters: { method: 'keepalive' } }, {});
  return {
    ability, keep, timers, ownerReleases, previews,
    get globalStops() { return globalStops; },
    get terminated() { return terminated; },
    get hasTask() { return hasTask; },
    outcome(value) { outcome = value; },
    previewError(value) { previewError = value; },
    pending(promise) { connectingReply = promise; },
    stopped() { keep.stop(); },
    channel(value) { channel = value; },
    probe(value) { probe = value; },
    death(id = sessionId) { deadSession = id; },
    ui(value) { watchdog.setUiAlive(value); },
    get channelChecks() { return channelChecks; },
    get probes() { return probes; },
    get connects() { return connects; },
    get wanted() { return watchdog.isWanted(); },
    get stops() { return stops; },
    get now() { return now; },
    get lastCard() { return cards.at(-1); },
    lost() { lost?.(); },
    session(id) { sessionId = id; },
    deferSubscription(promise) { pendingSub = promise; },
    starts, cards, subscribers, watchdog, logs,
    guidePrefs, get guideFlushes() { return guideFlushes; },
    created(id) { emit({ event: vpnEvents.EVENT_VPN_TUN_CREATED, parameters: { sessionId: id } }); },
    report(state, params = {}, bundleName = bundle) {
      emit({ event: healthEvent, data: state, bundleName, parameters: { sessionId, ts: now, ...params } });
    },
    async advance(ms) {
      const until = now + ms;
      for (;;) {
        const next = [...timers].sort((a, b) => a[1].at - b[1].at)[0];
        if (!next || next[1].at > until) break;
        now = next[1].at;
        if (next[1].interval) next[1].at += next[1].interval;
        else timers.delete(next[0]);
        next[1].callback(); await flush();
      }
      now = until;
      await flush();
    },
  };
}
(async () => {
  let h = cardHarness(true, true);
  h.ui(true);
  const launches = [];
  let callerReleaseCount = 0;
  const uiContext = {
    async startAbilityByCall(want) {
      assert.deepEqual(JSON.parse(JSON.stringify(want)), { bundleName: bundle, abilityName: 'TempAbility' });
      h.ability.onCreate(want, {});
      return {
        async call(method, parcel) {
          assert.equal(method, 'keepalive');
          assert.equal(typeof parcel.marshalling, 'function');
          h.ability.callee.invoke(method, {});
        },
        release() { callerReleaseCount++; },
      };
    },
    async startAbility(want) { launches.push(want); },
  };
  assert.equal(await h.watchdog.arm(uiContext, 'card-session', false), true);
  await flush();
  assert.equal(callerReleaseCount, 1);
  assert.deepEqual(launches, []);
  assert.equal(h.ability.windowStageReady, false);
  assert.equal(h.watchdog.bindingContext(), h.ability.context);
  const identity = { vpnPid: 9059, tunFd: 32 };
  h.report('healthy', identity);
  h.ui(false);
  for (let i = 0; i < 15; i++) { await h.advance(2000); h.report('healthy', identity); }
  h.ui(true);
  const polls = h.logs.filter(line => line.includes('watchdog active'));
  assert.equal(polls.length, 3);
  assert.ok(polls.every(line => line.includes('session=card-session vpnPid=9059 tunFd=32 task=1 notification=101')));
  assert.equal(h.watchdog.healthyTs('card-session'), h.now);
  assert.equal(h.watchdog.healthyTs('old'), 0);
  assert.equal(h.watchdog.boundSession(), 'card-session');
  h.probe({ known: true, sessionId: 'other', tunnelAlive: true, smartStopped: false });
  assert.equal(h.watchdog.boundSession(), '');
  assert.equal(h.channelChecks, 3);
  assert.equal(h.probes + h.starts.length + h.stops + h.globalStops, 0);
  assert.equal(h.hasTask, true);
  assert.equal(await h.watchdog.arm(uiContext, 'card-session', false), true);
  assert.equal(callerReleaseCount, 1, 'reopening reuses the resident shadow without another start');
  assert.deepEqual(launches, []);
  console.log('PASS: WAY background call keeps the windowless Temp session and task through 30s removal');

  h = cardHarness(true);
  h.ui(true);
  const trace = [];
  let ordinaryStarts = 0;
  const previewContext = {
    async startAbilityByCall() { throw { code: 16000050 }; },
    async startAbility() { ordinaryStarts++; },
  };
  assert.equal(await h.watchdog.arm(previewContext, 'card-session', false, message => trace.push(message)), true);
  assert.equal(ordinaryStarts, 0, 'call rejection must not create a foreground mission');
  assert.equal(h.watchdog.bindingContext(), h.ability.context);
  assert.equal(h.previews.length, 1);
  assert.deepEqual(JSON.parse(JSON.stringify(h.previews[0])), {
    bundleName: bundle, abilityName: 'BowelFormAbility', parameters: {
      'ohos.extra.param.key.form_dimension': 1,
      'ohos.extra.param.key.form_name': '',
      'ohos.extra.param.key.module_name': 'entry',
    },
  });
  assert.ok(trace.includes('TempAbility call failed code=16000050'));
  assert.ok(trace.includes('TempAbility call fallback opened BowelCard preview'));
  assert.equal(await h.watchdog.arm(uiContext, 'card-session', false), true);
  assert.equal(h.previews.length, 1, 'a successful preview takeover is reused');
  console.log('PASS: rejected shadow call opens one BowelCard preview and verifies Temp ownership');

  h = cardHarness(true); h.ui(true);
  const startingContext = {
    async startAbilityByCall() { throw { code: 16000050 }; },
    async startAbility() { assert.fail('starting failure must not open the foreground manager'); },
  };
  assert.equal(await h.watchdog.arm(startingContext, 'card-session', true), false);
  assert.equal(h.previews.length, 0, 'do not show the manager during VPN startup');
  assert.equal(await h.watchdog.arm(startingContext, 'card-session', false, () => {}, false), false);
  assert.equal(h.previews.length, 0, 'wait until the VPN data plane is ready');
  assert.equal(await h.watchdog.arm(startingContext, 'card-session', false, () => {}, true), true);
  assert.equal(h.previews.length, 1, 'show the transient preview after data plane readiness');
  console.log('PASS: manager preview waits for final data plane readiness');

  h = cardHarness(true); h.ui(true);
  const previewTrace = [];
  h.previewError({ code: 16501000, message: 'manager unavailable' });
  const failedPreviewContext = {
    async startAbilityByCall() { throw { code: 16000050 }; },
    async startAbility() { assert.fail('preview errors must not start a foreground ability'); },
  };
  assert.equal(await h.watchdog.arm(failedPreviewContext, 'first-session', false,
    message => previewTrace.push(message)), false);
  assert.equal(h.previews.length, 1);
  assert.ok(previewTrace.includes('BowelCard preview failed code=16501000 message=manager unavailable'));
  assert.equal(await h.watchdog.arm(failedPreviewContext, 'first-session', false,
    message => previewTrace.push(message)), false);
  assert.equal(h.previews.length, 1, 'do not repeat the manager request within one session');
  assert.equal(await h.watchdog.arm(failedPreviewContext, 'second-session', false,
    message => previewTrace.push(message)), false);
  assert.equal(h.previews.length, 2, 'a new session retries the transient preview');
  console.log('PASS: manager preview is limited to one attempt per session');

  h = cardHarness(true); h.ui(true);
  h.previewError({ code: 16501000, message: 'manager unavailable' });
  assert.equal(await h.watchdog.arm(failedPreviewContext, 'reopened-session', false), false);
  assert.equal(h.previews.length, 1, 'a new process can retry an unaccepted Manager request');
  console.log('PASS: a new process can retry the transient preview');

  h = cardHarness(true);
  let backgroundStarts = 0;
  assert.equal(await h.watchdog.arm({
    async startAbilityByCall() { throw { code: 16000050 }; },
    async startAbility() { backgroundStarts++; },
  }, 'card-session', false), false);
  assert.equal(h.previews.length, 0, 'a background UI cannot open the visible manager');
  assert.equal(backgroundStarts, 0, 'a rejected background call never starts a foreground ability');
  console.log('PASS: rejected background call stays headless without a manager or ordinary start');

  h = cardHarness(true); h.ui(true);
  let delivered = 0;
  let released = false;
  h.keep.status = () => ({ state: 'starting', owner: '' });
  const delayedOwner = h.watchdog.arm({
    async startAbilityByCall() { return {
      async call() { delivered++; h.watchdog.register(h.ability); },
      release() { released = true; },
    }; },
    async startAbility() { assert.fail('shadow takeover must not start a foreground ability'); },
  }, 'card-session', false);
  await flush();
  assert.equal(delivered, 1);
  assert.equal(released, true, 'release caller before waiting for the asynchronous task owner');
  h.keep.status = () => ({ state: 'active', owner: 'TempAbility' });
  await h.advance(50);
  assert.equal(await delayedOwner, true);
  console.log('PASS: shadow caller releases immediately while task ownership is verified separately');

  h = cardHarness(true, true);
  h.ui(true); h.watchdog.markWanted('card-session');
  h.ability.onCreate({ parameters: {} }, {}); await flush();
  h.report('healthy'); h.ui(false); h.channel('absent'); h.death();
  await h.advance(45000);
  assert.equal(h.starts.length + h.probes + h.stops, 0, 'removal itself never causes a restart');
  h.death(''); h.channel('owned'); h.report('healthy');
  await h.advance(10000);
  h.death('old'); h.channel('absent'); h.lost(); await flush();
  assert.equal(h.starts.length, 0);
  h.death(); h.channel('owned'); h.lost(); await flush();
  assert.equal(h.starts.length + h.probes + h.stops, 0);
  h.channel('absent'); h.lost(); h.lost(); await flush();
  assert.equal(h.starts.length, 1);
  h.created(h.starts[0]); await flush();
  h.report('healthy', { sessionId: h.starts[0] }); await h.advance(45000);
  assert.equal(h.stops, 0); assert.equal(h.starts.length, 1);
  console.log('PASS: only a confirmed later death of the current session with no bearer starts once without stopping');

  h = cardHarness(true);
  h.ability.onCreate({ parameters: { method: 'call' } }, {});
  await flush();
  assert.equal(h.hasTask, true);
  assert.equal(h.terminated, 0);
  h.stopped(); await flush();
  assert.equal(h.hasTask, false);
  assert.equal(h.globalStops, 1);
  console.log('PASS: card owner stays resident until the VPN stopped event');

  h = cardHarness(false);
  h.ability.onWindowStageCreate({});
  h.ability.onCreate({ parameters: { method: 'call' } }, {});
  await flush();
  assert.equal(h.terminated, 0);
  assert.equal(h.hasTask, true);
  assert.equal(h.globalStops, 0);
  console.log('PASS: connected card stays resident and reuses the task');

  h = cardHarness(true);
  h.outcome({ ok: false, needsUi: true, running: false, error: 'no config' });
  h.ability.onWindowStageCreate({});
  h.ability.onCreate({ parameters: { method: 'call' } }, {});
  await flush();
  assert.equal(h.terminated, 1);
  assert.equal(h.hasTask, false);
  console.log('PASS: no-config card releases its owner before opening the UI');

  h = cardHarness(true);
  h.ability.onCreate({ parameters: {} }, {});
  const oldExit = [...h.timers.values()][0].callback;
  h.ability.onNewWant({ parameters: { method: 'call' } }, {});
  await flush(); oldExit();
  assert.equal(h.terminated, 0);
  assert.equal(h.hasTask, true);
  console.log('PASS: old exit callback cannot terminate a reused resident card');

  h = cardHarness(true);
  let resolve;
  h.pending(new Promise(done => { resolve = done; }));
  h.ability.onCreate({ parameters: { method: 'call' } }, {});
  await flush();
  assert.equal(h.globalStops, 0);
  resolve({ ok: true, needsUi: false, running: true, error: '' }); await flush();
  assert.equal(h.hasTask, true);
  console.log('PASS: old stopped event during card connection does not release the task');

  h = cardHarness(false, true);
  h.ui(true); h.watchdog.markWanted('card-session');
  h.ability.onCreate({ parameters: {} }, {}); await flush();
  h.report('healthy');
  h.channel('absent'); h.probe({ known: false });
  h.ui(false); await flush();
  assert.equal(h.starts.length, 0, 'UI detach must not start a new VPN on a missing listing');
  assert.equal(h.lastCard.confirmed, true, 'current heartbeat survives a missing listing');
  await h.advance(4001);
  assert.equal(h.lastCard.confirmed, true);
  h.lost(); h.lost(); await flush();
  assert.equal(h.lastCard.confirmed, true, 'an intervening poll must not bypass hysteresis');
  await h.advance(4000);
  assert.equal(h.lastCard.detail, 'degraded');
  await h.advance(37000);
  assert.equal(h.channelChecks, 5, 'handoff, coalesced netLost and three 15s polls in 45001ms');
  assert.equal(h.starts.length, 0); assert.equal(h.stops, 0);
  assert.equal(h.probes, 0, 'a cold RPC bind can itself launch the extension');
  assert.equal(h.hasTask, true); assert.equal(h.wanted, true);
  h.report('healthy'); assert.equal(h.lastCard.confirmed, true);
  console.log('PASS: handoff, netLost, expired reports and 15s polls leave the same session and task in place');

  h.channel('owned');
  h.probe({ known: true, sessionId: 'card-session', tunnelAlive: false, smartStopped: false });
  h.lost(); await flush(); await h.advance(1500);
  h.channel('unknown'); await h.advance(120000);
  assert.equal(h.lastCard.detail, 'degraded');
  assert.equal(h.starts.length, 0); assert.equal(h.stops, 0); assert.equal(h.probes, 0);
  assert.equal(h.hasTask, true); assert.equal(h.wanted, true);
  h.report('healthy'); assert.equal(h.lastCard.confirmed, true);
  console.log('PASS: a stale or uncertain channel cannot trigger card cleanup, retries or extension binding');

  h.channel('absent'); h.ability.onNewWant(cardWant, {}); await flush();
  assert.equal(h.starts.length, 1, 'an explicit card call can still start a VPN');
  h.created(h.starts[0]); await flush();
  h.report('healthy', { sessionId: h.starts[0] });
  assert.equal(h.lastCard.confirmed, true); assert.equal(h.probes, 1);
  console.log('PASS: explicit card call still establishes a new session and binds after TUN_CREATED');

  h = cardHarness(true);
  h.ability.onCreate({ parameters: { method: 'call' } }, {});
  await flush();
  h.ui(true); h.channel('absent');
  await h.ability.tick();
  assert.equal(h.probes, 0);
  assert.equal(h.connects, 1);
  h.channel('foreign'); h.ui(false); await flush();
  await h.ability.tick();
  assert.equal(h.connects, 1);
  assert.equal(h.wanted, false);
  console.log('PASS: background recovery yields to the UI and never steals a foreign VPN');

  h = cardHarness(true);
  h.ability.onCreate({ parameters: { method: 'call' } }, {});
  await flush();
  let finishCheck;
  h.channel(new Promise(resolve => { finishCheck = resolve; }));
  const pendingTick = h.ability.tick();
  await flush();
  const publishedBeforeStop = h.cards.length;
  h.watchdog.stop();
  finishCheck('foreign');
  await pendingTick;
  assert.equal(h.cards.length, publishedBeforeStop, 'a late channel response cannot overwrite the stopped card');
  assert.equal(h.connects, 1);
  assert.equal(h.hasTask, false);
  console.log('PASS: manual stop invalidates a pending watchdog check');

  h = cardHarness(false);
  await h.ability.shutdown();
  assert.equal(h.hasTask, true, 'a retiring TempAbility cannot release a newer Entry owner');
  assert.equal(h.globalStops, 0);
  console.log('PASS: retiring TempAbility releases only its own task');

  h = cardHarness(true);
  h.ability.keeping = true;
  h.ability.stopWatch();
  await flush();
  assert.equal(h.hasTask, false);
  assert.equal(h.terminated, 0, 'windowless shutdown must wait for the window lifecycle');
  h.ability.onNewWant({ parameters: {} }, {});
  await flush();
  assert.equal(h.ability.keeping, false, 'an exiting instance cannot resume keepalive');
  assert.equal(h.hasTask, false);
  h.ability.onWindowStageCreate({});
  await flush();
  assert.equal(h.terminated, 1);
  console.log('PASS: watchdog shutdown releases its task before waiting for the window stage to terminate');

  h = cardHarness(true, true);
  h.ability.onCreate(cardWant, {}); await flush();
  assert.deepEqual(h.lastCard, { confirmed: false, detail: 'verifying' });
  assert.equal(h.subscribers.size, 1);
  await h.ability.tick();
  assert.equal(h.lastCard.confirmed, false);
  const publishedAtTick = h.cards.length;
  await h.ability.tick();
  assert.equal(h.cards.length, publishedAtTick, 'unchanged 15s poll must not republish the card');
  await h.advance(8000); assert.equal(h.lastCard.detail, 'verifying');
  await h.advance(1); assert.equal(h.lastCard.detail, 'degraded');
  await h.ability.tick(); assert.equal(h.lastCard.detail, 'degraded');
  assert.equal(h.hasTask, true); assert.equal(h.stops, 0);
  console.log('PASS: RPC adoption waits for health, degrades on third missed heartbeat and keeps control available');

  for (const params of [{ sessionId: '' }, { sessionId: 'other' }, { ts: NaN }, { ts: '123' },
    { ts: h.now + 1 }, { ts: h.now - 4001 }]) h.report('healthy', params);
  h.report('healthy', {}, 'foreign.bundle'); h.report('other');
  assert.equal(h.lastCard.detail, 'degraded');
  h.report('healthy'); assert.equal(h.lastCard.confirmed, true);
  const first = h.now;
  await h.advance(2000); h.report('healthy');
  await h.advance(2000); h.report('degraded', { ts: first });
  h.report('degraded', { ts: first + 2000 });
  await h.advance(2000); assert.equal(h.lastCard.confirmed, true);
  await h.advance(4000); assert.equal(h.lastCard.confirmed, true);
  await h.advance(1); assert.equal(h.lastCard.detail, 'degraded');
  h.report('healthy', { ts: h.now - 3900 });
  assert.equal(h.lastCard.confirmed, true);
  await h.advance(4100); assert.equal(h.lastCard.confirmed, true);
  await h.advance(1); assert.equal(h.lastCard.detail, 'degraded');
  console.log('PASS: bundle/session/ts filtering, 2s heartbeats and expiry measured from source ts');

  h.report('target_missing');
  assert.deepEqual(h.lastCard, { confirmed: false, detail: 'target_missing' });
  await h.advance(8000); assert.equal(h.lastCard.detail, 'target_missing');
  await h.advance(1); assert.equal(h.lastCard.detail, 'degraded');
  h.report('target_missing');
  await h.advance(1); h.report('healthy');
  assert.equal(h.lastCard.confirmed, true);
  assert.equal(h.hasTask, true); assert.equal(h.stops, 0);
  console.log('PASS: missing target keeps standalone control until fresh evidence or report expiry');

  h = cardHarness(true);
  h.ability.onCreate(cardWant, {}); await flush();
  h.report('healthy');
  let finishL3;
  h.channel(new Promise(done => { finishL3 = done; }));
  const l3Tick = h.ability.tick(); await flush(); await h.advance(1);
  const rebuildTs = h.now;
  h.report('degraded', { rebuilding: true });
  assert.equal(h.watchdog.session(), 'card-session');
  finishL3('foreign'); await l3Tick;
  h.channel('absent');
  h.lost(); await h.advance(2000);
  h.report('degraded', { rebuilding: true, ts: rebuildTs });
  h.ability.onNewWant(cardWant, {}); h.lost();
  await h.advance(9999);
  assert.equal(h.connects, 1); assert.equal(h.terminated, 0);
  assert.equal(h.lastCard.detail, 'degraded');
  assert.equal(h.channelChecks, 1);
  await h.advance(1);
  assert.equal(h.channelChecks, 2); assert.equal(h.watchdog.session(), '');
  assert.equal(h.connects, 1); assert.equal(h.probes, 0); assert.equal(h.lastCard.detail, 'degraded');
  h.report('healthy', { sessionId: 'replacement' }); assert.equal(h.lastCard.confirmed, false);
  h.report('healthy'); assert.equal(h.lastCard.confirmed, true);
  console.log('PASS: L3 guard invalidates pending checks and polls once after 12s without replacing the session');

  h = cardHarness(true);
  h.ability.onCreate(cardWant, {}); await flush();
  h.ui(true); const before = h.cards.length;
  await h.watchdog.arm(h.ability.context, 'ui-session', true);
  h.session('ui-session'); h.channel('absent');
  h.probe({ known: false }); h.ui(false); h.lost();
  await h.advance(6000); assert.equal(h.probes, 0); assert.equal(h.connects, 1);
  assert.equal(h.watchdog.session(), '');
  assert.equal(h.lastCard.detail, 'verifying', 'one missed window must not downgrade startup');
  h.ui(true); await h.watchdog.arm(h.ability.context, 'ui-session', false);
  h.report('degraded', { rebuilding: true });
  assert.equal(h.watchdog.session(), 'ui-session');
  assert.equal(h.cards.length, before + 1, 'only the UI handoff published a card before the third miss');
  h.ui(false); h.lost(); await flush();
  assert.equal(h.probes, 0); assert.equal(h.lastCard.detail, 'degraded');
  h.watchdog.stop(); await flush();
  assert.equal(h.hasTask, false); assert.equal(h.subscribers.size, 0);
  await h.advance(15000); assert.equal(h.connects, 1);
  console.log('PASS: handoff protects a starting tunnel, retains UI L3, and manual stop wins immediately');

  h = cardHarness(true);
  let finishCard;
  h.pending(new Promise(done => { finishCard = done; }));
  h.ability.onCreate({ parameters: {} }, {});
  h.ability.onNewWant(cardWant, {}); h.ability.onWindowStageCreate({});
  await h.advance(5000); assert.equal(h.terminated, 0);
  h.watchdog.stop(); await flush();
  finishCard({ ok: true, needsUi: false, error: '' }); await flush();
  assert.equal(h.hasTask, false); assert.equal(h.wanted, false); assert.equal(h.cards.length, 0);
  assert.equal(h.terminated, 1);
  console.log('PASS: old callee timeout cannot cut short card startup or resurrect a manual stop');

  h = cardHarness(true, true);
  h.channel('absent'); let finishSub;
  h.deferSubscription(new Promise(done => { finishSub = done; }));
  h.ability.onCreate(cardWant, {}); await flush();
  h.watchdog.stop(); finishSub(); await flush();
  assert.equal(h.starts.length, 0); assert.equal(h.subscribers.size, 0);
  assert.equal(h.wanted, false);
  console.log('PASS: closing during subscriber creation prevents a late system start');

  h = cardHarness(true, true);
  h.channel('absent'); h.ability.onCreate(cardWant, {}); await flush();
  assert.equal(h.starts.length, 1);
  h.probe({ known: true, sessionId: h.starts[0], smartStopped: false, tunnelAlive: false });
  h.watchdog.stop(); await flush(); h.created(h.starts[0]); await flush();
  assert.equal(h.stops, 1); assert.equal(h.hasTask, false); assert.equal(h.wanted, false);
  assert.equal(h.subscribers.size, 0); assert.equal(h.cards.length, 0);
  console.log('PASS: explicit stop retracts an in-flight card start with matching RPC ownership');

  h = cardHarness(true, true);
  h.channel('absent'); h.ability.onWindowStageCreate({}); h.ability.onCreate(cardWant, {}); await flush();
  h.probe({ known: false }); h.watchdog.stop(); await flush();
  assert.equal(h.hasTask, false); assert.equal(h.stops, 0); assert.equal(h.terminated, 0);
  h.probe({ known: true, sessionId: h.starts[0], tunnelAlive: true, smartStopped: false });
  h.created(h.starts[0]); await flush();
  assert.equal(h.stops, 1); assert.equal(h.terminated, 1); assert.equal(h.wanted, false);
  assert.equal(h.cards.length, 0); assert.equal(h.subscribers.size, 0);
  console.log('PASS: if RPC is unavailable at stop, a late TUN_CREATED is rechecked and retracted once');

  h = cardHarness(true, true);
  h.channel('absent'); h.ability.onCreate(cardWant, {}); await flush();
  h.ui(true); await h.watchdog.arm(h.ability.context, h.starts[0], false);
  h.probe({ known: true, sessionId: h.starts[0], tunnelAlive: true, smartStopped: false });
  h.watchdog.stop(); h.created(h.starts[0]); await flush();
  assert.equal(h.stops, 0); assert.equal(h.wanted, false); assert.equal(h.subscribers.size, 0);
  console.log('PASS: once UI controls the card session it exclusively owns stop');

  h = cardHarness(true, true);
  h.channel('absent'); h.ability.onCreate(cardWant, {}); await flush();
  assert.equal(h.starts.length, 1); assert.equal(h.cards.length, 0);
  h.created(h.starts[0]); await flush();
  assert.equal(h.lastCard.detail, 'verifying');
  h.report('healthy', { sessionId: 'wrong' }); assert.equal(h.lastCard.confirmed, false);
  h.report('healthy', { sessionId: h.starts[0] }); assert.equal(h.lastCard.confirmed, true);
  await h.advance(1); h.report('degraded', { sessionId: h.starts[0], rebuilding: true });
  await h.advance(1); h.report('healthy', { sessionId: h.starts[0] });
  assert.equal(h.lastCard.confirmed, true); assert.equal(h.watchdog.session(), '');
  const oldSubscriber = [...h.subscribers.values()][0];
  const published = h.cards.length;
  h.ability.onDestroy(); await h.advance(5000);
  oldSubscriber(null, { event: healthEvent, data: 'degraded', parameters: { sessionId: h.starts[0], ts: h.now } });
  assert.equal(h.subscribers.size, 0); assert.equal(h.timers.size, 0); assert.equal(h.cards.length, published);
  console.log('PASS: TUN_CREATED alone verifies, healthy ends L3 early, destroy drops timers and stale callbacks');

  h = cardHarness(true, true);
  h.channel('absent'); h.ability.onCreate(cardWant, {}); await flush();
  h.probe({ known: true, sessionId: 'replacement', tunnelAlive: true, smartStopped: false });
  h.watchdog.stop(); await flush(); h.created(h.starts[0]); await flush();
  assert.equal(h.stops, 0); assert.equal(h.wanted, false); assert.equal(h.subscribers.size, 0);
  console.log('PASS: late cancellation never stops a replacement session');

  let settingsText = '';
  const { readCardData } = load('form/CardState.ets', {
    '@ohos.net.connection': asDefault({ getAllNetsSync: () => [] }),
    '@kit.CoreFileKit': { fileIo: { readTextSync(path) { assert.equal(path, '/test/settings.json'); return settingsText; } } },
  });
  for (const [language, text] of [['zh', '未设置探测地址'], ['en', 'Probe URL not set'],
    ['ja', '確認先が未設定'], ['zh-Hant', '未設定探測位址'], ['', '未设置探测地址']]) {
    settingsText = language ? JSON.stringify({ language }) : '';
    const card = readCardData({ filesDir: '/test' }, false, 'target_missing');
    assert.equal(card.headline, text);
    assert.equal(card.statusText, text);
    assert.equal(card.pill, 'VPN');
  }
  console.log('PASS: missing target card uses app language, including fallback before settings exist');
  const verifyingCard = readCardData({}, false, 'verifying');
  const degradedCard = readCardData({}, false, 'degraded');
  assert.equal(verifyingCard.pill, '验证中'); assert.equal(degradedCard.pill, '恢复中');
  assert.notEqual(verifyingCard.tone, degradedCard.tone);
  for (const card of [verifyingCard, degradedCard]) {
    assert.equal(card.statusText, card.headline);
    assert.doesNotMatch(card.statusText, /已连接|占用|归属/);
  }
  console.log('PASS: old and new card text represent verification and recovery even during a bearer gap');

  const callbacks = []; const releases = []; const vpnEvents = [];
  class DiagLogMock {
    setContext() {}
    append() {}
    vpn(session, message) { vpnEvents.push({ session, message }); }
    readTiny() { return ''; }
    read() { return ''; }
    clear() {}
  }
  class VpnNetMock {
    constructor(_context, _log, _call) {}
    setContext() {}
    async prepare() { return ''; }
    cancelPreparation() {}
    watch() {}
    unwatch() {}
  }
  const Plugin = load('plugins/BowelPlugin.ets', {
    './VpnController': { VpnController: class {
      state = 'starting'; setOnChange() {} onStopped() {} onStartFailed() {} onTunCreated() {}
    }, VpnState: { on: 'on', off: 'off', starting: 'starting', stopping: 'stopping' } },
    './BowelKeepAlive': { __esModule: true, default: {
      async stop() { releases.push(true); },
      async start() { return true; },
      vpnConnected() {}, isPending() { return false; }, hasTask() { return false; },
      status() { return { mode: 'taskKeeping', state: 'off', owner: '', taskId: -1, notificationId: -1, error: '' }; },
    } },
    './TempWatchdog': { __esModule: true, default: {
      async arm() { return true; }, stop() {}, setUiAlive() {},
    } },
    './VpnSystem': { VPN_BUNDLE: 'com.oboo.bowel.ohos' },
    './VpnIpc': {},
    './DiagLog': { __esModule: true, default: DiagLogMock },
    './VpnNet': { __esModule: true, default: VpnNetMock },
    './BowelShellPlugin': { BowelShellPlugin: class {} },
    './VpnEvents': {
      EVENT_VPN_STOPPED: 'stopped', EVENT_VPN_START_FAILED: 'failed', EVENT_VPN_TUN_CREATED: 'created',
    },
    '@ohos.commonEventManager': { __esModule: true, default: {
      async createSubscriber() { return {}; },
      subscribe(_subscriber, callback) { callbacks.push(callback); },
      unsubscribe() {},
    } },
  });
  const plugin = new Plugin(); plugin.attachedToEngine = true;
  plugin.subscribeVpnEvents(); await flush();
  callbacks[0](null, { event: 'stopped' });
  callbacks[0](null, { event: 'failed', data: 'establish failed', parameters: { sessionId: 'first' } });
  callbacks[0](null, { event: 'created', parameters: { sessionId: 'retry' } }); await flush();
  assert.deepEqual(vpnEvents, [
    { session: '', message: 'event: VPN_STOPPED' },
    { session: 'first', message: 'event: VPN_START_FAILED establish failed' },
    { session: 'retry', message: 'event: VPN_TUN_CREATED' },
  ]);
  console.log('PASS: UI receives startup events with the originating extension session');
  assert.equal(releases.length, 0);
  plugin.vpn.state = 'on'; callbacks[0](null, { event: 'stopped' }); await flush();
  assert.equal(releases.length, 0);
  console.log('PASS: UI event forwarding does not bypass the shared task lifecycle subscription');

  const guideReadiness = [];
  const statePlugin = new Plugin();
  statePlugin.vpn.control = 'on'; statePlugin.vpn.session = 'ready-session';
  statePlugin.publishCardStatus = () => {};
  statePlugin.startBgTask = ready => guideReadiness.push(ready);
  statePlugin.onVpnState('verifying', '');
  statePlugin.onVpnState('on', 'core');
  statePlugin.onVpnState('degraded', 'core');
  assert.deepEqual(guideReadiness, [true, true], 'preview is allowed as soon as the bound tunnel is connected and refreshed on health');
  console.log('PASS: UI plugin forwards preview readiness when an existing tunnel moves from verifying to on');
})().catch(error => { console.error(error); process.exitCode = 1; });
