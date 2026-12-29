import VpnExtensionAbility from '@ohos.app.ability.VpnExtensionAbility';
import vpnExtension from '@ohos.net.vpnExtension';
import connection from '@ohos.net.connection';
import Want from '@ohos.app.ability.Want';
import commonEventManager from '@ohos.commonEventManager';
import { BusinessError } from '@ohos.base';
import hilog from '@ohos.hilog';
import { fileIo } from '@kit.CoreFileKit';
import process from '@ohos.process';
import entry from 'libentry.so';
import { rpc } from '@kit.IPCKit';
import { VpnIpcHost, VpnServiceStub } from '../plugins/VpnIpc';
import {
  EVENT_VPN_TUN_CREATED,
  EVENT_VPN_START_FAILED,
  EVENT_VPN_STOPPED
} from '../plugins/VpnEvents';

const DOMAIN = 0x0001;
const TAG = 'BowelVpnAbility';
const SELF_BUNDLE = 'com.oboo.bowel.ohos';

/** destroy 可能被主进程仍持有的 tun fd 卡住；超过这个时间就强退 :vpn。 */
const DESTROY_WATCHDOG_MS = 5000;
const STOP_EXIT_DELAY_MS = 100;
/** 等 Go 侧 mihomo 在扩展进程里真正起来的上限；超时按启动失败处理。 */
const CORE_READY_TIMEOUT_MS = 8000;
const EVENT_VPN_PLANE_HEALTH = 'BOWEL_VPN_PLANE_HEALTH';
const HEALTH_POLL_MS = 1000;
const REPORT_MS = 2000;
const TRANSIENT_DEGRADED_MAX_AGE_MS = 2 * REPORT_MS;
const REBUILD_COOLDOWN_MS = 31000;
const NETWORK_WINDOW_MS = 3000;
const MAX_NETWORK_WINDOW_MS = 5000;
const FLAP_HOLD_MS = 10000;

interface PlaneEvents {
  seq: number;
  events: string[];
}

interface PlaneHealth extends PlaneEvents {
  ts: number;
  state: string;
  action: string;
  degradedAt?: number;
}

interface PlaneNetwork {
  interface: string;
  servers: string[];
  netId: number;
}

/**
 * vNIC 的 MTU 合法区间。官方 `@ohos.net.vpnExtension.VpnConfig.mtu` 声明为 [576,1500]，
 * 而 Android 侧的默认值往往更长，必须在此夹取，否则要么被系统判为非法参数
 * （VPN 建链失败），要么得到一个与实际链路（1500）不匹配的网卡 MTU —— 超过 vNIC MTU 的
 * 下行报文会被内核丢弃，表现为「部分网站 TLS 握手/大响应卡死」。
 */
const MTU_MIN = 576;
const MTU_MAX = 1500;
const MTU_DEFAULT = 1500;

/** NetAddress.family：1 = IPv4，2 = IPv6 */
const FAMILY_IPV4 = 1;
const FAMILY_IPV6 = 2;

// 与 NekoBox / TunBox 的鸿蒙实现一致。不能沿用 Android 的 198.18.0.1/30：
// 198.18.0.0/16 是 mihomo 的 fake-ip 池，TUN 地址和 DNS 落进去后与 fake
// 地址共用一条路由表项，而鸿蒙 vNIC 不像 Android TUN 那样是 NOARP 设备。
const DEFAULT_IPV4_ADDRESS = '172.19.0.1';
const DEFAULT_IPV4_PREFIX = 30;
const DEFAULT_IPV6_PREFIX = 126;
const VPN_INTERFACE = 'vpn-tun';

interface AccessControlJson {
  enable?: boolean;
  mode?: string;
  acceptList?: string[];
  rejectList?: string[];
}

interface VpnOptionsJson {
  enable?: boolean;
  port?: number;
  ipv4Address?: string;
  ipv6Address?: string;
  accessControl?: AccessControlJson;
  routeAddress?: string[];
  routeMode?: string;
  dnsServerAddress?: string;
  mtu?: number;
}

/** 解析后的 CIDR（地址 + 前缀 + 地址族） */
interface Cidr {
  address: string;
  prefixLength: number;
  family: number;
}

/** 把 "10.0.0.0/8" / "fdfe:dcba:9876::1/126" 解析为 Cidr，非法输入返回 null */
function parseCidr(value: string, defaultPrefix: number): Cidr | null {
  const text = value.trim();
  if (text.length === 0) {
    return null;
  }
  const parts = text.split('/');
  const address = parts[0].trim();
  let family = 0;
  let maxPrefix = 0;
  if (address.indexOf(':') >= 0) {
    family = FAMILY_IPV6;
    maxPrefix = 128;
  } else if (address.indexOf('.') >= 0) {
    family = FAMILY_IPV4;
    maxPrefix = 32;
  } else {
    return null;
  }
  let prefixLength = defaultPrefix;
  if (parts.length > 1) {
    const parsed = Number.parseInt(parts[1].trim(), 10);
    if (!Number.isNaN(parsed)) {
      prefixLength = parsed;
    }
  }
  if (prefixLength < 0 || prefixLength > maxPrefix) {
    prefixLength = defaultPrefix;
  }
  return { address: address, prefixLength: prefixLength, family: family };
}

/** 组装单条 vNIC 路由（默认路由即前缀为 0 的路由） */
function buildRoute(cidr: Cidr, gateway: string): connection.RouteInfo {
  return {
    interface: VPN_INTERFACE,
    destination: {
      address: { address: cidr.address, family: cidr.family },
      prefixLength: cidr.prefixLength
    },
    gateway: { address: gateway, family: cidr.family },
    hasGateway: true,
    isDefaultRoute: cidr.prefixLength === 0
  };
}

/** 只取系统选择的非 VPN 默认网，通知中的句柄可能已失效。 */
class PlaneNetworkMonitor {
  private watch: connection.NetConnection | null = null;
  private registered: boolean = false;
  private active: boolean = false;
  private revision: number = 0;
  private timer: number = -1;
  private batchAt: number = -1;
  private applied: PlaneNetwork | null = null;
  private appliedAt: number = 0;
  private lastSwitch: number = -1;
  private holdUntil: number = 0;

  start(): void {
    this.active = true;
    this.listen();
    // 每个新核心都要重新同步动态 DNS，即使网卡和上次一样。
    this.refresh();
  }

