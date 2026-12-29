import common from '@ohos.app.ability.common';
import faultLogger from '@ohos.faultLogger';
import hiAppEvent from '@ohos.hiviewdfx.hiAppEvent';
import fs from '@ohos.file.fs';
import util from '@ohos.util';

const ROOT = '/data/storage/el2/log/hiappevent/';
const STORE_NAME = 'system-faults-v1.json';
const MAX_EVENTS = 6;
const MAX_LOG_BYTES = 1024 * 1024;
const MAX_IMPORTED_LOG_BYTES = 256 * 1024;
const MAX_STORE_BYTES = 4 * 1024 * 1024;
const MAX_METADATA_BYTES = 64 * 1024;
const MAX_LOGS = 8;
const MAX_SEEN = 128;
const MAX_PACKAGES = 64;
const CHUNK_BYTES = 64 * 1024;

interface FaultLog {
  path: string;
  status: string;
  text: string;
  bytes: number;
  truncated: boolean;
  error?: string;
  sourceBytes?: number;
}

interface FaultEvent {
  id: string;
  event: string;
  name: string;
  domain: string;
  eventType: number;
  receivedAt: string;
  params: Object;
  logs: FaultLog[];
  paramsTruncated: boolean;
  logsOmitted: number;
}

interface FaultStore {
  version: number;
  events: FaultEvent[];
  seen: string[];
  clearedThrough: number;
  evictedEvents: number;
  metadataTruncatedEvents: number;
  omittedLogs: number;
}

interface FaultLoggerParams {
  time: number;
  pid: number;
  uid: number;
  reason: string;
  module: string;
  summary: string;
  source: string;
}

interface FaultError {
  code?: number | string;
  message?: string;
}

interface MetadataBudget {
  left: number;
  nodes: number;
  truncated: boolean;
}

interface ReadResult {
  text: string;
  bytes: number;
  sourceBytes: number;
  truncated: boolean;
}

interface FaultLimits {
  maxEvents: number;
  maxLogBytes: number;
  maxStoreBytes: number;
  maxMetadataBytes: number;
  maxLogsPerEvent: number;
  maxSeenIds: number;
  maxPackagesPerDrain: number;
  drainLimited: boolean;
  evictedEvents: number;
  metadataTruncatedEvents: number;
  omittedLogs: number;
  truncatedLogs: number;
  storedBytes: number;
  clearedThrough: number;
  allowedLogRoots: string[];
  sourceFilesDeleted: boolean;
  buildTagError: string;
  faultLoggerError: string;
  faultLoggerImported: number;
}

interface FaultReport {
  state: string;
  error: string;
  limits: FaultLimits;
  events: FaultEvent[];
}

interface DiagnosticBuild {
  buildId: string;
}

/** Main UI process only. EntryAbility and TempAbility share this static collector.
 * onReceive bypasses the holder's retained data; use onTrigger exclusively so
 * startup/report can also consume OS history. No timer, upload or source deletion.
 */
export default class SystemFaultLog {
  private static directory: string = '';
  private static holder: hiAppEvent.AppEventPackageHolder | null = null;
  private static state: string = 'unavailable';
  private static error: string = 'System fault collection has not been started in the main UI process';
  private static loaded: boolean = false;
  private static buildTagStarted: boolean = false;
  private static buildTagError: string = '';
  private static faultLoggerError: string = '';
  private static faultLoggerImported: number = 0;
  private static drainQueued: boolean = false;
  private static drainLimited: boolean = false;
  private static queue: Promise<void> = Promise.resolve();
  private static store: FaultStore = {
    version: 1, events: [], seen: [], clearedThrough: 0,
    evictedEvents: 0, metadataTruncatedEvents: 0, omittedLogs: 0
  };

