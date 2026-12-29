import { formProvider } from '@kit.FormKit';
import { Caller, common, Want } from '@kit.AbilityKit';
import { rpc } from '@kit.IPCKit';
import { BusinessError } from '@kit.BasicServicesKit';
import hilog from '@ohos.hilog';
import BowelKeepAlive from './BowelKeepAlive';
import { boundVpnSession, releaseVpnExtension } from './VpnIpc';

const DOMAIN = 0x0001;
const TAG = 'BowelTempWatchdog';
const WAIT_OWNER_MS = 1500;
const PREVIEW_OWNER_MS = 5000;
const POLL_MS = 50;

/** 空的跨进程回执：只表示 TempAbility 的 keepalive callee 已经被调用。 */
export class KeepAliveParcel implements rpc.Parcelable {
  marshalling(_dataOut: rpc.MessageSequence): boolean {
    return true;
  }

  unmarshalling(_dataIn: rpc.MessageSequence): boolean {
    return true;
  }
}

export interface TempWatchdogHost {
  readonly context: common.UIAbilityContext;
  startWatch(sessionId: string, starting: boolean): void;
  healthyTs(sessionId: string): number;
  onUiChanged(alive: boolean): void;
  rebuildingSession(): string;
  stopWatch(): void;
}

function delay(ms: number): Promise<void> {
  return new Promise<void>((resolve: () => void) => {
    setTimeout(() => resolve(), ms);
  });
}

/**
 * 主进程与常驻 TempAbility 之间的唯一状态。
 *
 * UI 存活时由 VpnController 负责自动重连；UI 被划掉后 Flutter 引擎销毁，
 * TempAbility 接管 15s/netLost 看门狗。两者同进程，用静态单例交接，
 * 不再造第二套跨进程协议。
 */
export default class TempWatchdog {
  private static host: TempWatchdogHost | null = null;
  private static wanted: boolean = false;
  private static uiAlive: boolean = false;
  private static arming: Promise<boolean> | null = null;
  private static sessionId: string = '';
  private static starting: boolean = false;
  private static previewReady: boolean = false;
  private static previewAttempted: boolean = false;

  static register(host: TempWatchdogHost): void {
    TempWatchdog.host = host;
    if (TempWatchdog.wanted) {
      host.startWatch(TempWatchdog.sessionId, TempWatchdog.starting);
    }
  }

  static unregister(host: TempWatchdogHost): void {
    if (TempWatchdog.host === host) {
      TempWatchdog.host = null;
    }
  }

  static isWanted(): boolean {
    return TempWatchdog.wanted;
  }

  static markWanted(sessionId: string): void {
    TempWatchdog.setSession(sessionId);
    TempWatchdog.wanted = true;
    TempWatchdog.starting = false;
  }

  private static setSession(sessionId: string): void {
    if (sessionId === TempWatchdog.sessionId) return;
    TempWatchdog.sessionId = sessionId;
    TempWatchdog.previewReady = false;
    TempWatchdog.previewAttempted = false;
    TempWatchdog.arming = null;
  }

  private static isCurrent(sessionId: string): boolean {
    return TempWatchdog.wanted && TempWatchdog.sessionId === sessionId;
  }

  /** 只在本轮 L3 拆建期间允许 UI 复用已验证的会话，不能凭一次启动请求认领承载。 */
  static session(): string {
    return TempWatchdog.wanted ? (TempWatchdog.host?.rebuildingSession() ?? '') : '';
  }

  static bindingContext(): common.UIAbilityContext | null {
    return TempWatchdog.wanted ? TempWatchdog.host?.context ?? null : null;
  }

  static boundSession(): string {
    if (!TempWatchdog.wanted || TempWatchdog.host === null || TempWatchdog.starting) return '';
    const session = boundVpnSession();
    return session === TempWatchdog.sessionId ? session : '';
  }

  static healthyTs(sessionId: string): number {
    if (!TempWatchdog.wanted || sessionId !== TempWatchdog.sessionId) return 0;
    return TempWatchdog.host?.healthyTs(sessionId) ?? 0;
  }

  static setUiAlive(alive: boolean): void {
    if (alive === TempWatchdog.uiAlive) return;
    TempWatchdog.uiAlive = alive;
    TempWatchdog.host?.onUiChanged(alive);
  }