  stop(): void {
    this.active = false;
    ++this.revision;
    if (this.timer >= 0) clearTimeout(this.timer);
    this.timer = -1;
    this.batchAt = -1;
    this.applied = null;
    const watch = this.watch;
    this.watch = null;
    if (watch && this.registered) this.release(watch);
    this.registered = false;
  }

  private release(watch: connection.NetConnection): void {
    try {
      watch.unregister((err: BusinessError) => {
        if (err) hilog.warn(DOMAIN, TAG, 'plane network unregister failed');
      });
    } catch (err) {
      hilog.warn(DOMAIN, TAG, 'plane network unregister failed');
    }
  }

  private listen(): void {
    try {
      const watch = connection.createNetConnection();
      const moved = (): void => {
        if (this.watch === watch) this.changed();
      };
      watch.on('netAvailable', moved);
      watch.on('netLost', moved);
      watch.on('netUnavailable', moved);
      watch.on('netCapabilitiesChange', moved);
      watch.on('netConnectionPropertiesChange', moved);
      this.watch = watch;
      watch.register((err: BusinessError) => {
        if (this.watch !== watch) {
          // onDestroy 可能先于注册回执，旧回调不能接管下一轮监听。
          if (!err) this.release(watch);
          return;
        }
        if (err) {
          this.watch = null;
          this.changed();
        } else {
          this.registered = true;
        }
      });
    } catch (err) {
      this.watch = null;
      this.changed();
    }
  }

  /** 末次通知后 3s，持续通知时最长 5s。期间撤销所有旧的异步复核。 */
  private changed(): void {
    const now = Date.now();
    if (this.batchAt < 0) this.batchAt = now;
    this.schedule(Math.min(now + NETWORK_WINDOW_MS, this.batchAt + MAX_NETWORK_WINDOW_MS));
  }

  private schedule(due: number): void {
    const revision = ++this.revision;
    if (this.timer >= 0) clearTimeout(this.timer);
    this.timer = setTimeout((): void => {
      if (revision !== this.revision) return;
      this.timer = -1;
      this.batchAt = -1;
      if (!this.watch) this.listen();
      this.refresh();
    }, Math.max(0, due - Date.now()));
  }

  private async read(confirm: boolean): Promise<PlaneNetwork | null> {
    try {
      const net = await connection.getDefaultNet();
      const empty: PlaneNetwork = { interface: '', servers: [], netId: 0 };
      if (net.netId <= 0) return empty;
      const props = await connection.getConnectionProperties(net);
      const name = props.interfaceName ?? '';
      if (!name || name === 'lo' || name.includes('vpn') || name.startsWith('tun')) return empty;
      if (confirm) {
        const caps = await connection.getNetCapabilities(net);
        const flags = caps.networkCap;
        if (caps.bearerTypes.includes(connection.NetBearType.BEARER_VPN) ||
          (flags && (!flags.includes(connection.NetCap.NET_CAPABILITY_VALIDATED) ||
          flags.includes(connection.NetCap.NET_CAPABILITY_CHECKING_CONNECTIVITY) ||
          flags.includes(connection.NetCap.NET_CAPABILITY_PORTAL)))) return null;
      }
      const latest = await connection.getDefaultNet();
      if (latest.netId !== net.netId) return null;
      const servers: string[] = [];
      for (const dns of props.dnses ?? []) {
        const address = dns.address ?? '';
        if (address && !address.includes(':') && !servers.includes(`${address}:53`)) {
          servers.push(`${address}:53`);
        }
      }
      return { interface: name, servers: servers, netId: net.netId };
    } catch (err) {
      return null;
    }
  }

  private async refresh(): Promise<void> {
    const revision = this.revision;
    const net = await this.read(false);
    if (!this.active || revision !== this.revision) return;
    if (!net) {
      this.changed();
      return;
    }
    const payload = JSON.stringify(net);
    if (this.applied && payload === JSON.stringify(this.applied)) return;
    const now = Date.now();
    const previous = this.applied?.interface ?? '';
    const switched = (previous === 'wlan0' && net.interface === 'rmnet0') ||
      (previous === 'rmnet0' && net.interface === 'wlan0');
    if (switched && this.lastSwitch >= 0 && now - this.lastSwitch < FLAP_HOLD_MS) {
      // 快速折返时延后再读真实默认网，断网和从断网恢复不受滞后窗口限制。
      this.holdUntil = this.lastSwitch + FLAP_HOLD_MS;
      this.schedule(this.holdUntil);
      return;
    }
    try {
      entry.callBridge('planeNetwork', payload);
      this.applied = net;
      this.appliedAt = now;
      if (switched) this.lastSwitch = now;
    } catch (err) {
      this.changed();
    }
  }

  /** 必须仍是产生该请求时已同步的出口。复核期间换网、停机或出现风暴都放弃本次 L3。 */
  async canRebuild(ts: number): Promise<boolean> {
    const applied = this.applied;
    if (!applied || !applied.interface || ts < this.appliedAt || this.timer >= 0 ||
      !this.registered || Date.now() < this.holdUntil) return false;
    const revision = this.revision;
    const net = await this.read(true);
    if (!this.active || this.revision !== revision || !net) return false;
    if (JSON.stringify(net) !== JSON.stringify(applied)) {
      this.changed();
      return false;
    }
    return true;
  }
}

export default class BowelVpnAbility extends VpnExtensionAbility implements VpnIpcHost {
  private service: VpnServiceStub | null = null;
  private vpnConnection: vpnExtension.VpnConnection | null = null;
  private sessionId: string = '';
  private startCallTs: number = 0;
  private tunFd: number = 0;
  /** 隧道是否已就绪；由建链成功与停止收尾设置，不写任何心跳文件。 */
  private running: boolean = false;
  private startedAt: number = Date.now();
  private stopping: boolean = false;
  private exitScheduled: boolean = false;
  private destroyWatchdogId: number = -1;
  /** 主进程不在后，数据面是否已经搬进本扩展进程（Go 核心 + TUN）。 */
  private selfOwned: boolean = false;
  private selfHealing: boolean = false;
  /** 本进程是否已调用过 entry.startBridge（native 侧不便重入）。 */
  private bridgeReady: boolean = false;
  private setupTask: Promise<void> | null = null;
  private dataPlaneStop: Promise<void> | null = null;
  private vpnConfig: string | undefined = undefined;
  private network: PlaneNetworkMonitor = new PlaneNetworkMonitor();
  private healthTimer: number = -1;
  private planeStarted: number = 0;
  private readyAt: number = 0;
  private report: PlaneHealth | null = null;
  private lastEvent: number = -1;
  private publishedState: string = '';
  private publishedAt: number = 0;
  private publishedTs: number = -1;
  private rebuilding: boolean = false;
  private rebuildAfter: number = 0;
  private l3StartedAt: number = 0;
  private l3Seq: number = -1;
  private rebuildReason: string = '';

