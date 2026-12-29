import hilog from '@ohos.hilog';
import connection from '@ohos.net.connection';
import { BusinessError } from '@ohos.base';
import vpnExtension from '@ohos.net.vpnExtension';
import {
  probeVpnChannel,
  startVpnExtension,
  stopVpnExtension,
  vpnWant,
  waitVpn,
  VpnChannelSample
} from './VpnSystem';
import { VpnProbeResult } from './VpnIpc';
import { PlaneReportTimer, REPORT_MAX_AGE_MS } from './PlaneReportTimer';

const DOMAIN = 0x0001;
const TAG = 'VpnController';

/**
 * VPN 控制状态与数据面状态。
 *
 * 官方机制里 VPN 的生死只由系统决定：
 *   1. `vpnExtension.startVpnExtensionAbility(want)` 拉起 `:vpn` 扩展；
 *   2. `vpnExtension.stopVpnExtensionAbility(want)` 收掉它；
 *   3. 扩展 `VpnExtensionAbility.onCreate/onDestroy` 里 `createVpnConnection().create()/destroy()`；
 *   4. `connection.getAllNets()` 里有没有 `NetBearType.BEARER_VPN` 承载。
 * 系统控制状态和扩展上报的数据面状态分开保存。只有两者都就绪才展示 on。
 */
export enum VpnState {
  off = 'off',
  starting = 'starting',
  on = 'on',
  verifying = 'verifying',
  targetMissing = 'target_missing',
  degraded = 'degraded',
  stopping = 'stopping'
}

/** 状态变化的唯一出口：插件据此调用 entry.setVpnStatus 并刷新卡片。 */
export type VpnStateListener = (state: VpnState, detail: string) => void;

/**
 * 启动前的主进程准备：把物理链路信息交给核心写出 config.yaml，
 * 并返回官方要求的 `want.parameters.vpnConfig`。失败时抛出，原因直接给界面。
 */
export type VpnConfigProvider = () => Promise<string>;

/** 走 RPC 问扩展：隧道是否真的就绪。空 session 表示接管任意在跑实例。 */
export type VpnProber = (expectedSession: string, boundOnly?: boolean) => Promise<VpnProbeResult>;

/** 等 TUN 事件的上限：系统的授权弹窗也落在这一段里 */
const START_WAIT_MS = 9000;
const START_TIMEOUT = '等待 VPN 隧道创建超时';
const START_CANCELLED = '启动被后来的关闭取代';
/** 仅用于超时后清场，普通手动启停仍保留完整销毁间隔。 */
const RETRY_SETTLE_MS = 350;
/** 等系统拆掉 VPN 承载的上限，过长会让界面像卡死 */
const STOP_WAIT_MS = 8000;
/** 官方状态轮询间隔 */
const TICK_MS = 300;
/** 承载出现后，用 RPC 复核数据面的间隔（事件丢失时的兜底） */
const PROBE_EVERY_MS = 5000;
/** 上一轮 stop 与下一次 start 之间的最小间隔：给扩展的 destroy 留时间 */
const MIN_RESTART_GAP_MS = 1500;
/** 掉线后逐步退避，用户仍想连接时持续恢复，不因一次失败永久停在 off。 */
const AUTO_RESTART_BACKOFF_MS: number[] = [5000, 15000, 60000];
const STABLE_CONNECTION_MS = 120000;
/** on 状态下的数据面巡检间隔（承载消失仍是主判据） */
const ALIVE_PROBE_EVERY_MS = 15000;

function delay(ms: number): Promise<void> {
  return new Promise<void>((resolve: () => void) => {
    setTimeout(() => resolve(), ms);
  });
}

interface EstablishResult {
  reason: string;
  timedOut: boolean;
  acknowledged: boolean;
}

function establishError(err: Error | null | undefined): string {
  const msg = err?.message ?? 'establish failed';
  // 空串是 finish 的成功信号，不能把空错误当成隧道就绪。
  return msg || 'establish failed';
}

function newSessionId(): string {
  return `s${Date.now().toString(36)}${Math.floor(Math.random() * 1000000000).toString(36)}`;
}