  static start(context: common.UIAbilityContext): void {
    try {
      // A VPN extension must never create a second application-wide consumer.
      if (context.abilityInfo?.process?.indexOf(':') >= 0) {
        if (!SystemFaultLog.holder) {
          SystemFaultLog.state = 'unavailable';
          SystemFaultLog.error = 'System fault watcher is restricted to the main UI process';
        }
        return;
      }
      const directory = context.filesDir;
      if (!directory || (SystemFaultLog.directory && SystemFaultLog.directory !== directory)) {
        throw new Error('System fault storage context is unavailable or changed');
      }
      SystemFaultLog.directory = directory;
      if (!SystemFaultLog.buildTagStarted) {
        SystemFaultLog.buildTagStarted = true;
        SystemFaultLog.enqueue(async () => {
          try {
            const bytes = await context.resourceManager.getRawFileContent('diagnostic-build.json');
            if (bytes.length > 8192) {
              throw new Error('Diagnostic build metadata exceeded its byte limit');
            }
            const build = JSON.parse(util.TextDecoder.create('utf-8').decodeToString(bytes)) as DiagnosticBuild;
            if (typeof build.buildId !== 'string' || !/^[A-Za-z0-9_.-]{1,128}$/.test(build.buildId)) {
              throw new Error('Diagnostic build ID is invalid');
            }
            await hiAppEvent.setEventParam({ bowel_build_id: build.buildId }, hiAppEvent.domain.OS);
          } catch (err) {
            // Tag future faults at occurrence time; never label old events with the current build.
            SystemFaultLog.buildTagError = SystemFaultLog.describe(err);
          }
        }).catch(() => {});
      }
      if (SystemFaultLog.holder && SystemFaultLog.state === 'watching') {
        return;
      }
      if (!SystemFaultLog.holder) {
        if (typeof hiAppEvent.addWatcher !== 'function') {
          SystemFaultLog.state = 'unavailable';
          SystemFaultLog.error = 'hiAppEvent.addWatcher is unavailable';
          return;
        }
        const watcher: hiAppEvent.Watcher = {
          name: 'BowelSystemFaultsV1',
          appEventFilters: [{ domain: hiAppEvent.domain.OS,
            names: [hiAppEvent.event.APP_CRASH, hiAppEvent.event.APP_FREEZE] }],
          triggerCondition: { row: 1 },
          onTrigger: () => {
            try {
              SystemFaultLog.requestDrain();
            } catch (err) {
              SystemFaultLog.fail(err);
            }
          }
        };
        // Register before any file read; start never waits for retained logs.
        SystemFaultLog.holder = hiAppEvent.addWatcher(watcher);
        if (!SystemFaultLog.holder) {
          throw new Error('hiAppEvent.addWatcher returned no holder');
        }
      }
      SystemFaultLog.state = 'watching';
      SystemFaultLog.error = '';
      SystemFaultLog.requestDrain();
    } catch (err) {
      SystemFaultLog.fail(err);
    }
  }

  static async report(): Promise<string> {
    if (SystemFaultLog.directory) {
      try {
        // 导出只读已落盘的故障记录；收集发生在 onTrigger/启动的 requestDrain。
        await SystemFaultLog.enqueue(async () => {
          await SystemFaultLog.load();
        });
      } catch (err) {
        SystemFaultLog.fail(err);
      }
    }
    const report: FaultReport = {
      state: SystemFaultLog.state,
      error: SystemFaultLog.error,
      limits: {
        maxEvents: MAX_EVENTS, maxLogBytes: MAX_LOG_BYTES,
        maxStoreBytes: MAX_STORE_BYTES, maxMetadataBytes: MAX_METADATA_BYTES,
        maxLogsPerEvent: MAX_LOGS, maxSeenIds: MAX_SEEN,
        maxPackagesPerDrain: MAX_PACKAGES, drainLimited: SystemFaultLog.drainLimited,
        evictedEvents: SystemFaultLog.store.evictedEvents,
        metadataTruncatedEvents: SystemFaultLog.store.metadataTruncatedEvents,
        omittedLogs: SystemFaultLog.store.omittedLogs,
        truncatedLogs: SystemFaultLog.store.events.reduce((total: number, event: FaultEvent) =>
          total + event.logs.filter((log: FaultLog) => log.truncated).length, 0),
        storedBytes: SystemFaultLog.encode(JSON.stringify(SystemFaultLog.store)).length,
        clearedThrough: SystemFaultLog.store.clearedThrough,
        allowedLogRoots: [ROOT], sourceFilesDeleted: false,
        buildTagError: SystemFaultLog.buildTagError,
        faultLoggerError: SystemFaultLog.faultLoggerError,
        faultLoggerImported: SystemFaultLog.faultLoggerImported
      },
      events: SystemFaultLog.store.events
    };
    return JSON.stringify(report);
  }