  onCreate(want: Want): Promise<void> {
    this.sessionId = (want.parameters?.['sessionId'] as string | undefined) ?? '';
    this.startCallTs = (want.parameters?.['startCallTs'] as number | undefined) ?? 0;
    this.trace('onCreate: begin');
    const config = want.parameters?.['vpnConfig'] as string | undefined;
    // 系统冷连接可能不保留自定义探测参数；没有启动会话和配置就不取得 VPN 资源。
    if (want.parameters?.['bowel_probe'] === true || (this.sessionId.length === 0 && !config)) {
      this.stopping = true;
      hilog.info(DOMAIN, TAG, 'probe found no live extension; exiting without changing VPN state');
      process.exit(0);
      return Promise.resolve();
    }
    this.vpnConfig = config;
    this.setupTask = this.setup();
    return this.setupTask;
  }

  private async setup(): Promise<void> {
    try {
      if (this.stopping) {
        return;
      }
      const configParam = this.vpnConfig;
      if (!configParam) {
        throw new Error('vpnConfig parameter is missing');
      }
      const options: VpnOptionsJson = JSON.parse(configParam);
      const config = this.buildVpnConfig(options);
      // 配置校验通过后才取得连接，create 成功后才允许销毁它。
      const conn = vpnExtension.createVpnConnection(this.context);

      // 出站由扩展进程保护，blockedApplications 和绑定物理网卡一并防回环。
      // 官方未约定它必须早于 create()，因此先尝试一次；失败则在 create() 之后重试。
      const protectedBeforeCreate = await this.tryProtectProcessNet(conn);
      if (!protectedBeforeCreate) {
        hilog.warn(DOMAIN, TAG, 'protectProcessNet before create failed, will retry after create');
      }
      if (this.stopping) {
        hilog.info(DOMAIN, TAG, 'extension destroyed before TUN create');
        return;
      }

      this.trace('establish: call VpnConnection.create');
      const tunFd = await conn.create(config);
      this.trace('establish: callback');
      this.vpnConnection = conn;
      this.tunFd = tunFd;
      if (this.stopping) {
        await this.destroyConnection();
        return;
      }
      this.dpStage('created', `tunFd=${tunFd}`);
      hilog.info(DOMAIN, TAG,
        'VPN TUN created, tunFd=%{public}d mtu=%{public}d routes=%{public}d ipv6=%{public}s',
        tunFd, config.mtu ?? MTU_DEFAULT, config.routes?.length ?? 0,
        config.isIPv6Accepted ? 'on' : 'off');

      if (!protectedBeforeCreate && !(await this.tryProtectProcessNet(conn))) {
        // 未保护进程时核心出站连接会被系统再次送回 vpn-tun，形成回环；
        // 这里只告警不中断：部分机型 API < 22 无此能力，仍需依赖 fd 侧兜底。
        hilog.error(DOMAIN, TAG, 'protectProcessNet unavailable: traffic loop protection is degraded');
      }
      if (this.stopping) {
        throw new Error('VPN extension is stopping');
      }

      // 数据面留在本扩展进程里，不再把 fd 交给主进程。
      //
      // 依据（上游设计原话）：`bridge.go:5` 写着 "mihomo itself lives in
      // the tunnel package, in the extension"；`bridge.connect()` 用
      // `mihomo.NewUnix(dir/c.sock)` 通过 unix socket 连扩展里的 mihomo。
      // 官方的分工也是这个：VpnExtensionAbility 持有 VpnConnection 与隧道，
      // 控制面通过 c.sock 与扩展里的 mihomo 通信。
      //
      // 把 fd 交给主进程的旧做法，让数据面绑在主进程上：主进程被系统回收，
      // TUN 就没人读，「后台自动关 VPN」由此而来，任何保活参数都救不回来。
      const dataPlaneReady = await this.startDataPlane(tunFd);
      if (!dataPlaneReady) {
        // 数据面起不来就直接失败退出，不能留一个「连着但不转发」的壳。
        throw new Error('data plane did not start in the extension process');
      }
      // 必须先确认 Go 侧 mihomo 真的起来了，再宣告 running / 发 TUN_CREATED。
      //
      // fd 是异步交给 Go 的：`go startTunnel(fd)` 还要读 config.yaml、起 hub、
      // 在 dir/c.sock 上监听控制器。如果这时就写 running，主进程会立刻
      // setVpnStatus('on') → bridge.connect() → `mihomo.NewUnix(c.sock)`
      // 连不上（refresh 重试 20 次≈6 秒后放弃），结果就是：
      // 隧道其实在跑（流量通），但主进程的 client 是 nil——
      // UI 完全没有数据、后续切节点/测速全部作用在空对象上。
      if (!(await this.waitCoreRunning(CORE_READY_TIMEOUT_MS))) {
        throw new Error('data plane did not become ready in time');
      }
      if (this.stopping) {
        throw new Error('VPN extension is stopping');
      }

      // 先置 running 再发事件：主进程收到事件后可能立刻 RPC 复核，
      // getTunnelReady 必须已经能看到本轮隧道。
      this.running = true;
      this.dpStage('ready', `tunFd=${tunFd}`);
      this.startMonitoring();
      this.trace('publish TUN_CREATED: begin');
      commonEventManager.publish(EVENT_VPN_TUN_CREATED, {
        code: tunFd,
        data: tunFd.toString(),
        parameters: {
          'sessionId': this.sessionId
        }
      }, (err: BusinessError | null) => {
        this.trace(`publish TUN_CREATED: callback ok=${!err} code=${err?.code ?? 0}`);
        if (err) {
          hilog.error(DOMAIN, TAG, 'publish TUN_CREATED error: %{public}s', JSON.stringify(err));
        }
      });
    } catch (err) {
      const failure = err as BusinessError;
      const code = failure?.code;
      const message = failure?.message ?? 'establish failed';
      if (this.stopping) {
        // onDestroy 等待本轮 setup 完成后统一清理，不重复停止或发送失败事件。
        hilog.info(DOMAIN, TAG, 'setup interrupted by onDestroy: %{public}s', message);
        return;
      }
      hilog.error(DOMAIN, TAG, 'setup VPN failed: %{public}s', message);
      const why = code === 2203002 || message.toLowerCase().indexOf('vpn exist already') >= 0
        ? 'vpn_slot_busy' : (typeof code === 'number' ? `${code}: ${message}` : message);
      this.running = false;
      this.stopMonitoring();
      if (this.rebuilding) this.trace(`L3: setup failed elapsedMs=${this.l3ElapsedMs()} seq=${this.l3Seq}`);
      // 启动链路任何一步失败都要先停掉 Go 数据面，再回收已建立的 vNIC，
      // 避免系统侧残留一个没有核心接管的 VPN，或核心残留一个旧 fd。
      this.armDestroyWatchdog();
      try {
        await this.stopDataPlane();
        await this.destroyConnection();
        if (!this.stopping) this.disarmDestroyWatchdog();
      } catch (cleanupErr) {
        this.trace('setup cleanup failed');
      }
      if (this.stopping) return;
      try {
        this.publishStartFailed(why);
      } finally {
        this.failAndExit();
      }
    }
  }

