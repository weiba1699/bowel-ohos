// Transpile and execute the production ArkTS collector against SDK-shaped mocks.
// Usage: node scripts/check_system_faults.cjs <path-to-typescript-module>
const assert = require('node:assert/strict');
const fs = require('node:fs');
const path = require('node:path');
const vm = require('node:vm');
const { TextEncoder, TextDecoder } = require('node:util');
const ts = require(process.argv[2]);
const source = fs.readFileSync(path.join(__dirname, '../ohos/entry/src/main/ets/plugins/SystemFaultLog.ets'), 'utf8');
const compiled = ts.transpileModule(source, {
  compilerOptions: { target: ts.ScriptTarget.ES2020, module: ts.ModuleKind.CommonJS },
  fileName: 'SystemFaultLog.ts', reportDiagnostics: true,
});
assert.equal((compiled.diagnostics || []).filter(d => d.category === ts.DiagnosticCategory.Error).length, 0);
const ROOT = '/data/storage/el2/log/hiappevent/';
const DIR = '/data/storage/el2/base/haps/entry/files';
const STORE = `${DIR}/system-faults-v1.json`;
const context = { filesDir: DIR, abilityInfo: { name: 'EntryAbility', process: 'io.example.bowel' } };
const missing = () => Object.assign(new Error('No such file'), { code: 13900002 });