  static async clear(): Promise<void> {
    await SystemFaultLog.enqueue(async () => {
      if (!SystemFaultLog.directory) {
        throw new Error('System fault storage has not been initialized');
      }
      await SystemFaultLog.load();
      // Save the small suppression watermark/IDs together with the empty records.
      // Never store full params in tombstones or call hiAppEvent.clearData().
      const cleared: FaultStore = {
        version: 1, events: [], seen: SystemFaultLog.store.seen.slice(-MAX_SEEN),
        clearedThrough: Math.max(SystemFaultLog.store.clearedThrough, Date.now()),
        evictedEvents: 0, metadataTruncatedEvents: 0, omittedLogs: 0
      };
      await SystemFaultLog.persist(cleared);
      SystemFaultLog.store = cleared;
      if (SystemFaultLog.holder) {
        SystemFaultLog.state = 'watching';
        SystemFaultLog.error = '';
      }
    });
  }

  private static enqueue(operation: () => Promise<void>): Promise<void> {
    const work = SystemFaultLog.queue.then(operation);
    SystemFaultLog.queue = work.catch((err: Object) => { SystemFaultLog.fail(err); });
    return work;
  }

  private static requestDrain(): void {
    if (SystemFaultLog.drainQueued) {
      return;
    }
    SystemFaultLog.drainQueued = true;
    SystemFaultLog.enqueue(async () => {
      try {
        await SystemFaultLog.load();
        if (SystemFaultLog.holder) {
          await SystemFaultLog.drain();
          // 事件发生时就补齐当时还不可读的系统日志，不把这一步留到导出。
          await SystemFaultLog.retryMissing();
          // hiAppEvent 没有交付的 APP_FREEZE，从系统 faultLogger 缓存补一次。
          await SystemFaultLog.importFaultLogger();
          await SystemFaultLog.persist(SystemFaultLog.store);
          SystemFaultLog.state = 'watching';
          SystemFaultLog.error = '';
        }
      } finally {
        SystemFaultLog.drainQueued = false;
      }
    }).catch(() => {});
  }

  private static async drain(): Promise<void> {
    SystemFaultLog.drainLimited = false;
    for (let index = 0; index < MAX_PACKAGES; index++) {
      const pack = SystemFaultLog.holder?.takeNext();
      if (!pack) {
        return;
      }
      if (!Array.isArray(pack.appEventInfos)) {
        throw new Error('hiAppEvent package has no appEventInfos');
      }
      for (const info of pack.appEventInfos) {
        await SystemFaultLog.collect(info);
      }
    }
    SystemFaultLog.drainLimited = true;
  }

