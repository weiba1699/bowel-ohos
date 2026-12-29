import { AbilityConstant, UIAbility, Want } from '@kit.AbilityKit';
import { window } from '@kit.ArkUI';
import { hilog } from '@kit.PerformanceAnalysisKit';
import { BusinessError } from '@kit.BasicServicesKit';
import { rpc } from '@kit.IPCKit';
import commonEventManager from '@ohos.commonEventManager';
import { HeadlessConnectResult, HeadlessRequest, ensureConnectedHeadless } from '../plugins/VpnHeadless';
import { probeVpnChannel, stopVpnExtension, VPN_BUNDLE, watchVpnNetLost } from '../plugins/VpnSystem';
import { probeVpnExtension, vpnExtensionDied } from '../plugins/VpnIpc';
import BowelKeepAlive from '../plugins/BowelKeepAlive';
import BowelPlugin from '../plugins/BowelPlugin';
import { EVENT_VPN_TUN_CREATED, EVENT_VPN_STOPPED } from '../plugins/VpnEvents';
import TempWatchdog, { KeepAliveParcel } from '../plugins/TempWatchdog';
import { publishCard } from '../form/CardState';
import { PlaneReportTimer, REPORT_MAX_AGE_MS, REPORT_DEGRADE_MS } from '../plugins/PlaneReportTimer';
import DiagLog from '../plugins/DiagLog';

const DOMAIN = 0x0001;
const TAG = 'BowelTempAbility';

const PLANE_EVENT = 'BOWEL_VPN_PLANE_HEALTH';
const REBUILD_WAIT_MS = 12000;
/** 无页面 UIAbility 同步 terminateSelf 会走 null windowStage（JUA2516），必须等窗口。 */
const WINDOW_STAGE_GRACE_MS = 1500;
const WINDOW_STAGE_POLL_MS = 100;
/** 没有 callee 调用时，非卡片启动的能力等这么久就退出，避免留空壳。 */
const CALLEE_GRACE_MS = 3000;
/** 和 r9 一致：UI 进程被划掉后 15s 巡检一次。 */
const WATCH_INTERVAL_MS = 15000;

/**
 * 卡片「确保连接」与常驻保活共用同一个无页面能力。
 * UI 销毁后保留长时任务，按 15s/netLost 巡检。仅确认后台会话的远端进程死亡且
 * 无承载时才允许补拉一次。数据面状态由当前会话的健康广播和超时决定。
 */
export default class TempAbility extends UIAbility {
  private diag: DiagLog = new DiagLog();
  private windowStageReady: boolean = false;
  private destroyed: boolean = false;
  private shuttingDown: boolean = false;
  private exitScheduled: boolean = false;
  private connecting: boolean = false;
  private cardEventAt: number = 0;
  private headless: HeadlessRequest | null = null;
  private waitingForCancel: boolean = false;
  private sessionId: string = '';
  private plane: string = 'verifying';
  private reportTs: number = 0;
  private reportIdentity: string = '';
  private reportTimer: PlaneReportTimer = new PlaneReportTimer();
  private subscriber: commonEventManager.CommonEventSubscriber | null = null;
  private rebuildingUntil: number = 0;
  private guardTimer: number = -1;
  private revision: number = 0;

  private keeping: boolean = false;
  private watching: boolean = false;
  private tickBusy: boolean = false;
  private watchTimer: number = -1;
  private handoffAt: number = 0;
  private recoveredSession: string = '';
  private stopNetWatch: (() => void) | null = null;

  onCreate(want: Want, launchParam: AbilityConstant.LaunchParam): void {
    this.diag.setContext(this.context);
    this.diag.recordLaunch('TempAbility', launchParam);
    this.diag.append('TempAbility onCreate');
    hilog.info(DOMAIN, TAG, 'onCreate method=%{public}s',
      (want.parameters?.['method'] as string | undefined) ?? '');
    this.registerCallee();
    if (this.isCardCallWant(want)) {
      this.handleCardCall('onCreate');
      return;
    }
    if (TempWatchdog.isWanted()) {
      this.enterKeepAlive();
      this.publishPlane();
      return;
    }
    // call 不带业务参数。已有连接意图时在 onCreate 接管，callee 负责确认。
    setTimeout((): void => {
      if (!this.destroyed && !this.keeping) {
        this.scheduleExit('keepalive callee not called');
      }
    }, CALLEE_GRACE_MS);
  }

