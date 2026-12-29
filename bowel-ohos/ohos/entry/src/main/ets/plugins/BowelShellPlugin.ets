import { MethodCall, MethodCallHandler, MethodResult } from '@ohos/flutter_ohos';
import { abilityAccessCtrl, common, PermissionRequestResult, Permissions } from '@kit.AbilityKit';
import bundleManager from '@ohos.bundle.bundleManager';
import { fileIo as fs, picker } from '@kit.CoreFileKit';
import { photoAccessHelper } from '@kit.MediaLibraryKit';
import { BusinessError } from '@kit.BasicServicesKit';
import { hilog } from '@kit.PerformanceAnalysisKit';
import preferences from '@ohos.data.preferences';
import Want from '@ohos.app.ability.Want';
import { antifraudPicker } from '@kit.DeviceSecurityKit';
import { scanBarcode } from '@kit.ScanKit';
import pasteboard from '@ohos.pasteboard';
import { AppSplitData, AppSplitStore } from './AppSplitStore';

const DOMAIN = 0x0001;
const TAG = 'BowelShell';
const PREFS_NAME = 'bowel';

/** 把选择器返回的 URI 复制到 cacheDir，返回 Go 核心可直接读取的沙箱路径 */
function copyPickedToCache(context: common.UIAbilityContext, uri: string, prefix: string): string | null {
  try {
    const cleanPath = uri.split('?')[0];
    const segment = cleanPath.split('/').pop() ?? '';
    let name = segment;
    try {
      name = decodeURIComponent(segment);
    } catch (err) {
      name = segment;
    }
    if (name.length === 0) {
      name = `${prefix}_${Date.now()}`;
    }
    const dst = `${context.cacheDir}/${prefix}_${Date.now()}_${name}`;
    const src = fs.openSync(uri, fs.OpenMode.READ_ONLY);
    try {
      fs.copyFileSync(src.fd, dst);
    } finally {
      fs.closeSync(src);
    }
    return dst;
  } catch (err) {
    hilog.warn(DOMAIN, TAG, 'copy picked file failed: %{public}s', JSON.stringify(err));
    return null;
  }
}

/**
 * `bowel/shell`：Bowel 的 Shell 在 isPhoneOs 下会调用 getPrefs / appVersion /
 * device / takeLink / 选择器等。getPrefs 没有 try/catch，缺失会让 AppState.load()
 * 直接失败，所以这里必须完整实现。
 */
export class BowelShellPlugin implements MethodCallHandler {
  private context: common.UIAbilityContext;
  private store: preferences.Preferences | null = null;
  private linkProvider: (() => string) | null = null;
  /** 分流名单落盘成功后的回调：由 BowelPlugin 注入，用于让运行中的 VPN 重新建链 */
  private onSplitSaved: (() => void) | null = null;

  constructor(context: common.UIAbilityContext, linkProvider?: () => string,
    onSplitSaved?: () => void) {
    this.context = context;
    this.linkProvider = linkProvider ?? null;
    this.onSplitSaved = onSplitSaved ?? null;
  }

  private async getStore(): Promise<preferences.Preferences> {
    if (this.store !== null) {
      return this.store;
    }
    this.store = await preferences.getPreferences(this.context, PREFS_NAME);
    return this.store;
  }

  async onMethodCall(call: MethodCall, result: MethodResult): Promise<void> {
    switch (call.method) {
      case 'getPrefs':
        await this.getPrefs(result);
        break;

      case 'setPref':
        await this.setPref(call, result);
        break;

      case 'getAppSplit':
        await this.getAppSplit(result);
        break;

      case 'saveAppSplit':
        await this.saveAppSplit(call, result);
        break;

      case 'device':
        // 鸿蒙手机/平板：文件与图片选择器、扫码都已接
        result.success({ 'tv': false, 'camera': true, 'files': true, 'images': true });
        break;

      case 'takeLink':
        {
          const link = this.linkProvider ? this.linkProvider() : '';
          result.success(link.length > 0 ? link : null);
        }
        break;

      case 'appVersion':
        this.appVersion(result);
        break;

      case 'openURL':
        await this.openURL(call, result);
        break;

      case 'listApps':
        await this.listApps(result);
        break;

      case 'pickApps':
        await this.pickApps(result);
        break;

      case 'canSeeApp':
        await this.canSeeApp(call, result);
        break;

      case 'scanQR':
        await this.scanQR(result);
        break;

      case 'readClipboard':
        await this.readClipboard(result);
        break;

      case 'pickFile':
        await this.pickFile(result);
        break;

      case 'pickImage':
        await this.pickImage(result);
        break;

      case 'saveFile':
        await this.saveFile(call, result);
        break;

      case 'saveTextFile':
        await this.saveTextFile(call, result);
        break;

      default:
        result.notImplemented();
        break;
    }
  }

