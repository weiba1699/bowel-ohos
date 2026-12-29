import { common } from '@kit.AbilityKit';
import { fileIo as fs } from '@kit.CoreFileKit';
import { hilog } from '@kit.PerformanceAnalysisKit';
import preferences from '@ohos.data.preferences';

const DOMAIN = 0x0001;
const TAG = 'AppSplitStore';
const PREFS_NAME = 'bowel';
const FILE_NAME = 'vpn_app_split.json';
const MAX_LIST = 256;

export interface AppSplitJson {
  mode?: string;
  exclude?: string[];
  include?: string[];
  labels?: Record<string, string>;
  savedAt?: number;
}

/** 应用分流的唯一真源：模式、两份名单和包名显示名。 */
export class AppSplitData {
  mode: string = 'exclude';
  exclude: string[] = [];
  include: string[] = [];
  labels: Record<string, string> = {};
  savedAt: number = 0;
}

function splitList(text: string): string[] {
  const out: string[] = [];
  for (const part of text.split(',')) {
    const id = part.trim();
    if (id.length > 0 && out.indexOf(id) < 0) {
      out.push(id);
    }
  }
  return out;
}

function cleanList(raw: string[] | undefined): string[] {
  const out: string[] = [];
  if (raw === undefined || !Array.isArray(raw)) {
    return out;
  }
  for (const item of raw) {
    if (typeof item !== 'string') {
      continue;
    }
    const id = item.trim();
    if (id.length === 0 || id.length > 255 || out.indexOf(id) >= 0) {
      continue;
    }
    out.push(id);
    if (out.length >= MAX_LIST) {
      break;
    }
  }
  return out;
}

function cleanLabels(raw: Record<string, string> | undefined): Record<string, string> {
  const out: Record<string, string> = {};
  if (raw === undefined || raw === null || typeof raw !== 'object') {
    return out;
  }
  for (const key of Object.keys(raw)) {
    const value = raw[key];
    if (typeof value === 'string' && value.trim().length > 0 && key.length <= 255) {
      out[key] = value.trim().slice(0, 64);
    }
  }
  return out;
}

function modeOf(raw: string | undefined): string {
  if (raw === 'include' || raw === 'only') {
    return 'include';
  }
  if (raw === 'all') {
    return 'all';
  }
  return 'exclude';
}

/**
 * 应用分流存储。
 *
 * preferences 只做兼容镜像；真源是 filesDir 下的一个 JSON 文件：
 * 先写临时文件、fsync、再 rename，写完立刻回读比对。这样「设置页显示
 * 已保存，重启却丢了」不会再出现，也让 VPN 扩展和主进程读同一份数据。
 */
export class AppSplitStore {
  static filePath(context: common.Context): string {
    return `${context.filesDir}/${FILE_NAME}`;
  }

  static normalize(raw: AppSplitData): AppSplitData {
    const out = new AppSplitData();
    out.mode = modeOf(raw.mode);
    out.exclude = cleanList(raw.exclude);
    out.include = cleanList(raw.include);
    out.labels = cleanLabels(raw.labels);
    out.savedAt = raw.savedAt > 0 ? raw.savedAt : 0;
    return out;
  }

  static parse(text: string): AppSplitData | null {
    try {
      const j = JSON.parse(text) as AppSplitJson;
      if (j === null || typeof j !== 'object' || Array.isArray(j)) {
        return null;
      }
      const data = new AppSplitData();
      data.mode = modeOf(j.mode);
      data.exclude = cleanList(j.exclude);
      data.include = cleanList(j.include);
      data.labels = cleanLabels(j.labels);
      data.savedAt = typeof j.savedAt === 'number' ? j.savedAt : 0;
      return AppSplitStore.normalize(data);
    } catch (err) {
      hilog.warn(DOMAIN, TAG, 'parse split failed: %{public}s', JSON.stringify(err));
      return null;
    }
  }

  static readFile(context: common.Context): AppSplitData | null {
    try {
      const text = fs.readTextSync(AppSplitStore.filePath(context));
      if (text.trim().length === 0) {
        return null;
      }
      return AppSplitStore.parse(text);
    } catch (err) {
      return null;
    }
  }

