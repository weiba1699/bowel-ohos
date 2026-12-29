import {
  FlutterPlugin,
  FlutterPluginBinding,
  MethodCall,
  MethodCallHandler,
  MethodChannel,
  MethodResult
} from '@ohos/flutter_ohos';
import common from '@ohos.app.ability.common';
import commonEventManager from '@ohos.commonEventManager';
import { BusinessError } from '@ohos.base';
import hilog from '@ohos.hilog';
import { fileIo } from '@kit.CoreFileKit';
import entry from 'libentry.so';
import { BowelShellPlugin } from './BowelShellPlugin';
import { VPN_BUNDLE } from './VpnSystem';
import { VpnController, VpnState } from './VpnController';
import { probeVpnExtension, vpnExtensionBound, VpnProbeResult } from './VpnIpc';
import DiagLog from './DiagLog';
import SystemFaultLog from './SystemFaultLog';
import VpnNet from './VpnNet';
import BowelKeepAlive from './BowelKeepAlive';
import TempWatchdog from './TempWatchdog';
import {
  EVENT_VPN_TUN_CREATED,
  EVENT_VPN_START_FAILED,
  EVENT_VPN_STOPPED
} from './VpnEvents';
import { publishCard } from '../form/CardState';

const DOMAIN = 0x0001;
const TAG = 'BowelPlugin';
const DIAG_NL = '\n';

interface CoreJobReply {
  id: number;
  result?: Object;
  error?: string;
}

interface PendingCoreJobView {
  method: string;
  elapsedMs: number;
}

interface PendingCoreJob {
  resolve: (value: string) => void;
  reject: (error: Error) => void;
  timer: number;
  method: string;
  startedAt: number;
  trace: boolean;
}

/**
 * Bowel Dart 只认 `MethodChannel('bowel/core')`：
 *   start  启动 Go 桥接
 *   call   {method, payload} -> JSON 字符串
 *   setVPN {on} -> bool
 * Go 反向通过 `emit` {name, payload} 推送。
 *
 * 这个类只做 Flutter 侧该做的事：方法派发、核心 job 收发、诊断读取。
 * VPN 的生死在 VpnController，物理网络与
 * vpnConfig 准备在 VpnNet，诊断文件在 DiagLog——三者都不在这里。
 */
export default class BowelPlugin implements FlutterPlugin, MethodCallHandler {
  private static pendingLink: string = '';
  // 同一个 napi_env 只注册一次原生回调，它不能捕获首个插件实例。
  private static owner: BowelPlugin | null = null;
  /** 核心监控当前绑定的已确认 VPN 会话；旧会话收尾不能关闭新会话。 */
  private static bridgeVpnSession: string = '';

  /** TempAbility 与 UI 共用这一个 native bridge 和静态 emit 回调。 */
  static startHeadlessBridge(context: common.UIAbilityContext): void {
    BowelPlugin.startBridgeCore(context);
  }

  /** 仅由没有 UI 控制器的、已确认会话同步状态；旧 session 不得关掉新监控。 */
  static syncHeadlessVpnStatus(sessionId: string, status: string): boolean {
    if (sessionId.length === 0 || BowelPlugin.owner !== null || TempWatchdog.isUiAlive() ||
      (status !== 'on' && BowelPlugin.bridgeVpnSession !== sessionId)) return false;
    try {
      BowelPlugin.setBridgeVpnStatus(sessionId, status, '');
      return true;
    } catch (err) {
      hilog.warn(DOMAIN, TAG, 'headless VPN status update failed: %{public}s', JSON.stringify(err));
      return false;
    }
  }

  private static setBridgeVpnStatus(sessionId: string, status: string, detail: string): void {
    if (['on', 'degraded', 'verifying', 'target_missing'].indexOf(status) >= 0 &&
      BowelPlugin.bridgeVpnSession.length > 0 && BowelPlugin.bridgeVpnSession !== sessionId) {
      // Go 的 on 只在 client 为空时连接；会话变了必须先退休旧 monitor。
      entry.setVpnStatus('rebuilding', '');
    }
    entry.setVpnStatus(status, detail);
    BowelPlugin.bridgeVpnSession = status === 'off' ? '' : sessionId;
  }

  private static emit(name: string, payload: string): void {
    const owner = BowelPlugin.owner;
    if (!owner) return;
    if (name === 'job') {
      owner.finishCoreJob(payload);
    } else if (owner.channel) {
      owner.channel.invokeMethod('emit', { 'name': name, 'payload': payload });
    }
  }

  static takePendingLink(): string {
    const v = BowelPlugin.pendingLink;
    BowelPlugin.pendingLink = '';
    return v;
  }

