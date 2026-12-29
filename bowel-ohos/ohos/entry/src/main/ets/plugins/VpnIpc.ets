import { common, Want } from '@kit.AbilityKit';
import { rpc } from '@kit.IPCKit';
import { hilog } from '@kit.PerformanceAnalysisKit';

const DOMAIN = 0x0001;
const TAG = 'BowelVpnIpc';
const DESCRIPTOR = 'com.oboo.bowel.ohos.VpnProbe';
const GET_RUN_TIME = 1001;
const IS_SMART_STOPPED = 1002;
const GET_TUNNEL_READY = 1003;
const PROBE_TIMEOUT_MS = 1200;

export interface VpnProbeResult {
  known: boolean;
  sessionId: string;
  runTime: number;
  tunnelReady: boolean;
  tunnelAlive: boolean;
  smartStopped: boolean;
}

export interface VpnIpcHost {
  getSessionId(): string;
  getRunTime(): number;
  getTunnelReady(): boolean;
  isSmartStopped(): boolean;
}

export class VpnServiceStub extends rpc.RemoteObject {
  private host: VpnIpcHost;

  constructor(host: VpnIpcHost) {
    super(DESCRIPTOR);
    this.host = host;
  }

  onRemoteMessageRequest(code: number, data: rpc.MessageSequence,
    reply: rpc.MessageSequence, _options: rpc.MessageOption): boolean {
    if (data.readInterfaceToken() !== DESCRIPTOR) {
      return false;
    }
    if (code !== GET_RUN_TIME && code !== IS_SMART_STOPPED && code !== GET_TUNNEL_READY) {
      return false;
    }
    reply.writeString(this.host.getSessionId());
    switch (code) {
      case GET_RUN_TIME:
        reply.writeLong(this.host.getRunTime());
        break;
      case IS_SMART_STOPPED:
        reply.writeBoolean(this.host.isSmartStopped());
        break;
      case GET_TUNNEL_READY:
        reply.writeBoolean(this.host.getTunnelReady());
        break;
    }
    return true;
  }
}

interface ProbeValue {
  sessionId: string;
  value: number;
}

function unknownProbe(): VpnProbeResult {
  return {
    known: false, sessionId: '', runTime: 0, tunnelReady: false,
    tunnelAlive: false, smartStopped: false
  };
}

async function requestValue(remote: rpc.IRemoteObject, code: number): Promise<ProbeValue> {
  const data = rpc.MessageSequence.create();
  const reply = rpc.MessageSequence.create();
  try {
    data.writeInterfaceToken(DESCRIPTOR);
    const result = await remote.sendMessageRequest(code, data, reply,
      new rpc.MessageOption(rpc.MessageOption.TF_SYNC));
    if (result.errCode !== 0) {
      throw new Error(`VPN probe RPC error ${result.errCode}`);
    }
    const sessionId = result.reply.readString();
    const value = code === GET_RUN_TIME ? result.reply.readLong()
      : (result.reply.readBoolean() ? 1 : 0);
    return { sessionId: sessionId, value: value };
  } finally {
    // 只能在 sendMessageRequest 完成后释放；外层超时不提前 reclaim 在途 parcel。
    data.reclaim();
    reply.reclaim();
  }
}

interface VpnBinding {
  context: common.UIAbilityContext;
  connectionId: number;
  remote: rpc.IRemoteObject | null;
  closed: boolean;
  disconnected: boolean;
  ready: Promise<rpc.IRemoteObject | null>;
  resolveReady: ((remote: rpc.IRemoteObject | null) => void) | null;
}

// EntryAbility 与 TempAbility 同进程共用；context 只用于释放创建这条绑定的连接。
let vpnBinding: VpnBinding | null = null;
let previousBinding: VpnBinding | null = null;
// 只记住经 RPC 验证过的活会话。onDisconnect、超时、netLost 本身均不是进程死亡证明。
let liveRemote: rpc.IRemoteObject | null = null;
let liveSession: string = '';
let deathRecipient: rpc.DeathRecipient | null = null;
let remoteDied: boolean = false;