  private async getPrefs(result: MethodResult): Promise<void> {
    const out: Record<string, string> = {};
    try {
      const store = await this.getStore();
      const all: Object = await store.getAll();
      const record = all as Record<string, Object>;
      for (const key of Object.keys(record)) {
        const value = record[key];
        if (value !== undefined && value !== null) {
          out[key] = `${value}`;
        }
      }
      // 应用分流的真源是文件；preferences 只做镜像。启动时以文件为准，
      // 避免旧键和新键不一致时页面读到过期名单。
      const split = await AppSplitStore.load(this.context);
      out['vpnAppMode'] = split.mode;
      out['vpnExcluded'] = split.exclude.join(',');
      out['vpnIncluded'] = split.include.join(',');
      out['vpnAppLabels'] = JSON.stringify(split.labels);
      out['vpnAppSavedAt'] = `${split.savedAt}`;
    } catch (err) {
      hilog.warn(DOMAIN, TAG, 'getPrefs failed: %{public}s', JSON.stringify(err));
    }
    result.success(out);
  }

  private async setPref(call: MethodCall, result: MethodResult): Promise<void> {
    const key = (call.argument('key') as string | undefined) ?? '';
    const value = (call.argument('value') as string | undefined) ?? '';
    if (key.length === 0) {
      result.success(null);
      return;
    }
    try {
      // 关键偏好必须同步落盘：用户切完开关立刻划掉应用时，onDestroy 读到的
      // 必须是新值。异步 put/flush 与退出流程存在竞态。
      const store = preferences.getPreferencesSync(this.context, { name: PREFS_NAME });
      this.store = store;
      // HarmonyOS Preferences uses put(key, value); putString is an Android
      // SharedPreferences API and does not exist here.
      store.putSync(key, value);
      store.flushSync();
      // 写完立刻回读：put/flush 返回成功但盘上没变时，Dart 侧会看到
      // 「保存不住」。读回不一致就重试一次，仍不一致则明确报错。
      const back = store.getSync(key, '');
      if (`${back}` !== value) {
        store.putSync(key, value);
        store.flushSync();
        const again = store.getSync(key, '');
        if (`${again}` !== value) {
          result.error('SET_PREF_NOT_PERSISTED',
            `setPref(${key}) wrote but read back ${`${again}`}`, null);
          return;
        }
      }
      // 这里故意不立即 STOP 锚点。
      // 「关闭应用后保持 VPN」只在应用真正被划掉时生效：EntryAbility.onDestroy
      // 会读这个开关，关闭时自行停 VPN 并广播 STOP。若这里直接停锚点，
      // 用户关掉再打开开关后锚点已经没了，划掉应用仍然会断 VPN。
    } catch (err) {
      hilog.warn(DOMAIN, TAG, 'setPref(%{public}s) failed: %{public}s',
        key, JSON.stringify(err));
      result.error('SET_PREF_FAILED', (err as Error).message ?? 'setPref failed', null);
      return;
    }
    result.success(null);
  }

  private async getAppSplit(result: MethodResult): Promise<void> {
    try {
      const split = await AppSplitStore.load(this.context);
      result.success(JSON.stringify(split));
    } catch (err) {
      hilog.warn(DOMAIN, TAG, 'getAppSplit failed: %{public}s', JSON.stringify(err));
      result.error('GET_APP_SPLIT_FAILED', (err as Error).message ?? 'getAppSplit failed', null);
    }
  }

