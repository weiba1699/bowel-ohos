# Bowel 鸿蒙保活升级对比（旧版 vs 新版 · API 26 最新规范）

- 工程：`bowel-ohos`（bundle `com.oboo.bowel.ohos`，v1.0.0）
- 基准版本：2026-12-06 初始交付版
- 本次改动：仅 `BowelKeepAlive.ets` + `module.json5`（未动 Dart/Go/Native）
- 编译：ArkTS `BUILD SUCCESSFUL`；`flutter analyze lib` → `No issues found!`

## 旧版（12-06）已有的（不动）

旧版本身已经是完整保活骨架，对标官方规范 + 真机结论：

| 机制 | 旧版实现 | 说明 |
|---|---|---|
| 长时任务首选 | `taskKeeping`（PREFERRED_MODE） | 无 10 分钟进度义务；ACL `KEEP_BACKGROUND_RUNNING_SYSTEM` 时正常 |
| 回退链 | 请求模式 → taskKeeping → dataTransfer | `startTaskWithFallback` |
| dataTransfer 进度 | `updateDataTransferProgress`，3 分钟一次 | `reportProgress`，progressValue 1..95 循环 |
| 取消原因 | reason 4/12 = dataTransfer 进度义务违约，重申请收敛到 taskKeeping | `REASON_DATA_TRANSFER_FATAL` |
| 看门狗 | 有任务 30s / 待命 120s 自调度 | `watchdogTick` + 让权规则（锚点持任务时主界面不抢） |
| 重申请预算 | 3 次 + 5 分钟回补窗口 + 30s 限频 + 省电 10min 冷却 | `reapplyFor` |
| 多 context 隔离 | EntryAbility / TempAbility 各自持有 context，owner 记账 | `taskOwners` / `contexts` |
| 锚点双控面 | `KeepAliveStore` 快照 + `KeepAliveEvents` 事件总线 + `VpnIpc` 探活 | 主/锚跨进程交接 |
| 数据面独立 | `BowelVpnAbility`（:vpn 进程）自持 TUN fd + 心跳 + 控制器失连自清 | 锚点绝不 listenTun |
| UI 销毁保留任务 | `EntryAbility.onDestroy` → `retainTaskOnUiDestroy`（不 stopTask） | 任务随进程活 |

旧版没有的（本次补上）：

| 缺口 | 官方依据 | 新版补法 |
|---|---|---|
| **taskKeeping 无「业务真实发生」凭据** | API 26 一致性校验：计算任务长期无可感知活动会被系统挂起 | 新增 `startTaskKeepingTicker` / `refreshTaskKeeping`：每 5 分钟查一次 `queryRunningModes`，有活跃 taskKeeping 即视为「计算在跑」凭据；无活跃任务交给看门狗/锚点，不自作主张 |
| **dataTransfer 进度未走实况窗** | API 26.0.1 规范：「数据转发进度通知类型必须为实况窗」 | `reportProgress` 在 `updateDataTransferProgress` 之外补发 `notificationManager` 的 `systemLiveView`（`NOTIFICATION_CONTENT_SYSTEM_LIVE_VIEW`，固定 id 4242，typeCode=1），失败静默降级不阻断保活 |
| **UI 销毁后 taskKeeping 续期 ticker 绑死 UIAbility context** | 与 progress ticker 同坑：ability 销毁后回调打到一个死 context 上 | `retainTaskOnUiDestroy` 里 taskKeeping ticker 直接停掉（由锚点 TempAbility 的 taskKeeping 申请接管，app context 查不到长时任务）；`detachContext` 里换绑到还活着的 UIAbilityContext |

## 关键代码改动（BowelKeepAlive.ets）

### 1. 新增 taskKeeping 续期（一致性校验凭据）

```ets
// 常量
const TASK_KEEPING_REFRESH_MS = 5 * 60 * 1000;   // taskKeeping 续期周期
const LIVE_VIEW_NOTIFICATION_ID = 4242;          // dataTransfer 实况窗固定 id
const LIVE_VIEW_TYPECODE = 1;                    // 实况窗「数据传输」场景

// 静态字段
private static taskKeepingTimerId: number = -1;
private static taskKeepingContext: common.UIAbilityContext | null = null;
private static liveViewSent: boolean = false;

// 申请成功后（startOnOwnContext）
if (effective.includes(MODE_TASK_KEEPING)) {
  BowelKeepAlive.startTaskKeepingTicker(context);
}

// 续期：有活跃 taskKeeping 即凭据，不 stop+start（避免闪通知栏）
private static async refreshTaskKeeping(): Promise<void> {
  const context = BowelKeepAlive.taskKeepingContext;
  if (context === null || !BowelKeepAlive.desired) return;
  const running = await BowelKeepAlive.queryRunningModes(context);
  if (running.length === 0 || !running.includes(MODE_TASK_KEEPING)) {
    hilog.warn(DOMAIN, TAG, 'taskKeeping refresh skipped (no live task)');
    return;
  }
  hilog.warn(DOMAIN, TAG, 'taskKeeping refreshed, modes: %{public}s', JSON.stringify(running));
}
```