function rememberRemote(remote: rpc.IRemoteObject | null, session: string): void {
  if (liveRemote === remote && liveSession === session) return;
  if (liveRemote !== null && deathRecipient !== null) {
    try { liveRemote.unregisterDeathRecipient(deathRecipient, 0); } catch (err) {
      hilog.debug(DOMAIN, TAG, 'old VPN remote already gone');
    }
  }
  liveRemote = remote;
  liveSession = session;
  deathRecipient = null;
  remoteDied = false;
  if (remote === null) return;
  const recipient: rpc.DeathRecipient = {
    onRemoteDied: (): void => {
      if (deathRecipient === recipient) remoteDied = true;
    }
  };
  deathRecipient = recipient;
  try { remote.registerDeathRecipient(recipient, 0); } catch (err) {
    deathRecipient = null;
    hilog.debug(DOMAIN, TAG, 'VPN death notification unavailable');
  }
}

function remoteDead(remote: rpc.IRemoteObject): boolean {
  return (remote === liveRemote && remoteDied) || remote.isObjectDead();
}

export function vpnExtensionDied(session: string): boolean {
  return session.length > 0 && session === liveSession && liveRemote !== null && remoteDead(liveRemote);
}

/** 系统枚举短暂漏项时只允许复核现存代理对象，不冷拉新扩展。 */
export function boundVpnSession(): string {
  return liveRemote !== null && vpnBinding?.remote === liveRemote && !vpnExtensionDied(liveSession) ? liveSession : '';
}

function disconnectBinding(binding: VpnBinding): void {
  if (binding.connectionId < 0 || binding.disconnected) {
    return;
  }
  binding.disconnected = true;
  try {
    binding.context.disconnectServiceExtensionAbility(binding.connectionId).catch((err: Error) => {
      hilog.debug(DOMAIN, TAG, 'probe disconnect failed: %{public}s', JSON.stringify(err));
    });
  } catch (err) {
    hilog.debug(DOMAIN, TAG, 'probe disconnect failed: %{public}s', JSON.stringify(err));
  }
}

function releaseBinding(binding: VpnBinding): void {
  binding.closed = true;
  binding.remote = null;
  if (vpnBinding === binding) {
    vpnBinding = previousBinding;
    previousBinding = null;
  } else if (previousBinding === binding) {
    previousBinding = null;
  }
  if (binding.resolveReady !== null) {
    binding.resolveReady(null);
    binding.resolveReady = null;
  }
  disconnectBinding(binding);
}

export function vpnExtensionBound(): boolean {
  return vpnBinding !== null && !vpnBinding.closed && vpnBinding.remote !== null;
}

/** 明确停 VPN 时释放；旧连接的迟到回调不能重新登记绑定。 */
export function releaseVpnExtension(): void {
  rememberRemote(null, '');
  if (previousBinding !== null) releaseBinding(previousBinding);
  if (vpnBinding !== null) releaseBinding(vpnBinding);
}

function connectBinding(context: common.UIAbilityContext): VpnBinding {
  let resolveReady: ((remote: rpc.IRemoteObject | null) => void) | null = null;
  const ready = new Promise<rpc.IRemoteObject | null>((resolve) => { resolveReady = resolve; });
  const binding: VpnBinding = {
    context: context, connectionId: -1, remote: null, closed: false,
    disconnected: false, ready: ready, resolveReady: resolveReady
  };
  // 必须先登记：connect 可能同步回调，或在回调后才返回 connectionId。
  vpnBinding = binding;
  const want: Want = {
    bundleName: 'com.oboo.bowel.ohos',
    abilityName: 'BowelVpnAbility',
    parameters: { 'bowel_probe': true }
  };
  try {
    binding.connectionId = context.connectServiceExtensionAbility(want, {
      onConnect: (_element, remote: rpc.IRemoteObject): void => {
        if (binding.closed) {
          disconnectBinding(binding);
          return;
        }
        if (binding.resolveReady !== null) {
          binding.resolveReady(remote);
          binding.resolveReady = null;
        }
      },
      onDisconnect: (_element): void => {
        binding.disconnected = true;
        releaseBinding(binding);
      },
      onFailed: (_code: number): void => releaseBinding(binding)
    });
    if (binding.closed) {
      disconnectBinding(binding);
    }
  } catch (err) {
    releaseBinding(binding);
  }
  return binding;
}

