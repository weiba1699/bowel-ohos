import common from '@ohos.app.ability.common';
import Want from '@ohos.app.ability.Want';
import commonEventManager from '@ohos.commonEventManager';
import { BusinessError } from '@ohos.base';
import { fileIo as fs } from '@kit.CoreFileKit';
import hilog from '@ohos.hilog';
import { AppSplitData, AppSplitStore } from './AppSplitStore';
import {
  probeVpnChannel,
  startVpnExtension,
  stopVpnExtension,
  VPN_BUNDLE,
  vpnWant,
  waitVpn
} from './VpnSystem';
import { probeVpnExtension, VpnProbeResult } from './VpnIpc';
import {
  EVENT_VPN_TUN_CREATED,
  EVENT_VPN_START_FAILED
} from './VpnEvents';

const DOMAIN = 0x0001;
const TAG = 'VpnHeadless';

const CONFIG_FILE = 'config.yaml';
const START_WAIT_MS = 25000;
const STOP_WAIT_MS = 8000;
/** 扩展 onDestroy 收尾后还要 800ms 才退进程；等它退干净再拉，避免命中旧实例。 */
const STALE_EXIT_WAIT_MS = 1000;

export interface HeadlessConnectResult {
  ok: boolean;
  running: boolean;
  error: string;
  /** 没有可用的 config.yaml，需要主界面先完成一次连接。 */
  needsUi: boolean;
}

/** 只在独立卡片请求期间有效。session 由本轮系统启动或本应用 RPC 给出，不能取自健康广播。 */
export interface HeadlessRequest {
  current: () => boolean;
  sessionId: string;
  dispatched: boolean;
  /** 后台只补已确认死亡的会话。不得走卡片的清理、抢占或冷探测路径。 */
  recovery?: boolean;
  cancel: (() => void) | null;
}

const CANCELLED = 'card_request_cancelled';

interface AppSelection {
  mode: string;
  list: string[];
}

function readText(path: string): string {
  try {
    return fs.readTextSync(path);
  } catch (err) {
    return '';
  }
}

function newSessionId(): string {
  return `s${Date.now().toString(36)}${Math.floor(Math.random() * 1000000000).toString(36)}`;
}

function delay(ms: number): Promise<void> {
  return new Promise<void>((resolve: () => void) => {
    setTimeout(() => resolve(), ms);
  });
}

async function readAppSelection(context: common.UIAbilityContext): Promise<AppSelection> {
  try {
    const split: AppSplitData = await AppSplitStore.load(context);
    const mode = split.mode === 'include' ? 'include' : (split.mode === 'all' ? 'all' : 'exclude');
    const out = (mode === 'include' ? split.include : split.exclude)
      .filter((id: string): boolean => id !== VPN_BUNDLE);
    return { mode: mode, list: out };
  } catch (err) {
    hilog.warn(DOMAIN, TAG, 'read app split failed: %{public}s', JSON.stringify(err));
    return { mode: 'exclude', list: [] };
  }
}

/** 与主界面 startVpn 里那份 VpnConfig 同构：扩展只认它。 */
function buildVpnConfig(selection: AppSelection): string {
  let accessControl: Record<string, Object> = { 'enable': false };
  if (selection.mode === 'include' && selection.list.length > 0) {
    accessControl = {
      'enable': true,
      'mode': 'acceptSelected',
      'acceptList': selection.list
    };
  } else if (selection.mode === 'exclude' && selection.list.length > 0) {
    accessControl = {
      'enable': true,
      'mode': 'rejectSelected',
      'rejectList': selection.list
    };
  }
  return JSON.stringify({
    'enable': true,
    'ipv4Address': '172.19.0.1/30',
    'mtu': 1500,
    'routeAddress': ['0.0.0.0/0'],
    'accessControl': accessControl
  });
}

interface TunnelEventResult {
  ready: boolean;
  error: string;
}

/** 先建立本轮事件订阅，再启动扩展，快速失败也能保留占用原因。 */
function startAndWaitTunnel(request: HeadlessRequest, want: Want, timeoutMs: number): Promise<TunnelEventResult> {
  const sessionId = request.sessionId;
  return new Promise<TunnelEventResult>((resolve: (result: TunnelEventResult) => void) => {
    let settled = false;
    let subscriber: commonEventManager.CommonEventSubscriber | null = null;
    let timer = -1;
    const finish = (ready: boolean, error: string = ''): void => {
      if (settled) {
        return;
      }
      settled = true;
      request.cancel = null;
      if (timer >= 0) {
        clearTimeout(timer);
        timer = -1;
      }
      if (subscriber !== null) {
        const sub = subscriber;
        subscriber = null;
        commonEventManager.unsubscribe(sub, (err: BusinessError | null) => {});
      }
      resolve({ ready: ready, error: error });
    };
    request.cancel = (): void => finish(false, CANCELLED);
    timer = setTimeout(() => finish(false), timeoutMs);
    commonEventManager.createSubscriber({
      events: [EVENT_VPN_TUN_CREATED, EVENT_VPN_START_FAILED],
      publisherBundleName: VPN_BUNDLE
    }).then(async (sub: commonEventManager.CommonEventSubscriber): Promise<void> => {
      if (settled) {
        commonEventManager.unsubscribe(sub, (err: BusinessError | null) => {});
        return;
      }
      subscriber = sub;
      commonEventManager.subscribe(sub,
        (err: BusinessError | null, data: commonEventManager.CommonEventData): void => {
          if (err) {
            return;
          }
          const parameters = data.parameters;
          let sid = '';
          if (parameters !== undefined) {
            const value: Object | undefined = parameters['sessionId'] as Object | undefined;
            if (typeof value === 'string') {
              sid = value as string;
            }
          }
          if (sid !== sessionId) {
            return;
          }
          if (data.event === EVENT_VPN_START_FAILED) {
            finish(false, data.data ?? 'VPN extension failed');
          } else if (data.event === EVENT_VPN_TUN_CREATED) {
            finish(true);
          }
        });
      const slotTaken = request.recovery && (await probeVpnChannel()).state !== 'absent';
      if (settled || !request.current() || slotTaken) {
        finish(false, CANCELLED);
        return;
      }
      request.dispatched = true;
      startVpnExtension(want).catch((err: Error): void => {
        const why = err?.message ?? 'establish failed';
        hilog.warn(DOMAIN, TAG, 'start VPN extension failed: %{public}s', why);
        finish(false, why);
      });
    }).catch((err: BusinessError): void => {
      hilog.warn(DOMAIN, TAG, 'subscribe tunnel events failed: %{public}s', JSON.stringify(err));
      finish(false, err?.message ?? 'subscribe tunnel events failed');
    });
  });
}

