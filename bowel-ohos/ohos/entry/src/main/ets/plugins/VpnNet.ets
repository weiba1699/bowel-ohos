import common from '@ohos.app.ability.common';
import connection from '@ohos.net.connection';
import hilog from '@ohos.hilog';
import { AppSplitData, AppSplitStore } from './AppSplitStore';
import DiagLog from './DiagLog';
import { VPN_BUNDLE } from './VpnSystem';

const DOMAIN = 0x0001;
const TAG = 'BowelVpnNet';
/** 默认网络的物理网卡与它的 DNS（核心里要绑定和替换 "system" 用） */
interface PhysicalNetwork {
  netId: number;
  ifname: string;
  dnses: string[];
}

/** VpnConfig.accessControl：rejectSelected 排除，acceptSelected 只放行 */
interface VpnAccessControl {
  enable: boolean;
  mode?: string;
  rejectList?: string[];
  acceptList?: string[];
}

/** 分流方式与它选中的 App：all / exclude / include */
interface AppSelection {
  mode: string;
  list: string[];
}

/** 调核心的一次调用（由插件提供，走 NAPI 异步 job）。 */
export type CoreCaller = (method: string, payload: string) => Promise<string>;

/** 物理网络的 DNS，写成核心要的 ip:53；只收 IPv4 */
function dnsOf(props: connection.ConnectionProperties): string[] {
  const dnses: string[] = [];
  const list: Array<connection.NetAddress> = props.dnses ?? [];
  for (const d of list) {
    const address = d.address ?? '';
    // 下发列表里同时有 IPv6 时，核心按 ip:53 解析不起
    if (address.length > 0 && address.indexOf(':') < 0) {
      dnses.push(`${address}:53`);
    }
  }
  return dnses;
}

/**
 * 主进程的物理网络与 VPN 配置准备。
 *
 * 仅提供启动配置。运行中的物理出口监听与数据面健康由 VPN 扩展持有。
 */
export default class VpnNet {
  private ctx: common.UIAbilityContext | null = null;
  private diag: DiagLog;
  private call: CoreCaller;
  private networkQueue: Promise<void> = Promise.resolve();
  private networkGeneration: number = 0;

  constructor(ctx: common.UIAbilityContext | null, diag: DiagLog, call: CoreCaller) {
    this.ctx = ctx;
    this.diag = diag;
    this.call = call;
  }

  setContext(ctx: common.UIAbilityContext | null): void {
    this.ctx = ctx;
  }

  cancelPreparation(): void {
    ++this.networkGeneration;
  }

  /**
   * 启动前的主进程准备（VpnController 在 startVpnExtensionAbility 之前调用）：
   * 把物理网卡推给核心，让它写出 config.yaml，再生成官方
   * `want.parameters.vpnConfig`。扩展 onCreate 里只认这份配置。
   */
  prepare(): Promise<string> {
    const generation = this.networkGeneration;
    const work = this.networkQueue.then(() => this.prepareConfig(generation));
    this.networkQueue = work.then(() => {}, () => {});
    return work;
  }

  private checkPreparation(generation: number): void {
    if (generation !== this.networkGeneration) {
      throw new Error('VPN network preparation was superseded');
    }
  }