  onNewWant(want: Want, _launchParam: AbilityConstant.LaunchParam): void {
    this.diag.append('TempAbility onNewWant');
    if (this.destroyed || this.shuttingDown) {
      return;
    }
    if (this.isCardCallWant(want)) {
      this.handleCardCall('onNewWant');
      return;
    }
    if (TempWatchdog.isWanted()) {
      this.enterKeepAlive();
      this.publishPlane();
      return;
    }
    if (!this.keeping) {
      this.scheduleExit('not a card call');
    }
  }

  /** call 路径不加载页面；窗口生命周期由系统处理。 */
  onWindowStageCreate(_windowStage: window.WindowStage): void {
    this.diag.append('TempAbility onWindowStageCreate');
    this.windowStageReady = true;
    if (this.exitScheduled) {
      this.exit('window-stage-ready');
    }
  }

  onWindowStageDestroy(): void {
    this.windowStageReady = false;
  }

  onDestroy(): void {
    this.diag.append('TempAbility onDestroy: begin');
    this.destroyed = true;
    this.stopWatchTimers();
    TempWatchdog.unregister(this);
    try {
      this.callee.off('keepalive');
    } catch (err) {
      hilog.debug(DOMAIN, TAG, 'callee.off failed: %{public}s', JSON.stringify(err));
    }
    hilog.info(DOMAIN, TAG, 'card entry destroyed, keeping=%{public}s',
      this.keeping ? 'true' : 'false');
    this.diag.append('TempAbility onDestroy: end');
  }

  private registerCallee(): void {
    try {
      this.callee.on('keepalive', (_data: rpc.MessageSequence): rpc.Parcelable => {
        hilog.info(DOMAIN, TAG, 'callee keepalive invoked');
        this.enterKeepAlive();
        this.publishPlane();
        return new KeepAliveParcel();
      });
    } catch (err) {
      hilog.warn(DOMAIN, TAG, 'register keepalive callee failed: %{public}s', JSON.stringify(err));
    }
  }

  private isCardCallWant(want: Want): boolean {
    return want.parameters?.['method'] === 'call';
  }

  private handleCardCall(source: string): void {
    if (this.destroyed || this.shuttingDown || this.connecting || this.tickBusy || this.guardTimer >= 0) {
      return;
    }
    // UI 正在启动或已持有控制面时，卡片不能把暂时未 ready 的隧道当作残留清掉。
    if (TempWatchdog.isUiAlive() && TempWatchdog.isWanted()) {
      this.enterKeepAlive();
      return;
    }
    // 卡片可能同时走 onCreate/onNewWant，500ms 内只处理一次。
    const now = Date.now();
    if (now - this.cardEventAt < 500) {
      hilog.info(DOMAIN, TAG, 'duplicate card call ignored (%{public}s)', source);
      return;
    }
    this.cardEventAt = now;
    this.exitScheduled = false;
    hilog.info(DOMAIN, TAG, 'card call from %{public}s', source);
    this.ensureConnectedFromCard();
  }