function harness(files = new Map(), history = []) {
  let nextFd = 0;
  const handles = new Map();
  const calls = [];
  const watchers = [];
  const links = new Set();
  const options = { registrationFailure: false, nullHolder: false, drainFailure: false,
    readFailure: false, writeFailure: false, renameFailure: false, shortWrite: false, tagFailure: false,
    holdReads: null, repeatPackage: null, callbackDuringRegistration: false,
    faultLogs: [], faultLoggerFailure: false };
  let packages = history.map(info => ({ appEventInfos: [info] }));
  const stat = (name, directory = false) => ({
    size: directory ? 0 : files.get(name).length,
    isFile: () => !directory && !links.has(name),
    isDirectory: () => directory,
    isSymbolicLink: () => links.has(name),
  });
  const io = {
    OpenMode: { READ_ONLY: 0, WRITE_ONLY: 1, CREATE: 2, TRUNC: 4, NOFOLLOW: 8 },
    async lstat(name) {
      calls.push(['lstat', name]);
      if (files.has(name)) return stat(name);
      if (name.startsWith(ROOT) && [...files.keys()].some(p => p.startsWith(`${name}/`))) return stat(name, true);
      throw missing();
    },
    async open(name, mode) {
      calls.push(['open', name, mode]);
      assert.ok((mode & 8) !== 0, 'all collector opens must refuse symlinks');
      if (links.has(name)) throw Object.assign(new Error('Symlink rejected'), { code: 13900033 });
      if (!files.has(name)) {
        if (!(mode & 2)) throw missing();
        files.set(name, Buffer.alloc(0));
      }
      if (mode & 4) files.set(name, Buffer.alloc(0));
      const file = { fd: ++nextFd };
      handles.set(file.fd, { name, offset: 0 });
      return file;
    },
    async close(file) { handles.delete(typeof file === 'number' ? file : file.fd); },
    async stat(fd) { return stat(handles.get(fd).name); },
    async read(fd, buffer) {
      const handle = handles.get(fd);
      calls.push(['read', handle.name, buffer.byteLength]);
      if (options.holdReads) await options.holdReads;
      if (options.readFailure && handle.name.startsWith(ROOT)) throw new Error('Read denied');
      const bytes = files.get(handle.name);
      const count = Math.min(buffer.byteLength, bytes.length - handle.offset, 17011);
      new Uint8Array(buffer).set(bytes.subarray(handle.offset, handle.offset + count));
      handle.offset += count;
      return count;
    },
    async write(fd, buffer) {
      if (options.writeFailure) throw new Error('Store write failed');
      const handle = handles.get(fd);
      const incoming = Buffer.from(buffer);
      const count = options.shortWrite ? Math.min(7919, incoming.length) : incoming.length;
      const old = files.get(handle.name);
      const bytes = Buffer.alloc(Math.max(old.length, handle.offset + count));
      old.copy(bytes);
      incoming.copy(bytes, handle.offset, 0, count);
      files.set(handle.name, bytes);
      handle.offset += count;
      calls.push(['write', handle.name, count]);
      return count;
    },
    async rename(from, to) {
      if (options.renameFailure) throw new Error('Store commit failed');
      assert.equal(from, `${STORE}.tmp`);
      assert.equal(to, STORE);
      files.set(to, files.get(from));
      files.delete(from);
      calls.push(['rename', from, to]);
    },
    async unlink(name) {
      assert.equal(name, `${STORE}.tmp`, 'only our temporary file may be deleted');
      calls.push(['unlink', name]);
      if (!files.delete(name)) throw missing();
    },
  };
  const holder = {
    takeNext() {
      calls.push(['takeNext']);
      if (options.drainFailure) throw new Error('Holder failed');
      return options.repeatPackage || packages.shift() || null;
    },
  };
  const faultLogger = {
    FaultType: { CPP_CRASH: 2, JS_CRASH: 3, APP_FREEZE: 4 },
    async query() {
      if (options.faultLoggerFailure) throw new Error('FaultLogger denied');
      return options.faultLogs;
    },
  };
  const sdk = {
    domain: { OS: 'OS' }, event: { APP_CRASH: 'APP_CRASH', APP_FREEZE: 'APP_FREEZE' },
    async setEventParam(params, domain) {
      if (options.tagFailure) throw new Error('Build tag denied');
      calls.push(['setEventParam', params, domain]);
    },
    addWatcher(watcher) {
      calls.push(['addWatcher']);
      if (options.registrationFailure) throw new Error('Registration denied');
      if (options.nullHolder) return null;
      watchers.push(watcher);
      assert.equal(watcher.name, 'BowelSystemFaultsV1');
      assert.equal(watcher.onReceive, undefined, 'onReceive would bypass historical holder delivery');
      assert.equal(watcher.triggerCondition.row, 1);
      assert.deepEqual(Array.from(watcher.appEventFilters[0].names), ['APP_CRASH', 'APP_FREEZE']);
      if (options.callbackDuringRegistration) watcher.onTrigger(1, 1, holder);
      return holder;
    },
    clearData() { assert.fail('must never clear global hiAppEvent data'); },
  };
  const moduleObject = { exports: {} };
  vm.runInNewContext(compiled.outputText, {
    exports: moduleObject.exports, module: moduleObject,
    require(name) {
      if (name === '@ohos.hiviewdfx.hiAppEvent') return { __esModule: true, default: sdk };
      if (name === '@ohos.faultLogger') return { __esModule: true, default: faultLogger };
      if (name === '@ohos.file.fs') return { __esModule: true, default: io };
      if (name === '@ohos.util') return { __esModule: true, default: {
        TextEncoder: class { encodeInto(text) { return new TextEncoder().encode(text); } },
        TextDecoder: { create(encoding, opts) {
          const decoder = new TextDecoder(encoding, opts);
          return { decodeToString(bytes, options) { return decoder.decode(bytes, options); } };
        } },
      } };
      if (name === '@ohos.app.ability.common') return {};
      throw new Error(`Unexpected import ${name}`);
    },
    setTimeout() { assert.fail('collector must not poll with timers'); },
    setInterval() { assert.fail('collector must not poll with timers'); },
  });
  return {
    collector: moduleObject.exports.default, files, options, sdk, calls, watchers, links,
    push(...events) { packages.push({ appEventInfos: events }); },
    trigger() {
      assert.doesNotThrow(() => watchers.at(-1).onTrigger(1, 1, holder));
    },
    async report() { return JSON.parse(await moduleObject.exports.default.report()); },
  };
}

function event(id, paths = [], more = {}) {
  return { domain: 'OS', name: 'APP_CRASH', eventType: 1, params: {
    time: Date.now() - 10000 + id, pid: 100 + id, uuid: 'same-fault-characteristic',
    external_log: paths, exception: { name: 'SIGSEGV', signal: { address: '0x1234' },
      frames: [{ pc: '000001', symbol: 'OriginalStack::frame()' }] }, ...more,
  } };
}
let passed = 0;
async function test(name, action) {
  await action();
  passed++;
  console.log(`PASS: ${name}`);
}