  private async prepareConfig(generation: number): Promise<string> {
    this.checkPreparation(generation);
    const context = this.ctx;
    if (!context) {
      throw new Error('UIAbilityContext unavailable');
    }
    this.diag.append('prepareVpnConfig: start');
    // 系统默认网络始终是非 VPN 出口；切网间隙不能继续绑定已失效的旧网卡。
    const physical = await this.detectPhysicalNetwork();
    this.checkPreparation(generation);
    if (physical.ifname.length === 0) {
      this.diag.append('prepareVpnConfig: no default physical network');
      throw new Error('physical_network_unavailable');
    }
    this.diag.append(`physical network: net=${physical.netId} interface=${physical.ifname} dns=${physical.dnses.join(',')}`);
    await this.call('setInterface', JSON.stringify({ 'interface': physical.ifname }));
    this.checkPreparation(generation);

    // 扩展里的 tunnel.Start 只读 config.yaml：必须先 prepareTunnel，
    // 否则它一开始就失败。
    // 让控制器保留准备失败的真实原因，特别是无 Provider 时不能按核心离线重试。
    await this.call('prepareTunnel', '{}');

    this.checkPreparation(generation);
    const selection = await this.readAppSelection(context);
    this.checkPreparation(generation);
    let accessControl: VpnAccessControl = { 'enable': false };
    if (selection.mode === 'include') {
      // 白名单：只有名单里的 App 进 VPN。名单为空时保持 enable:false，
      // 否则系统会一个 App 都不放行，看起来像“VPN 没生效”。
      if (selection.list.length > 0) {
        accessControl = {
          'enable': true,
          'mode': 'acceptSelected',
          'acceptList': selection.list
        };
      }
    } else if (selection.mode === 'exclude' && selection.list.length > 0) {
      accessControl = {
        'enable': true,
        'mode': 'rejectSelected',
        'rejectList': selection.list
      };
    }
    const vpnConfig = JSON.stringify({
      'enable': true,
      // 不能用 198.18.0.1/30：那是 mihomo 的 fake-ip 池，TUN 自身地址落进去后，
      // DNS 地址与 fake 地址共用一条路由表项；鸿蒙的 vNIC 不像 Android 的
      // TUN 那样是 NOARP。
      'ipv4Address': '172.19.0.1/30',
      'mtu': 1500,
      'routeAddress': ['0.0.0.0/0'],
      // 「不走 Bowel 的 App」：扩展把它们放进 accessControl 的排除名单，
      // 改动在下次开启 VPN 生效。
      'accessControl': accessControl
    });
    this.diag.append('prepareVpnConfig: vpnConfig ready');
    return vpnConfig;
  }

  /** SDK 的默认网络始终是系统选择的非 VPN 出口；不能用全部网卡的顺序猜。 */
  private async detectPhysicalNetwork(): Promise<PhysicalNetwork> {
    for (let i = 0; i < 5; i++) {
      try {
        const net = await connection.getDefaultNet();
        if (net && net.netId !== 0) {
          const props = await connection.getConnectionProperties(net);
          const latest = await connection.getDefaultNet();
          const name = props.interfaceName ?? '';
          if (latest.netId === net.netId && name.length > 0 && name !== 'lo' && name.indexOf('vpn') < 0) {
            return { netId: net.netId, ifname: name, dnses: dnsOf(props) };
          }
        }
      } catch (err) {
        hilog.warn(DOMAIN, TAG, 'detect physical network: %{public}s', JSON.stringify(err));
      }
      if (i < 4) {
        await new Promise<void>((resolve) => {
          setTimeout(() => resolve(), 200);
        });
      }
    }
    return { netId: 0, ifname: '', dnses: [] };
  }

  /** 应用分流：名单与方式，和设置页写的是同一份文件。 */
  private async readAppSelection(context: common.UIAbilityContext): Promise<AppSelection> {
    try {
      const split: AppSplitData = await AppSplitStore.load(context);
      const mode = split.mode === 'include' ? 'include' : (split.mode === 'all' ? 'all' : 'exclude');
      const out = (mode === 'include' ? split.include : split.exclude)
        .filter((id: string): boolean => id !== VPN_BUNDLE);
      if (out.length > 0) {
        hilog.info(DOMAIN, TAG, 'app split %{public}s: %{public}d apps', mode, out.length);
      }
      return { mode: mode, list: out };
    } catch (err) {
      hilog.warn(DOMAIN, TAG, 'read app split failed: %{public}s', JSON.stringify(err));
      return { mode: 'exclude', list: [] };
    }
  }
}