export class VpnController {
  private stateValue: VpnState = VpnState.off;
  /** 最后一次意图：true 想开，false 想关。只用于让排队的旧请求自行作废，不落盘。 */
  private wantOn: boolean = false;
  /** 单条串行链：同一时刻只有一个 start/stop 在跑 */
  private chain: Promise<void> = Promise.resolve();
  /** 本轮终态的单一出口，同时接收创建事件、RPC、授权拒绝、取消和截止时间。 */
  private finishStart: ((reason: string) => void) | null = null;
  private trace: (session: string, message: string) => void;
  /** 本轮会话：事件与 RPC 都按它过滤，旧扩展的迟到回执不会影响新隧道 */
  private sessionId: string = '';
  /** 最近一次数据面 RPC 复核的时刻 */
  private lastAliveProbeAt: number = 0;
  private listener: VpnStateListener | null = null;
  private provider: VpnConfigProvider;
  private prober: VpnProber;
  /** observer 跟随主进程复用，避免 UI 销毁触发系统 native finalizer。 */
  private static observer: vpnExtension.VpnObserver | null = null;
  private static observerOwner: VpnController | null = null;
  private observerCallback: ((granted: boolean) => void) | null = null;
  /** 用户刚在系统弹窗里拒绝了授权 */
  private authDenied: boolean = false;
  /** 这次启动是否收到过授权结果（诊断用） */
  private authSeen: boolean = false;
  /** 上次 stop 真正落地的时刻，用于给下一次 start 防抖（扩展 destroy 是异步的） */
  private lastStopAt: number = 0;
  /** 本轮 on 是否由 RPC 复核过（诊断用） */
  private verifiedByProbe: boolean = false;
  private autoTries: number = 0;
  private connectedAt: number = 0;
  private restarting: boolean = false;
  private restartTimer: number = -1;
  private aliveTimer: number = -1;
  private healthTask: Promise<void> | null = null;
  private healthGeneration: number = -1;
  private generation: number = 0;
  private intent: number = 0;
  private startTask: Promise<boolean> | null = null;
  private stopTask: Promise<boolean> | null = null;
  private lastFailure: string = '';
  private disposed: boolean = false;
  /** 系统 VPN 承载消失的即时监听：比界面轮询更早发现扩展被回收 */
  private lostWatch: connection.NetConnection | null = null;
  private lostTimer: number = -1;

  /** 给诊断页看：granted / denied / unknown */
  get auth(): string {
    if (this.authDenied) {
      return 'denied';
    }
    return this.authSeen ? 'granted' : 'unknown';
  }

  constructor(provider: VpnConfigProvider, prober: VpnProber,
    trace: (session: string, message: string) => void) {
    this.provider = provider;
    this.prober = prober;
    this.trace = trace;
  }

  get session(): string { return this.sessionId; }

  // The OS tunnel can stay up while its exit is being verified or repaired.
  private plane: VpnState = VpnState.verifying;
  private planeTimer: PlaneReportTimer = new PlaneReportTimer();
  private planeTS: number = 0;
  private rebuildingUntil: number = 0;

  get control(): VpnState { return this.stateValue; }
  get state(): VpnState { return this.stateValue === VpnState.on ? this.plane : this.stateValue; }

  private clearPlane(): void {
    this.planeTimer.clear();
    this.planeTS = 0;
    this.plane = VpnState.verifying;
    this.rebuildingUntil = 0;
  }

  private expectReport(age: number = 0): void {
    const generation = this.generation;
    this.planeTimer.expect(age, (count: number, expired: boolean): void => {
      if (generation !== this.generation || this.disposed || !this.wantOn || this.stateValue !== VpnState.on) return;
      this.trace(this.sessionId, `plane missed report count=${count} lastTs=${this.planeTS}`);
      if (expired) this.updatePlane(VpnState.degraded, 'report_timeout');
    });
  }

  private updatePlane(next: VpnState, reason: string): void {
    if (this.plane === next && reason !== 'L3') return;
    this.plane = next;
    this.trace(this.sessionId, `plane control=on state=${next} reason=${reason}`);
    this.listener?.(next, reason);
  }

  onPlaneReport(session: string, state: string, ts: number, rebuilding: boolean): void {
    if (this.disposed || !this.wantOn || this.stateValue !== VpnState.on || session.length === 0 ||
      session !== this.sessionId || !Number.isFinite(ts) || ts <= 0 || ts <= this.planeTS) return;
    const age = Date.now() - ts;
    if (age < -1000 || age > REPORT_MAX_AGE_MS || (rebuilding && state !== 'degraded')) return;
    let next: VpnState;
    switch (state) {
      case 'healthy': next = VpnState.on; break;
      case 'verifying': next = VpnState.verifying; break;
      case 'target_missing': next = VpnState.targetMissing; break;
      case 'degraded': next = VpnState.degraded; break;
      default: return;
    }
    this.planeTS = ts;
    if (rebuilding) this.rebuildingUntil = Date.now() + 12000;
    if (state === 'healthy') this.rebuildingUntil = 0;
    this.expectReport(Math.max(age, 0));
    this.updatePlane(next, rebuilding ? 'L3' : 'core');
  }

  get recovering(): boolean {
    return this.wantOn && !this.disposed && (this.restartTimer >= 0 || this.restarting);
  }

  setOnChange(listener: VpnStateListener | null): void {
    this.listener = listener;
  }