  private l3ElapsedMs(): number {
    return this.l3StartedAt > 0 ? Math.max(0, Date.now() - this.l3StartedAt) : 0;
  }

  private startMonitoring(): void {
    this.readyAt = Date.now();
    this.report = null;
    this.publishedState = '';
    this.network.start();
    if (this.rebuilding) {
      this.rebuilding = false;
      this.rebuildAfter = this.readyAt + REBUILD_COOLDOWN_MS;
      const reason = this.rebuildReason === 'L3' ? 'L3' : 'core';
      this.trace(`${reason}: ready elapsedMs=${this.l3ElapsedMs()} seq=${this.l3Seq}`);
      this.l3StartedAt = 0;
      this.l3Seq = -1;
      this.rebuildReason = '';
    }
    if (this.healthTimer < 0) {
      this.healthTimer = setInterval((): void => this.pollHealth(), HEALTH_POLL_MS);
    }
  }

  private stopMonitoring(): void {
    if (this.healthTimer >= 0) clearInterval(this.healthTimer);
    this.healthTimer = -1;
    this.network.stop();
  }

  /** 本进程 Go 主动生成快照。重复读取、空对象和调用失败均不能刷新报告时间。 */
  private pollHealth(): void {
    if (this.stopping) return;
    if (this.rebuilding) {
      this.publishHealth('degraded');
      return;
    }
    if (!this.running) return;
    let next: PlaneHealth | null = null;
    try {
      const current: PlaneHealth = JSON.parse(entry.callBridge('planeHealth', '{}'));
      if (current && Number.isSafeInteger(current.seq) && current.seq > (this.report?.seq ?? -1) &&
        Number.isSafeInteger(current.ts) && current.ts >= (this.report?.ts ?? this.planeStarted) &&
        current.ts <= Date.now() && (current.state === 'healthy' || current.state === 'verifying' ||
        current.state === 'target_missing' || current.state === 'degraded') && (current.degradedAt === undefined ||
        (Number.isSafeInteger(current.degradedAt) && current.degradedAt > 0 && current.degradedAt <= current.ts))) {
        next = current;
      }
    } catch (err) {
      // 本轮缺报，沿用上次 ts 作超时判断。
    }
    if (next) {
      this.report = next;
      this.recordEvents(next);
    }
    const now = Date.now();
    if (next && (next.action === 'core_dead' ||
      (next.state === 'degraded' && next.action === 'L3' && now >= this.rebuildAfter)) &&
      now - next.ts <= REPORT_MS) {
      // 显式 core_dead 独立于探测目标状态、物理网络与 L3 冷却。
      this.checkRebuild(next);
      return;
    }
    if (next && (next.state === 'healthy' || next.state === 'target_missing')) {
      const degradedAt = this.transientDegradedAt(next, now);
      if (degradedAt !== null) {
        // 核心可能在两次读取之间已经恢复；先补一次真实降级时间，再在下一轮报当前状态。
        this.publishHealth('degraded', true, degradedAt);
        return;
      }
    }
    this.publishCurrentHealth();
  }

  private transientDegradedAt(report: PlaneHealth, now: number): number | null {
    const at = report.degradedAt;
    if (at === undefined || !Number.isSafeInteger(at) ||
      at <= this.publishedTs || at > report.ts || now - at > TRANSIENT_DEGRADED_MAX_AGE_MS ||
      now < at) return null;
    return at;
  }

  private publishCurrentHealth(): void {
    const stale = Date.now() - (this.report?.ts ?? this.readyAt) > 2 * REPORT_MS;
    this.publishHealth(stale ? 'degraded' : (this.report?.state ?? 'verifying'));
  }

  private recordEvents(report: PlaneEvents): void {
    if (!Array.isArray(report.events)) return;
    const lines: string[] = [];
    for (const event of report.events) {
      if (typeof event !== 'string' || !/^\d+ /.test(event)) continue;
      const id = Number.parseInt(event, 10);
      if (id > this.lastEvent) {
        this.lastEvent = id;
        lines.push(event);
      }
    }
    if (lines.length > 0) this.trace(`plane seq=${report.seq} ${lines.join(' | ')}`);
  }

  private publishHealth(state: string, force: boolean = false, tsOverride: number | undefined = undefined): void {
    const now = Date.now();
    if (!force && state === this.publishedState && now - this.publishedAt < REPORT_MS) return;
    const reportTs = this.report?.ts ?? this.readyAt;
    const eventTs = tsOverride ?? reportTs;
    const params: Record<string, Object> = {
      'sessionId': this.sessionId, 'ts': eventTs, 'vpnPid': process.pid, 'tunFd': this.tunFd
    };
    if (this.rebuilding) params['rebuilding'] = true;
    try {
      commonEventManager.publish(EVENT_VPN_PLANE_HEALTH, {
        bundleName: SELF_BUNDLE, data: state, parameters: params
      }, (err: BusinessError | null) => {
        if (err) hilog.warn(DOMAIN, TAG, 'plane health publish failed');
      });
      this.publishedTs = eventTs;
      this.publishedAt = now;
      this.publishedState = state;
    } catch (err) {
      hilog.warn(DOMAIN, TAG, 'plane health publish failed');
    }
  }