  private async connectHeadless(recovery: boolean = false): Promise<HeadlessConnectResult | null> {
    const revision = this.revision;
    const session = this.sessionId;
    const request: HeadlessRequest = {
      current: (): boolean => revision === this.revision && !this.destroyed && !this.shuttingDown &&
        (!recovery || (TempWatchdog.isWanted() && !TempWatchdog.isUiAlive() &&
          session === this.sessionId && (request.dispatched || this.confirmedDead()))),
      sessionId: '', dispatched: false, recovery: recovery, cancel: null
    };
    this.headless = request;
    try {
      const result = await ensureConnectedHeadless(this.context, request);
      if (!request.current()) {
        // 首次撤销时扩展可能尚未 onCreate。保留本轮订阅到回执，再按 session 核对一次。
        if (this.shuttingDown && request.dispatched && !TempWatchdog.isWanted()) await this.cancelStart(request);
        return null;
      }
      if (result.ok) {
        TempWatchdog.markWanted(request.sessionId);
        this.bindSession(request.sessionId, false);
        // 只在本应用隧道已确认后启动主进程 bridge；不依赖 Flutter 引擎。
        try {
          BowelPlugin.startHeadlessBridge(this.context);
          BowelPlugin.syncHeadlessVpnStatus(request.sessionId, 'on');
          this.diag.vpn(request.sessionId, 'headless bridge ready');
        } catch (err) {
          // 通知监控失败不能撤销已经成功建立的隧道和保活。
          this.diag.vpn(request.sessionId, `headless bridge failed: ${(err as Error)?.message ?? 'start failed'}`);
        }
        BowelKeepAlive.vpnConnected();
      }
      return result;
    } finally {
      if (this.headless === request) this.headless = null;
      if (this.waitingForCancel) this.scheduleExit('card cancellation completed');
    }
  }

  private async ensureConnectedFromCard(): Promise<void> {
    this.connecting = true;
    // 在首个 await 前登记宿主，让主界面的关闭也能取消独立卡片启动。
    if (!this.keeping) TempWatchdog.register(this);
    BowelKeepAlive.vpnRecovering();
    let result: HeadlessConnectResult | null;
    try {
      result = await this.connectHeadless();
    } catch (err) {
      hilog.warn(DOMAIN, TAG, 'card connect failed: %{public}s', JSON.stringify(err));
      result = null;
    } finally {
      this.connecting = false;
    }
    if (this.destroyed || this.shuttingDown) return;
    if (result === null) {
      this.scheduleExit('card connect cancelled');
      return;
    }
    if (!result.ok) publishCard(this.context, false, result.error);
    if (result.needsUi) {
      // 没有配置可连：先释放卡片可能持有的任务，再让主界面接管。
      this.stopWatch();
      const want: Want = {
        bundleName: VPN_BUNDLE,
        abilityName: 'EntryAbility',
        parameters: { 'from': 'card' }
      };
      this.context.startAbility(want).then(() => {
        this.scheduleExit('needs UI');
      }).catch((err: BusinessError) => {
        hilog.warn(DOMAIN, TAG, 'open EntryAbility failed: %{public}s', JSON.stringify(err));
        this.scheduleExit('needs UI, open failed');
      });
      return;
    }
    if (!result.ok) {
      hilog.warn(DOMAIN, TAG, 'card connect did not connect: %{public}s', result.error);
      this.scheduleExit('card connect failed');
      return;
    }
    // 卡片连上后不再退出：让这个无页面能力持有任务并替 UI 看住 :vpn。
    this.enterKeepAlive();
    this.publishPlane();
  }

  private enterKeepAlive(): void {
    if (this.destroyed || this.shuttingDown) {
      return;
    }
    if (!TempWatchdog.isWanted()) {
      this.scheduleExit('keepalive request canceled');
      return;
    }
    this.exitScheduled = false;
    TempWatchdog.register(this);
  }

  /** UI 在场时只缓存心跳。交给独立入口时立即刷新，不等下一次 15 秒巡检。 */
  onUiChanged(alive: boolean): void {
    if (this.destroyed || this.shuttingDown) return;
    if (alive) {
      // UI 可在首次卡片启动尚未取得任务时接管，迟到结果不得再认领状态。
      ++this.revision;
      return;
    }
    if (!this.keeping) return;
    this.handoffAt = Date.now();
    this.publishPlane();
    this.checkWatch();
  }

  healthyTs(sessionId: string): number {
    if (sessionId !== this.sessionId || !this.keeping || this.guardTimer >= 0 || this.plane !== 'healthy') return 0;
    return this.reportTs;
  }

  rebuildingSession(): string {
    return Date.now() < this.rebuildingUntil ? this.sessionId : '';
  }

  private clearGuard(): void {
    if (this.guardTimer >= 0) clearTimeout(this.guardTimer);
    this.guardTimer = -1;
    this.rebuildingUntil = 0;
  }