/**
 * 卡片 call 的连接入口：本应用的 TUN 已就绪就保持现状；只剩假承载就先收掉；
 * 没有配置时返回 needsUi，由调用方打开主界面。启动后必须收到本轮会话的
 * TUN_CREATED 或 RPC 确认控制面。数据面健康另由当前 session 的心跳确认。
 */
export async function ensureConnectedHeadless(context: common.UIAbilityContext,
  request: HeadlessRequest = { current: (): boolean => true, sessionId: '', dispatched: false, cancel: null }): Promise<HeadlessConnectResult> {
  const cancelled: HeadlessConnectResult = { ok: false, running: false, error: CANCELLED, needsUi: false };
  const channel = await probeVpnChannel();
  if (!request.current() || (request.recovery && channel.state !== 'absent')) return cancelled;
  if (channel.state === 'owned') {
    const probe = await probeVpnExtension(context, '');
    if (!request.current()) return cancelled;
    // 地址被多个 VPN 共用，只有本应用 RPC 回应才能确认归属；不明时不接管、不清理。
    if (!probe.known || probe.sessionId.length === 0) {
      return { ok: false, running: false, error: 'vpn_slot_unverified', needsUi: false };
    }
    if (probe.tunnelAlive && !probe.smartStopped) {
      request.sessionId = probe.sessionId;
      return { ok: true, running: true, error: '', needsUi: false };
    }
    // 有承载、数据面明确已停：这是一条假连接，先收干净再重新拉。
    hilog.warn(DOMAIN, TAG, 'stale VPN channel found, cleaning it before start');
    try {
      await stopVpnExtension();
    } catch (err) {
      hilog.warn(DOMAIN, TAG, 'stop stale VPN extension failed: %{public}s',
        (err as Error)?.message ?? '');
    }
    if (!(await waitVpn(false, STOP_WAIT_MS))) {
      return { ok: false, running: false, error: 'vpn_slot_unverified', needsUi: false };
    }
    // onDestroy 里 scheduleExit 还要 800ms 才真正退进程；紧接着 start 会
    // 命中旧实例（不重走 onCreate），这里等它退干净。
    await delay(STALE_EXIT_WAIT_MS);
    if (!request.current()) return cancelled;
  } else if (channel.state === 'foreign') {
    return { ok: false, running: false, error: 'vpn_slot_busy', needsUi: false };
  } else if (channel.state === 'unknown') {
    return { ok: false, running: false, error: 'vpn_state_unknown', needsUi: false };
  }

  if (readText(`${context.filesDir}/${CONFIG_FILE}`).length === 0) {
    return { ok: false, running: false, error: 'no config.yaml', needsUi: true };
  }
  const selection = await readAppSelection(context);
  if (!request.current()) return cancelled;
  const sessionId = newSessionId();
  request.sessionId = sessionId;
  const want: Want = vpnWant({
    'vpnConfig': buildVpnConfig(selection),
    'sessionId': sessionId
  });
  const event = await startAndWaitTunnel(request, want, START_WAIT_MS);
  if (!request.current()) return cancelled;
  if (event.ready) {
    // 事件确认启动后立即保留 IPC 绑定，不能等下一轮看门狗才提升扩展驻留。
    await probeVpnExtension(context, sessionId);
    return { ok: true, running: true, error: '', needsUi: false };
  }
  if (event.error.length > 0) {
    return { ok: false, running: false, error: event.error, needsUi: false };
  }
  // 保活补拉不通过冷 RPC 拉起空扩展，也不清理可能刚恢复的隧道。
  if (request.recovery) return { ok: false, running: false, error: 'recovery_timeout', needsUi: false };
  // 事件可能丢：再问一次 RPC，数据面确实就绪也算成功。
  const probe: VpnProbeResult = await probeVpnExtension(context, sessionId);
  if (!request.current()) return cancelled;
  if (probe.known && probe.sessionId === sessionId && probe.tunnelAlive && !probe.smartStopped) {
    return { ok: true, running: true, error: '', needsUi: false };
  }
  if (!probe.known || probe.sessionId !== sessionId) {
    return { ok: false, running: false, error: 'VPN did not come up in time', needsUi: false };
  }
  try {
    await stopVpnExtension();
  } catch (err) {
    hilog.warn(DOMAIN, TAG, 'stop failed VPN extension failed: %{public}s',
      (err as Error)?.message ?? '');
  }
  await waitVpn(false, STOP_WAIT_MS);
  return {
    ok: false,
    running: false,
    error: 'VPN extension is not ready',
    needsUi: false
  };
}