  static isUiAlive(): boolean {
    return TempWatchdog.uiAlive;
  }

  static pausePreview(): void {
    TempWatchdog.previewReady = false;
  }

  /** 用户主动关闭：停止看门狗；BowelKeepAlive.stop() 由调用方释放任务。 */
  static stop(): void {
    TempWatchdog.wanted = false;
    TempWatchdog.sessionId = '';
    TempWatchdog.starting = false;
    TempWatchdog.previewReady = false;
    TempWatchdog.previewAttempted = false;
    TempWatchdog.arming = null;
    releaseVpnExtension();
    const host = TempWatchdog.host;
    if (host !== null) {
      host.stopWatch();
    }
  }

  /** 通过无窗口 call 拉起 TempAbility；隧道建立后可尝试一次卡片预览。 */
  static arm(context: common.UIAbilityContext, sessionId: string = '', starting: boolean = false,
    trace: (message: string) => void = (_message: string): void => {}, previewReady: boolean = !starting): Promise<boolean> {
    TempWatchdog.setSession(sessionId);
    TempWatchdog.wanted = true;
    TempWatchdog.starting = starting;
    TempWatchdog.previewReady = TempWatchdog.previewReady || previewReady;
    if (TempWatchdog.host !== null) {
      TempWatchdog.host.startWatch(sessionId, starting);
      return TempWatchdog.waitForOwner(sessionId);
    }
    if (TempWatchdog.arming !== null) return TempWatchdog.arming;
    const run = TempWatchdog.doArm(context, trace, sessionId).finally((): void => {
      if (TempWatchdog.arming === run) TempWatchdog.arming = null;
    });
    TempWatchdog.arming = run;
    return run;
  }

  private static async doArm(context: common.UIAbilityContext, trace: (message: string) => void,
    sessionId: string): Promise<boolean> {
    let caller: Caller | null = null;
    let called = false;
    const want: Want = {
      bundleName: 'com.oboo.bowel.ohos', abilityName: 'TempAbility'
    };
    try {
      caller = await context.startAbilityByCall(want);
      if (!TempWatchdog.isCurrent(sessionId)) return false;
      await caller.call('keepalive', new KeepAliveParcel());
      called = true;
    } catch (err) {
      trace(`TempAbility call failed code=${(err as BusinessError)?.code ?? -1}`);
    } finally {
      if (caller !== null) {
        try { caller.release(); } catch (err) {
          hilog.debug(DOMAIN, TAG, 'caller.release failed: %{public}s', JSON.stringify(err));
        }
      }
    }
    if (called && await TempWatchdog.waitForOwner(sessionId)) return true;
    if (!TempWatchdog.isCurrent(sessionId) || !TempWatchdog.uiAlive || !TempWatchdog.previewReady ||
      !TempWatchdog.openCardPreview(trace)) return false;
    trace('TempAbility call fallback opened BowelCard preview');
    return TempWatchdog.waitForOwner(sessionId, PREVIEW_OWNER_MS);
  }

  private static openCardPreview(trace: (message: string) => void): boolean {
    if (TempWatchdog.previewAttempted) return false;
    TempWatchdog.previewAttempted = true;
    const want: Want = {
      bundleName: 'com.oboo.bowel.ohos',
      abilityName: 'BowelFormAbility',
      parameters: {
        'ohos.extra.param.key.form_dimension': 1,
        'ohos.extra.param.key.form_name': '',
        'ohos.extra.param.key.module_name': 'entry'
      }
    };
    try {
      formProvider.openFormManager(want);
      return true;
    } catch (err) {
      const failure = err as BusinessError;
      trace(`BowelCard preview failed code=${failure?.code ?? -1} message=${failure?.message ?? ''}`);
      return false;
    }
  }

  private static async waitForOwner(sessionId: string, timeoutMs: number = WAIT_OWNER_MS): Promise<boolean> {
    const deadline = Date.now() + timeoutMs;
    while (TempWatchdog.isCurrent(sessionId) && Date.now() < deadline) {
      const status = BowelKeepAlive.status();
      if (TempWatchdog.host !== null) {
        if (status.owner === 'TempAbility' && status.state === 'active') return true;
        if (status.state === 'off' && !BowelKeepAlive.isPending()) return false;
      }
      await delay(POLL_MS);
    }
    return false;
  }
}