  private async saveAppSplit(call: MethodCall, result: MethodResult): Promise<void> {
    const raw = (call.argument('json') as string | undefined) ?? '';
    const restart = (call.argument('restart') as boolean | undefined) ?? true;
    if (raw.length === 0 || raw.length > 128 * 1024) {
      result.error('BAD_APP_SPLIT', '应用分流数据为空或过大', null);
      return;
    }
    const parsed = AppSplitStore.parse(raw);
    if (parsed === null) {
      result.error('BAD_APP_SPLIT', '应用分流数据格式无效', null);
      return;
    }
    try {
      // writeFile 内部会 fsync + rename + 回读比对，返回盘上的那份。
      const stored: AppSplitData = AppSplitStore.writeFile(this.context, parsed);
      await AppSplitStore.mirrorPrefs(this.context, stored);
      result.success(JSON.stringify(stored));
      // 系统只在 create(config) 时读取 accessControl，运行中的 VPN 没法热改；
      // 保存成功后让主进程防抖重连一次，用户不用手动开关 VPN。
      // 只改显示名时不需要重连。
      if (restart && this.onSplitSaved) {
        this.onSplitSaved();
      }
    } catch (err) {
      hilog.warn(DOMAIN, TAG, 'saveAppSplit failed: %{public}s', JSON.stringify(err));
      result.error('SAVE_APP_SPLIT_FAILED', (err as Error).message ?? 'saveAppSplit failed', null);
    }
  }

  private appVersion(result: MethodResult): void {
    try {
      const info = bundleManager.getBundleInfoForSelfSync(
        bundleManager.BundleFlag.GET_BUNDLE_INFO_DEFAULT);
      result.success(info.versionName);
    } catch (err) {
      hilog.warn(DOMAIN, TAG, 'read app version failed: %{public}s', JSON.stringify(err));
      result.success('');
    }
  }

  /**
   * 已安装应用（用户应用，不含系统应用）。
   * `getInstalledBundleList` 在部分鸿蒙版本要求企业权限
   * （ENTERPRISE_GET_INSTALLED_BUNDLE_LIST），普通应用会拿不到；
   * 失败时至少把「已排除」名单连同应用名返回，界面仍保留导入通道。
   */
  private async listApps(result: MethodResult): Promise<void> {
    const out: Array<Record<string, string>> = [];
    const seen: Set<string> = new Set<string>();
    const selfBundle = this.context.applicationInfo.name;
    const flags: number = bundleManager.BundleFlag.GET_BUNDLE_INFO_WITH_APPLICATION;
    const add = (bundleName: string, label: string, systemApp: boolean): void => {
      if (bundleName.length === 0 || bundleName === selfBundle || seen.has(bundleName) || systemApp) {
        return;
      }
      seen.add(bundleName);
      out.push({ 'id': bundleName, 'name': label.length > 0 ? label : bundleName });
    };
    try {
      const bundles: Array<bundleManager.BundleInfo> = await bundleManager.getInstalledBundleList(flags);
      for (const info of bundles) {
        const bundleName = info.name ?? '';
        const appInfo = info.appInfo;
        const label = (appInfo?.label ?? '').trim();
        add(bundleName, label, appInfo === undefined || appInfo.enabled === false || appInfo.systemApp === true);
      }
    } catch (err) {
      hilog.warn(DOMAIN, TAG, 'listApps failed: %{public}s', JSON.stringify(err));
    }
    try {
      const split = await AppSplitStore.load(this.context);
      const saved = split.exclude.concat(split.include);
      let labelsChanged = false;
      for (const id of saved) {
        if (seen.has(id)) {
          continue;
        }
        seen.add(id);
        let label = split.labels[id] ?? id;
        try {
          const info = await bundleManager.getBundleInfo(id, flags);
          const raw = (info.appInfo?.label ?? '').trim().slice(0, 64);
          if (raw.length > 0) {
            label = raw;
            if (split.labels[id] !== raw) {
              split.labels[id] = raw;
              labelsChanged = true;
            }
          }
        } catch (err) {
          // 没装或读不到名字：保留包名，装上后生效
        }
        out.push({ 'id': id, 'name': label });
      }
      if (labelsChanged) {
        try {
          const stored = AppSplitStore.writeFile(this.context, split);
          await AppSplitStore.mirrorPrefs(this.context, stored);
        } catch (err) {
          hilog.warn(DOMAIN, TAG, 'persist app labels failed: %{public}s', JSON.stringify(err));
        }
      }
    } catch (err) {
      hilog.warn(DOMAIN, TAG, 'saved split apps failed: %{public}s', JSON.stringify(err));
    }
    out.sort((a: Record<string, string>, b: Record<string, string>): number =>
      (a['name'] ?? '').localeCompare(b['name'] ?? '', 'zh-Hans'));
    result.success(out);
  }