  /** 插件 detach 时释放当前监听；进程级 observer 保留，VPN 本身不在这里拆。 */
  dispose(): void {
    this.disposed = true;
    this.clearPlane();
    this.finishStart?.(START_CANCELLED);
    ++this.generation;
    ++this.intent;
    this.listener = null;
    this.cancelRestart();
    this.stopAliveWatch();
    this.unwatchChannelLost();
    this.releaseObserver();
    this.observerCallback = null;
  }

  /** 每次迁移都通知一次：同一状态重复通知是幂等的，界面据此重设一次即可。 */
  private setState(next: VpnState, detail: string = '', healthyTs: number = 0): void {
    ++this.generation;
    this.clearPlane();
    this.stateValue = next;
    if (next === VpnState.off) {
      this.lastFailure = detail;
    }
    if (next === VpnState.on && !this.disposed) {
      this.connectedAt = Date.now();
      if (detail === 'L3') {
        this.rebuildingUntil = Date.now() + 12000;
        this.plane = VpnState.degraded;
      }
      const age = this.connectedAt - healthyTs;
      if (healthyTs > 0 && age >= 0 && age <= REPORT_MAX_AGE_MS && detail !== 'L3') {
        this.plane = VpnState.on;
        this.planeTS = healthyTs;
      }
      this.expectReport(this.planeTS > 0 ? age : 0);
      this.watchChannelLost();
      this.startAliveWatch();
    } else if (next === VpnState.off) {
      this.stopAliveWatch();
      this.unwatchChannelLost();
    }
    hilog.info(DOMAIN, TAG, 'state=%{public}s%{public}s', next, detail.length > 0 ? ` (${detail})` : '');
    if (this.listener !== null) {
      this.listener(this.state, detail);
    }
  }

  start(): Promise<boolean> {
    if (this.disposed) { return Promise.resolve(false); }
    if (this.wantOn && this.startTask !== null) { return this.startTask; }
    if (this.wantOn && this.stateValue === VpnState.on) { return Promise.resolve(true); }
    this.cancelRestart();
    this.autoTries = 0;
    this.wantOn = true;
    const intent = ++this.intent;
    ++this.generation;
    const operation = this.enqueue((): Promise<boolean> => this.doStart(intent));
    const task = operation.finally((): void => {
      if (this.startTask === task) { this.startTask = null; }
    });
    this.startTask = task;
    return task;
  }

  stop(): Promise<boolean> {
    if (this.disposed) { return Promise.resolve(false); }
    if (!this.wantOn && this.stopTask !== null) { return this.stopTask; }
    this.cancelRestart();
    this.wantOn = false;
    this.finishStart?.(START_CANCELLED);
    const intent = ++this.intent;
    ++this.generation;
    const operation = this.enqueue((): Promise<boolean> =>
      intent === this.intent && !this.disposed ? this.doStop() : Promise.resolve(false));
    const task = operation.finally((): void => {
      if (this.stopTask === task) { this.stopTask = null; }
    });
    this.stopTask = task;
    return task;
  }

  /** 冷启动接管必须由本应用扩展确认；通用 TUN 地址不能证明 VPN 属于 Bowel。 */
  async adopt(rebuilding: string = '', healthyTs?: (session: string) => number,
    boundSession?: () => string): Promise<boolean> {
    if (this.stateValue === VpnState.on) {
      return true;
    }
    if (this.stateValue !== VpnState.off) {
      return false;
    }
    if (this.disposed) return false;
    if (rebuilding.length > 0) {
      // TempWatchdog verified this extension before its short L3 window.
      this.wantOn = true;
      this.sessionId = rebuilding;
      this.setState(VpnState.on, 'L3');
      return true;
    }
    const intent = this.intent;
    const sample = await probeVpnChannel();
    if (this.disposed || intent !== this.intent || sample.state === 'foreign') return false;
    // 上滑重开时系统可能暂未列出 VPN。只复核 Temp 已持有的活会话，不新建连接或触发恢复。
    const boundOnly = sample.state !== 'owned';
    const expected = boundOnly ? (boundSession?.() ?? '') : '';
    if (boundOnly && !expected) return false;
    const probe = await this.prober(expected, boundOnly);
    if (this.disposed || intent !== this.intent || !probe.known || probe.sessionId.length === 0 ||
      (boundOnly && (!probe.tunnelAlive || probe.sessionId !== expected || boundSession?.() !== expected))) {
      hilog.warn(DOMAIN, TAG, 'adopt rejected: no live Bowel session for the VPN channel');
      return false;
    }
    if (probe.smartStopped) {
      return false;
    }
    this.wantOn = true;
    this.sessionId = probe.sessionId;
    if (!probe.tunnelAlive) {
      this.lastAliveProbeAt = 0;
      this.lost('核心数据面已停止，正在自动重连');
      return true;
    }
    this.lastAliveProbeAt = Date.now();
    this.setState(VpnState.on, '已接管在跑的 VPN', healthyTs?.(probe.sessionId) ?? 0);
    return true;
  }