  private static async collect(info: hiAppEvent.AppEventInfo): Promise<void> {
    if (info.domain !== hiAppEvent.domain.OS ||
      (info.name !== hiAppEvent.event.APP_CRASH && info.name !== hiAppEvent.event.APP_FREEZE)) {
      return;
    }
    const original = info.params as Record<string, Object>;
    if (!original || typeof original !== 'object' || Array.isArray(original)) {
      throw new Error('OS fault event has invalid params');
    }
    const eventTime = original['time'];
    if (typeof eventTime === 'number' && eventTime > 0 && eventTime <= SystemFaultLog.store.clearedThrough) {
      return;
    }
    const budget: MetadataBudget = { left: MAX_METADATA_BYTES - 1024, nodes: 2048, truncated: false };
    const params = SystemFaultLog.copyMetadata(original, budget, 0) as Object;
    // Canonicalized metadata includes name/time/pid/uuid/paths and unknown fields.
    // uuid identifies a fault characteristic and is deliberately not used alone.
    const id = SystemFaultLog.fingerprint(`${info.domain}/${info.name}/${info.eventType}/${JSON.stringify(params)}`);
    if (SystemFaultLog.store.seen.indexOf(id) >= 0) {
      return;
    }
    const external = original['external_log'];
    const paths: Object[] = Array.isArray(external) ? external as Object[] : [];
    const event: FaultEvent = {
      id: id, event: info.name, name: info.name, domain: info.domain,
      eventType: info.eventType, receivedAt: new Date().toISOString(), params: params,
      logs: [], paramsTruncated: budget.truncated, logsOmitted: Math.max(0, paths.length - MAX_LOGS)
    };
    if (budget.truncated) {
      SystemFaultLog.store.metadataTruncatedEvents++;
    }
    SystemFaultLog.store.omittedLogs += event.logsOmitted;
    SystemFaultLog.store.events.push(event);
    SystemFaultLog.store.events.sort((a: FaultEvent, b: FaultEvent) => SystemFaultLog.eventTime(a) - SystemFaultLog.eventTime(b));
    while (SystemFaultLog.store.events.length > MAX_EVENTS) {
      SystemFaultLog.store.events.shift();
      SystemFaultLog.store.evictedEvents++;
    }
    SystemFaultLog.store.seen.push(id);
    SystemFaultLog.store.seen = SystemFaultLog.store.seen.slice(-MAX_SEEN);
    // Only read the OS event's actual external_log entries, never inferred paths.
    if (SystemFaultLog.store.events.indexOf(event) >= 0) {
      for (let index = 0; index < Math.min(paths.length, MAX_LOGS); index++) {
        const value = paths[index];
        const path = typeof value === 'string' ? value : '<invalid external_log value>';
        const log: FaultLog = { path: path.slice(0, 1024), status: 'missing', text: '', bytes: 0, truncated: false };
        event.logs.push(log);
        if (typeof value !== 'string' || !SystemFaultLog.allowedPath(path)) {
          log.status = 'error';
          log.error = 'Rejected external_log path: expected a file under the OS hiappevent sandbox root';
        }
      }
    }
    // Commit the consumed event and every path before starting potentially large reads.
    await SystemFaultLog.persist(SystemFaultLog.store);
    if (SystemFaultLog.store.events.indexOf(event) >= 0) {
      for (const log of event.logs) {
        if (log.status === 'missing') {
          await SystemFaultLog.readLog(log);
          await SystemFaultLog.persist(SystemFaultLog.store);
        }
      }
    }
  }

  private static eventTime(event: FaultEvent): number {
    const time = (event.params as Record<string, Object>)['time'];
    return typeof time === 'number' && Number.isFinite(time) ? time : Date.parse(event.receivedAt);
  }

  private static allowedPath(path: string): boolean {
    if (!path.startsWith(ROOT) || path.length > 1024 || /[\\%:\u0000-\u001f\u007f]/.test(path)) {
      return false;
    }
    const segments = path.slice(ROOT.length).split('/');
    return segments.length <= 16 && segments.every((part: string) => part.length > 0 && part !== '.' && part !== '..');
  }

  private static async readLog(log: FaultLog): Promise<void> {
    try {
      if (!SystemFaultLog.allowedPath(log.path)) {
        throw new Error('Rejected external_log path');
      }
      const parts = log.path.slice(ROOT.length).split('/');
      let parent = ROOT.slice(0, -1);
      for (let index = 0; index < parts.length - 1; index++) {
        parent += `/${parts[index]}`;
        const stat = await fs.lstat(parent);
        if (!stat.isDirectory() || stat.isSymbolicLink()) {
          throw new Error('Rejected external_log parent: not a sandbox directory');
        }
      }
      const result = await SystemFaultLog.readFile(log.path, MAX_LOG_BYTES, true);
      log.text = result.text;
      log.bytes = result.bytes;
      log.sourceBytes = result.sourceBytes;
      log.truncated = result.truncated;
      log.status = result.truncated ? 'truncated' : 'collected';
      if (result.truncated) {
        log.error = 'Log exceeded the per-file byte limit';
      } else {
        log.error = undefined;
      }
    } catch (err) {
      log.status = SystemFaultLog.isMissing(err) ? 'missing' : 'error';
      log.error = SystemFaultLog.describe(err);
    }
  }