  /**
   * 系统「选择应用」面板（鸿蒙防诈选择器）。
   * 需要签名 Profile 授予 ohos.permission.USE_FRAUD_APP_PICKER（system_basic
   * ACL）；未授予时抛 201，由 Dart 侧提示改用包名/剪贴板导入。
   */
  private async pickApps(result: MethodResult): Promise<void> {
    try {
      const picked = await antifraudPicker.selectFraudApp(this.context, { maxSelectNumber: 50 });
      const out: Array<Record<string, string>> = [];
      for (const info of picked.appInfo ?? []) {
        const id = info.bundleName ?? '';
        if (id.length === 0) {
          continue;
        }
        const label = (info.label ?? info.applicationName ?? '').trim();
        out.push({ 'id': id, 'name': label.length > 0 ? label : id });
      }
      result.success(out);
    } catch (err) {
      hilog.warn(DOMAIN, TAG, 'pickApps failed: %{public}s', JSON.stringify(err));
      result.error('PICK_APPS_FAILED', (err as Error).message ?? JSON.stringify(err), null);
    }
  }

  /** 规则里的应用名是否能在这台机器上看到（没装/被系统隐藏时为 false） */
  private async canSeeApp(call: MethodCall, result: MethodResult): Promise<void> {
    const id = (call.argument('id') as string | undefined) ?? '';
    if (id.length === 0) {
      result.success(false);
      return;
    }
    try {
      await bundleManager.getBundleInfo(id, bundleManager.BundleFlag.GET_BUNDLE_INFO_DEFAULT);
      result.success(true);
    } catch (err) {
      result.success(false);
    }
  }

  private async hasPermission(name: Permissions): Promise<boolean> {
    try {
      const atManager = abilityAccessCtrl.createAtManager();
      const tokenId = this.context.applicationInfo.accessTokenId;
      return atManager.checkAccessTokenSync(tokenId, name)
        === abilityAccessCtrl.GrantStatus.PERMISSION_GRANTED;
    } catch (err) {
      hilog.warn(DOMAIN, TAG, 'check permission %{public}s failed: %{public}s',
        name, JSON.stringify(err));
      return false;
    }
  }

  private async requestPermission(name: Permissions): Promise<boolean> {
    try {
      const atManager = abilityAccessCtrl.createAtManager();
      const res: PermissionRequestResult =
        await atManager.requestPermissionsFromUser(this.context, [name]);
      for (let i = 0; i < res.permissions.length; i++) {
        if (res.permissions[i] === name && res.authResults[i] === 0) {
          return true;
        }
      }
      return false;
    } catch (err) {
      hilog.warn(DOMAIN, TAG, 'request permission %{public}s failed: %{public}s',
        name, JSON.stringify(err));
      return false;
    }
  }

  /** 扫码：权限被拒或用户取消都返回 null，不把取消当异常抛给 Dart */
  private async scanQR(result: MethodResult): Promise<void> {
    if (!(await this.hasPermission('ohos.permission.CAMERA'))
      && !(await this.requestPermission('ohos.permission.CAMERA'))) {
      hilog.warn(DOMAIN, TAG, 'camera permission denied, scanQR returns null');
      result.success(null);
      return;
    }
    try {
      const r = await scanBarcode.startScanForResult(this.context);
      result.success(r.originalValue ?? null);
    } catch (err) {
      hilog.warn(DOMAIN, TAG, 'scanQR failed: %{public}s', JSON.stringify(err));
      result.success(null);
    }
  }

  /** 剪贴板：已授权就直接读；被拒或读取失败返回空串，交给 Dart 走兜底 */
  private async readClipboard(result: MethodResult): Promise<void> {
    if (!(await this.hasPermission('ohos.permission.READ_PASTEBOARD'))
      && !(await this.requestPermission('ohos.permission.READ_PASTEBOARD'))) {
      hilog.warn(DOMAIN, TAG, 'pasteboard permission denied, readClipboard returns empty');
      result.success('');
      return;
    }
    try {
      const data = await pasteboard.getSystemPasteboard().getData();
      result.success(data.getPrimaryText() ?? '');
    } catch (err) {
      hilog.warn(DOMAIN, TAG, 'readClipboard failed: %{public}s', JSON.stringify(err));
      result.success('');
    }
  }