  private guardStart(rebuilding: boolean): void {
    ++this.revision;
    this.clearGuard();
    if (rebuilding) this.rebuildingUntil = Date.now() + REBUILD_WAIT_MS;
    this.guardTimer = setTimeout((): void => {
      this.clearGuard();
      this.checkWatch();
    }, REBUILD_WAIT_MS);
  }

  private bindSession(sessionId: string, starting: boolean): void {
    if (sessionId === this.sessionId) {
      if (!starting && this.rebuildingUntil === 0) this.clearGuard();
      return;
    }
    this.clearGuard();
    this.sessionId = sessionId;
    this.plane = 'verifying';
    this.reportTs = 0;
    this.reportIdentity = '';
    this.expectReport(0);
    if (starting) this.guardStart(false);
  }

  private expectReport(age: number): void {
    this.reportTimer.expect(age, (count: number, expired: boolean): void => {
      if (!TempWatchdog.isUiAlive()) this.diag.append(`TempAbility missed report session=${this.sessionId} count=${count}`);
      if (expired) this.setPlane('degraded');
    });
  }

  private setPlane(state: string): void {
    if (this.plane === state) return;
    this.plane = state;
    this.publishPlane();
  }

  private publishPlane(): void {
    if (!this.keeping || TempWatchdog.isUiAlive() || !TempWatchdog.isWanted()) return;
    const healthy = this.plane === 'healthy' && this.reportTs > 0 && this.guardTimer < 0;
    const note = this.plane === 'verifying' || this.plane === 'target_missing' ? this.plane : 'degraded';
    publishCard(this.context, healthy, healthy ? '' : note);
  }

  private async watchHealth(): Promise<void> {
    const sub = await commonEventManager.createSubscriber({
      events: [PLANE_EVENT, EVENT_VPN_TUN_CREATED, EVENT_VPN_STOPPED], publisherBundleName: VPN_BUNDLE
    });
    if (!this.watching) {
      commonEventManager.unsubscribe(sub, (err: BusinessError | null): void => {});
      return;
    }
    this.subscriber = sub;
    commonEventManager.subscribe(sub, (err: BusinessError | null, data: commonEventManager.CommonEventData): void => {
      if (err || sub !== this.subscriber ||
        (data.bundleName && data.bundleName !== VPN_BUNDLE) || !this.sessionId ||
        data.parameters?.['sessionId'] !== this.sessionId) return;
      if (data.event === EVENT_VPN_STOPPED) {
        BowelPlugin.syncHeadlessVpnStatus(this.sessionId, 'off');
        return;
      }
      if (data.event === EVENT_VPN_TUN_CREATED) {
        BowelPlugin.syncHeadlessVpnStatus(this.sessionId, 'on');
        return;
      }
      if (data.event !== PLANE_EVENT) return;
      const ts = data.parameters?.['ts'] as number;
      const state = data.data ?? '';
      const age = Date.now() - ts;
      if (!Number.isSafeInteger(ts) || ts <= this.reportTs || age < 0 || age > REPORT_MAX_AGE_MS ||
        (state !== 'healthy' && state !== 'verifying' && state !== 'degraded' && state !== 'target_missing')) return;
      this.reportTs = ts;
      this.reportIdentity = `vpnPid=${data.parameters?.['vpnPid']} tunFd=${data.parameters?.['tunFd']}`;
      const rebuilding = data.parameters?.['rebuilding'] === true;
      if (rebuilding) {
        this.guardStart(true);
        BowelPlugin.syncHeadlessVpnStatus(this.sessionId, 'rebuilding');
      } else if (state === 'healthy' || this.rebuildingUntil === 0) {
        this.clearGuard();
        BowelPlugin.syncHeadlessVpnStatus(this.sessionId, 'on');
      }
      this.expectReport(age);
      this.setPlane(rebuilding ? 'degraded' : state);
    });
  }