  private static async retryMissing(): Promise<void> {
    // At most 6 * 8 paths once per report; no timer/poll and no retry of rejected paths.
    for (const event of SystemFaultLog.store.events) {
      for (const log of event.logs) {
        if (log.status === 'missing') {
          await SystemFaultLog.readLog(log);
          SystemFaultLog.fitStore(SystemFaultLog.store);
        }
      }
    }
  }

  /**
   * 查询系统缓存的 APP_FREEZE 完整日志。
   *
   * hiAppEvent 的 watcher 不保证把 LIFECYCLE_TIMEOUT 这类退出交付给应用；
   * faultLogger 的 fullLog 正是系统 faultlog 的原文，可在启动/trigger 时补录。
   * 该接口自 API 18 起标记 deprecated，但仍由 SDK 提供；失败只记录错误，
   * 不影响 hiAppEvent 主链路。
   */
  private static async importFaultLogger(): Promise<void> {
    try {
      const types: faultLogger.FaultType[] = [
        faultLogger.FaultType.APP_FREEZE,
        faultLogger.FaultType.CPP_CRASH,
        faultLogger.FaultType.JS_CRASH
      ];
      const logs: faultLogger.FaultLogInfo[] = [];
      for (const type of types) {
        const found = await faultLogger.query(type);
        for (const info of found) {
          logs.push(info);
        }
      }
      for (const info of logs) {
        if (!info || typeof info.timestamp !== 'number' || info.timestamp <= 0) {
          continue;
        }
        const pid = typeof info.pid === 'number' ? info.pid : 0;
        const id = `faultlogger/${info.type}/${pid}/${info.timestamp}`;
        if (SystemFaultLog.store.seen.indexOf(id) >= 0) {
          continue;
        }
        const source = typeof info.fullLog === 'string' ? info.fullLog : '';
        const sourceBytes = SystemFaultLog.encode(source).length;
        const reason = typeof info.reason === 'string' ? info.reason : '';
        let duplicate = false;
        for (const event of SystemFaultLog.store.events) {
          const params = event.params as Record<string, Object>;
          if (params === null || params['pid'] !== pid) {
            continue;
          }
          const existing = event.logs.length > 0
            ? (event.logs[0].sourceBytes ?? event.logs[0].bytes) : 0;
          if (params['time'] === info.timestamp ||
            (reason.length > 0 && params['reason'] === reason) ||
            (sourceBytes > 0 && existing === sourceBytes)) {
            duplicate = true;
            break;
          }
        }
        if (duplicate) {
          SystemFaultLog.store.seen.push(id);
          continue;
        }
        const text = SystemFaultLog.clip(source, MAX_IMPORTED_LOG_BYTES);
        const eventName = info.type === faultLogger.FaultType.APP_FREEZE ? 'APP_FREEZE' : 'APP_CRASH';
        const params: FaultLoggerParams = {
          time: info.timestamp,
          pid: pid,
          uid: typeof info.uid === 'number' ? info.uid : 0,
          reason: reason,
          module: typeof info.module === 'string' ? info.module : '',
          summary: typeof info.summary === 'string' ? info.summary : '',
          source: 'faultLogger'
        };
        const log: FaultLog = {
          path: 'faultLogger',
          status: text.length === source.length ? 'collected' : 'truncated',
          text: text,
            bytes: SystemFaultLog.encode(text).length,
            sourceBytes: sourceBytes,
            truncated: text.length !== source.length
        };
        const event: FaultEvent = {
          id: id, event: eventName, name: eventName,
          domain: 'OS', eventType: typeof info.type === 'number' ? info.type : 0,
          receivedAt: new Date().toISOString(),
          params: params as Object,
          logs: [log],
          paramsTruncated: false,
          logsOmitted: 0
        };
        SystemFaultLog.store.events.push(event);
        SystemFaultLog.store.events.sort((a: FaultEvent, b: FaultEvent) =>
          SystemFaultLog.eventTime(a) - SystemFaultLog.eventTime(b));
        while (SystemFaultLog.store.events.length > MAX_EVENTS) {
          SystemFaultLog.store.events.shift();
          SystemFaultLog.store.evictedEvents++;
        }
        SystemFaultLog.store.seen.push(id);
        SystemFaultLog.store.seen = SystemFaultLog.store.seen.slice(-MAX_SEEN);
        SystemFaultLog.faultLoggerImported++;
      }
      SystemFaultLog.faultLoggerError = '';
    } catch (err) {
      SystemFaultLog.faultLoggerError = SystemFaultLog.describe(err);
    }
  }