  /** 官方事件：扩展 onCreate 里 create() 成功并交出 TUN。 */
  onTunCreated(session: string): void {
    if (!this.sessionMatches(session)) {
      hilog.info(DOMAIN, TAG, 'ignore TUN_CREATED from other session');
      return;
    }
    if (this.rebuildingUntil > 0 && this.stateValue === VpnState.on && this.wantOn && !this.disposed) {
      this.rebuildingUntil = 0;
      this.updatePlane(VpnState.verifying, 'tun_recreated');
      this.expectReport();
    }
    this.finishStart?.('');
  }

  /** 官方事件：扩展启动链路失败，带上它自己的原因。 */
  onStartFailed(session: string, message: string): void {
    if (!this.sessionMatches(session)) {
      hilog.info(DOMAIN, TAG, 'ignore START_FAILED from other session');
      return;
    }
    this.finishStart?.(message.length > 0 ? message : '扩展报告启动失败');
  }

  /**
   * 官方事件：扩展 onDestroy 完成，VPN 承载已经拆掉。
   *
   * 系统静默回收扩展时不会走 onDestroy（主进程这边由承载巡检发现）。
   * 两种情况都落 off，但只有「用户没主动关」才自动拉一次：
   * 用户点了关闭（wantOn=false）绝不自动重连。
   */
  onStopped(session: string): void {
    if (!this.sessionMatches(session)) {
      hilog.info(DOMAIN, TAG, 'ignore VPN_STOPPED from other session');
      return;
    }
    if (this.stateValue !== VpnState.on) {
      // 启动/停止过程中的 STOPPED 属于那一轮自己的收尾，由 start()/stop() 落终态
      hilog.info(DOMAIN, TAG, 'ignore VPN_STOPPED during %{public}s', this.stateValue);
      return;
    }
    this.lost('VPN 已被系统停止');
  }

  /**
   * 承载 + 数据面巡检：界面每隔几秒会调一次，同时 `netLost` 也会触发。
   * 承载消失立即落 off；承载还在但 RPC 明确说数据面没了，也落 off 并回收，
   * 让下一次 auto restart 走干净的启动链路。
   */
  verifyAlive(): Promise<void> {
    if (this.disposed || this.stateValue !== VpnState.on || !this.wantOn || Date.now() < this.rebuildingUntil) {
      return Promise.resolve();
    }
    if (this.healthTask !== null && this.healthGeneration === this.generation) {
      return this.healthTask;
    }
    const generation = this.generation;
    const session = this.sessionId;
    const task = this.checkAlive(generation, session).finally((): void => {
      if (this.healthTask === task) { this.healthTask = null; }
    });
    this.healthTask = task;
    this.healthGeneration = generation;
    return task;
  }

  private healthCurrent(generation: number, session: string): boolean {
    return !this.disposed && this.wantOn && this.stateValue === VpnState.on
      && generation === this.generation && session === this.sessionId && Date.now() >= this.rebuildingUntil;
  }

  private async checkAlive(generation: number, session: string): Promise<void> {
    const sample: VpnChannelSample = await probeVpnChannel();
    if (!this.healthCurrent(generation, session)) {
      return;
    }
    if (sample.state === 'absent') {
      const probe = await this.prober(session);
      if (!this.healthCurrent(generation, session)) {
        return;
      }
      if (probe.known && probe.tunnelAlive && !probe.smartStopped) {
        // 网络枚举有可见性限制；本轮扩展实时确认仍活着时不凭一次缺项误断。
        this.lastAliveProbeAt = Date.now();
        return;
      }
      hilog.warn(DOMAIN, TAG, 'VPN lost: bearer gone and current extension not alive');
      this.lost('VPN 承载与扩展已消失');
      return;
    }
    if (sample.state === 'foreign') {
      // 别的 VPN 占住了系统通道，本应用的隧道已经不在了。
      hilog.warn(DOMAIN, TAG, 'VPN lost: channel is now owned by another VPN');
      this.lost('系统 VPN 通道已被其他应用占用', false);
      return;
    }
    if (this.sessionId.length === 0) {
      return;
    }
    const now = Date.now();
    if (now - this.lastAliveProbeAt < ALIVE_PROBE_EVERY_MS) {
      return;
    }
    this.lastAliveProbeAt = now;
    const probe = await this.prober(session);
    if (!this.healthCurrent(generation, session)) {
      return;
    }
    if (probe.known && !probe.tunnelAlive) {
      hilog.warn(DOMAIN, TAG, 'VPN lost: extension reports data plane stopped');
      await this.enqueue(async (): Promise<boolean> => {
        if (!this.healthCurrent(generation, session)) { return false; }
        await this.stopChannelQuietly();
        if (!this.healthCurrent(generation, session)) { return false; }
        this.lost('VPN 数据面已停止');
        return true;
      });
    }
  }