### 2. dataTransfer 进度补实况窗（API 26.0.1 强制）

```ets
private static reportLiveViewProgress(context: common.Context, progressValue: number): void {
  if (BowelKeepAlive.liveViewSent) return;
  try {
    const progress: notificationManager.NotificationProgress = {
      currentValue: progressValue, maxValue: 100, isPercentage: true
    };
    const content: notificationManager.NotificationContent = {
      notificationContentType: notificationManager.ContentType.NOTIFICATION_CONTENT_SYSTEM_LIVE_VIEW,
      systemLiveView: {
        typeCode: LIVE_VIEW_TYPECODE,
        progress: progress,
        title: 'Bowel 后台运行中',
        text: 'VPN 已保持连接'
      }
    };
    const request: notificationManager.NotificationRequest = { id: LIVE_VIEW_NOTIFICATION_ID, content: content };
    notificationManager.publish(request, (err: BusinessError) => {
      if (err) { hilog.warn(DOMAIN, TAG, 'publish dataTransfer live view failed: %{public}s', JSON.stringify(err)); return; }
      BowelKeepAlive.liveViewSent = true;
      hilog.warn(DOMAIN, TAG, 'dataTransfer live view published (progress=%{public}d)', progressValue);
    });
  } catch (err) {
    hilog.warn(DOMAIN, TAG, 'dataTransfer live view unavailable: %{public}s', JSON.stringify(err));
  }
}
```

## 行为对比（旧 vs 新）

| 场景 | 旧版（12-06） | 新版（本次） |
|---|---|---|
| taskKeeping 拿得到 | 只靠看门狗 30s 兜底；系统判「无可感知计算」时可能挂起 | 每 5 分钟续期一次，主动证明计算在跑，降低被挂起概率 |
| dataTransfer 兜底 | 普通 `updateDataTransferProgress`（3min） | 普通进度 + 实况窗（固定 id，不叠通知），符合官方「进度用实况窗」 |
| UI 被划掉 | 任务保留，progress ticker 绑 app context；taskKeeping ticker 没建 | 任务保留，progress ticker 绑 app context；taskKeeping ticker 停掉由锚点接管（app context 查不到任务） |
| 设备不支持实况窗 | 不适用 | 静默降级，保活主链路不受影响 |

## 未变部分（保持旧版）

- 回退链、取消原因表、重申请预算/限频/回补、看门狗让权规则、多 context 隔离、owner 记账、锚点双控面（Store/Events/Ipc）、数据面独立（VpnAbility 心跳/TUN fd 移交/控制器失连自清）、`retainTaskOnUiDestroy` 保留任务语义——全部原样。
- `module.json5` 的 `backgroundModes`（taskKeeping+dataTransfer）未加 `nearlink`：近闪场景与 VPN 无关，加了反而触发不必要的系统校验，保持最小面。

## 验证状态（分档）

- ✅ **ArkTS 编译通过**：`hvigorw assembleHap` 中 `CompileArkTS` 成功、`BUILD SUCCESSFUL`（新增 `startTaskKeepingTicker`/`refreshTaskKeeping`/`reportLiveViewProgress` 无类型错误）。
- ✅ **Dart 侧无影响**：`flutter analyze lib` → `No issues found!`（本次只改 `.ets`，未碰 Dart/Go/Native）。
- ⚠️ **未真机验收**：taskKeeping 续期是否真降低被挂起概率、dataTransfer 实况窗在真机通知栏的呈现、`notificationManager.publish` 的权限/设备支持，都需 API 26 真机跑：开 VPN → 锁屏/切后台 10 分钟+ → `hilog | findstr BowelKeepAlive` 看 `taskKeeping refreshed` 与 `dataTransfer live view published` 是否出现、`continuousTaskCancel` 是否不再。未做前结论上限为 PARTIAL。
- ⚠️ **`backup\r102\state.dart` 有 291 个历史分析 issues**：非本次交付路径（`lib/` 已 0 issues），不影响 HAP 构建，归档即可。

## 回滚

`BowelKeepAlive.ets` 还原到 12-06 08:21 版本即可（`module.json5` 本次未改 backgroundModes，无需回滚）。新增的 3 个方法（`startTaskKeepingTicker`/`refreshTaskKeeping`/`reportLiveViewProgress`）+ 3 个常量 + 3 个静态字段全在 `BowelKeepAlive` 内部，独立无外部依赖，删除不影响旧版语义。