  /** TempWatchdogHost：重复调用只更新会话和任务，不重复订阅。 */
  startWatch(sessionId: string, starting: boolean): void {
    if (this.destroyed || this.shuttingDown || !TempWatchdog.isWanted()) {
      return;
    }
    if (this.headless !== null) {
      ++this.revision;
      this.headless.cancel?.();
      this.headless = null;
    }
    this.bindSession(sessionId, starting);
    this.keeping = true;
    BowelKeepAlive.start(this.context, true, true).then((active: boolean): void => {
      if (!this.keeping || this.destroyed || this.shuttingDown) return;
      const task = BowelKeepAlive.status();
      this.diag.append(`TempAbility taskKeeping owner=${task.owner} active=${active} id=${task.taskId} notification=${task.notificationId}`);
    }).catch((err: Error): void => {
      hilog.warn(DOMAIN, TAG, 'taskKeeping start failed: %{public}s',
        err.message ?? JSON.stringify(err));
    });
    if (this.watching) {
      return;
    }
    this.watching = true;
    this.watchHealth().catch((err: Error): void => {
      hilog.warn(DOMAIN, TAG, 'watch health failed: %{public}s', err?.message ?? 'subscribe failed');
    });
    this.stopNetWatch = watchVpnNetLost((): void => this.checkWatch());
    this.watchTimer = setInterval((): void => this.checkWatch(), WATCH_INTERVAL_MS);
    hilog.info(DOMAIN, TAG, 'watchdog started');
  }

  private checkWatch(): void {
    this.tick().catch((err: Error): void => {
      hilog.warn(DOMAIN, TAG, 'watchdog tick failed: %{public}s', err?.message ?? 'tick failed');
    });
  }

  /** TempWatchdogHost：用户主动关闭时调用。 */
  stopWatch(): void {
    const request = this.headless;
    if (request?.dispatched) {
      this.cancelStart(request).catch((err: Error): void => {
        hilog.warn(DOMAIN, TAG, 'cancel start failed: %{public}s', err?.message ?? 'stop failed');
      });
    } else {
      request?.cancel?.();
    }
    this.stopWatchTimers();
    this.keeping = false;
    TempWatchdog.unregister(this);
    this.shutdown().catch((err: Error): void => {
      hilog.warn(DOMAIN, TAG, 'watchdog shutdown failed: %{public}s', err.message);
    });
  }

  /** 已发给系统的启动只撤销本轮。被 UI 接管时 startWatch 已移除此请求。 */
  private async cancelStart(request: HeadlessRequest): Promise<void> {
    const probe = await probeVpnExtension(this.context, request.sessionId);
    if (!request.dispatched || TempWatchdog.isWanted() || !probe.known ||
      probe.sessionId !== request.sessionId || probe.smartStopped) return;
    request.dispatched = false;
    request.cancel?.();
    await stopVpnExtension();
    if (!TempWatchdog.isWanted()) BowelPlugin.syncHeadlessVpnStatus(request.sessionId, 'off');
  }

  private stopWatchTimers(): void {
    ++this.revision;
    this.watching = false;
    this.clearGuard();
    this.reportTimer.clear();
    if (this.subscriber !== null) {
      commonEventManager.unsubscribe(this.subscriber, (err: BusinessError | null): void => {});
      this.subscriber = null;
    }
    if (this.watchTimer !== -1) {
      clearInterval(this.watchTimer);
      this.watchTimer = -1;
    }
    if (this.stopNetWatch !== null) {
      this.stopNetWatch();
      this.stopNetWatch = null;
    }
  }

  private async shutdown(): Promise<void> {
    if (this.destroyed || this.shuttingDown) {
      return;
    }
    this.shuttingDown = true;
    try {
      await BowelKeepAlive.stopOwner(this.context);
    } catch (err) {
      hilog.warn(DOMAIN, TAG, 'release task failed: %{public}s', JSON.stringify(err));
    }
    // 已释放任务。若系统启动仍在途，保留 context 到本轮有界等待结束，供取消复核。
    if (this.headless?.dispatched) {
      this.waitingForCancel = true;
      return;
    }
    this.scheduleExit('watchdog stopped');
  }

  /** 上滑后须先收到原会话新心跳，随后远端进程确实死亡。单次漏报、解绑或 netLost 都不算。 */
  private confirmedDead(): boolean {
    return this.guardTimer < 0 && this.reportTs > this.handoffAt &&
      Date.now() - this.reportTs > REPORT_DEGRADE_MS && vpnExtensionDied(this.sessionId);
  }