  static setPendingLink(uri: string): void {
    if (uri.length === 0) return;
    BowelPlugin.pendingLink = uri;
    // 应用已在前台时 onNewWant 不会再触发 resumed：主动通知 Dart 取走链接；
    // 引擎尚未挂好时 owner 为空，链接留在 pendingLink 等启动后 takeLink。
    BowelPlugin.emit('link', JSON.stringify(uri));
  }

  private channel: MethodChannel | null = null;
  private shellChannel: MethodChannel | null = null;
  private context: common.UIAbilityContext | null = null;
  private attachedToEngine: boolean = false;
  /** 原生入口只投递 Go job；结果事件恢复等待，不在平台线程等核心。 */
  private coreJobs: Map<string, PendingCoreJob> = new Map();
  private diagLog: DiagLog = new DiagLog();
  /** 开关序号：上一轮异步收尾不能把用户刚点开的长时任务停掉 */
  private keepAliveIntent: number = 0;
  /** 承载复核的节流时刻：只在已有调用点上顺带查，不另设定时器 */
  private lastBearerCheck: number = 0;
  /** 启动前配置。运行期间由扩展持有网络监听。 */
  private net: VpnNet = new VpnNet(null, this.diagLog,
    (method: string, payload: string): Promise<string> => this.callCoreAsync(method, payload));
  /** VPN 状态与串行开关：全在这个对象里，插件只订阅它的变化 */
  private vpn: VpnController = new VpnController(
    (): Promise<string> => this.net.prepare(),
    (expected: string, boundOnly?: boolean): Promise<VpnProbeResult> => this.probeVpn(expected, boundOnly),
    (session: string, message: string): void => this.diagLog.vpn(session, message));
  /** 扩展生命周期和健康心跳共用一条订阅 */
  private vpnEvents: commonEventManager.CommonEventSubscriber | null = null;

  constructor(context?: common.UIAbilityContext) {
    if (context) {
      this.context = context;
    }
    this.diagLog.setContext(this.context ?? null);
    this.net.setContext(this.context ?? null);
    this.vpn.setOnChange((state: VpnState, detail: string): void => this.onVpnState(state, detail));
  }

  private callCoreAsync(method: string, payload: string): Promise<string> {
    // prepareTunnel 失败由状态出口记录一次，避免同一失败被三层重复写入。
    const trace = ['logs', 'logsDelta', 'view', 'conns', 'viewing', 'clearLogs', 'prepareTunnel'].indexOf(method) < 0;
    const startedAt = Date.now();
    if (trace) this.diagLog.append(`core begin: ${method}`);
    return new Promise<string>((resolve, reject) => {
      try {
        const id = entry.callBridge('background', JSON.stringify({ method: method, payload: payload }));
        if (id.length === 0) {
          if (trace) this.diagLog.append(`core failed: ${method} dispatch`);
          reject(new Error('core background job did not start'));
          return;
        }
        // Go 有自己的请求时限。NAPI 回执丢失时也不能让网络队列等满四分钟。
        const timeout = ['view', 'conns', 'setInterface'].indexOf(method) >= 0 ? 3500 : 4 * 60 * 1000;
        const timer = setTimeout(() => {
          this.coreJobs.delete(id);
          if (trace) this.diagLog.append(`core timeout: ${method} elapsed=${Date.now() - startedAt}ms`);
          reject(new Error('core background job timed out'));
        }, timeout);
        this.coreJobs.set(id, { resolve: resolve, reject: reject, timer: timer, method: method, startedAt: startedAt, trace: trace });
      } catch (err) {
        const msg = (err as Error)?.message ?? 'core background job failed';
        if (trace) this.diagLog.append(`core failed: ${method} dispatch error=${msg.replace(/[\r\n]+/g, ' ').slice(0, 200)} elapsed=${Date.now() - startedAt}ms`);
        reject(new Error(msg));
      }
    });
  }

  private finishCoreJob(payload: string): void {
    let reply: CoreJobReply;
    try {
      reply = JSON.parse(payload) as CoreJobReply;
    } catch (err) {
      // NAPI 回调里的未捕获异常会直接杀进程；坏的 job 回执只能丢掉。
      hilog.error(DOMAIN, TAG, 'drop malformed core job reply: %{public}s',
        (err as Error).message ?? '');
      return;
    }
    if (reply === null || typeof reply.id !== 'number') {
      hilog.warn(DOMAIN, TAG, 'drop core job reply without a numeric id');
      return;
    }
    const id = `${reply.id}`;
    const pending = this.coreJobs.get(id);
    if (pending === undefined) {
      return;
    }
    this.coreJobs.delete(id);
    clearTimeout(pending.timer);
    const why = reply.error === undefined ? ''
      : ` error=${reply.error.replace(/[\r\n]+/g, ' ').slice(0, 200)}`;
    if (pending.trace) this.diagLog.append(`core ${reply.error !== undefined ? 'failed' : 'end'}: ${pending.method}${why} elapsed=${Date.now() - pending.startedAt}ms`);
    if (reply.error !== undefined) {
      pending.reject(new Error(reply.error));
    } else {
      pending.resolve(reply.result === undefined ? 'null' : JSON.stringify(reply.result));
    }
  }