  private async checkRebuild(request: PlaneHealth): Promise<void> {
    const coreDead = request.action === 'core_dead';
    const available = coreDead || await this.network.canRebuild(request.ts);
    // 复核不能占住 setupTask，否则系统网络查询卡住时用户也无法停止。
    if (this.stopping || !this.running || this.rebuilding || this.report !== request) return;
    // publishedTs 只去重健康广播，不代表动作已执行；新 seq 可与旧广播同毫秒，
    // 物理网络复核期间也可能先广播。动作由当前报告身份和 rebuilding 串行保护。
    if (!available || Date.now() - request.ts > REPORT_MS ||
      (!coreDead && Date.now() < this.rebuildAfter)) {
      this.publishCurrentHealth();
      return;
    }
    this.startRebuild(coreDead ? 'core_api' : 'L3', request.seq, request.ts);
  }

  private startRebuild(reason: string, seq: number, eventTs: number): void {
    if (this.stopping || !this.running || this.rebuilding) return;
    const startedAt = Date.now();
    this.l3StartedAt = startedAt;
    this.l3Seq = seq;
    this.rebuildReason = reason;
    this.rebuilding = true;
    this.running = false;
    this.rebuildAfter = startedAt + REBUILD_COOLDOWN_MS;
    this.publishHealth('degraded', true, eventTs);
    this.network.stop();
    this.trace(`${reason === 'L3' ? 'L3' : `core restart=${reason}`}: begin elapsedMs=${this.l3ElapsedMs()} seq=${seq}`);
    this.setupTask = this.rebuild();
  }

  /** 整段替换共用 setupTask。onDestroy 只需置 stopping 并等待这一个任务。 */
  private async rebuild(): Promise<void> {
    this.armDestroyWatchdog();
    try {
      await this.stopDataPlane();
      if (!await this.destroyConnection()) throw new Error('VPN destroy failed');
      if (this.stopping) return;
      this.disarmDestroyWatchdog();
      // 系统可能不回调 protect/create，此时没有 UI 启动超时替扩展收尾。
      this.armDestroyWatchdog(CORE_READY_TIMEOUT_MS + 1000);
      await this.setup();
      if (!this.stopping) this.disarmDestroyWatchdog();
    } catch (err) {
      if (this.stopping) {
        this.trace(`L3: cancelled elapsedMs=${this.l3ElapsedMs()} seq=${this.l3Seq}`);
        return;
      }
      this.trace(`L3: cleanup failed elapsedMs=${this.l3ElapsedMs()} seq=${this.l3Seq}`);
      this.failAndExit();
    }
  }

  onConnect(_want: Want): rpc.IRemoteObject {
    if (this.service === null) {
      this.service = new VpnServiceStub(this);
    }
    return this.service;
  }

  getSessionId(): string {
    return this.sessionId;
  }

  getRunTime(): number {
    return this.getTunnelReady() ? Math.max(1, Date.now() - this.startedAt) : 0;
  }

  getTunnelReady(): boolean {
    return !this.stopping && this.running && this.tunFd > 2 && entry.tunnelRunning();
  }

  isSmartStopped(): boolean {
    return this.stopping;
  }


  /**
   * 停掉本进程里的 Go 隧道（如果起过）。幂等，失败只记日志。
   *
   * 断链/重启前必须调用：`tunnel.Stop` 会关掉旧 TUN fd 并把 `tunAlive`
   * 复位，否则下一次 `startTunnel` 可能撞上旧的 `running=true`，或者
   * `waitCoreRunning` 看到上一轮的 true 直接误判就绪。
   */
  private stopDataPlane(): Promise<void> {
    if (this.dataPlaneStop !== null) {
      return this.dataPlaneStop;
    }
    if (!this.selfOwned) {
      return Promise.resolve();
    }
    const work = this.waitDataPlaneStopped().then((): void => {
      this.selfOwned = false;
    });
    this.dataPlaneStop = work.finally((): void => {
      this.dataPlaneStop = null;
    });
    return this.dataPlaneStop;
  }

  private async waitDataPlaneStopped(): Promise<void> {
    this.trace('stopTunnel: begin');
    entry.stopTunnel();
    const deadline = Date.now() + DESTROY_WATCHDOG_MS;
    while (entry.tunnelStopping()) {
      if (Date.now() >= deadline) {
        throw new Error('VPN data plane stop timed out');
      }
      await new Promise<void>((resolve) => { setTimeout(() => resolve(), 50); });
    }
    try {
      const snapshot: PlaneEvents = JSON.parse(entry.callBridge('planeFinal', '{}'));
      if (snapshot && Number.isSafeInteger(snapshot.seq) && snapshot.seq >= 0) {
        this.recordEvents(snapshot);
      }
    } catch (err) {
      // 停机快照仅补记日志，读取失败不影响连接销毁。
    }
    this.trace('stopTunnel: end');
  }

  /** 只销毁已取得的连接。L3 必须确认旧连接释放后才能重新 create。 */
  private async destroyConnection(): Promise<boolean> {
    const connectionInstance = this.vpnConnection;
    if (!connectionInstance) {
      return true;
    }
    this.vpnConnection = null;
    this.tunFd = 0;
    this.trace('destroyConnection: begin');
    try {
      await connectionInstance.destroy();
      this.trace('destroyConnection: end');
      return true;
    } catch (e) {
      hilog.warn(DOMAIN, TAG, 'destroy vpnConnection failed: %{public}s', JSON.stringify(e));
      return false;
    }
  }