  /** 巡检只查承载和已有 RPC 对象。不冷拉 :vpn 探活，不清理已存在的隧道。 */
  private async tick(): Promise<void> {
    if (!this.keeping || this.tickBusy || this.connecting || this.destroyed || this.shuttingDown) {
      return;
    }
    if (!TempWatchdog.isWanted()) {
      this.stopWatch();
      return;
    }
    if (TempWatchdog.isUiAlive() || this.guardTimer >= 0) {
      return;
    }
    this.tickBusy = true;
    // 等待探测时也可能发生手动关停、UI 接管或 L3 拆建。
    const revision = this.revision;
    try {
      const sample = await probeVpnChannel();
      if (revision !== this.revision || !this.keeping || this.destroyed || this.shuttingDown ||
        !TempWatchdog.isWanted() || TempWatchdog.isUiAlive()) return;
      if (sample.state === 'foreign') {
        BowelPlugin.syncHeadlessVpnStatus(this.sessionId, 'off');
        publishCard(this.context, false, 'vpn_slot_busy');
        TempWatchdog.stop();
        return;
      }
      if (sample.state === 'absent' && this.confirmedDead()) {
        BowelPlugin.syncHeadlessVpnStatus(this.sessionId, 'off');
      }
      const task = BowelKeepAlive.status();
      const active = task.state === 'active' && BowelKeepAlive.ownsTask(this.context);
      this.diag.append(`TempAbility watchdog ${active ? 'active' : task.state === 'off' ? 'off' : 'unavailable'} ` +
        `session=${this.sessionId} ${this.reportIdentity} task=${task.taskId} notification=${task.notificationId} ` +
        `channel=${sample.state} reportTs=${this.reportTs}`);
      // 卡片只在状态变化、交接或卡片 keepalive 时推送；无人看时 15 秒巡检不再重复 updateForm。
      if (active && sample.state === 'absent' && this.sessionId !== this.recoveredSession && this.confirmedDead()) {
        const session = this.sessionId;
        this.diag.append(`TempAbility watchdog remote died session=${session}`);
        const result = await this.connectHeadless(true);
        if (result !== null && result.error !== 'card_request_cancelled') {
          this.recoveredSession = session;
          this.diag.append(`TempAbility watchdog recovery session=${session} ok=${result.ok}`);
        }
      }
    } finally {
      this.tickBusy = false;
    }
  }

  private scheduleExit(reason: string): void {
    if (this.destroyed || this.exitScheduled || this.keeping || (this.connecting && !this.shuttingDown)) {
      return;
    }
    this.exitScheduled = true;
    hilog.info(DOMAIN, TAG, 'card entry exit: %{public}s', reason);
    if (this.windowStageReady) {
      this.exit('window-stage-ready');
      return;
    }
    let waited = 0;
    const step = (): void => {
      if (this.destroyed || this.keeping || !this.exitScheduled) {
        return;
      }
      if (this.windowStageReady) {
        this.exit('window-stage-late');
        return;
      }
      waited += WINDOW_STAGE_POLL_MS;
      if (waited >= WINDOW_STAGE_GRACE_MS) {
        this.exit('window-stage-timeout');
        return;
      }
      setTimeout(step, WINDOW_STAGE_POLL_MS);
    };
    setTimeout(step, WINDOW_STAGE_POLL_MS);
  }

  private exit(reason: string): void {
    if (this.destroyed || this.keeping) {
      return;
    }
    this.destroyed = true;
    this.diag.append(`TempAbility terminateSelf: ${reason}`);
    hilog.info(DOMAIN, TAG, 'terminateSelf: %{public}s', reason);
    try {
      this.context.terminateSelf().catch((err: Error) => {
        hilog.warn(DOMAIN, TAG, 'terminateSelf failed: %{public}s', JSON.stringify(err));
      });
    } catch (err) {
      hilog.warn(DOMAIN, TAG, 'terminateSelf failed: %{public}s', JSON.stringify(err));
    }
  }
}