  /** RPC 问扩展数据面；没有 context 时按 unknown 处理。 */
  private probeVpn(expectedSession: string, boundOnly: boolean = false): Promise<VpnProbeResult> {
    const context = this.context;
    if (!context) {
      const unknown: VpnProbeResult = {
        known: false, sessionId: '', runTime: 0, tunnelReady: false,
        tunnelAlive: false, smartStopped: false
      };
      return Promise.resolve(unknown);
    }
    const anchor = TempWatchdog.bindingContext();
    return probeVpnExtension(anchor ?? context, expectedSession, anchor !== null, boundOnly);
  }

  private async bridgeOrError(method: string, payload: string): Promise<string> {
    try {
      return await this.callCoreAsync(method, payload);
    } catch (err) {
      return `error: ${(err as Error).message ?? JSON.stringify(err)}`;
    }
  }

  /**
   * 一次自检：把当前判定用的量和核心的 view/conns/logs 回执一起写进日志。
   * 界面空的时候跑一次，就能区分「没连上控制面」和「连上了但没数据」。
   */
  private async runSelfCheck(): Promise<string> {
    const lines: string[] = [];
    lines.push(`=== self check ${new Date().toISOString()} ===`);
    lines.push(`context=${this.context ? 'ok' : 'missing'} state=${this.vpn.state}`);
    lines.push(`control=${this.diagLog.readTiny('control.txt')}`);
    const viewText = await this.bridgeOrError('view', '{}');
    lines.push(`view=${viewText.slice(0, 400)}`);
    try {
      const parsed: Record<string, Object> = JSON.parse(viewText) as Record<string, Object>;
      const nodes = parsed.nodes as Object[];
      const providers = parsed.providers as Object[];
      const routes = parsed.routes as Object[];
      lines.push(`view counts: nodes=${nodes === undefined ? -1 : nodes.length}`
        + ` providers=${providers === undefined ? -1 : providers.length}`
        + ` routes=${routes === undefined ? -1 : routes.length}`
        + ` core=${String(parsed.core ?? '')}`);
    } catch (viewErr) {
      lines.push('view counts: parse failed');
    }
    lines.push(`conns=${(await this.bridgeOrError('conns', '{"on":true}')).slice(0, 400)}`);
    lines.push(`logs=${await this.bridgeOrError('logs', '{}')}`);
    const text = lines.join('\n');
    this.diagLog.append(`self check ->\n${text}`);
    return text;
  }

