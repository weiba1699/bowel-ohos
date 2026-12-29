import { common, wantAgent } from '@kit.AbilityKit';
import { backgroundTaskManager } from '@kit.BackgroundTasksKit';
import { hilog } from '@kit.PerformanceAnalysisKit';
import { BusinessError } from '@kit.BasicServicesKit';
import process from '@ohos.process';
import commonEventManager from '@ohos.commonEventManager';
import { vpnActive } from './VpnSystem';

const DOMAIN = 0x0001;
const TAG = 'BowelKeepAlive';
const VPN_STOPPED = 'com.oboo.bowel.ohos.VPN_STOPPED';

export interface KeepAliveStatus {
  mode: string;
  state: string;
  owner: string;
  taskId: number;
  notificationId: number;
  error: string;
}

/** 一条官方计算任务，优先由 TempAbility 持有。Entry 只负责前台兜底。 */
export default class BowelKeepAlive {
  private static owner: common.UIAbilityContext | null = null;
  private static taskAbilityName: string = '';
  private static taskId: number = -1;
  private static notificationId: number = -1;
  private static suspended: boolean = false;
  private static wanted: boolean = false;
  private static vpnReady: boolean = false;
  private static blocked: boolean = false;
  private static generation: number = 0;
  private static queue: Promise<void> = Promise.resolve();
  private static registered: boolean = false;
  private static releasing: boolean = false;
  private static applying: boolean = false;
  private static applyingContext: common.UIAbilityContext | null = null;
  private static canceledWhileApplying: Map<number, string> = new Map();
  private static lastError: string = '';
  private static listeners: Set<() => void> = new Set();
  private static vpnEvents: commonEventManager.CommonEventSubscriber | null = null;

  static hasTask(): boolean { return BowelKeepAlive.owner !== null; }
  static ownsTask(context: common.UIAbilityContext): boolean { return BowelKeepAlive.owner === context; }
  static isPending(): boolean { return BowelKeepAlive.wanted && !BowelKeepAlive.blocked && !BowelKeepAlive.hasTask(); }
  static vpnConnected(): void {
    BowelKeepAlive.vpnReady = true;
  }
  static vpnRecovering(): void {
    BowelKeepAlive.vpnReady = false;
  }
  static addListener(listener: () => void): void { BowelKeepAlive.listeners.add(listener); }
  static removeListener(listener: () => void): void { BowelKeepAlive.listeners.delete(listener); }

  static status(): KeepAliveStatus {
    return {
      mode: 'taskKeeping',
      state: BowelKeepAlive.hasTask() ? (BowelKeepAlive.suspended ? 'suspended' : 'active') : 'off',
      owner: BowelKeepAlive.taskAbilityName.length > 0
        ? BowelKeepAlive.taskAbilityName : (BowelKeepAlive.owner?.abilityInfo.name ?? ''),
      taskId: BowelKeepAlive.taskId,
      notificationId: BowelKeepAlive.notificationId,
      error: BowelKeepAlive.lastError
    };
  }

  private static notify(): void {
    BowelKeepAlive.listeners.forEach((listener: () => void): void => {
      try { listener(); } catch (err) {
        hilog.warn(DOMAIN, TAG, 'task listener failed: %{public}s', JSON.stringify(err));
      }
    });
  }

  private static clear(): void {
    BowelKeepAlive.owner = null;
    BowelKeepAlive.taskAbilityName = '';
    BowelKeepAlive.taskId = -1;
    BowelKeepAlive.notificationId = -1;
    BowelKeepAlive.suspended = false;
    if (BowelKeepAlive.vpnEvents) {
      commonEventManager.unsubscribe(BowelKeepAlive.vpnEvents, (err: BusinessError | null): void => {});
      BowelKeepAlive.vpnEvents = null;
    }
    BowelKeepAlive.notify();
  }