  /** 组装 VpnConfig：地址、路由、DNS、MTU、分应用名单 */
  private buildVpnConfig(options: VpnOptionsJson): vpnExtension.VpnConfig {
    const parsedIpv4 = parseCidr(options.ipv4Address ?? DEFAULT_IPV4_ADDRESS, DEFAULT_IPV4_PREFIX);
    const ipv4: Cidr = parsedIpv4 !== null && parsedIpv4.family === FAMILY_IPV4
      ? parsedIpv4
      : { address: DEFAULT_IPV4_ADDRESS, prefixLength: DEFAULT_IPV4_PREFIX, family: FAMILY_IPV4 };

    // 只有核心真正启用了 IPv6（Dart 侧下发 ipv6Address）才接受 IPv6：
    // 反之 IPv6 流量会绕过 vpn-tun 直连物理网卡（双栈站点实际未被代理）。
    let ipv6: Cidr | null = null;
    const ipv6Option = options.ipv6Address ?? '';
    if (ipv6Option.length > 0) {
      const parsed = parseCidr(ipv6Option, DEFAULT_IPV6_PREFIX);
      if (parsed !== null && parsed.family === FAMILY_IPV6) {
        ipv6 = parsed;
      } else {
        hilog.warn(DOMAIN, TAG, 'ignore invalid ipv6Address: %{public}s', ipv6Option);
      }
    }

    const addresses: connection.LinkAddress[] = [
      { address: { address: ipv4.address, family: FAMILY_IPV4 }, prefixLength: ipv4.prefixLength }
    ];
    if (ipv6 !== null) {
      addresses.push({
        address: { address: ipv6.address, family: FAMILY_IPV6 },
        prefixLength: ipv6.prefixLength
      });
    }

    const routes = this.buildRoutes(options, ipv4, ipv6);

    // 与 B8 原版一致：172.19.0.2 是 mihomo 在 TUN 内的 DNS 入口（B8 用这个地址能正常上网），
    // 不能换成物理 DNS——那会绕过核心的 DNS 劫持/fake-ip。
    const dnsAddress = (options.dnsServerAddress ?? '').trim();
    const dnsAddr = dnsAddress.length > 0 ? [dnsAddress] : ['172.19.0.2'];

    const requestedMtu = options.mtu ?? 0;
    const mtu = requestedMtu >= MTU_MIN && requestedMtu <= MTU_MAX ? requestedMtu : MTU_DEFAULT;

    const selfBundle = SELF_BUNDLE;
    let trustedApps: string[] | undefined = undefined;
    let blockedApps: string[] | undefined = undefined;

    if (options.accessControl?.enable) {
      if (options.accessControl.mode === 'acceptSelected' && options.accessControl.acceptList?.length) {
        trustedApps = options.accessControl.acceptList.filter((b: string) => b !== selfBundle);
      } else if (options.accessControl.mode === 'rejectSelected' && options.accessControl.rejectList?.length) {
        const list = [...options.accessControl.rejectList];
        if (!list.includes(selfBundle)) list.push(selfBundle);
        blockedApps = list;
      } else {
        blockedApps = [selfBundle];
      }
    } else {
      blockedApps = [selfBundle];
    }

    const config: vpnExtension.VpnConfig = {
      addresses: addresses,
      routes: routes,
      mtu: mtu,
      dnsAddresses: dnsAddr,
      isIPv4Accepted: true,
      isIPv6Accepted: ipv6 !== null,
      isBlocking: false
    };
    // 只下发当前生效的一份名单。把未使用的那份以 undefined 传给 NAPI，
    // 会被原生解析当成“存在但不是数组”，报 blockedApplications/trustedApplications
    // is not array，随后 create() 直接返回 2200003 System internal error。
    if (trustedApps !== undefined && trustedApps.length > 0) {
      config.trustedApplications = trustedApps;
    } else if (blockedApps !== undefined && blockedApps.length > 0) {
      config.blockedApplications = blockedApps;
    }
    return config;
  }

  /**
   * 路由表：与 Android 端保持同一语义 ——
   * 配置了下发路由就按列表下发，否则回落到默认路由。
   * 这样局域网/私有网段不会被 vpn-tun 劫持。
   */
  private buildRoutes(
    options: VpnOptionsJson,
    ipv4: Cidr,
    ipv6: Cidr | null
  ): connection.RouteInfo[] {
    const ipv4Routes: connection.RouteInfo[] = [];
    const ipv6Routes: connection.RouteInfo[] = [];
    const configured = options.routeAddress ?? [];
    for (const item of configured) {
      // 路由必须带前缀长度（如 10.0.0.0/8），否则无从判断网段，直接忽略
      if (item.indexOf('/') < 0) {
        continue;
      }
      const cidr = parseCidr(item, -1);
      if (cidr === null || cidr.prefixLength < 0) {
        continue;
      }
      if (cidr.family === FAMILY_IPV4) {
        ipv4Routes.push(buildRoute(cidr, ipv4.address));
      } else if (ipv6 !== null) {
        ipv6Routes.push(buildRoute(cidr, ipv6.address));
      }
    }

    if (ipv4Routes.length === 0) {
      ipv4Routes.push(buildRoute({
        address: '0.0.0.0',
        prefixLength: 0,
        family: FAMILY_IPV4
      }, ipv4.address));
    }
    if (ipv6 !== null && ipv6Routes.length === 0) {
      ipv6Routes.push(buildRoute({
        address: '::',
        prefixLength: 0,
        family: FAMILY_IPV6
      }, ipv6.address));
    }

    return ipv4Routes.concat(ipv6Routes);
  }

  /** 保护本进程出站流量，返回是否成功（API 22+ 才有该能力） */
  private async tryProtectProcessNet(connectionInstance: vpnExtension.VpnConnection): Promise<boolean> {
    try {
      await connectionInstance.protectProcessNet();
      hilog.info(DOMAIN, TAG, 'protectProcessNet succeeded');
      return true;
    } catch (e) {
      hilog.warn(DOMAIN, TAG, 'protectProcessNet error: %{public}s', JSON.stringify(e));
      return false;
    }
  }

  /** 通知宿主启动失败（带上错误信息，Dart 侧据此提示并回滚连接状态） */
  private publishStartFailed(message: string): void {
    this.trace('publish START_FAILED: begin');
    commonEventManager.publish(EVENT_VPN_START_FAILED, {
      code: -1,
      data: message,
      parameters: {
        'sessionId': this.sessionId
      }
    }, (err: BusinessError | null) => {
      this.trace(`publish START_FAILED: callback ok=${!err} code=${err?.code ?? 0}`);
      if (err) {
        hilog.error(DOMAIN, TAG, 'publish START_FAILED error: %{public}s', JSON.stringify(err));
      }
    });
  }