  /**
   * 结构化诊断：界面按项目一条条显示，不用人去读一大段文本。
   * 每一项都是「能独立判定对错」的量，出问题时一眼看出断在哪一层。
   */
  private async diagReport(summary: boolean = false): Promise<string> {
    const report: Record<string, Object> = {};
    // 完整导出会分配大字符串；启动过渡中不解绑，以免丢掉正在等的授权结果。
    if (!summary && this.vpn.state !== VpnState.starting) this.vpn.releaseObserverForExport();
    const state = this.vpn.state;
    const keepAlive = BowelKeepAlive.status();
    report.state = this.vpn.recovering ? 'recovering' : state;
    report.recovering = this.vpn.recovering || state === VpnState.degraded;
    report.controlState = this.vpn.control;
    report.planeState = state === VpnState.on ? 'healthy' : state;
    report.bgTask = keepAlive.state === 'active' ? 'running' : keepAlive.state;
    report.entryLaunch = this.diagLog.readTiny('EntryAbility-launch.json');
    // 普通状态页不等待完整故障采集、核心 job 或全文日志读取。
    if (summary) return JSON.stringify(report);

    // 控制面与数据面统一从 VpnController 读取
    report.status = state === VpnState.on ? 'running' : (state === VpnState.targetMissing ? state
      : (state === VpnState.starting || this.vpn.control === VpnState.on || this.vpn.recovering ? 'starting' : 'off'));
    report.vpnBinding = vpnExtensionBound();
    report.isRunning = state === VpnState.on;
    report.control = this.diagLog.readTiny('control.txt');
    // 长时任务与授权结果：任务由 BowelKeepAlive 统一持有，授权在 VpnController
    report.keepAlive = keepAlive;
    report.auth = this.vpn.auth;
    // 数据面：扩展逐阶段写在 data-plane.txt 里（create→listen→sendTun→ready），
    // 闪退前的最后阶段就从这里看；ext-exit 是扩展 onDestroy 的落点。
    report.dataPlane = this.diagLog.readTiny('data-plane.txt');
    report.extExit = this.diagLog.readTiny('ext-exit.txt');
    report.vpnEvents = this.diagLog.readTiny('vpn-events.log');
    report.tempLaunch = this.diagLog.readTiny('TempAbility-launch.json');
    report.systemFaults = await SystemFaultLog.report();
    report.diagnosticBuild = this.diagnosticBuild();
    const pending: PendingCoreJobView[] = [];
    for (const job of this.coreJobs.values()) {
      if (job.trace) pending.push({ method: job.method, elapsedMs: Date.now() - job.startedAt });
    }
    report.pendingCoreJobs = pending;

    let nodes = -1;
    let providers = -1;
    let routes = -1;
    let rules = -1;
    let exit = '';
    let core = '';
    let viewError = '';
    try {
      const parsed: Record<string, Object> = JSON.parse(await this.bridgeOrError('view', '{}')) as Record<string, Object>;
      const nodeList = parsed.nodes as Object[];
      nodes = nodeList === undefined ? -1 : nodeList.length;
      const provList = parsed.providers as Object[];
      providers = provList === undefined ? -1 : provList.length;
      const routeList = parsed.routes as Object[];
      routes = routeList === undefined ? -1 : routeList.length;
      rules = typeof parsed.ruleCount === 'number' ? parsed.ruleCount as number : -1;
      core = String(parsed.core ?? '');
      if (routeList !== undefined) {
        for (const item of routeList) {
          const row = item as Record<string, Object>;
          if (row.id === 'default') {
            exit = String(row.node ?? '');
          }
        }
      }
    } catch (err) {
      viewError = (err as Error).message ?? 'view parse failed';
    }
    report.nodes = nodes;
    report.providers = providers;
    report.routes = routes;
    report.rules = rules;
    report.exit = exit;
    report.core = core;
    report.viewError = viewError;

    let logCount = -1;
    let lastLog = '';
    const coreLogs = await this.bridgeOrError('logs', '{}');
    report.coreLogs = coreLogs;
    try {
      const logs = JSON.parse(coreLogs) as Object[];
      if (logs !== undefined) {
        logCount = logs.length;
        if (logs.length > 0) {
          const first = logs[0] as Record<string, Object>;
          lastLog = String(first.text ?? '');
        }
      }
    } catch (logErr) {
      logCount = -1;
    }
    report.logs = logCount;
    report.lastLog = lastLog.length > 120 ? lastLog.slice(0, 120) : lastLog;

    // 最近一次停止的原因：从诊断日志里倒着找状态迁移那几行
    let lastLost = '';
    try {
      const text = this.diagLog.read();
      if (text.length > 0) {
        const lines = text.split(DIAG_NL);
        for (let i = lines.length - 1; i >= 0; i--) {
          const line = lines[i];
          if (line.indexOf('vpn state: off (') >= 0) {
            lastLost = line;
            break;
          }
        }
      }
    } catch (scanErr) {
      lastLost = '';
    }
    report.lastLost = lastLost;
    return JSON.stringify(report);
  }

  private diagnosticBuild(): string {
    if (!this.context) return JSON.stringify({ error: 'context unavailable' });
    try {
      const bytes = this.context.resourceManager.getRawFileContentSync('diagnostic-build.json');
      let text = '';
      for (let i = 0; i < bytes.length; i++) text += String.fromCharCode(bytes[i]);
      return text;
    } catch (err) {
      return JSON.stringify({ error: 'build metadata unavailable' });
    }
  }

  getUniqueClassName(): string {
    return 'BowelPlugin';
  }

  onAttachedToEngine(binding: FlutterPluginBinding): void {
    this.attachedToEngine = true;
    // UI 在线时自动重连归 VpnController；划掉后由 TempAbility 看门狗接手。
    TempWatchdog.setUiAlive(true);
    this.channel = new MethodChannel(binding.getBinaryMessenger(), 'bowel/core');
    this.channel.setMethodCallHandler(this);
    hilog.info(DOMAIN, TAG, 'BowelPlugin attached to bowel/core');

    if (this.context) {
      // Bowel 的 Dart 依赖 bowel/shell（getPrefs 无 try/catch，缺了 AppState.load 会失败）。
      this.shellChannel = new MethodChannel(binding.getBinaryMessenger(), 'bowel/shell');
      this.shellChannel.setMethodCallHandler(
        new BowelShellPlugin(this.context,
          (): string => BowelPlugin.takePendingLink(),
          (): void => this.diagLog.append('app split saved; it applies on the next VPN start')));
      hilog.info(DOMAIN, TAG, 'BowelPlugin attached to bowel/shell');
    } else {
      hilog.warn(DOMAIN, TAG, 'UIAbilityContext unavailable, bowel/shell not attached');
    }

    this.subscribeVpnEvents();
  }