  private static cancelHandler = (info: backgroundTaskManager.ContinuousTaskCancelInfo): void => {
    const reason = `task canceled: reason=${info.reason}, detailed=${info.detailedReason ?? 0}`;
    if (info.id !== BowelKeepAlive.taskId || !BowelKeepAlive.hasTask()) {
      if (BowelKeepAlive.applying && !BowelKeepAlive.releasing) {
        BowelKeepAlive.canceledWhileApplying.set(info.id, reason);
      }
      return;
    }
    if (!BowelKeepAlive.releasing) {
      ++BowelKeepAlive.generation;
      BowelKeepAlive.blocked = true;
      BowelKeepAlive.lastError = reason;
      hilog.warn(DOMAIN, TAG, '%{public}s; waiting for explicit user action', reason);
    }
    BowelKeepAlive.clear();
  };

  private static suspendHandler = (info: backgroundTaskManager.ContinuousTaskSuspendInfo): void => {
    if (info.continuousTaskId === BowelKeepAlive.taskId && BowelKeepAlive.hasTask()) {
      BowelKeepAlive.suspended = info.suspendState;
      hilog.warn(DOMAIN, TAG, 'task suspended=%{public}s reason=%{public}d', `${info.suspendState}`, info.suspendReason);
      BowelKeepAlive.notify();
    }
  };

  private static activeHandler = (info: backgroundTaskManager.ContinuousTaskActiveInfo): void => {
    if (info.id === BowelKeepAlive.taskId && BowelKeepAlive.hasTask()) {
      BowelKeepAlive.suspended = false;
      BowelKeepAlive.notify();
    }
  };

  private static register(): void {
    if (BowelKeepAlive.registered) { return; }
    backgroundTaskManager.on('continuousTaskCancel', BowelKeepAlive.cancelHandler);
    backgroundTaskManager.on('continuousTaskSuspend', BowelKeepAlive.suspendHandler);
    backgroundTaskManager.on('continuousTaskActive', BowelKeepAlive.activeHandler);
    BowelKeepAlive.registered = true;
  }

  private static async watchVpnStop(generation: number): Promise<void> {
    if (BowelKeepAlive.vpnEvents !== null) { return; }
    const subscriber = await commonEventManager.createSubscriber({
      events: [VPN_STOPPED], publisherBundleName: 'com.oboo.bowel.ohos'
    });
    if (generation !== BowelKeepAlive.generation || !BowelKeepAlive.wanted) {
      commonEventManager.unsubscribe(subscriber, (err: BusinessError | null): void => {});
      return;
    }
    BowelKeepAlive.vpnEvents = subscriber;
    commonEventManager.subscribe(subscriber,
      (err: BusinessError | null, data: commonEventManager.CommonEventData): void => {
        if (!err && data.event === VPN_STOPPED) {
          BowelKeepAlive.releaseIfVpnStopped().catch((failure: Error): void => {
            hilog.warn(DOMAIN, TAG, 'VPN stop cleanup failed: %{public}s', JSON.stringify(failure));
          });
        }
      });
  }

  private static async releaseIfVpnStopped(): Promise<void> {
    const owner = BowelKeepAlive.owner;
    const generation = BowelKeepAlive.generation;
    if (owner === null || BowelKeepAlive.applying || !BowelKeepAlive.vpnReady || await vpnActive()) { return; }
    if (BowelKeepAlive.vpnReady && owner === BowelKeepAlive.owner && generation === BowelKeepAlive.generation) {
      await BowelKeepAlive.stop();
    }
  }

  private static isKnownTask(context: common.UIAbilityContext, task: backgroundTaskManager.ContinuousTaskInfo): boolean {
    return task.uid === process.uid && task.uid === context.applicationInfo.uid &&
      task.wantAgentBundleName === 'com.oboo.bowel.ohos' && task.wantAgentAbilityName === 'EntryAbility' &&
      (task.abilityName === 'EntryAbility' || task.abilityName === 'TempAbility') &&
      !task.isFromWebView && task.backgroundModes.includes('taskKeeping');
  }