  private static async readFile(path: string, limit: number, truncate: boolean): Promise<ReadResult> {
    const file = await fs.open(path, fs.OpenMode.READ_ONLY | fs.OpenMode.NOFOLLOW);
    try {
      const stat = await fs.stat(file.fd);
      if (!stat.isFile()) {
        throw new Error('Expected a regular sandbox file');
      }
      if (!truncate && stat.size > limit) {
        throw new Error('System fault store exceeded its byte limit');
      }
      const target = Math.min(stat.size, limit);
      const bytes = new Uint8Array(target);
      let used = 0;
      while (used < target) {
        const chunk = new ArrayBuffer(Math.min(CHUNK_BYTES, target - used));
        const count = await fs.read(file.fd, chunk);
        if (count <= 0) {
          break;
        }
        bytes.set(new Uint8Array(chunk, 0, count), used);
        used += count;
      }
      const decoder = util.TextDecoder.create('utf-8', { ignoreBOM: true });
      const text = used === 0 ? '' : decoder.decodeToString(bytes.subarray(0, used), { stream: stat.size > used });
      const clipped = SystemFaultLog.clip(text, limit);
      return { text: clipped, bytes: SystemFaultLog.encode(clipped).length, sourceBytes: stat.size,
        truncated: stat.size > used || clipped.length < text.length };
    } finally {
      await fs.close(file);
    }
  }

  private static async load(): Promise<void> {
    if (SystemFaultLog.loaded) {
      return;
    }
    try {
      const text = (await SystemFaultLog.readFile(`${SystemFaultLog.directory}/${STORE_NAME}`, MAX_STORE_BYTES, false)).text;
      const saved = JSON.parse(text) as FaultStore;
      if (saved.version !== 1 || !Array.isArray(saved.events) || !Array.isArray(saved.seen) ||
        saved.events.length > MAX_EVENTS || saved.seen.length > MAX_SEEN ||
        !Number.isFinite(saved.clearedThrough) || saved.clearedThrough < 0) {
        throw new Error('Invalid system fault store');
      }
      for (const event of saved.events) {
        if (!event.params || !Array.isArray(event.logs) || event.logs.length > MAX_LOGS || typeof event.id !== 'string') {
          throw new Error('Invalid persisted system fault event');
        }
      }
      SystemFaultLog.store = saved;
    } catch (err) {
      if (!SystemFaultLog.isMissing(err)) {
        throw new Error(SystemFaultLog.describe(err));
      }
    }
    SystemFaultLog.loaded = true;
  }

  private static fitStore(store: FaultStore): string {
    let text = JSON.stringify(store);
    let size = SystemFaultLog.encode(text).length;
    // Retain the newest six metadata records; trim older copied text first.
    // The bound covers JSON escaping/metadata too, not just source byte counts.
    while (size > MAX_STORE_BYTES) {
      let oldest: FaultLog | null = null;
      for (const event of store.events) {
        oldest = event.logs.find((log: FaultLog) => log.text.length > 0) ?? null;
        if (oldest) {
          break;
        }
      }
      if (!oldest) {
        throw new Error('System fault metadata exceeded the store limit');
      }
      const keep = Math.max(0, SystemFaultLog.encode(oldest.text).length - (size - MAX_STORE_BYTES) - 1024);
      oldest.text = SystemFaultLog.clip(oldest.text, keep);
      oldest.bytes = SystemFaultLog.encode(oldest.text).length;
      oldest.status = 'truncated';
      oldest.truncated = true;
      oldest.error = 'Copied log text truncated by the total local store byte limit';
      text = JSON.stringify(store);
      size = SystemFaultLog.encode(text).length;
    }
    return text;
  }