(async () => {
  await test('unstarted collection is unavailable; main Entry/Temp share one nonblocking watcher', async () => {
    const h = harness();
    assert.equal((await h.report()).state, 'unavailable');
    h.collector.start(context);
    assert.deepEqual(h.calls.map(c => c[0]), ['addWatcher'], 'start must perform no file I/O');
    h.collector.start({ ...context, abilityInfo: { ...context.abilityInfo, name: 'TempAbility' } });
    assert.equal(h.watchers.length, 1);
    const report = await h.report();
    assert.equal(report.state, 'watching');
    assert.deepEqual(report.events, []);
    assert.equal(report.error, '');
    const vpn = harness();
    vpn.collector.start({ ...context, abilityInfo: { process: 'io.example.bowel:vpn' } });
    assert.equal(vpn.watchers.length, 0);
    assert.equal((await vpn.report()).state, 'unavailable');
  });

  await test('build tag attaches to future OS faults without relabeling retained history', async () => {
    const h = harness(new Map(), [event(500, [], { custom: { bowel_build_id: 'previous-build' } })]);
    const tagged = { ...context, resourceManager: { async getRawFileContent(name) {
      assert.equal(name, 'diagnostic-build.json');
      return new TextEncoder().encode(JSON.stringify({ buildId: 'fix14-synthetic-build' }));
    } } };
    h.collector.start(tagged);
    h.collector.start(tagged);
    const report = await h.report();
    const tags = h.calls.filter(c => c[0] === 'setEventParam');
    assert.equal(tags.length, 1);
    assert.equal(tags[0][1].bowel_build_id, 'fix14-synthetic-build');
    assert.equal(tags[0][2], 'OS');
    assert.equal(report.events[0].params.custom.bowel_build_id, 'previous-build');
    assert.equal(report.limits.buildTagError, '');
    const failure = harness();
    failure.options.tagFailure = true;
    failure.collector.start(tagged);
    const failed = await failure.report();
    assert.equal(failed.state, 'watching');
    assert.ok(failed.limits.buildTagError.includes('Build tag denied'));
  });

  await test('event metadata and pending paths are committed before reading a fault file', async () => {
    const file = `${ROOT}metadata-first.txt`;
    const h = harness(new Map([[file, Buffer.from('complete stack')]]), [event(501, [file])]);
    h.collector.start(context);
    await h.report();
    const committed = h.calls.findIndex(c => c[0] === 'rename');
    const opened = h.calls.findIndex(c => c[0] === 'open' && c[1] === file);
    assert.ok(committed >= 0 && committed < opened);
    assert.equal(JSON.parse(h.files.get(STORE)).events[0].logs[0].text, 'complete stack');
  });

  await test('historical holder delivery retains original multiline stack and complete OS fields', async () => {
    const file = `${ROOT}cppcrash-1.txt`;
    const text = '\ufeffFault thread: main\r\n' + '多语言 full frame OriginalStack::frame()\r\n'.repeat(5000) + '\nLAST FRAME\n';
    const original = event(1, [file], { custom_unknown: { nested: ['kept', true, 42] } });
    const h = harness(new Map([[file, Buffer.from(text)]]), [original]);
    h.options.shortWrite = true;
    h.options.callbackDuringRegistration = true;
    h.collector.start(context);
    const report = await h.report();
    assert.equal(report.events.length, 1);
    const row = report.events[0];
    assert.equal(row.event, 'APP_CRASH');
    assert.equal(row.name, original.name);
    assert.equal(row.domain, original.domain);
    assert.equal(row.eventType, original.eventType);
    assert.deepEqual(row.params, original.params);
    assert.equal(row.paramsTruncated, false);
    assert.equal(row.logs[0].status, 'collected');
    assert.equal(row.logs[0].text, text);
    assert.equal(row.logs[0].bytes, Buffer.byteLength(text));
    assert.ok(Buffer.byteLength(text) > 24000);
    assert.ok(h.files.get(STORE).length <= 4 * 1024 * 1024);
    assert.ok(h.calls.filter(c => c[0] === 'read').every(c => c[2] <= 64 * 1024));
    assert.equal(row.logs[0].truncated, false);
    assert.equal(h.files.get(file).toString(), text);
    assert.deepEqual(JSON.parse(h.files.get(STORE)).events, report.events);
  });

  await test('restart and reordered params deduplicate; uuid alone does not merge distinct incidents', async () => {
    const original = event(2);
    const h = harness(new Map(), [original]);
    h.collector.start(context);
    const before = await h.report();
    const reordered = { ...original, params: Object.fromEntries(Object.entries(original.params).reverse()) };
    const restarted = harness(h.files, [reordered]);
    restarted.collector.start(context);
    let report = await restarted.report();
    assert.equal(report.events.length, 1);
    assert.equal(report.events[0].id, before.events[0].id);
    restarted.push(event(3));
    restarted.trigger();
    report = await restarted.report();
    assert.equal(report.events.length, 2);
    assert.notEqual(report.events[0].id, report.events[1].id);
    assert.equal(report.events[0].params.uuid, report.events[1].params.uuid);
  });

  await test('missing external log is retained and retried on the next trigger, not on export', async () => {
    const file = `${ROOT}appfreeze-late.txt`;
    const info = { ...event(4, [file]), name: 'APP_FREEZE' };
    const h = harness(new Map(), [info]);
    h.collector.start(context);
    let report = await h.report();
    assert.equal(report.events[0].event, 'APP_FREEZE');
    assert.equal(report.events[0].logs[0].status, 'missing');
    h.files.set(file, Buffer.from('full appfreeze\nthreads\nevent_handler\npeer_binder\n'));
    h.trigger();
    report = await h.report();
    assert.equal(report.events[0].logs[0].status, 'collected');
    assert.ok(report.events[0].logs[0].text.includes('peer_binder'));
    assert.equal(report.events.length, 1);
    const over = harness(new Map(), [event(5, [], { log_over_limit: true })]);
    over.collector.start(context);
    const overReport = await over.report();
    assert.equal(overReport.events[0].params.log_over_limit, true);
    assert.deepEqual(overReport.events[0].logs, []);
  });

  await test('rejects URLs, traversal, arbitrary absolute paths, encoding tricks and symbolic links', async () => {
    const paths = ['https://example.invalid/fault', '/etc/passwd', '/data/storage/el2/base/files/private.txt',
      `${ROOT}../secret`, `${ROOT}a/../../secret`, `${ROOT}%2e%2e/secret`, `${ROOT}bad\\file`, `${ROOT}a//b`,
      `${ROOT}linked.txt`, `${ROOT}dir/file.txt`];
    const h = harness();
    h.files.set(paths[8], Buffer.from('not allowed'));
    h.links.add(paths[8]);
    h.files.set(`${ROOT}dir`, Buffer.from('symlink directory'));
    h.links.add(`${ROOT}dir`);
    h.files.set(paths[9], Buffer.from('not allowed'));
    h.collector.start(context);
    h.push(event(6, paths.slice(0, 8)), event(7, paths.slice(8)));
    h.trigger();
    const report = await h.report();
    const logs = report.events.flatMap(e => e.logs);
    assert.equal(logs.length, paths.length);
    assert.ok(logs.every(log => log.status === 'error' && log.text === ''));
    const opened = h.calls.filter(c => c[0] === 'open' && !c[1].startsWith(DIR)).map(c => c[1]);
    assert.deepEqual(opened, [`${ROOT}linked.txt`]);
    assert.ok(!opened.includes(paths[9]), 'symlink parent must be rejected before opening a file');
  });

  await test('single log cap, total JSON cap, six-event eviction and bounded metadata are explicit', async () => {
    const h = harness();
    for (let index = 0; index < 7; index++) {
      const file = `${ROOT}large-${index}.txt`;
      h.files.set(file, Buffer.from('x'.repeat(1024 * 1024 + 50)));
      h.push(event(10 + index, [file]));
    }
    h.collector.start(context);
    let report = await h.report();
    assert.equal(report.events.length, 6);
    assert.equal(report.limits.evictedEvents, 1);
    assert.equal(report.limits.maxLogBytes, 1024 * 1024);
    assert.ok(report.events.every(e => e.logs[0].bytes <= report.limits.maxLogBytes));
    assert.ok(report.events.every(e => e.logs[0].truncated && e.logs[0].status === 'truncated'));
    assert.ok(report.events.some(e => e.logs[0].error.includes('total local store')));
    assert.ok(report.limits.storedBytes <= report.limits.maxStoreBytes);
    assert.equal(h.files.get(STORE).length, report.limits.storedBytes);
    const file = `${ROOT}metadata.txt`;
    const paths = Array.from({ length: 20 }, (_, i) => `${ROOT}absent-${i}.txt`);
    h.push(event(20, paths, { arbitrary: 'z'.repeat(300000), threads: Array.from({ length: 3000 }, (_, i) => ({ tid: i })) }));
    h.trigger();
    report = await h.report();
    const bounded = report.events.at(-1);
    assert.equal(bounded.paramsTruncated, true);
    assert.ok(Buffer.byteLength(JSON.stringify(bounded.params)) <= report.limits.maxMetadataBytes);
    assert.equal(bounded.logs.length, 8);
    assert.equal(bounded.logsOmitted, 12);
    assert.equal(report.limits.omittedLogs, 12);
    assert.ok(report.limits.metadataTruncatedEvents >= 1);
    assert.ok(h.files.get(STORE).length <= report.limits.maxStoreBytes);
  });

  await test('clear commits local removal and small tombstones; restart cannot replay cleared history', async () => {
    const file = `${ROOT}clear.txt`;
    const original = event(30, [file], { private_data: 'test-only example.invalid 192.0.2.1' });
    const noTime = event(31);
    delete noTime.params.time;
    const h = harness(new Map([[file, Buffer.from('private stack example.invalid\n')]]), [original, noTime]);
    h.collector.start(context);
    assert.equal((await h.report()).events.length, 2);
    await h.collector.clear();
    const saved = JSON.parse(h.files.get(STORE));
    assert.deepEqual(saved.events, []);
    assert.ok(saved.seen.length <= 128);
    assert.ok(saved.clearedThrough > 0);
    assert.ok(!h.files.get(STORE).toString().includes('private_data'));
    assert.ok(!h.files.get(STORE).toString().includes('example.invalid'));
    assert.equal(h.files.get(file).toString(), 'private stack example.invalid\n');
    const restarted = harness(h.files, [original, noTime, event(32, [], { time: saved.clearedThrough - 1 })]);
    restarted.collector.start(context);
    assert.deepEqual((await restarted.report()).events, []);
    restarted.push(event(33, [], { time: saved.clearedThrough + 1 }));
    restarted.trigger();
    assert.equal((await restarted.report()).events.length, 1);
  });

  await test('failed clear throws, preserves committed data and exposes an error until recovery', async () => {
    const h = harness(new Map(), [event(40)]);
    h.collector.start(context);
    await h.report();
    const before = Buffer.from(h.files.get(STORE));
    h.options.renameFailure = true;
    await assert.rejects(h.collector.clear(), /Store commit failed/);
    assert.deepEqual(h.files.get(STORE), before);
    let report = await h.report();
    assert.equal(report.state, 'error');
    assert.ok(report.error.includes('Store commit failed'));
    assert.equal(report.events.length, 1);
    h.options.renameFailure = false;
    await h.collector.clear();
    report = await h.report();
    assert.equal(report.state, 'watching');
    assert.deepEqual(report.events, []);
  });

  await test('registration/null-holder and storage errors never claim watching; start retries safely', async () => {
    for (const option of ['registrationFailure', 'nullHolder']) {
      const h = harness();
      h.options[option] = true;
      assert.doesNotThrow(() => h.collector.start(context));
      assert.equal((await h.report()).state, 'error');
      h.options[option] = false;
      h.collector.start(context);
      assert.equal((await h.report()).state, 'watching');
      assert.equal(h.watchers.length, 1);
    }
    const corrupt = harness(new Map([[STORE, Buffer.from('{broken')]]));
    corrupt.collector.start(context);
    assert.equal((await corrupt.report()).state, 'error');
    corrupt.files.delete(STORE);
    corrupt.collector.start(context);
    assert.equal((await corrupt.report()).state, 'watching');
    assert.equal(corrupt.watchers.length, 1);
    const unsupported = harness();
    unsupported.sdk.addWatcher = undefined;
    unsupported.collector.start(context);
    assert.equal((await unsupported.report()).state, 'unavailable');
  });

  await test('callback failures stay contained and unreadable source logs remain explicit errors', async () => {
    const h = harness();
    h.collector.start(context);
    await h.report();
    h.options.drainFailure = true;
    h.trigger();
    let report = await h.report();
    assert.equal(report.state, 'error');
    assert.ok(report.error.includes('Holder failed'));
    h.options.drainFailure = false;
    h.collector.start(context);
    assert.equal((await h.report()).state, 'watching');
    const file = `${ROOT}denied.txt`;
    h.files.set(file, Buffer.from('unreadable stack'));
    h.options.readFailure = true;
    h.push(event(50, [file]));
    h.trigger();
    report = await h.report();
    assert.equal(report.events[0].logs[0].status, 'error');
    assert.ok(report.events[0].logs[0].error.includes('Read denied'));
    h.push({ ...event(51), params: null });
    h.trigger();
    await h.report();
    h.trigger();
    assert.equal((await h.report()).state, 'watching', 'a later trigger may recover holder operation');
  });

  await test('holder draining and IDs are bounded even under repeated delivery', async () => {
    const h = harness();
    h.options.repeatPackage = { appEventInfos: [event(60)] };
    h.collector.start(context);
    const report = await h.report();
    assert.equal(report.events.length, 1);
    assert.equal(report.limits.drainLimited, true);
    assert.ok(h.calls.filter(c => c[0] === 'takeNext').length <= 128);
    h.options.repeatPackage = null;
    h.push(...Array.from({ length: 140 }, (_, i) => event(1000 + i)));
    h.trigger();
    const bounded = await h.report();
    assert.equal(bounded.events.length, 6);
    assert.equal(JSON.parse(h.files.get(STORE)).seen.length, 128);
  });

  await test('clear and queued callbacks serialize without losing newly delivered incidents', async () => {
    const h = harness(new Map(), [event(70)]);
    h.collector.start(context);
    await h.report();
    const clearing = h.collector.clear();
    h.push(event(71, [], { time: Date.now() + 10000 }));
    h.trigger();
    await clearing;
    const report = await h.report();
    assert.equal(report.events.length, 1);
    assert.equal(report.events[0].params.pid, 171);
    assert.equal(h.files.has(`${STORE}.tmp`), false);
  });

  await test('faultLogger history imports APP_FREEZE full log once and dedupes', async () => {
    const h = harness();
    h.options.faultLogs = [{
      pid: 49660, uid: 20020409, type: 4, timestamp: 1797135485766,
      reason: 'LIFECYCLE_TIMEOUT', module: 'com.oboo.bowel.ohos', summary: 'main thread blocked',
      fullLog: 'Reason: LIFECYCLE_TIMEOUT\nTid: 100 main\n#00 pc 0001 libentry.so\n',
    }];
    h.collector.start(context);
    let report = await h.report();
    const freeze = report.events.find(e => e.params.source === 'faultLogger');
    assert.ok(freeze);
    assert.equal(freeze.params.reason, 'LIFECYCLE_TIMEOUT');
    assert.ok(freeze.logs[0].text.includes('main'));
    h.collector.start(context);
    report = await h.report();
    assert.equal(report.events.filter(e => e.params.source === 'faultLogger').length, 1);
    assert.equal(report.limits.faultLoggerError, '');
    assert.equal(report.limits.faultLoggerImported, 1);
  });

  await test('faultLogger failure is visible without breaking hiAppEvent collection', async () => {
    const h = harness(new Map(), [event(80)]);
    h.options.faultLoggerFailure = true;
    h.collector.start(context);
    const report = await h.report();
    assert.equal(report.events.length, 1);
    assert.ok(report.limits.faultLoggerError.includes('FaultLogger denied'));
  });

  await test('faultLogger import dedupes a hiAppEvent crash whose time was truncated', async () => {
    const file = `${ROOT}same-crash.txt`;
    const h = harness(new Map(), [event(90, [file])]);
    h.files.set(file, Buffer.alloc(1000, 120));
    h.options.faultLogs = [{
      pid: 190, uid: 1, type: 2, timestamp: 1797000000000,
      reason: 'Signal:SIGSEGV', module: 'x', summary: 'same',
      fullLog: 'y'.repeat(1000),
    }];
    h.collector.start(context);
    const report = await h.report();
    assert.equal(report.events.filter(e => e.params.pid === 190).length, 1);
    assert.equal(report.events.filter(e => e.params.source === 'faultLogger').length, 0);
    assert.equal(report.limits.faultLoggerImported, 0);
  });

  await test('faultLogger full text is bounded to 256 KiB per event', async () => {
    const h = harness();
    h.options.faultLogs = [{
      pid: 999, uid: 1, type: 2, timestamp: 1797000000001,
      reason: 'Signal:SIGSEGV', module: 'x', summary: 'large',
      fullLog: 'z'.repeat(300 * 1024),
    }];
    h.collector.start(context);
    const report = await h.report();
    const event = report.events.find(e => e.params.pid === 999);
    assert.ok(event);
    assert.equal(event.logs[0].truncated, true);
    assert.ok(event.logs[0].bytes <= 256 * 1024);
    assert.ok(event.logs[0].sourceBytes >= 300 * 1024);
  });

  console.log(`${passed} system fault collector contract tests passed`);
})().catch(error => { console.error(error); process.exitCode = 1; });