  private lost(detail: string, retry: boolean = true): void {
    if (this.connectedAt > 0 && Date.now() - this.connectedAt >= STABLE_CONNECTION_MS) {
      this.autoTries = 0;
    }
    this.connectedAt = 0;
    this.sessionId = '';
    if (retry) {
      this.maybeAutoRestart();
    } else {
      this.cancelRestart();
    }
    this.setState(VpnState.off, detail);
  }

  private cancelRestart(): void {
    if (this.restartTimer >= 0) {
      clearTimeout(this.restartTimer);
      this.restartTimer = -1;
    }
  }

  /** 持续恢复用户仍想开启的 VPN，失败逐步退避；授权拒绝或他人占用不抢通道。 */
  private maybeAutoRestart(): void {
    if (!this.wantOn || this.disposed || this.restartTimer >= 0) {
      return;
    }
    const wait = AUTO_RESTART_BACKOFF_MS[Math.min(this.autoTries, AUTO_RESTART_BACKOFF_MS.length - 1)];
    this.autoTries += 1;
    hilog.warn(DOMAIN, TAG, 'auto restart #%{public}d in %{public}dms', this.autoTries, wait);
    this.restartTimer = setTimeout(() => {
      this.restartTimer = -1;
      if (!this.wantOn || this.disposed || this.stateValue !== VpnState.off) {
        return;
      }
      this.restarting = true;
      const intent = this.intent;
      this.enqueue((): Promise<boolean> => this.doStart(intent)).then((ok: boolean): void => {
        this.restarting = false;
        if (intent !== this.intent || this.disposed) { return; }
        hilog.info(DOMAIN, TAG, 'auto restart result: %{public}s', ok ? 'on' : 'failed');
        if (!ok && this.wantOn && this.stateValue === VpnState.off) {
          const blocked = this.lastFailure === 'vpn_slot_busy' || this.lastFailure === 'vpn_slot_unverified'
            || this.lastFailure === '用户未授权 VPN';
          if (!blocked) {
            this.maybeAutoRestart();
          }
          this.setState(VpnState.off, this.lastFailure);
        }
      });
    }, wait);
  }

  private startAliveWatch(): void {
    if (this.disposed || this.aliveTimer >= 0) {
      return;
    }
    this.aliveTimer = setInterval((): void => {
      this.verifyAlive().catch((err: Error): void => {
        hilog.warn(DOMAIN, TAG, 'scheduled VPN check failed: %{public}s', err?.message ?? 'VPN check failed');
      });
    }, ALIVE_PROBE_EVERY_MS);
  }

  private stopAliveWatch(): void {
    if (this.aliveTimer >= 0) {
      clearInterval(this.aliveTimer);
      this.aliveTimer = -1;
    }
  }

  /** 只在已确认的当前会话内接受事件。 */
  private sessionMatches(session: string): boolean {
    return this.sessionId.length > 0 && session === this.sessionId;
  }

  /** 官方 stop + 等承载消失；任何错误只记日志，结果交给调用方判断。 */
  private async stopChannelQuietly(retry: boolean = false, session: string = this.sessionId): Promise<boolean> {
    try {
      await stopVpnExtension(vpnWant(), retry ? RETRY_SETTLE_MS : STOP_WAIT_MS);
    } catch (err) {
      const msg = (err as Error)?.message ?? 'stopVpnExtensionAbility failed';
      this.trace(session, `stop stale VPN extension failed: ${msg}`);
      hilog.warn(DOMAIN, TAG, 'stop stale VPN extension failed: %{public}s', msg);
    }
    const down = await waitVpn(false, retry ? RETRY_SETTLE_MS : STOP_WAIT_MS);
    this.lastStopAt = Date.now();
    return down;
  }

  private enqueue(task: () => Promise<boolean>): Promise<boolean> {
    const run = (): Promise<boolean> => task().catch((err: Error): boolean => {
      const msg = err?.message ?? 'VPN 操作失败';
      hilog.error(DOMAIN, TAG, 'vpn op failed: %{public}s', msg);
      this.setState(VpnState.off, msg);
      return false;
    });
    const next: Promise<boolean> = this.chain.then(run, run);
    this.chain = next.then((): void => {}, (): void => {});
    return next;
  }

  private startCurrent(intent: number): boolean {
    return !this.disposed && this.wantOn && intent === this.intent;
  }

