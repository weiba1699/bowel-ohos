import Want from '@ohos.app.ability.Want';
import connection from '@ohos.net.connection';
import vpnExtension from '@ohos.net.vpnExtension';
import hilog from '@ohos.hilog';
import { releaseVpnExtension } from './VpnIpc';

const DOMAIN = 0x0001;
const TAG = 'VpnSystem';

export const VPN_BUNDLE = 'com.oboo.bowel.ohos';
export const VPN_ABILITY = 'BowelVpnAbility';

/** 本应用配置的 TUN 地址，也被其他 VPN 使用；命中后仍须扩展 RPC 确认归属。 */
export const TUN_ADDRESS_V4 = '172.19.0.1';
export const TUN_ADDRESS_V6 = 'fdfe:dcba:9876::1';

const API_TIMEOUT_MS = 8000;
const POLL_MS = 400;

export type VpnChannelState = 'owned' | 'absent' | 'foreign' | 'unknown';

export interface VpnChannelSample {
  state: VpnChannelState;
  netId: number;
}

function normalizeAddress(raw: string): string {
  return raw.split('/')[0].split('%')[0].trim().toLowerCase();
}

/**
 * `owned` 仅表示 VPN 地址与本应用配置相符，归属还需本应用扩展 RPC 确认。
 *
 * 多个 VPN 共用同一套 TUN 地址；地址不同可排除，地址相同不能直接接管。
 * 读取失败返回 unknown，不能当成没有 VPN。
 */
export async function probeVpnChannel(): Promise<VpnChannelSample> {
  try {
    let vpnCount = 0;
    let ambiguous = false;
    const nets = await connection.getAllNets();
    for (const net of nets) {
      try {
        const caps = await connection.getNetCapabilities(net);
        const bearers: Array<connection.NetBearType> = caps.bearerTypes ?? [];
        if (bearers.indexOf(connection.NetBearType.BEARER_VPN) < 0) {
          continue;
        }
        vpnCount++;
        const props = await connection.getConnectionProperties(net);
        const addresses: string[] = [];
        const links: Array<connection.LinkAddress> = props.linkAddresses ?? [];
        for (const item of links) {
          const addr = normalizeAddress(item.address.address ?? '');
          if (addr.length > 0 && addr !== '0.0.0.0' && addr !== '::') {
            addresses.push(addr);
          }
        }
        if (addresses.length === 0) {
          ambiguous = true;
          continue;
        }
        if (addresses.indexOf(TUN_ADDRESS_V4) >= 0 || addresses.indexOf(TUN_ADDRESS_V6) >= 0) {
          return { state: 'owned', netId: net.netId };
        }
      } catch (err) {
        // 查不到能力或地址就无法证明没有 VPN；不能把查询失败当成空闲。
        ambiguous = true;
      }
    }
    if (vpnCount === 0 && !ambiguous) {
      return { state: 'absent', netId: -1 };
    }
    return { state: ambiguous ? 'unknown' : 'foreign', netId: -1 };
  } catch (err) {
    hilog.warn(DOMAIN, TAG, 'probe VPN channel failed: %{public}s', JSON.stringify(err));
    return { state: 'unknown', netId: -1 };
  }
}

/** 配置相符的承载是否还在；仅用于等待拆除，不构成应用归属证明。 */
export async function vpnActive(): Promise<boolean> {
  return (await probeVpnChannel()).state === 'owned';
}

export function vpnWant(parameters?: Record<string, Object>): Want {
  const want: Want = { bundleName: VPN_BUNDLE, abilityName: VPN_ABILITY };
  if (parameters !== undefined) {
    want.parameters = parameters;
  }
  return want;
}

function withTimeout(task: Promise<void>, label: string, timeout: number = API_TIMEOUT_MS): Promise<void> {
  return new Promise<void>((resolve: () => void, reject: (err: Error) => void) => {
    let settled = false;
    const timer = setTimeout(() => {
      if (!settled) {
        settled = true;
        reject(new Error(`${label} timed out`));
      }
    }, timeout);
    task.then(() => {
      if (!settled) {
        settled = true;
        clearTimeout(timer);
        resolve();
      }
    }).catch((err: Error) => {
      if (!settled) {
        settled = true;
        clearTimeout(timer);
        reject(err);
      }
    });
  });
}

/** 官方启动入口：VPN 扩展由 startVpnExtensionAbility 拉起。 */
export function startVpnExtension(want: Want, controllerDeadline: boolean = false): Promise<void> {
  const start = vpnExtension.startVpnExtensionAbility(want);
  // UI 启动由同一枚 9s 定时器覆盖系统回执和 TUN_READY；卡片入口保留原保护。
  return controllerDeadline ? start : withTimeout(start, 'startVpnExtensionAbility');
}

/** 官方停止入口：stopVpnExtensionAbility 让系统收掉扩展与它的 VpnConnection。 */
export function stopVpnExtension(want: Want = vpnWant(), timeout: number = API_TIMEOUT_MS): Promise<void> {
  releaseVpnExtension();
  return withTimeout(vpnExtension.stopVpnExtensionAbility(want), 'stopVpnExtensionAbility', timeout);
}

function delay(ms: number): Promise<void> {
  return new Promise<void>((resolve: () => void) => {
    setTimeout(() => resolve(), ms);
  });
}

/**
 * VPN 承载消失的即时通知：扩展被系统回收时不走 onDestroy，界面轮询要等
 * 15s 才看到。300ms 去抖后回调，和 r9 的实测复活路径一致。
 */
export function watchVpnNetLost(onLost: () => void): () => void {
  try {
    const conn: connection.NetConnection = connection.createNetConnection({
      netCapabilities: {
        bearerTypes: [connection.NetBearType.BEARER_VPN]
      }
    });
    let timer = -1;
    conn.on('netLost', (_handle: connection.NetHandle): void => {
      if (timer !== -1) {
        clearTimeout(timer);
      }
      timer = setTimeout(() => {
        timer = -1;
        onLost();
      }, 300);
    });
    conn.register((err: BusinessError): void => {
      if (err) {
        hilog.warn(DOMAIN, TAG, 'VPN netLost watch register failed: %{public}s',
          JSON.stringify(err));
      }
    });
    return (): void => {
      if (timer !== -1) {
        clearTimeout(timer);
        timer = -1;
      }
      try {
        conn.unregister((): void => {});
      } catch (err) {
        hilog.debug(DOMAIN, TAG, 'VPN netLost watch unregister failed: %{public}s',
          JSON.stringify(err));
      }
    };
  } catch (err) {
    hilog.warn(DOMAIN, TAG, 'VPN netLost watch failed: %{public}s', JSON.stringify(err));
    return (): void => {};
  }
}

/** 等系统状态落到期望值；VPN 的生死由系统网络状态决定，不靠应用自报心跳。 */
export async function waitVpn(up: boolean, timeoutMs: number): Promise<boolean> {
  const deadline = Date.now() + timeoutMs;
  while (Date.now() < deadline) {
    if ((await vpnActive()) === up) {
      return true;
    }
    await delay(POLL_MS);
  }
  return (await vpnActive()) === up;
}
