import { FlutterAbility, FlutterEngine } from '@ohos/flutter_ohos';
import { AbilityConstant, Want } from '@kit.AbilityKit';
import { hilog } from '@kit.PerformanceAnalysisKit';
import { BusinessError } from '@kit.BasicServicesKit';
import { window } from '@kit.ArkUI';
import entry from 'libentry.so';
import { GeneratedPluginRegistrant } from '../plugins/GeneratedPluginRegistrant';
import BowelPlugin from '../plugins/BowelPlugin';
import DiagLog from '../plugins/DiagLog';

const DOMAIN = 0x0001;
const TAG = 'EntryAbility';

export default class EntryAbility extends FlutterAbility {
  private diag: DiagLog = new DiagLog();
  private plugin: BowelPlugin | null = null;
  private trimPending: boolean = false;

  onCreate(want: Want, launchParam: AbilityConstant.LaunchParam): void {
    this.diag.setContext(this.context);
    this.diag.recordLaunch('EntryAbility', launchParam);
    this.diag.append('EntryAbility onCreate: begin');
    super.onCreate(want, launchParam);
    this.applyLink(want);
    this.diag.append('EntryAbility onCreate: end');
  }

  onNewWant(want: Want, launchParam: AbilityConstant.LaunchParam): void {
    this.diag.append('EntryAbility onNewWant: begin');
    super.onNewWant(want, launchParam);
    this.applyLink(want);
    this.diag.append('EntryAbility onNewWant: end');
  }

  onForeground(): void {
    this.trimPending = false;
    this.diag.append('EntryAbility onForeground: begin');
    super.onForeground();
    this.diag.append('EntryAbility onForeground: end');
  }

  onBackground(): void {
    this.diag.append('EntryAbility onBackground: begin');
    super.onBackground();
    // 建链窗口内推迟非必要的 VM 回收。系统低内存回调仍立即处理。
    this.trimPending = true;
    const trim = (): void => {
      if (!this.trimPending) return;
      this.trimPending = false;
      this.getFlutterEngine()?.getDartExecutor().notifyLowMemoryWarning();
    };
    if (!this.plugin?.deferTrimUntilEstablished(trim)) trim();
    this.diag.append('EntryAbility onBackground: end');
  }

  onMemoryLevel(level: AbilityConstant.MemoryLevel): void {
    super.onMemoryLevel(level);
    // 宿主已转发前台 CRITICAL，补齐低内存和后台告警，避免重复触发。
    if (level === AbilityConstant.MemoryLevel.MEMORY_LEVEL_LOW ||
      level === AbilityConstant.MemoryLevel.MEMORY_LEVEL_BACKGROUND_LOW ||
      level === AbilityConstant.MemoryLevel.MEMORY_LEVEL_BACKGROUND_CRITICAL) {
      const engine = this.getFlutterEngine();
      engine?.getDartExecutor().notifyLowMemoryWarning();
      engine?.getSystemChannel()?.sendMemoryPressureWarning();
    }
  }

  onWindowStageCreate(stage: window.WindowStage): void {
    this.diag.append('EntryAbility onWindowStageCreate: begin');
    super.onWindowStageCreate(stage);
    this.diag.append('EntryAbility onWindowStageCreate: end');
  }

  onWindowStageDestroy(): void {
    this.diag.append('EntryAbility onWindowStageDestroy: begin');
    super.onWindowStageDestroy();
    this.diag.append('EntryAbility onWindowStageDestroy: end');
  }

  /** UI 销毁前交接，不能等 Flutter 卸载插件后再判断连接意图。 */
  onDestroy(): void {
    this.trimPending = false;
    this.diag.append('EntryAbility onDestroy: begin');
    const keepAliveOnRemove = this.plugin?.prepareUiRemoval() ?? false;
    this.plugin = null;
    if (keepAliveOnRemove) {
      this.diag.append('EntryAbility onDestroy keepAliveOnRemove=true, tunnel & task left running');
    } else {
      this.diag.append('EntryAbility detachBridge: begin');
      try {
        entry.detachBridge();
        this.diag.append('EntryAbility detachBridge: end');
      } catch (err) {
        hilog.warn(DOMAIN, TAG, 'detachBridge on destroy failed: %{public}s', JSON.stringify(err));
      }
    }
    this.diag.append('EntryAbility Flutter destroy: begin');
    super.onDestroy();
    this.diag.append('EntryAbility onDestroy: end');
  }

  private applyLink(want: Want): void {
    const uri = (want.uri ?? '').trim();
    if (uri.length === 0) return;
    // 机场网页的「一键订阅」多走 clash://install-config?url=…，其余客户端
    // 还常用这些 scheme；只接安装链接，真正的订阅地址由 core 校验并弹确认。
    const schemes = ['bowel', 'clash', 'clashx', 'clash-meta', 'mihomo', 'stash', 'clashmi', 'flclash', 'sub'];
    const lower = uri.toLowerCase();
    for (const scheme of schemes) {
      if (lower.startsWith(scheme + ':')) {
        BowelPlugin.setPendingLink(uri);
        return;
      }
    }
  }

  configureFlutterEngine(flutterEngine: FlutterEngine) {
    super.configureFlutterEngine(flutterEngine);
    GeneratedPluginRegistrant.registerWith(flutterEngine);
    // Bowel 的 Dart 只认 bowel/core 与 bowel/shell，没有 pub 插件，
    // 所以由宿主直接按 context 构造并挂到引擎上。
    const plugin = new BowelPlugin(this.context);
    this.plugin = plugin;
    flutterEngine.getPlugins()?.add(plugin);
  }

  /**
   * Dart 的 SystemNavigator.pop()（根页面按返回）走这里：只把 UIAbility 移到
   * 后台，不 terminateSelf，引擎与 Go 控制面都保留。
   */
  popSystemNavigator(): boolean {
    this.context.moveAbilityToBackground().catch((err: BusinessError) => {
      hilog.warn(DOMAIN, TAG, 'moveAbilityToBackground failed: %{public}s', JSON.stringify(err));
    });
    return true;
  }
}