  private static async stopKnownTasks(
    context: common.UIAbilityContext,
    tasks: backgroundTaskManager.ContinuousTaskInfo[],
    generation: number
  ): Promise<boolean> {
    let stopped = true;
    for (const task of tasks) {
      if (!BowelKeepAlive.wanted || BowelKeepAlive.blocked || generation !== BowelKeepAlive.generation) return false;
      if (BowelKeepAlive.canceledWhileApplying.has(task.continuousTaskId)) continue;
      try {
        await backgroundTaskManager.stopBackgroundRunning(context, task.continuousTaskId);
        BowelKeepAlive.canceledWhileApplying.delete(task.continuousTaskId);
      } catch (err) {
        stopped = false;
        hilog.warn(DOMAIN, TAG, 'known task release failed id=%{public}d: %{public}s',
          task.continuousTaskId, JSON.stringify(err));
      }
      if (!BowelKeepAlive.wanted || BowelKeepAlive.blocked || generation !== BowelKeepAlive.generation) return false;
    }
    return stopped;
  }

  private static async reuseExistingTask(
    context: common.UIAbilityContext,
    generation: number,
    takeOver: boolean
  ): Promise<boolean | null> {
    let tasks: backgroundTaskManager.ContinuousTaskInfo[];
    try {
      tasks = await backgroundTaskManager.getAllContinuousTasks(context, true);
    } catch (err) {
      hilog.warn(DOMAIN, TAG, 'existing task query failed: %{public}s', JSON.stringify(err));
      return null;
    }
    if (!BowelKeepAlive.wanted || BowelKeepAlive.blocked || generation !== BowelKeepAlive.generation) return false;
    if (BowelKeepAlive.canceledWhileApplying.size > 0) {
      BowelKeepAlive.blocked = true;
      BowelKeepAlive.lastError = 'task canceled while reusing existing tasks';
      BowelKeepAlive.clear();
      return false;
    }

    const known = tasks.filter((item: backgroundTaskManager.ContinuousTaskInfo): boolean =>
      BowelKeepAlive.isKnownTask(context, item));
    const live = known.filter((item: backgroundTaskManager.ContinuousTaskInfo): boolean =>
      !BowelKeepAlive.canceledWhileApplying.has(item.continuousTaskId));
    const sameProcess = live.filter((item: backgroundTaskManager.ContinuousTaskInfo): boolean => item.pid === process.pid);
    const abilityName = context.abilityInfo.name;
    const hasTemp = live.some((item: backgroundTaskManager.ContinuousTaskInfo): boolean => item.abilityName === 'TempAbility');
    const matching = sameProcess.filter((item: backgroundTaskManager.ContinuousTaskInfo): boolean => item.abilityName === abilityName);
    matching.sort((a: backgroundTaskManager.ContinuousTaskInfo,
      b: backgroundTaskManager.ContinuousTaskInfo): number => Number(a.suspendState) - Number(b.suspendState));
    const task = matching[0];

    // Temp 已存在时 Entry 只清理自身兜底，不借用或伪造 Temp 的 context。
    if (hasTemp && abilityName === 'EntryAbility') {
      const entries = sameProcess.filter((item: backgroundTaskManager.ContinuousTaskInfo): boolean => item.abilityName === 'EntryAbility');
      const stopped = await BowelKeepAlive.stopKnownTasks(context, entries, generation);
      if (!BowelKeepAlive.wanted || generation !== BowelKeepAlive.generation) return false;
      if (!stopped) BowelKeepAlive.lastError = 'known Entry task cleanup incomplete; Temp task retained';
      return false;
    }

    if (abilityName === 'TempAbility' && hasTemp && task === undefined) {
      const entries = sameProcess.filter((item: backgroundTaskManager.ContinuousTaskInfo): boolean => item.abilityName === 'EntryAbility');
      const stopped = await BowelKeepAlive.stopKnownTasks(context, entries, generation);
      if (!BowelKeepAlive.wanted || generation !== BowelKeepAlive.generation) return false;
      BowelKeepAlive.lastError = stopped
        ? 'Temp task belongs to another process; retained'
        : 'known Entry task cleanup incomplete; Temp task retained';
      return false;
    }

    if (task !== undefined) {
      BowelKeepAlive.owner = context;
      BowelKeepAlive.taskAbilityName = abilityName;
      BowelKeepAlive.taskId = task.continuousTaskId;
      BowelKeepAlive.notificationId = task.notificationId;
      BowelKeepAlive.suspended = task.suspendState;
      BowelKeepAlive.lastError = '';
      const duplicates = sameProcess.filter((item: backgroundTaskManager.ContinuousTaskInfo): boolean =>
        item.continuousTaskId !== task.continuousTaskId);
      const stopped = await BowelKeepAlive.stopKnownTasks(context, duplicates, generation);
      if (BowelKeepAlive.owner !== context || BowelKeepAlive.taskId !== task.continuousTaskId ||
        !BowelKeepAlive.wanted || BowelKeepAlive.blocked || generation !== BowelKeepAlive.generation) return false;
      if (!stopped) BowelKeepAlive.lastError = 'duplicate task cleanup incomplete; reused task retained';
      hilog.info(DOMAIN, TAG, 'reused taskKeeping owner=%{public}s id=%{public}d duplicateCleanup=%{public}s',
        abilityName, task.continuousTaskId, `${stopped}`);
      BowelKeepAlive.notify();
      return BowelKeepAlive.hasTask() && BowelKeepAlive.wanted && generation === BowelKeepAlive.generation &&
        !BowelKeepAlive.suspended;
    }

    const canceled = known.find((item: backgroundTaskManager.ContinuousTaskInfo): boolean =>
      item.abilityName === abilityName && BowelKeepAlive.canceledWhileApplying.has(item.continuousTaskId));
    if (canceled !== undefined) {
      ++BowelKeepAlive.generation;
      BowelKeepAlive.blocked = true;
      BowelKeepAlive.lastError = BowelKeepAlive.canceledWhileApplying.get(canceled.continuousTaskId) ?? 'task canceled';
      BowelKeepAlive.clear();
      return false;
    }
    if (live.length === 0) return null;
    if (sameProcess.length === 0) {
      BowelKeepAlive.lastError = 'known task belongs to another process; not adopted or stopped';
      return false;
    }
    if (abilityName === 'TempAbility' && takeOver) {
      const entries = sameProcess.filter((item: backgroundTaskManager.ContinuousTaskInfo): boolean => item.abilityName === 'EntryAbility');
      if (!await BowelKeepAlive.stopKnownTasks(context, entries, generation)) {
        if (generation === BowelKeepAlive.generation) BowelKeepAlive.lastError = 'Entry task handoff failed';
        return false;
      }
      return null;
    }
    return false;
  }