  /**
   * 扩展进程持有数据面：mihomo 与 TUN 都在 :vpn 里，界面进程退出不影响转发。
   *
   * 两步就够：
   *  1. `setAppDir(filesDir)` 让 Go 核心拿到 appDir（`tunnel.Start` 从该目录
   *     读 `config.yaml`，配置由主进程在正常启动时已写好）；
   *  2. `startTunnel(tunFd)` —— 原生侧先 dup 一份 fd，再交给 Go 在**本进程**
   *     启动 mihomo。原 fd 仍归平台，避免两边 close 同一个描述符。
   *
   * 旧实现用 listenTun + sendTunFd 走抽象 socket 的 SCM_RIGHTS，自己发自己：
   * 原生调用要在 JS 线程同步 poll（真机上触发过 appfreeze），还多了一层
   * 120 秒监听器和重试。直传后这些中间状态都不存在了。
   *
   * 失败必须返回 false：调用方会 destroy 掉这条没有数据面的 vNIC，不能留一个
   * 「连接但没流量」的假隧道。
   */
  private async startDataPlane(tunFd: number): Promise<boolean> {
    if (this.selfHealing) {
      return false;
    }
    if (tunFd <= 2) {
      hilog.warn(DOMAIN, TAG, 'start data plane skipped: invalid tunFd=%{public}d', tunFd);
      return false;
    }
    this.selfHealing = true;
    try {
      await this.stopDataPlane();
      if (this.stopping) {
        return false;
      }
      if (!this.ensureCoreBridge()) {
        // 注意：这里是 setAppDir 失败，不是 startBridge——扩展进程绝不能
        // 起 bridge（会与主进程抢 provider/stats/规则集文件）。
        throw new Error('setAppDir in extension failed');
      }
      // config.yaml 已由主进程的 prepareTunnel 原子写盘（含 tun 段：
      // stack=mips / inet4-address 172.19.0.1/30 / dns-hijack any:53），
      // `tunnel.Start` 会读它并把 file-descriptor 换成传进去的 fd。
      this.trace('startTunnel: begin');
      this.planeStarted = Math.max(Date.now(), (this.report?.ts ?? 0) + 1);
      // 事件按隧道实例编号，未进入 startMonitoring 就失败也要能补记。
      this.lastEvent = -1;
      this.selfOwned = true;
      const code = entry.startTunnel(tunFd, this.sessionId);
      this.trace(`startTunnel: end code=${code}`);
      this.dpStage('startTun', `code=${code}`);
      if (code !== 0) {
        throw new Error(`startTunnel failed: ${code}`);
      }
      return true;
    } catch (err) {
      this.dpStage('fail', (err as Error)?.message ?? 'establish failed');
      hilog.warn(DOMAIN, TAG, 'start data plane failed: %{public}s', JSON.stringify(err));
      await this.stopDataPlane();
      return false;
    } finally {
      this.selfHealing = false;
    }
  }

  /**
   * 等本进程里的 Go 核心把 tunnel 真正跑起来。
   *
   * `entry.tunnelRunning()` 读的是**本进程**的 `tunAlive`——数据面已经在扩展
   * 进程里，所以这个判断在这里有效（在主进程里恒为 false，别在那边用）。
   */
  private async waitCoreRunning(timeoutMs: number): Promise<boolean> {
    const deadline = Date.now() + timeoutMs;
    while (!this.stopping && Date.now() < deadline) {
      if (entry.tunnelRunning()) {
        return true;
      }
      await new Promise<void>((resolve) => {
        setTimeout(() => resolve(), 100);
      });
    }
    return !this.stopping && entry.tunnelRunning();
  }

  /**
   * 只把 appDir 告诉 Go 内核，**绝不启动 bridge**。
   *
   * `bridge.Start` 不止设 appDir：它还会 `provider.Open(dir/providers)`、
   * `openSettings`、`monitor.New(dir/stats.json)`、`startSpeed`、
   * `go webdavAutoLoop()`、`openRuleSets()`、`go loop()`（每秒 tick：
   * autoUpdate / locateExits / locateYou）。在扩展进程再起一份 bridge，
   * 就会和主进程的 bridge 抢同一批文件——stats.json 被交替写（UI 流量乱跳/空）、
   * provider 与规则集被交替覆盖（节点/分流乱）。r29 的「没有 UI + 流量全乱」
   * 就是这么来的。
   *
   * 而 `startTunnel` 只需要 appDir 去读 `dir/config.yaml`，所以 setAppDir 足够。
   */
  private ensureCoreBridge(): boolean {
    if (this.bridgeReady) {
      return true;
    }
    try {
      const code = entry.setAppDir(this.context.filesDir);
      if (code !== 0) {
        hilog.warn(DOMAIN, TAG, 'setAppDir in extension returned %{public}d', code);
        return false;
      }
      this.bridgeReady = true;
      hilog.info(DOMAIN, TAG, 'extension appDir set (bridge intentionally not started)');
      return true;
    } catch (err) {
      hilog.warn(DOMAIN, TAG, 'setAppDir in extension failed: %{public}s', JSON.stringify(err));
      return false;
    }
  }

  /**
   * 扩展跑在独立 :vpn 进程。连接销毁后如果能力实例还活着，下一次
   * startVpnExtensionAbility 不会重走 onCreate，只会白等。这里主动退出，
   * 保证下一次启动是干净的新实例。
   */
  private scheduleExit(): void {
    if (this.exitScheduled) {
      return;
    }
    this.exitScheduled = true;
    setTimeout(() => {
      hilog.info(DOMAIN, TAG, 'exiting :vpn process after stop request');
      process.exit(0);
    }, STOP_EXIT_DELAY_MS);
  }

  private armDestroyWatchdog(timeout: number = DESTROY_WATCHDOG_MS): void {
    if (this.destroyWatchdogId !== -1) {
      return;
    }
    this.destroyWatchdogId = setTimeout(() => {
      this.destroyWatchdogId = -1;
      this.stopping = true;
      this.running = false;
      this.stopMonitoring();
      this.trace(this.rebuilding ? 'L3: watchdog exit' : 'destroy: watchdog exit');
      hilog.warn(DOMAIN, TAG, 'destroy did not settle in time, exiting :vpn');
      process.exit(0);
    }, timeout);
  }