  /**
   * 官方事件 3：扩展 onCreate/onDestroy 广播的隧道已创建、启动失败、已停止。
   * 这里只做转发，状态迁移全在 VpnController 里。
   */
  private subscribeVpnEvents(): void {
    commonEventManager.createSubscriber({
      events: [EVENT_VPN_TUN_CREATED, EVENT_VPN_START_FAILED, EVENT_VPN_STOPPED, 'BOWEL_VPN_PLANE_HEALTH'],
      publisherBundleName: VPN_BUNDLE
    }).then((subscriber: commonEventManager.CommonEventSubscriber): void => {
      if (!this.attachedToEngine) {
        // detach 之后这个 Promise 才完成：不能再挂到一个已经销毁的引擎上
        commonEventManager.unsubscribe(subscriber, (err: BusinessError | null) => {});
        hilog.info(DOMAIN, TAG, 'dropping VPN subscriber created after detach');
        return;
      }
      this.vpnEvents = subscriber;
      commonEventManager.subscribe(subscriber,
        (err: BusinessError | null, data: commonEventManager.CommonEventData): void => {
          if (err) {
            hilog.warn(DOMAIN, TAG, 'VPN event error: %{public}s', err.message);
            return;
          }
          const session = this.eventSession(data);
          if (data.event === 'BOWEL_VPN_PLANE_HEALTH') {
            this.vpn.onPlaneReport(session, data.data ?? '', Number(data.parameters?.['ts']), data.parameters?.['rebuilding'] === true);
          } else if (data.event === EVENT_VPN_TUN_CREATED) {
            this.diagLog.vpn(session, 'event: VPN_TUN_CREATED');
            this.vpn.onTunCreated(session);
          } else if (data.event === EVENT_VPN_START_FAILED) {
            const why = typeof data.data === 'string' ? data.data : '';
            this.diagLog.vpn(session, `event: VPN_START_FAILED ${why}`);
            this.vpn.onStartFailed(session, why);
          } else if (data.event === EVENT_VPN_STOPPED) {
            this.diagLog.vpn(session, 'event: VPN_STOPPED');
            this.vpn.onStopped(session);
          }
        });
    }).catch((err: BusinessError) => {
      hilog.warn(DOMAIN, TAG, 'subscribe VPN events failed: %{public}s', JSON.stringify(err));
    });
  }

  /** 扩展广播里的会话 id；旧扩展没有这个字段时为空串，控制器会忽略。 */
  private eventSession(data: commonEventManager.CommonEventData): string {
    const parameters = data.parameters;
    if (parameters === undefined) {
      return '';
    }
    const value: Object | undefined = parameters['sessionId'] as Object | undefined;
    return typeof value === 'string' ? value as string : '';
  }

  private cancelJobs(): void {
    for (const pending of this.coreJobs.values()) {
      clearTimeout(pending.timer);
      pending.reject(new Error('core bridge detached'));
    }
    this.coreJobs.clear();
  }

  private keepAliveOnRemove: boolean = false;

  prepareUiRemoval(): boolean {
    // 连接意图在用户按下关闭时即撤销，不等异步 stop 完成。数据面暂时降级仍有 TUN。
    const task = BowelKeepAlive.status();
    const shadowReady = task.owner === 'TempAbility' && task.state === 'active';
    this.keepAliveOnRemove = this.vpn.control === VpnState.on && TempWatchdog.isWanted() && shadowReady;
    if (BowelPlugin.owner === this) {
      if (this.keepAliveOnRemove) TempWatchdog.setUiAlive(false);
      this.diagLog.vpn(this.vpn.session,
        `UI handoff owner=${task.owner} task=${task.state} shadowReady=${shadowReady} keepAliveOnRemove=${this.keepAliveOnRemove} bound=${vpnExtensionBound()}`);
    }
    return this.keepAliveOnRemove;
  }