  private async doStart(intent: number = this.intent): Promise<boolean> {
    // 排队或等待期间已被新意图取代的请求不再碰系统。
    if (!this.startCurrent(intent)) {
      return false;
    }
    // 上一轮 stop 刚收掉：扩展的 onDestroy/destroy() 是异步的，紧接着 create()
    // 会撞 2203002 或被系统判成 appfreeze。留 1.5s 让上一轮的销毁真正落地。
    const since = Date.now() - this.lastStopAt;
    if (this.lastStopAt > 0 && since < MIN_RESTART_GAP_MS) {
      const wait = MIN_RESTART_GAP_MS - since;
      hilog.info(DOMAIN, TAG, 'start debounced %{public}dms after stop', wait);
      await delay(wait);
      if (!this.startCurrent(intent)) {
        return false;
      }
    }
    if (this.stateValue === VpnState.on) { return true; }
    // 系统里已有 VPN 通道：即使界面原来是 on，也重新确认本应用扩展，避免沿用旧状态。
    const sample = await probeVpnChannel();
    if (!this.startCurrent(intent)) { return false; }
    if (sample.state === 'owned') {
      const probe = await this.prober('');
      if (!this.startCurrent(intent)) { return false; }
      if (!probe.known || probe.sessionId.length === 0) {
        // 172.19.0.1 / fdfe:dcba:9876::1 被多个 VPN 共用，RPC 不可用不能认作本应用。
        this.setState(VpnState.off, 'vpn_slot_unverified');
        return false;
      }
      if (probe.tunnelAlive && !probe.smartStopped) {
        this.sessionId = probe.sessionId;
        this.lastAliveProbeAt = Date.now();
        this.setState(VpnState.on, '已接管在跑的 VPN');
        return true;
      }
      // 承载在、RPC 明确说数据面已死：这是一条假连接，先收干净再重新拉。
      hilog.warn(DOMAIN, TAG, 'stale VPN channel found, cleaning it before start');
      const down = await this.stopChannelQuietly();
      if (!down) {
        this.setState(VpnState.off, '残留 VPN 通道清理失败，请再试一次');
        return false;
      }
      // 给扩展的异步销毁留出时间，避免复用即将退出的旧实例。
      await delay(1000);
      if (!this.startCurrent(intent)) {
        return false;
      }
    } else if (sample.state === 'foreign') {
      // 用错误码而不是中文句子：Dart 侧 Core.message 已有四语言翻译，
      // 主界面失败收口时按它弹提示。
      this.setState(VpnState.off, 'vpn_slot_busy');
      return false;
    } else if (sample.state === 'unknown') {
      this.setState(VpnState.off, 'vpn_state_unknown');
      return false;
    }

    if (!this.startCurrent(intent)) {
      return false;
    }
    let retryAfter = 0;
    // 首次超时仍只快速重试一次。若重试连系统回执都没收到，再完整拆建一次。
    for (let attempt = 1; attempt <= 3; attempt++) {
      const session = newSessionId();
      this.sessionId = session;
      this.trace(session, `establish: prepare attempt=${attempt}`);
      let config = '';
      try {
        config = await this.provider();
      } catch (err) {
        if (!this.startCurrent(intent)) return false;
        const why = (err as Error)?.message ?? '准备 VPN 配置失败';
        // 与核心 i18n.T 返回值一致。无可用 Provider 要等导入或用户显式再开。
        if (['还没有 Provider', '還沒有 Provider', 'まだ Provider がありません', 'No Provider yet'].indexOf(why) >= 0) {
          this.wantOn = false;
        }
        this.sessionId = '';
        this.setState(VpnState.off, why);
        return false;
      }
      if (!this.startCurrent(intent)) return false;
      if (attempt > 1) {
        const remaining = retryAfter - Date.now();
        if (remaining > 0) await delay(remaining);
        if (!this.startCurrent(intent)) return false;
        const slot = await probeVpnChannel();
        if (!this.startCurrent(intent)) return false;
        if (slot.state !== 'absent') {
          this.sessionId = '';
          this.wantOn = false;
          this.setState(VpnState.off, slot.state === 'foreign' ? 'vpn_slot_busy' : 'vpn_slot_unverified');
          return false;
        }
      }
      this.authDenied = false;
      this.authSeen = false;
      this.verifiedByProbe = false;
      this.ensureObserver();
      if (attempt === 1) this.setState(VpnState.starting);
      const result = await this.establish(config, session, intent);
      if (result.reason.length === 0 && this.startCurrent(intent)) {
        this.setState(VpnState.on, this.verifiedByProbe ? '数据面已复核' : '');
        return true;
      }
      if (this.disposed && this.wantOn) return false;
      const timeout = result.timedOut && this.startCurrent(intent);
      const retry = timeout && attempt === 1;
      const rebuild = timeout && attempt === 2 && !result.acknowledged;
      this.releaseObserver();
      this.sessionId = '';
      if (retry) this.trace(session, 'establish: timeout retry=1');
      if (rebuild) this.trace(session, 'establish: timeout retry=1 callback=false rebuild=1');
      const stoppedAt = Date.now();
      const down = await this.stopChannelQuietly(retry, session);
      if (!this.startCurrent(intent)) return false;
      if ((!retry && !rebuild) || !down) {
        if (timeout) this.wantOn = false;
        const why = timeout && attempt === 3 && !result.acknowledged
          ? 'VPN 扩展重建后系统仍未回调' : result.reason;
        this.setState(VpnState.off, down ? why : `${why}（残留通道未在限时内消失）`);
        return false;
      }
      // 快速重试与配置并行。完整重建按正常 stop 的销毁间隔等待，发起前再次核对承载。
      retryAfter = rebuild ? this.lastStopAt + MIN_RESTART_GAP_MS : stoppedAt + RETRY_SETTLE_MS;
    }
    return false;
  }