  private static async stopUntrackedTasks(context: common.UIAbilityContext, abilityName?: string): Promise<void> {
    const tasks = await backgroundTaskManager.getAllContinuousTasks(context, true);
    for (const task of tasks) {
      if (!BowelKeepAlive.isKnownTask(context, task) || task.pid !== process.pid ||
        (abilityName !== undefined && task.abilityName !== abilityName)) continue;
      await backgroundTaskManager.stopBackgroundRunning(context, task.continuousTaskId);
    }
    if (!BowelKeepAlive.hasTask()) BowelKeepAlive.clear();
  }

  /** 只有连接按钮/卡片点击才解除取消抑制。 */
  static start(context: common.UIAbilityContext, explicit: boolean = false, takeOver: boolean = false): Promise<boolean> {
    if (explicit) { BowelKeepAlive.blocked = false; }
    if (BowelKeepAlive.blocked) { return Promise.resolve(false); }
    BowelKeepAlive.wanted = true;
    const generation = BowelKeepAlive.generation;
    const operation = BowelKeepAlive.queue.then(async (): Promise<boolean> => {
      if (!BowelKeepAlive.wanted || BowelKeepAlive.blocked || generation !== BowelKeepAlive.generation) { return false; }
      BowelKeepAlive.applying = true;
      BowelKeepAlive.applyingContext = context;
      // 仅 Temp 注册晚于前台兜底时交接。正常连接直接由 Temp 持有，上滑不进此队列。
      if (takeOver && BowelKeepAlive.taskAbilityName === 'EntryAbility' &&
        context.abilityInfo.name === 'TempAbility') {
        await BowelKeepAlive.release();
        if (!BowelKeepAlive.wanted || BowelKeepAlive.blocked || generation !== BowelKeepAlive.generation) return false;
      }
      if (BowelKeepAlive.hasTask()) {
        if (BowelKeepAlive.taskAbilityName === context.abilityInfo.name) BowelKeepAlive.owner = context;
        return !BowelKeepAlive.suspended;
      }
      BowelKeepAlive.register();
      await BowelKeepAlive.watchVpnStop(generation);
      if (!BowelKeepAlive.wanted || BowelKeepAlive.blocked || generation !== BowelKeepAlive.generation) return false;
      const reused = await BowelKeepAlive.reuseExistingTask(context, generation, takeOver);
      if (!BowelKeepAlive.wanted || BowelKeepAlive.blocked || generation !== BowelKeepAlive.generation) return false;
      if (reused !== null) {
        if (!BowelKeepAlive.hasTask()) BowelKeepAlive.clear();
        return reused;
      }
      const agent = await wantAgent.getWantAgent({
        wants: [{ bundleName: 'com.oboo.bowel.ohos', moduleName: 'entry', abilityName: 'EntryAbility' }],
        operationType: wantAgent.OperationType.START_ABILITY,
        requestCode: 0,
        wantAgentFlags: [wantAgent.WantAgentFlags.UPDATE_PRESENT_FLAG]
      });
      if (!BowelKeepAlive.wanted || BowelKeepAlive.blocked || generation !== BowelKeepAlive.generation) { return false; }
      const request = new backgroundTaskManager.ContinuousTaskRequest();
      request.backgroundTaskModes = [backgroundTaskManager.BackgroundTaskMode.MODE_TASK_KEEPING];
      request.backgroundTaskSubmodes = [backgroundTaskManager.BackgroundTaskSubmode.SUBMODE_NORMAL_NOTIFICATION];
      request.wantAgent = agent;
      const result = await backgroundTaskManager.startBackgroundRunning(context, request);
      const canceled = BowelKeepAlive.canceledWhileApplying.get(result.continuousTaskId ?? -1);
      if (canceled !== undefined) {
        if (generation === BowelKeepAlive.generation && BowelKeepAlive.wanted) {
          ++BowelKeepAlive.generation;
          BowelKeepAlive.lastError = canceled;
          BowelKeepAlive.blocked = true;
        }
        BowelKeepAlive.clear();
        return false;
      }
      BowelKeepAlive.owner = context;
      BowelKeepAlive.taskAbilityName = context.abilityInfo.name;
      BowelKeepAlive.taskId = result.continuousTaskId ?? -1;
      BowelKeepAlive.notificationId = result.notificationId;
      BowelKeepAlive.suspended = false;
      if (BowelKeepAlive.taskId < 0) {
        try {
          const tasks = await backgroundTaskManager.getAllContinuousTasks(context, true);
          const task = tasks.find((item: backgroundTaskManager.ContinuousTaskInfo): boolean =>
            BowelKeepAlive.isKnownTask(context, item) && item.pid === process.pid &&
            item.abilityName === context.abilityInfo.name && item.notificationId === result.notificationId);
          if (task === undefined || BowelKeepAlive.canceledWhileApplying.has(task.continuousTaskId)) {
            if (generation === BowelKeepAlive.generation && BowelKeepAlive.wanted) {
              ++BowelKeepAlive.generation;
              BowelKeepAlive.lastError = 'continuous task missing after registration';
              BowelKeepAlive.blocked = true;
            }
            BowelKeepAlive.clear();
            return false;
          }
          BowelKeepAlive.taskId = task.continuousTaskId;
          BowelKeepAlive.suspended = task.suspendState;
        } catch (err) {
          // 查询失败不是任务消失；保留 owner，关闭时仍能按上下文释放。
          hilog.warn(DOMAIN, TAG, 'task ID query failed: %{public}s', JSON.stringify(err));
        }
      }
      if (!BowelKeepAlive.wanted || BowelKeepAlive.blocked || generation !== BowelKeepAlive.generation) {
        await BowelKeepAlive.release();
        return false;
      }
      BowelKeepAlive.lastError = '';
      hilog.warn(DOMAIN, TAG, 'official taskKeeping active owner=%{public}s id=%{public}d',
        context.abilityInfo.name, BowelKeepAlive.taskId);
      BowelKeepAlive.notify();
      return BowelKeepAlive.hasTask() && BowelKeepAlive.wanted && generation === BowelKeepAlive.generation &&
        !BowelKeepAlive.suspended;
    }).catch((err: Error): boolean => {
      if (generation !== BowelKeepAlive.generation) { return false; }
      BowelKeepAlive.lastError = err.message ?? JSON.stringify(err);
      BowelKeepAlive.blocked = true;
      hilog.warn(DOMAIN, TAG, 'taskKeeping failed: %{public}s', BowelKeepAlive.lastError);
      if (!BowelKeepAlive.hasTask()) { BowelKeepAlive.clear(); } else { BowelKeepAlive.notify(); }
      return false;
    }).finally((): void => {
      BowelKeepAlive.applying = false;
      BowelKeepAlive.applyingContext = null;
      BowelKeepAlive.canceledWhileApplying.clear();
    });
    BowelKeepAlive.queue = operation.then((): void => {}, (): void => {});
    return operation;
  }