  onDetachedFromEngine(binding: FlutterPluginBinding): void {
    this.diagLog.append('plugin detach: begin');
    this.afterEstablish = null;
    this.attachedToEngine = false;
    const ownsBridge = BowelPlugin.owner === this;
    if (ownsBridge) BowelPlugin.owner = null;
    if (!BowelPlugin.owner) TempWatchdog.setUiAlive(false);
    this.cancelJobs();
    this.net.cancelPreparation();
    this.vpn.dispose();
    if (ownsBridge && !this.keepAliveOnRemove) {
      this.diagLog.append('plugin detach: native begin');
      try {
        entry.detachBridge();
        this.diagLog.append('plugin detach: native end');
      } catch (err) {
        hilog.warn(DOMAIN, TAG, 'detachBridge failed: %{public}s', JSON.stringify(err));
      }
    }
    if (this.channel) {
      this.channel.setMethodCallHandler(null);
      this.channel = null;
    }
    if (this.shellChannel) {
      this.shellChannel.setMethodCallHandler(null);
      this.shellChannel = null;
    }
    if (this.vpnEvents) {
      commonEventManager.unsubscribe(this.vpnEvents, (err: BusinessError | null) => {});
      this.vpnEvents = null;
    }
    this.diagLog.append('plugin detach: end');
    hilog.info(DOMAIN, TAG, 'BowelPlugin detached');
  }

  async onMethodCall(call: MethodCall, result: MethodResult): Promise<void> {
    switch (call.method) {
      case 'start':
        try {
          await this.startBridge();
          // 冷启动必须由本应用扩展确认会话，其他 VPN 的相同地址不能冒认。
          if (!(await this.vpn.adopt(TempWatchdog.session(), TempWatchdog.healthyTs, TempWatchdog.boundSession))) {
            BowelPlugin.setBridgeVpnStatus('', 'off', '');
          }
          result.success(true);
        } catch (err) {
          hilog.error(DOMAIN, TAG, 'startBridge failed: %{public}s',
            (err as Error).message ?? JSON.stringify(err));
          result.error('BRIDGE_START_FAILED', (err as Error).message, null);
        }
        break;

      case 'call':
        // Dart 每几秒就会打一次 view/logs：借这些现成的调用点核对一次承载，
        // 不新增定时器。承载没了就记一笔并落 off，界面不再一直「已连接」。
        this.maybeDetectLoss();
        try {
          const method = (call.argument('method') as string | undefined) ?? '';
          const payload = (call.argument('payload') as string | undefined) ?? '{}';
          const out = await this.callCoreAsync(method, payload);
          result.success(out);
        } catch (err) {
          const message = (err as Error).message ?? JSON.stringify(err);
          hilog.error(DOMAIN, TAG, 'callBridge failed: %{public}s', message);
          // 核心不在线时不要把 "dial tcp 127.0.0.1:19090: connect: connection
          // refused" 这种内部地址原样弹给用户；换成一句人话，让界面自己
          // 去重试或提示。判据只看控制面：隧道还在时控制端口也可能已经拒连。
          const coreDown = message.indexOf('connection refused') >= 0
            || message.indexOf('dial tcp') >= 0;
          if (coreDown) {
            this.diagLog.append(`core network unreachable: ${message}`);
            result.error('CORE_DOWN', '核心还没就绪，正在重新拉起', null);
            return;
          }
          result.error('CALL_FAILED', message, null);
        }
        break;

      case 'diagLog':
        result.success(this.diagLog.read());
        break;

      case 'diagClear':
        try {
          const cleared = await this.callCoreAsync('clearLogs', '{}');
          if (cleared !== 'true') throw new Error('core log clear failed');
          await SystemFaultLog.clear();
          if (!this.diagLog.clear()) throw new Error('diagnostic log clear failed');
          result.success(true);
        } catch (err) {
          result.error('DIAG_CLEAR_FAILED', (err as Error).message, null);
        }
        break;

      case 'diagReport':
        try {
          result.success(await this.diagReport(call.argument('summary') === true));
        } catch (err) {
          result.error('DIAG_REPORT_FAILED', (err as Error).message, null);
        }
        break;

      case 'selfCheck':
        try {
          result.success(await this.runSelfCheck());
        } catch (err) {
          result.error('SELF_CHECK_FAILED', (err as Error).message, null);
        }
        break;

      case 'setVPN': {
        const on = (call.argument('on') as boolean | undefined) ?? false;
        const intent = ++this.keepAliveIntent;
        if (!on) {
          TempWatchdog.stop();
          BowelKeepAlive.stop().catch((err: Error): void => {
            this.diagLog.append(`taskKeeping stop failed: ${err?.message ?? 'unknown error'}`);
          });
        }
        try {
          const ok = on ? await this.vpn.start() : await this.vpn.stop();
          if (intent === this.keepAliveIntent && (!on || (!ok && this.vpn.state === VpnState.off))) {
            await BowelKeepAlive.stop();
          }
          result.success(ok);
        } catch (err) {
          const msg = (err as Error)?.message ?? 'establish failed';
          hilog.error(DOMAIN, TAG, 'setVPN(%{public}s) failed: %{public}s', on ? 'true' : 'false', msg);
          result.error('SET_VPN_FAILED', msg, null);
        }
        break;
      }

      default:
        result.notImplemented();
        break;
    }
  }