  private disarmDestroyWatchdog(): void {
    if (this.destroyWatchdogId !== -1) {
      clearTimeout(this.destroyWatchdogId);
      this.destroyWatchdogId = -1;
    }
  }

  /**
   * 启动失败后主动收掉本能力实例。扩展进程如果一直挂着，
   * 下一次 startVpnExtensionAbility 会复用它而不重新走 onCreate，
   * 主进程只能白等到超时——这正是“开了没反应”的一大来源。
   */
  private failAndExit(): void {
    this.stopping = true;
    this.running = false;
    this.stopMonitoring();
    this.disarmDestroyWatchdog();
    this.scheduleExit();
  }

  /**
   * 把数据面走到哪一步落盘：`filesDir/data-plane.txt`。
   *
   * 扩展进程崩溃或被系统直接杀掉时 hilog 抓不到；只有这份文件能在下次
   * 打开 App 时告诉主进程「卡在 create / listenTun / sendTunFd / waitCore 的哪一步」。
   */
  private dpStage(stage: string, detail: string = ''): void {
    this.trace(stage === 'fail' ? 'stage=fail' : `stage=${stage} ${detail}`);
    try {
      const path = `${this.context.filesDir}/data-plane.txt`;
      const f = fileIo.openSync(path,
        fileIo.OpenMode.CREATE | fileIo.OpenMode.WRITE_ONLY | fileIo.OpenMode.TRUNC);
      try {
        fileIo.writeSync(f.fd, `${new Date().toISOString()} ts=${Date.now()} pid=${process.pid} session=${this.sessionId} stage=${stage} ${detail}\n`);
      } finally {
        fileIo.closeSync(f);
      }
    } catch (err) {
      hilog.warn(DOMAIN, TAG, 'dpStage write failed: %{public}s', JSON.stringify(err));
    }
  }

  /** 扩展退出的落点，用来区分「正常 onDestroy」与「被系统杀掉（无此文件更新）」。 */
  private dpExit(reason: string): void {
    try {
      const path = `${this.context.filesDir}/ext-exit.txt`;
      const f = fileIo.openSync(path,
        fileIo.OpenMode.CREATE | fileIo.OpenMode.WRITE_ONLY | fileIo.OpenMode.TRUNC);
      try {
        fileIo.writeSync(f.fd, `${new Date().toISOString()} exit=${reason}\n`);
      } finally {
        fileIo.closeSync(f);
      }
    } catch (err) {
      hilog.warn(DOMAIN, TAG, 'dpExit write failed: %{public}s', JSON.stringify(err));
    }
  }

  onDestroy(): void {
    this.trace('onDestroy: begin');
    hilog.info(DOMAIN, TAG, 'BowelVpnAbility onDestroy');
    this.dpExit('onDestroy');
    if (this.rebuilding) {
      this.trace(`L3: cancelled elapsedMs=${this.l3ElapsedMs()} seq=${this.l3Seq}`);
    }
    if (this.stopping) {
      return;
    }
    this.stopping = true;
    this.running = false;
    this.stopMonitoring();
    if (this.rebuilding) this.disarmDestroyWatchdog();
    // create 未交出 fd 时没有数据面要排空。短暂接收迟到的 fd 并销毁，
    // 如系统始终不回调，及时退出独立扩展以便下一次 start 重新进入 onCreate。
    this.armDestroyWatchdog(this.vpnConnection === null && !this.selfOwned ? 200 : DESTROY_WATCHDOG_MS);
    this.finishDestroy().catch((err: Error): void => {
      hilog.error(DOMAIN, TAG, 'finish VPN destroy failed: %{public}s', JSON.stringify(err));
      this.scheduleExit();
    });
  }

  private async finishDestroy(): Promise<void> {
    // create/启动迟到后仍可能取得 fd；等待 setup 收回它，再发布停止和退出。
    if (this.setupTask !== null) {
      await this.setupTask;
    }
    await this.stopDataPlane();
    await this.destroyConnection();
    this.disarmDestroyWatchdog();
    this.publishStopped();
    this.trace('onDestroy: end');
    this.scheduleExit();
  }

  private trace(message: string): void {
    const ts = Date.now();
    const elapsed = this.startCallTs > 0 ? ` sinceCallMs=${ts - this.startCallTs}` : '';
    const line = `ts=${ts} pid=${process.pid} session=${this.sessionId} ${message}${elapsed}`;
    hilog.info(DOMAIN, TAG, '%{public}s', line);
    try {
      const path = `${this.context.filesDir}/vpn-events.log`;
      const size = fileIo.accessSync(path) ? fileIo.statSync(path).size : 0;
      const keep = 64 * 1024;
      const trimmed = size > 2 * keep;
      let recent = '';
      if (trimmed) {
        // 停机还有后续日志，轮转时保留刚写入的探测终态，跳过开头的残行。
        const tail = fileIo.readTextSync(path, { offset: size - keep, length: keep });
        const firstBreak = tail.indexOf('\n');
        if (firstBreak >= 0) recent = tail.slice(firstBreak + 1);
      }
      const mode = fileIo.OpenMode.CREATE | fileIo.OpenMode.WRITE_ONLY |
        (trimmed ? fileIo.OpenMode.TRUNC : fileIo.OpenMode.APPEND);
      const file = fileIo.openSync(path, mode);
      try {
        if (trimmed) fileIo.writeSync(file.fd, `--- older VPN lifecycle records discarded at 128KiB ---\n${recent}`);
        fileIo.writeSync(file.fd, `${new Date(ts).toISOString()} ${line}\n`);
      } finally {
        fileIo.closeSync(file);
      }
    } catch (err) {
      hilog.warn(DOMAIN, TAG, 'VPN diagnostic trace failed');
    }
  }

  private publishStopped(): void {
    this.trace('publishStopped');
    commonEventManager.publish(EVENT_VPN_STOPPED, {
      code: 0,
      // 带上会话 id：主进程关闭后很快重开时，旧扩展的 STOPPED 可能晚到，
      // 不能让它把新会话的 tunnel 拆掉。
      data: this.sessionId,
      parameters: {
        'sessionId': this.sessionId
      }
    }, (err: BusinessError | null) => {});
  }
}