  private static async persist(store: FaultStore): Promise<void> {
    const text = SystemFaultLog.fitStore(store);
    const temporary = `${SystemFaultLog.directory}/${STORE_NAME}.tmp`;
    try {
      const file = await fs.open(temporary,
        fs.OpenMode.CREATE | fs.OpenMode.WRITE_ONLY | fs.OpenMode.TRUNC | fs.OpenMode.NOFOLLOW);
      try {
        const bytes = SystemFaultLog.encode(text);
        let used = 0;
        while (used < bytes.length) {
          const chunk = bytes.slice(used, Math.min(used + CHUNK_BYTES, bytes.length));
          const count = await fs.write(file.fd, chunk.buffer as ArrayBuffer);
          if (count <= 0) {
            throw new Error('System fault store write made no progress');
          }
          used += count;
        }
      } finally {
        await fs.close(file);
      }
      await fs.rename(temporary, `${SystemFaultLog.directory}/${STORE_NAME}`);
    } catch (err) {
      try {
        await fs.unlink(temporary);
      } catch (cleanupError) {
        // The original failure is reported; never remove the previous good store.
      }
      throw new Error(SystemFaultLog.describe(err));
    }
  }

  private static copyMetadata(value: Object | null, budget: MetadataBudget, depth: number): Object | null {
    if (budget.left <= 16 || budget.nodes-- <= 0 || depth > 16) {
      budget.truncated = true;
      return '[metadata limit]';
    }
    if (value === null || typeof value === 'boolean' || typeof value === 'number') {
      budget.left -= 24;
      return value;
    }
    if (typeof value === 'string') {
      // JSON string escaping costs at most six UTF-8 bytes per source code unit.
      const maximum = Math.max(0, Math.floor((budget.left - 2) / 6));
      const text = value.slice(0, maximum);
      budget.left -= SystemFaultLog.encode(JSON.stringify(text)).length;
      budget.truncated = budget.truncated || text.length !== value.length;
      return text;
    }
    if (typeof value !== 'object') {
      budget.left -= 4;
      return null;
    }
    if (Array.isArray(value)) {
      const result: (Object | null)[] = [];
      for (const item of value as (Object | null)[]) {
        if (budget.left <= 32 || budget.nodes <= 0 || result.length >= 512) {
          budget.truncated = true;
          break;
        }
        budget.left -= 2;
        result.push(SystemFaultLog.copyMetadata(item, budget, depth + 1));
      }
      return result;
    }
    const result: Record<string, Object | null> = {};
    const record = value as Record<string, Object | null>;
    // Sorting also makes the event ID stable across delivery key order changes.
    for (const key of Object.keys(record).sort()) {
      if (budget.left <= key.length * 6 + 32 || budget.nodes <= 0) {
        budget.truncated = true;
        break;
      }
      budget.left -= key.length * 6 + 4;
      result[key] = SystemFaultLog.copyMetadata(record[key], budget, depth + 1);
    }
    return result;
  }

  private static fingerprint(text: string): string {
    let first = 0x811c9dc5;
    let second = 0x9e3779b9;
    for (let index = 0; index < text.length; index++) {
      const unit = text.charCodeAt(index);
      first = Math.imul(first ^ unit, 16777619);
      second = Math.imul(second ^ unit, 0x85ebca6b);
    }
    return `${(first >>> 0).toString(16).padStart(8, '0')}${(second >>> 0).toString(16).padStart(8, '0')}`;
  }

  private static encode(text: string): Uint8Array {
    return new util.TextEncoder().encodeInto(text);
  }

  private static clip(text: string, limit: number): string {
    const bytes = SystemFaultLog.encode(text.slice(0, limit));
    if (bytes.length <= limit) {
      return text.slice(0, limit);
    }
    return util.TextDecoder.create('utf-8').decodeToString(bytes.subarray(0, limit), { stream: true });
  }

  private static isMissing(err: Object): boolean {
    const code = (err as FaultError)?.code;
    return code === 13900002 || code === 'ENOENT' || code === 2;
  }

  private static describe(err: Object): string {
    const detail = err as FaultError;
    return `${detail?.code ?? ''} ${detail?.message ?? String(err)}`.trim().slice(0, 512);
  }

  private static fail(err: Object): void {
    SystemFaultLog.state = 'error';
    SystemFaultLog.error = SystemFaultLog.describe(err);
  }
}