  /**
   * 状态变化的唯一出口：翻译成核心认识的四个状态串（on/off/connecting/
   * disconnecting），推给 Dart 与核心，并同步桌面卡片与网络监听。
   */
  // 只推迟可选的 VM 回收，不拦截系统切后台或主动关停。
  private afterEstablish: (() => void) | null = null;

  deferTrimUntilEstablished(trim: () => void): boolean {
    if (this.vpn.state !== VpnState.starting) return false;
    this.afterEstablish = trim;
    return true;
  }

  private boundSession: string = '';

  private onVpnState(state: VpnState, detail: string): void {
    if (state !== VpnState.starting && this.afterEstablish !== null) {
      const trim = this.afterEstablish;
      this.afterEstablish = null;
      setTimeout(trim, 0);
    }
    const connected = this.vpn.control === VpnState.on;
    if (!connected) TempWatchdog.pausePreview();
    const recovering = !connected && this.vpn.recovering;
    const status = connected ? state : (recovering || state === VpnState.starting ? 'connecting'
      : (state === VpnState.off ? 'off' : 'disconnecting'));
    this.diagLog.append(`vpn state: ${recovering ? 'recovering' : state}${detail.length > 0 ? ` (${detail})` : ''}`);
    if (BowelPlugin.owner === this) {
      if (connected) BowelPlugin.bridgeVpnSession = this.vpn.session;
      else if (state === VpnState.off) BowelPlugin.bridgeVpnSession = '';
    }
    try {
      entry.setVpnStatus(detail === 'L3' ? 'rebuilding' : status, recovering ? `vpn_recovering:${detail}` : (state === VpnState.off ? detail : ''));
    } catch (err) {
      hilog.warn(DOMAIN, TAG, 'setVpnStatus failed: %{public}s', JSON.stringify(err));
    }
    this.publishCardStatus(connected ? '' : detail);
    if (connected && this.boundSession === this.vpn.session) {
      if (state === VpnState.on) this.startBgTask(true);
      return;
    }
    this.boundSession = connected ? this.vpn.session : '';
    if (connected) {
      BowelKeepAlive.vpnConnected();
      // armBgTask 在系统 VPN 隧道建立后即可打开预览，不等待探测全部完成。
      this.startBgTask(connected);
    } else if (recovering || state === VpnState.starting) {
      BowelKeepAlive.vpnRecovering();
      // 已有可用配置，且尚未弹出授权窗口。无 Provider 不会进入 starting。
      if (state === VpnState.starting && this.context) this.startBgTask(false);
    } else if (state === VpnState.off) {
      ++this.keepAliveIntent;
      TempWatchdog.stop();
      BowelKeepAlive.stop().catch((err: Error): void => {
        this.diagLog.append(`taskKeeping stop failed: ${err?.message ?? 'unknown error'}`);
      });
    }
  }

  /**
   * 承载与数据面复核：只在 `VpnState.on` 时查，3 秒节流。
   *
   * 扩展被系统静默回收时不会走 onDestroy，`EVENT_VPN_STOPPED` 也不会来，
   * 界面就会一直显示「已连接」。控制器先用系统网络里的 VPN 承载判断，
   * 承载还在时再按 15 秒间隔走 RPC 问扩展的数据面。
   */
  private maybeDetectLoss(): void {
    if (this.vpn.control !== VpnState.on) {
      return;
    }
    const now = Date.now();
    if (now - this.lastBearerCheck < 3000) {
      return;
    }
    this.lastBearerCheck = now;
    this.vpn.verifyAlive().then((): void => {
      this.publishCardStatus('');
    }).catch((err: Error): void => {
      this.diagLog.append(`vpn alive check failed: ${err?.message ?? 'unknown error'}`);
    });
  }

  /** 官方 continuousTask 优先交给 TempAbility；EntryAbility 任务只作当前进程兜底。 */
  private startBgTask(previewReady: boolean = false): void {
    const context = this.context;
    if (!context) {
      this.diagLog.append('bg task: no UIAbilityContext');
      return;
    }
    this.armBgTask(context, this.keepAliveIntent, previewReady).catch((err: Error): void => {
      this.diagLog.append(`bg task start failed: ${err?.message ?? 'unknown error'}`);
    });
  }