  static stop(): Promise<void> {
    const pendingContext = BowelKeepAlive.applyingContext;
    BowelKeepAlive.wanted = false;
    BowelKeepAlive.vpnReady = false;
    ++BowelKeepAlive.generation;
    const operation = BowelKeepAlive.queue.then(async (): Promise<void> => {
      await BowelKeepAlive.release();
      if (pendingContext !== null) await BowelKeepAlive.stopUntrackedTasks(pendingContext);
    });
    BowelKeepAlive.queue = operation.then((): void => {}, (): void => {});
    return operation;
  }

  static stopOwner(context: common.UIAbilityContext): Promise<void> {
    const pending = BowelKeepAlive.applyingContext === context;
    const stopping = BowelKeepAlive.owner === context || pending;
    if (stopping) {
      BowelKeepAlive.wanted = false;
      BowelKeepAlive.vpnReady = false;
      ++BowelKeepAlive.generation;
    }
    const operation = BowelKeepAlive.queue.then(async (): Promise<void> => {
      if (BowelKeepAlive.owner === context) {
        if (!stopping) {
          BowelKeepAlive.wanted = false;
          BowelKeepAlive.vpnReady = false;
          ++BowelKeepAlive.generation;
        }
        await BowelKeepAlive.release();
      }
      if (pending) await BowelKeepAlive.stopUntrackedTasks(context, context.abilityInfo.name);
    });
    BowelKeepAlive.queue = operation.then((): void => {}, (): void => {});
    return operation;
  }

  private static async release(): Promise<void> {
    const owner = BowelKeepAlive.owner;
    const id = BowelKeepAlive.taskId;
    if (owner === null) { BowelKeepAlive.clear(); return; }
    BowelKeepAlive.releasing = true;
    try {
      if (id >= 0) { await backgroundTaskManager.stopBackgroundRunning(owner, id); }
      else { await backgroundTaskManager.stopBackgroundRunning(owner); }
      if (BowelKeepAlive.owner === owner && BowelKeepAlive.taskId === id) { BowelKeepAlive.clear(); }
    } finally { BowelKeepAlive.releasing = false; }
  }
}