  /** 原子写：临时文件 fsync 后 rename，最后回读确认。 */
  static writeFile(context: common.Context, raw: AppSplitData): AppSplitData {
    const data = AppSplitStore.normalize(raw);
    data.savedAt = Date.now();
    const path = AppSplitStore.filePath(context);
    const tmp = `${path}.${data.savedAt}.tmp`;
    const json = JSON.stringify({
      'mode': data.mode,
      'exclude': data.exclude,
      'include': data.include,
      'labels': data.labels,
      'savedAt': data.savedAt
    });
    const file = fs.openSync(tmp, fs.OpenMode.CREATE | fs.OpenMode.READ_WRITE | fs.OpenMode.TRUNC);
    try {
      fs.writeSync(file.fd, json);
      fs.fsyncSync(file.fd);
    } finally {
      fs.closeSync(file);
    }
    try {
      fs.renameSync(tmp, path);
    } catch (err) {
      // 个别实现不允许 rename 覆盖已存在的目标：删掉再换。
      try {
        fs.unlinkSync(path);
      } catch (ignore) {
        // 目标本来就不存在
      }
      fs.renameSync(tmp, path);
    }
    const back = AppSplitStore.readFile(context);
    if (back === null || !AppSplitStore.same(back, data)) {
      throw new Error('应用分流写入后回读不一致');
    }
    return back;
  }

  static same(a: AppSplitData, b: AppSplitData): boolean {
    if (a.mode !== b.mode) {
      return false;
    }
    const ax = a.exclude.slice().sort().join(',');
    const bx = b.exclude.slice().sort().join(',');
    const ai = a.include.slice().sort().join(',');
    const bi = b.include.slice().sort().join(',');
    return ax === bx && ai === bi && JSON.stringify(a.labels) === JSON.stringify(b.labels);
  }

  static async loadPrefs(context: common.Context): Promise<AppSplitData> {
    const data = new AppSplitData();
    try {
      const store = await preferences.getPreferences(context, PREFS_NAME);
      const modeRaw = await store.get('vpnAppMode', '');
      const mode = typeof modeRaw === 'string' ? modeRaw : '';
      const excludeRaw = await store.get('vpnExcluded', '');
      data.exclude = splitList(typeof excludeRaw === 'string' ? excludeRaw : '');
      const includeRaw = await store.get('vpnIncluded', '');
      data.include = splitList(typeof includeRaw === 'string' ? includeRaw : '');
      // 旧版只有 exclude 一种名单；没有 mode 时按旧行为当作排除模式。
      data.mode = mode.length === 0 ? 'exclude' : modeOf(mode);
      const labelsRaw = await store.get('vpnAppLabels', '');
      if (typeof labelsRaw === 'string' && labelsRaw.length > 0) {
        try {
          data.labels = cleanLabels(JSON.parse(labelsRaw) as Record<string, string>);
        } catch (err) {
          data.labels = {};
        }
      }
      const savedRaw = await store.get('vpnAppSavedAt', 0);
      data.savedAt = typeof savedRaw === 'number' ? savedRaw : 0;
    } catch (err) {
      hilog.warn(DOMAIN, TAG, 'load split prefs failed: %{public}s', JSON.stringify(err));
    }
    return AppSplitStore.normalize(data);
  }

  /**
   * 读应用分流：文件优先；第一次升级时从旧的 preferences 迁移并落盘。
   */
  static async load(context: common.Context): Promise<AppSplitData> {
    const file = AppSplitStore.readFile(context);
    if (file !== null) {
      return file;
    }
    const data = await AppSplitStore.loadPrefs(context);
    try {
      AppSplitStore.writeFile(context, data);
    } catch (err) {
      hilog.warn(DOMAIN, TAG, 'migrate split to file failed: %{public}s', JSON.stringify(err));
    }
    return data;
  }

  /** preferences 镜像：给仍读旧键的代码和回滚留后路，失败不影响文件真源。 */
  static async mirrorPrefs(context: common.Context, data: AppSplitData): Promise<void> {
    try {
      const store = await preferences.getPreferences(context, PREFS_NAME);
      await store.put('vpnAppMode', data.mode);
      await store.put('vpnExcluded', data.exclude.join(','));
      await store.put('vpnIncluded', data.include.join(','));
      await store.put('vpnAppLabels', JSON.stringify(data.labels));
      await store.put('vpnAppSavedAt', data.savedAt);
      await store.flush();
    } catch (err) {
      hilog.warn(DOMAIN, TAG, 'mirror split prefs failed: %{public}s', JSON.stringify(err));
    }
  }
}