  /** 自 starting 统一计时。系统启动 Promise、网络枚举或 RPC 不回调也不能拖长截止时间。 */
  private establish(config: string, session: string, intent: number): Promise<EstablishResult> {
    return new Promise<EstablishResult>((resolve: (result: EstablishResult) => void) => {
      let probeTimer = -1;
      let acknowledged = false;
      const timer = setTimeout((): void => {
        this.trace(session, `establish: deadline callback=${acknowledged} wait=${START_WAIT_MS}ms elapsedMs=${Date.now() - calledAt}`);
        finish(START_TIMEOUT, true);
      }, START_WAIT_MS);
      const finish = (why: string, timedOut: boolean = false): void => {
        if (this.finishStart !== finish) return;
        this.finishStart = null;
        clearTimeout(timer);
        if (probeTimer >= 0) clearTimeout(probeTimer);
        resolve({ reason: why, timedOut: timedOut, acknowledged: acknowledged });
      };
      this.finishStart = finish;
      // 事件可能丢失。只在承载出现时复核本轮 RPC，承载本身不能证明就绪。
      const check = async (): Promise<void> => {
        const sample = await probeVpnChannel();
        if (this.finishStart !== finish || !this.startCurrent(intent)) return;
        if (sample.state === 'owned') {
          const probe = await this.prober(session);
          if (this.finishStart !== finish || !this.startCurrent(intent)) return;
          if (probe.known && probe.sessionId === session) {
            if (probe.smartStopped) {
              finish('VPN 扩展已停止');
              return;
            }
            if (probe.tunnelAlive) {
              this.verifiedByProbe = true;
              finish('');
              return;
            }
          }
        }
        probeTimer = setTimeout(tick, PROBE_EVERY_MS);
      };
      const tick = (): void => {
        check().catch((err: Error): void => {
          if (this.finishStart !== finish) return;
          this.trace(session, `establish: RPC unavailable ${establishError(err)}`);
          probeTimer = setTimeout(tick, PROBE_EVERY_MS);
        });
      };
      probeTimer = setTimeout(tick, TICK_MS);
      this.trace(session, 'establish: call startVpnExtensionAbility');
      const calledAt = Date.now();
      // 即使本轮已超时，迟到的系统回执也只记在原 session，不接触新一轮的状态。
      const timing = (): string => {
        const elapsedMs = Date.now() - calledAt;
        // TUN 事件可以先于系统回执到达，这种同轮正常乱序不算迟到。
        const late = elapsedMs >= START_WAIT_MS || !this.sessionMatches(session) || !this.startCurrent(intent);
        return `elapsedMs=${elapsedMs} late=${late}`;
      };
      try {
        const start = startVpnExtension(vpnWant({
          'vpnConfig': config, 'sessionId': session, 'startCallTs': calledAt
        }), true);
        this.trace(session, `establish: dispatch returned callTs=${calledAt} elapsedMs=${Date.now() - calledAt}`);
        start.then((): void => {
          acknowledged = true;
          this.trace(session, `establish: system callback ${timing()}`);
        }, (err: Error): void => {
          const msg = establishError(err);
          this.trace(session, `establish: system rejected ${timing()} error=${msg}`);
          finish(msg);
        });
      } catch (err) {
        const msg = establishError(err as Error);
        this.trace(session, `establish: dispatch failed ${timing()} error=${msg}`);
        finish(msg);
      }
    });
  }