  private async openURL(call: MethodCall, result: MethodResult): Promise<void> {
    const url = (call.argument('url') as string | undefined) ?? '';
    if (url.length === 0) {
      result.success(null);
      return;
    }
    const allowHttp = call.argument('http') === true;
    const colon = url.indexOf(':');
    const scheme = colon > 0 ? url.substring(0, colon).toLowerCase() : '';
    if (scheme !== 'https' && !(allowHttp && scheme === 'http')) {
      result.error('url', 'not an https link', null);
      return;
    }
    try {
      const want: Want = {
        action: 'ohos.want.action.viewData',
        entities: ['entity.system.browsable'],
        uri: url
      };
      await this.context.startAbility(want);
      result.success(null);
    } catch (err) {
      const message = (err as BusinessError).message ?? 'open URL failed';
      // 不打印 message：它可能含用户粘贴的链接内容。
      hilog.warn(DOMAIN, TAG, 'openURL failed: code=%{public}d',
        (err as BusinessError).code);
      result.error('OPEN_URL_FAILED', message, null);
    }
  }

  private async pickFile(result: MethodResult): Promise<void> {
    try {
      const options = new picker.DocumentSelectOptions();
      options.maxSelectNumber = 1;
      const uris = await new picker.DocumentViewPicker(this.context).select(options);
      if (uris.length === 0) {
        result.success(null);
        return;
      }
      result.success(copyPickedToCache(this.context, uris[0], 'pick'));
    } catch (err) {
      // 用户取消时部分版本返回错误码；统一按「没选」处理。
      hilog.warn(DOMAIN, TAG, 'pickFile failed: %{public}s', JSON.stringify(err));
      result.success(null);
    }
  }

  private async pickImage(result: MethodResult): Promise<void> {
    try {
      const options = new photoAccessHelper.PhotoSelectOptions();
      options.MIMEType = photoAccessHelper.PhotoViewMIMETypes.IMAGE_TYPE;
      options.maxSelectNumber = 1;
      const picked = await new photoAccessHelper.PhotoViewPicker().select(options);
      if (picked.photoUris.length === 0) {
        result.success(null);
        return;
      }
      result.success(copyPickedToCache(this.context, picked.photoUris[0], 'image'));
    } catch (err) {
      hilog.warn(DOMAIN, TAG, 'pickImage failed: %{public}s', JSON.stringify(err));
      result.success(null);
    }
  }

  private async saveFile(call: MethodCall, result: MethodResult): Promise<void> {
    const name = (call.argument('name') as string | undefined) ?? '';
    const path = (call.argument('path') as string | undefined) ?? '';
    if (name.length === 0 || path.length === 0) {
      result.success(null);
      return;
    }
    try {
      result.success(await this.saveDocument(name, path));
    } catch (err) {
      hilog.warn(DOMAIN, TAG, 'saveFile failed: %{public}s', JSON.stringify(err));
      result.success(null);
    }
  }

  private async saveDocument(name: string, path: string): Promise<string | null> {
    const options = new picker.DocumentSaveOptions();
    options.newFileNames = [name];
    const uris = await new picker.DocumentViewPicker(this.context).save(options);
    if (uris.length === 0) {
      return null;
    }
    const src = await fs.open(path, fs.OpenMode.READ_ONLY);
    try {
      const dst = await fs.open(uris[0], fs.OpenMode.READ_WRITE | fs.OpenMode.TRUNC);
      try {
        await fs.copyFile(src.fd, dst.fd);
      } finally {
        await fs.close(dst);
      }
    } finally {
      await fs.close(src);
    }
    return uris[0];
  }

  private async saveTextFile(call: MethodCall, result: MethodResult): Promise<void> {
    const name = (call.argument('name') as string | undefined) ?? '';
    const text = (call.argument('text') as string | undefined) ?? '';
    if (name.length === 0) {
      result.success(null);
      return;
    }
    const temporary = `${this.context.cacheDir}/bowel_text_${Date.now()}.txt`;
    try {
      const file = await fs.open(temporary,
        fs.OpenMode.CREATE | fs.OpenMode.WRITE_ONLY | fs.OpenMode.TRUNC);
      try {
        await fs.write(file.fd, text, { encoding: 'utf-8' });
      } finally {
        await fs.close(file);
      }
      result.success(await this.saveDocument(name, temporary));
    } catch (err) {
      hilog.warn(DOMAIN, TAG, 'saveTextFile failed: %{public}s', JSON.stringify(err));
      result.error('TEXT_EXPORT_FAILED', 'Could not save the diagnostic file', null);
    } finally {
      try {
        await fs.unlink(temporary);
      } catch (cleanupErr) {
        // 临时文件未生成或已被回收。
      }
    }
  }
}