/**
 * 只连接探测，不调用 startVpnExtensionAbility；失败/超时保持 unknown。
 * UI 冷接管先验证归属。Temp 就绪后先建新绑定，验证同一会话再释放 UI 绑定。
 * expectedSession 为空时采用扩展的非空 session；非空时必须一致。
 */
export function probeVpnExtension(context: common.UIAbilityContext,
  expectedSession: string, anchor: boolean = false, boundOnly: boolean = false): Promise<VpnProbeResult> {
  return new Promise<VpnProbeResult>((resolve) => {
    let settled = false;
    let binding: VpnBinding | null = null;
    const finish = (result: VpnProbeResult, discard: boolean = false): void => {
      if (!settled) {
        settled = true;
        clearTimeout(timer);
        if (discard && binding !== null && (binding.remote === null || remoteDead(binding.remote))) {
          releaseBinding(binding);
        }
        resolve(result);
      }
    };
    // 同机 IPC 的 MessageOption.waitTime 不保证超时，连接与三次请求共用此限时。
    const timer = setTimeout(() => finish(unknownProbe(), true), PROBE_TIMEOUT_MS);
    if (boundOnly) {
      if (!expectedSession || expectedSession !== boundVpnSession()) {
        finish(unknownProbe());
        return;
      }
    } else if (vpnBinding?.remote && remoteDead(vpnBinding.remote)) {
      releaseBinding(vpnBinding);
    }
    const transfer = !boundOnly && anchor && vpnBinding !== null && vpnBinding.context !== context && previousBinding === null;
    if (transfer) previousBinding = vpnBinding;
    const current = transfer || vpnBinding === null ? connectBinding(context) : vpnBinding;
    binding = current;
    const connected = current.remote === null ? current.ready : Promise.resolve(current.remote);
    connected.then((remote: rpc.IRemoteObject | null) => {
      if (settled || current.closed || remote === null) {
        finish(unknownProbe());
        return;
      }
      Promise.all([
        requestValue(remote, GET_RUN_TIME),
        requestValue(remote, IS_SMART_STOPPED),
        requestValue(remote, GET_TUNNEL_READY)
      ]).then((values: ProbeValue[]) => {
        if (settled || current.closed || vpnBinding !== current || remoteDead(remote)) {
          finish(unknownProbe(), true);
          return;
        }
        const actualSession = values[0].sessionId;
        if (actualSession.length === 0 ||
          values.some((value: ProbeValue): boolean => value.sessionId !== actualSession)) {
          finish(unknownProbe(), true);
          return;
        }
        const smartStopped = values[1].value !== 0;
        const runTime = values[0].value;
        const ready = values[2].value !== 0;
        const alive = runTime > 0 && ready && !smartStopped;
        if (previousBinding !== null) {
          // 交接失败时保留原绑定，不能为更换 owner 造成一次断链。
          if (!alive || (expectedSession.length > 0 && actualSession !== expectedSession) ||
            (liveSession.length > 0 && liveSession !== actualSession)) {
            finish(unknownProbe(), true);
            return;
          }
          releaseBinding(previousBinding);
        }
        current.remote = remote;
        if (expectedSession.length > 0 && actualSession !== expectedSession) {
          finish(unknownProbe());
          return;
        }
        if (alive) {
          rememberRemote(remote, actualSession);
        } else if (smartStopped) {
          rememberRemote(null, '');
        }
        finish({
          known: true, sessionId: actualSession, runTime: runTime,
          tunnelReady: ready, tunnelAlive: runTime > 0 && ready,
          smartStopped: smartStopped
        });
      }).catch(() => finish(unknownProbe(), true));
    });
  });
}