  /**
   * 官方 API 26 的 `createVpnObserver()`：注册后能拿到系统授权弹窗的结果。
   * 同一时刻只保留一个回调（官方说明重复注册以最后一次为准），结果只对应
   * 当前这次 VPN。低版本 SDK 没有该接口时不影响主链路：起没起来仍由
   * 「承载 + 数据面」判据兜住。
   */
  private ensureObserver(): void {
    if (VpnController.observer === null) {
      try {
        VpnController.observer = vpnExtension.createVpnObserver();
      } catch (err) {
        hilog.warn(DOMAIN, TAG, 'createVpnObserver failed: %{public}s',
          (err as Error)?.message ?? '');
        return;
      }
    }
    const observer = VpnController.observer;
    if (observer === null) return;
    if (VpnController.observerOwner !== this && VpnController.observerOwner !== null) {
      VpnController.observerOwner.releaseObserver();
    }
    if (this.observerCallback === null) {
      this.observerCallback = (granted: boolean): void => {
        if (VpnController.observerOwner !== this || this.disposed) return;
        hilog.info(DOMAIN, TAG, 'authorization result: %{public}s', granted ? 'granted' : 'denied');
        this.authSeen = true;
        if (!granted) {
          this.authDenied = true;
          this.finishStart?.('用户未授权 VPN');
        }
      };
    }
    try {
      // 同一个 native observer 在主进程内复用；重进 UI 时先解除旧控制器回调。
      VpnController.observerOwner = this;
      observer.onAuthorizationResult(this.observerCallback);
    } catch (err) {
      VpnController.observerOwner = null;
      hilog.warn(DOMAIN, TAG, 'onAuthorizationResult failed: %{public}s',
        (err as Error)?.message ?? '');
    }
  }

  /** 解除当前控制器回调，native observer 在主进程生命周期内保留。 */
  private releaseObserver(): void {
    if (VpnController.observerOwner !== this) return;
    const observer = VpnController.observer;
    VpnController.observerOwner = null;
    if (observer !== null) {
      try {
        observer.offAuthorizationResult();
      } catch (err) {
        hilog.warn(DOMAIN, TAG, 'offAuthorizationResult failed: %{public}s',
          (err as Error)?.message ?? '');
      }
    }
  }

  /** 导出前解除授权回调，避免把 observer 的 native 回调带入导出窗口。 */
  releaseObserverForExport(): void {
    this.releaseObserver();
  }

  /** 监听 BEARER_VPN 的 netLost：系统回收扩展时比界面轮询更早发现。 */
  private watchChannelLost(): void {
    if (this.lostWatch !== null) {
      return;
    }
    try {
      const conn: connection.NetConnection = connection.createNetConnection({
        netCapabilities: {
          bearerTypes: [connection.NetBearType.BEARER_VPN]
        }
      });
      conn.on('netLost', (_handle: connection.NetHandle): void => {
        if (this.lostTimer >= 0) {
          clearTimeout(this.lostTimer);
        }
        this.lostTimer = setTimeout(() => {
          this.lostTimer = -1;
          this.verifyAlive().catch((err: Error): void => {
            hilog.warn(DOMAIN, TAG, 'verify after netLost failed: %{public}s', err?.message ?? 'VPN check failed');
          });
        }, 500);
      });
      conn.register((err: BusinessError): void => {
        if (err) {
          hilog.warn(DOMAIN, TAG, 'VPN netLost watch register failed: %{public}s',
            JSON.stringify(err));
        }
      });
      this.lostWatch = conn;
    } catch (err) {
      hilog.warn(DOMAIN, TAG, 'VPN netLost watch failed: %{public}s', JSON.stringify(err));
    }
  }

  private unwatchChannelLost(): void {
    if (this.lostTimer >= 0) {
      clearTimeout(this.lostTimer);
      this.lostTimer = -1;
    }
    const conn = this.lostWatch;
    this.lostWatch = null;
    if (conn === null) {
      return;
    }
    try {
      conn.unregister((err: BusinessError): void => {
        if (err) {
          hilog.debug(DOMAIN, TAG, 'VPN netLost watch unregister: %{public}s',
            JSON.stringify(err));
        }
      });
    } catch (err) {
      hilog.debug(DOMAIN, TAG, 'VPN netLost watch unregister failed: %{public}s',
        JSON.stringify(err));
    }
  }

  private async doStop(): Promise<boolean> {
    if (this.wantOn) {
      // 用户已经又点了开：这条 stop 作废，交给后面的 start 接管
      return false;
    }
    if (this.stateValue === VpnState.off) {
      this.setState(VpnState.off);
      return true;
    }
    this.setState(VpnState.stopping);
    try {
      // 官方入口 2：让系统收掉 :vpn 扩展，扩展 onDestroy 里再销毁 VpnConnection
      await stopVpnExtension();
    } catch (err) {
      // 这个接口偶尔不回调/报错；真正的判据是系统里那条承载有没有消失
      hilog.warn(DOMAIN, TAG, 'stopVpnExtensionAbility failed: %{public}s',
        (err as Error)?.message ?? '');
    }
    const down = await waitVpn(false, STOP_WAIT_MS);
    this.sessionId = '';
    if (down) {
      this.releaseObserver();
      this.lastStopAt = Date.now();
      this.setState(VpnState.off);
      return true;
    }
    // 承载没在限时内消失：仍按「已关闭」对外，残留由下一次开启前的官方判据接住
    this.setState(VpnState.off, '系统 VPN 承载未在限时内消失');
    return false;
  }
}
