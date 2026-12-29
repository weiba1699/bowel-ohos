// Exercise lifecycle breadcrumbs without altering the Flutter host's behavior.
const assert = require('node:assert/strict');
const fs = require('node:fs');
const path = require('node:path');
const vm = require('node:vm');
const ts = require(process.argv[2]);
const events = [];
let failDestroy = false;
class FlutterAbility {
  onCreate() { events.push('host:create'); }
  onNewWant() { events.push('host:want'); }
  onForeground() { events.push('host:foreground'); }
  onBackground() { events.push('host:background'); }
  onMemoryLevel(level) {
    events.push('host:level');
    if (level === 2) events.push('vm:trim', 'ui:trim');
  }
  getFlutterEngine() {
    return {
      getDartExecutor: () => ({ notifyLowMemoryWarning: () => events.push('vm:trim') }),
      getSystemChannel: () => ({ sendMemoryPressureWarning: () => events.push('ui:trim') }),
    };
  }
  onWindowStageCreate() { events.push('host:windowCreate'); }
  onWindowStageDestroy() { events.push('host:windowDestroy'); }
  onDestroy() { events.push('host:destroy'); if (failDestroy) throw new Error('host teardown failed'); }
}
class DiagLog {
  setContext() {}
  recordLaunch() { events.push('launch'); }
  append(text) { events.push(text); }
}
const moduleObject = { exports: {} };
const source = fs.readFileSync(path.join(__dirname, '../ohos/entry/src/main/ets/entryability/EntryAbility.ets'), 'utf8');
const code = ts.transpileModule(source, {
  compilerOptions: { target: ts.ScriptTarget.ES2020, module: ts.ModuleKind.CommonJS }, fileName: 'EntryAbility.ts',
}).outputText;
vm.runInNewContext(code, {
  exports: moduleObject.exports, module: moduleObject,
  require(name) {
    if (name === '@ohos/flutter_ohos') return { FlutterAbility };
    if (name === '@kit.AbilityKit') return { AbilityConstant: { MemoryLevel: {
      MEMORY_LEVEL_LOW: 1, MEMORY_LEVEL_BACKGROUND_LOW: 5, MEMORY_LEVEL_BACKGROUND_CRITICAL: 6,
    } } };
    if (name === '../plugins/DiagLog') return { __esModule: true, default: DiagLog };
    if (name === 'libentry.so') return { __esModule: true, default: { detachBridge() { events.push('native:detach'); } } };
    if (name === '@kit.PerformanceAnalysisKit') return { hilog: { warn() {} } };
    return {};
  },
});
const ability = new moduleObject.exports.default();
ability.context = {};
ability.onCreate({}, {});
assert.deepEqual(events, ['launch', 'EntryAbility onCreate: begin', 'host:create', 'EntryAbility onCreate: end']);
console.log('PASS: launch capture precedes Flutter creation and brackets it once');
for (const [method, host] of [
  ['onNewWant', 'want'], ['onForeground', 'foreground'], ['onBackground', 'background'],
  ['onWindowStageCreate', 'windowCreate'], ['onWindowStageDestroy', 'windowDestroy'],
]) {
  events.length = 0;
  ability[method]({}, {});
  const trim = method === 'onBackground' ? ['vm:trim'] : [];
  assert.deepEqual(events, [`EntryAbility ${method}: begin`, `host:${host}`, ...trim, `EntryAbility ${method}: end`]);
}
console.log('PASS: foreground, background, window and warm-start records preserve host calls');
let pendingTrim;
ability.plugin = {
  prepareUiRemoval() { return false; },
  deferTrimUntilEstablished(trim) { pendingTrim = trim; return true; },
};
events.length = 0;
ability.onBackground();
assert.ok(events.includes('host:background'));
assert.ok(!events.includes('vm:trim'));
ability.onForeground();
pendingTrim();
assert.ok(!events.includes('vm:trim'));
ability.onBackground();
pendingTrim();
assert.equal(events.filter(e => e === 'vm:trim').length, 1);
console.log('PASS: establish defers optional VM trim, preserves host lifecycle and drops stale foreground trim');
for (const level of [0, 1, 2, 3, 4, 5, 6]) {
  events.length = 0;
  ability.onMemoryLevel(level);
  assert.deepEqual(events, [1, 2, 5, 6].includes(level) ? ['host:level', 'vm:trim', 'ui:trim'] : ['host:level']);
}
console.log('PASS: low and critical foreground/background levels trim once without duplicating host warnings');
ability.onBackground();
assert.ok(pendingTrim);
events.length = 0;
ability.onDestroy();
pendingTrim();
assert.ok(!events.includes('vm:trim'), 'destroy must discard pending trim');
assert.deepEqual(events, ['EntryAbility onDestroy: begin', 'EntryAbility detachBridge: begin', 'native:detach',
  'EntryAbility detachBridge: end', 'EntryAbility Flutter destroy: begin', 'host:destroy', 'EntryAbility onDestroy: end']);
console.log('PASS: native detach and Flutter teardown have distinct start and completion records');
events.length = 0;
ability.plugin = { prepareUiRemoval() { events.push('handoff'); return true; } };
ability.onDestroy();
assert.deepEqual(events, ['EntryAbility onDestroy: begin', 'handoff',
  'EntryAbility onDestroy keepAliveOnRemove=true, tunnel & task left running',
  'EntryAbility Flutter destroy: begin', 'host:destroy', 'EntryAbility onDestroy: end']);
console.log('PASS: connected removal hands off before destroying Flutter and preserves the bridge');
events.length = 0;
failDestroy = true;
assert.throws(() => ability.onDestroy(), /host teardown failed/);
assert.equal(events.at(-1), 'host:destroy');
assert.equal(events.includes('EntryAbility onDestroy: end'), false);
console.log('PASS: a failed teardown leaves no misleading completion record');