  private async armBgTask(context: common.UIAbilityContext, intent: number, previewReady: boolean): Promise<void> {
    const session = this.vpn.session;
    const starting = this.vpn.control === VpnState.starting;
    const armed = await TempWatchdog.arm(context, session, starting,
      (message: string): void => this.diagLog.vpn(session, message), previewReady);
    if (intent !== this.keepAliveIntent || !TempWatchdog.isWanted() || session !== this.vpn.session) return;
    if (armed) {
      this.diagLog.append(`bg task: TempAbility watchdog active session=${session}`);
    } else if (TempWatchdog.isUiAlive()) {
      const active = await BowelKeepAlive.start(context, true);
      this.diagLog.append(`bg task: fallback owner=${BowelKeepAlive.status().owner} active=${active}`);
    }
    // 每次连接只在 ready 时保留一次绑定，不能在等授权或上滑时冷探测。
    if (!starting && intent === this.keepAliveIntent && TempWatchdog.isWanted() &&
      this.vpn.control === VpnState.on && this.vpn.session === session && TempWatchdog.isUiAlive()) {
      const probe = await this.probeVpn(session);
      this.diagLog.vpn(session, `VPN binding alive=${probe.tunnelAlive} anchor=${TempWatchdog.bindingContext() !== null}`);
    }
  }

  /** 启动 Go 桥接；UI 与 TempAbility 都传同一个静态回调。 */
  private async startBridge(): Promise<void> {
    const context = this.context;
    if (!context) {
      throw new Error('UIAbilityContext unavailable');
    }
    const dir = BowelPlugin.startBridgeCore(context);
    const old = BowelPlugin.owner;
    BowelPlugin.owner = this;
    if (old && old !== this) {
      old.cancelJobs();
      old.net.cancelPreparation();
      old.vpn.dispose();
    }
    this.diagLog.append(`startBridge ok: dir=${dir}`);
    hilog.info(DOMAIN, TAG, 'bridge started, dir=%{public}s', dir);
  }

  private static startBridgeCore(context: common.UIAbilityContext): string {
    const dir = BowelPlugin.ensureFilesDir(context);
    BowelPlugin.copyBundledGeo(context, dir);
    // 按 UID 匹配的应用路由规则在鸿蒙不可用，显式关闭。
    entry.setAppRules(false);
    const code = entry.startBridge(dir, BowelPlugin.emit);
    if (code !== 0) {
      throw new Error(`startBridge returned ${code}`);
    }
    return dir;
  }

  /** filesDir 由系统创建，但 Go 的 provider.Open 不会替我们建目录 */
  private static ensureFilesDir(context: common.UIAbilityContext): string {
    const dir = context.filesDir;
    let exists = false;
    try {
      exists = fileIo.accessSync(dir);
    } catch (err) {
      hilog.warn(DOMAIN, TAG, 'accessSync(filesDir) failed: %{public}s', JSON.stringify(err));
    }
    if (!exists) {
      try {
        fileIo.mkdirSync(dir);
      } catch (err) {
        if (!fileIo.accessSync(dir)) {
          throw new Error(`create filesDir failed: ${JSON.stringify(err)}`);
        }
      }
    }
    return dir;
  }

  /** 随包 Geo 文件（资源线放在 resources/rawfile/geo/）复制到 filesDir。 */
  private static copyBundledGeo(context: common.UIAbilityContext, dir: string): void {
    const names: string[] = ['GeoSite.dat', 'GeoIP.dat'];
    for (const name of names) {
      const target = `${dir}/${name}`;
      try {
        if (fileIo.accessSync(target)) {
          continue;
        }
      } catch (err) {
        // 不存在就走复制流程
      }
      let raw: Uint8Array | null = null;
      try {
        raw = context.resourceManager.getRawFileContentSync(`geo/${name}`);
      } catch (err) {
        hilog.warn(DOMAIN, TAG, 'bundled geo/%{public}s unavailable: %{public}s',
          name, JSON.stringify(err));
        continue;
      }
      if (raw === null || raw.length === 0) {
        hilog.warn(DOMAIN, TAG, 'bundled geo/%{public}s is empty', name);
        continue;
      }

      try {
        const file = fileIo.openSync(target,
          fileIo.OpenMode.CREATE | fileIo.OpenMode.WRITE_ONLY | fileIo.OpenMode.TRUNC);
        try {
          fileIo.writeSync(file.fd, raw.buffer as ArrayBuffer);
        } finally {
          fileIo.closeSync(file);
        }
        hilog.info(DOMAIN, TAG, 'copied bundled geo %{public}s to filesDir', name);
      } catch (err) {
        hilog.warn(DOMAIN, TAG, 'copy bundled geo %{public}s failed: %{public}s',
          name, JSON.stringify(err));
        try {
          fileIo.unlinkSync(target);
        } catch (unlinkErr) {
          // 清理失败不影响启动
        }
      }
    }
  }

  /** 把当前 VPN 状态推给桌面卡片；没有卡片时是空操作。 */
  private publishCardStatus(detail: string): void {
    if (this.context) {
      const state = this.vpn.state;
      const note = this.vpn.control === VpnState.on && state !== VpnState.on ? state : detail;
      publishCard(this.context, state === VpnState.on, note);
    }
  }
}