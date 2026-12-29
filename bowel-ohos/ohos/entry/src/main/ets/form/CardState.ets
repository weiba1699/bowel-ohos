/**
 * 桌面卡片的状态与刷新。
 *
 * 显示已连接需要本应用会话的新鲜健康报告，并且系统承载仍存在。
 * 通用 TUN 地址只能辅助检查，卡片自身不能仅凭地址冒认其他 VPN。
 *
 * 卡片添加时把自己的 formId 记到 bowel-card-ids.json；主界面在 VPN 状态变化时
 * 按这份名单推送新内容。form_config 关闭系统定时刷新，手动 updateForm 是即时
 * 状态的唯一路径。
 */
import common from '@ohos.app.ability.common';
import { fileIo } from '@kit.CoreFileKit';
import { formBindingData, formInfo, formProvider } from '@kit.FormKit';
import { BusinessError } from '@ohos.base';
import { hilog } from '@kit.PerformanceAnalysisKit';
import connection from '@ohos.net.connection';

const DOMAIN: number = 0x0001;
const TAG: string = 'BowelCardState';
const CARD_IDS_FILE: string = 'bowel-card-ids.json';
const DEFAULT_TITLE: string = 'Bowel';
const DEFAULT_STATUS: string = 'Bowel 未连接';

interface CardIdsFile {
  ids: string[];
}

/**
 * 字段名必须与 BowelCard 的 @LocalStorageProp key 一致。
 *
 * statusText 是旧版卡片用的单串状态，保留下来给已添加到桌面的旧卡刷新用；
 * 当前极简卡只读 headline，其余字段仍保留给桌面旧卡，判断全在 applyStatus 里做完。
 */
export class CardData {
  title: string = DEFAULT_TITLE;
  statusText: string = DEFAULT_STATUS;
  pill: string = '未连接';
  headline: string = '尚未连接';
  tone: string = '#7D867F';
  toneBg: string = '#F1F3F2';
}

/** 配置相符的候选 TUN 地址，不能单独作为已连接依据。 */
const TUN_ADDRESS_V4: string = '172.19.0.1';
const TUN_ADDRESS_V6: string = 'fdfe:dcba:9876::1';

/** 系统候选承载是否存在；归属由调用方的实时确认给出。 */
function vpnUp(): boolean {
  try {
    const nets: Array<connection.NetHandle> = connection.getAllNetsSync();
    for (const net of nets) {
      try {
        const caps: connection.NetCapabilities = connection.getNetCapabilitiesSync(net);
        const bearers: Array<connection.NetBearType> = caps.bearerTypes ?? [];
        if (bearers.indexOf(connection.NetBearType.BEARER_VPN) < 0) {
          continue;
        }
        const props: connection.ConnectionProperties = connection.getConnectionPropertiesSync(net);
        const links: Array<connection.LinkAddress> = props.linkAddresses ?? [];
        for (const item of links) {
          const raw: string = item.address.address ?? '';
          const addr: string = raw.split('/')[0].split('%')[0].trim().toLowerCase();
          if (addr === TUN_ADDRESS_V4 || addr === TUN_ADDRESS_V6) {
            return true;
          }
        }
      } catch (err) {
        // 单条网络读不到能力不影响其它候选
      }
    }
  } catch (err) {
    hilog.warn(DOMAIN, TAG, 'read VPN state failed: %{public}s', JSON.stringify(err));
  }
  return false;
}

// 独立卡片沿用应用语言，设置尚未写入时使用默认简中。
function missingTargetText(context: common.Context): string {
  try {
    const settings = JSON.parse(readText(context, 'settings.json')) as Record<string, Object>;
    switch (settings['language']) {
      case 'zh-Hant': return '未設定探測位址';
      case 'ja': return '確認先が未設定';
      case 'en': return 'Probe URL not set';
    }
  } catch (err) {
    // 使用默认语言。
  }
  return '未设置探测地址';
}

export function readCardData(context: common.Context,
  confirmed: boolean = false, detail: string = ''): CardData {
  const card: CardData = new CardData();
  if (detail === 'verifying' || detail === 'degraded' || detail === 'target_missing') {
    const missing = detail === 'target_missing';
    const degraded = detail === 'degraded';
    card.pill = missing ? 'VPN' : (degraded ? '恢复中' : '验证中');
    card.headline = missing ? missingTargetText(context) : (degraded ? 'VPN 正在恢复' : '正在验证连接');
    card.statusText = card.headline;
    card.tone = degraded ? TONE_FAIL : TONE_BUSY;
    card.toneBg = degraded ? TONE_BG_FAIL : TONE_BG_BUSY;
    return card;
  }
  const channelPresent = vpnUp();
  applyStatus(card, confirmed && channelPresent);
  if (!confirmed && (channelPresent || detail.length > 0)) {
    const occupied = detail === 'vpn_slot_busy' || detail === 'vpn_slot_unverified';
    card.pill = occupied ? 'VPN 占用' : '待确认';
    card.headline = occupied ? '请先关闭其他 VPN' : 'VPN 归属待确认';
    card.statusText = card.headline;
    card.tone = occupied ? TONE_FAIL : TONE_BUSY;
    card.toneBg = occupied ? TONE_BG_FAIL : TONE_BG_BUSY;
  }
  return card;
}

export function hasAddedCard(context: common.Context): boolean {
  return readCardIds(context).length > 0;
}

export function addCardId(context: common.Context, id: string): void {
  if (id.length === 0) {
    return;
  }
  const ids: string[] = readCardIds(context);
  if (ids.indexOf(id) < 0) {
    ids.push(id);
    writeCardIds(context, ids);
  }
}

export function removeCardId(context: common.Context, id: string): void {
  const ids: string[] = readCardIds(context);
  const kept: string[] = ids.filter((one: string): boolean => one !== id);
  if (kept.length !== ids.length) {
    writeCardIds(context, kept);
  }
}

/** 刷新单张卡片；formId 为空或 updateForm 失败都只记日志，可安全重复调用。 */
export function refreshCard(context: common.Context, formId: string): void {
  if (formId.length === 0) {
    return;
  }
  try {
    const data: formBindingData.FormBindingData =
      formBindingData.createFormBindingData(readCardData(context));
    updateSingleCard(formId, data);
  } catch (err) {
    hilog.warn(DOMAIN, TAG, 'refresh card %{public}s failed: %{public}s',
      formId, JSON.stringify(err));
  }
}

/**
 * ids 文件丢过（旧版本添加卡片时没记、或清过应用数据）时，从系统已发布的
 * 卡片里补回来。否则 publishCard 永远找不到目标，卡片就一直是加卡那天的样子。
 */
function adoptPublishedCards(context: common.Context, confirmed: boolean, detail: string): void {
  formProvider.getPublishedRunningFormInfos().then((infos: formInfo.RunningFormInfo[]): void => {
    const ids: string[] = [];
    for (const info of infos) {
      if (typeof info.formId === 'string' && info.formId.length > 0) {
        ids.push(info.formId);
      }
    }
    if (ids.length === 0) {
      return;
    }
    writeCardIds(context, ids);
    const data: formBindingData.FormBindingData =
      formBindingData.createFormBindingData(readCardData(context, confirmed, detail));
    for (const id of ids) {
      updateSingleCard(id, data);
    }
    hilog.info(DOMAIN, TAG, 'adopted %{public}d published cards', ids.length);
  }).catch((err: BusinessError): void => {
    hilog.warn(DOMAIN, TAG, 'published cards lookup failed: %{public}s',
      JSON.stringify(err));
  });
}

/** 把当前状态推给所有已添加的卡片；没有卡片时什么也不做。 */
export function publishCard(context: common.Context,
  confirmed: boolean = false, detail: string = ''): void {
  try {
    const ids: string[] = readCardIds(context);
    if (ids.length === 0) {
      adoptPublishedCards(context, confirmed, detail);
      return;
    }
    const data: formBindingData.FormBindingData =
      formBindingData.createFormBindingData(readCardData(context, confirmed, detail));
    for (const id of ids) {
      updateSingleCard(id, data);
    }
  } catch (err) {
    // 卡片刷新失败绝不能影响 VPN 开关本身。
    hilog.warn(DOMAIN, TAG, 'publish card failed: %{public}s', JSON.stringify(err));
  }
}

function updateSingleCard(formId: string, data: formBindingData.FormBindingData): void {
  if (formId.length === 0) {
    return;
  }
  try {
    formProvider.updateForm(formId, data).then((): void => {
    }).catch((err: BusinessError) => {
      hilog.warn(DOMAIN, TAG,
        'update card %{public}s failed; if it is an old card, remove and re-add it or wait for updateForm: %{public}s',
        formId, JSON.stringify(err));
    });
  } catch (err) {
    hilog.warn(DOMAIN, TAG,
      'update card %{public}s threw; if it is an old card, remove and re-add it: %{public}s',
      formId, JSON.stringify(err));
  }
}

const TONE_OFF: string = '#7D867F';
const TONE_BG_OFF: string = '#F1F3F2';
const TONE_ON: string = '#1D9E6B';
const TONE_BG_ON: string = '#E8F7EF';
const TONE_BUSY: string = '#B57A16';
const TONE_BG_BUSY: string = '#FBF3E2';
const TONE_FAIL: string = '#C2483D';
const TONE_BG_FAIL: string = '#FBECEA';

/** 卡片文案与配色只在这里算一次，卡片本身不做判断。 */
function applyStatus(card: CardData, up: boolean): void {
  if (up) {
    card.statusText = 'Bowel 已连接';
    card.pill = '已连接';
    card.headline = 'VPN 已连接';
    card.tone = TONE_ON;
    card.toneBg = TONE_BG_ON;
    return;
  }
  card.statusText = DEFAULT_STATUS;
  card.pill = '未连接';
  card.headline = '尚未连接';
  card.tone = TONE_OFF;
  card.toneBg = TONE_BG_OFF;
}

function readCardIds(context: common.Context): string[] {
  const text: string = readText(context, CARD_IDS_FILE);
  if (text.length === 0) {
    return [];
  }
  try {
    const parsed: CardIdsFile = JSON.parse(text) as CardIdsFile;
    return Array.isArray(parsed.ids) ? parsed.ids : [];
  } catch (err) {
    return [];
  }
}

function writeCardIds(context: common.Context, ids: string[]): void {
  try {
    const target: string = `${context.filesDir}/${CARD_IDS_FILE}`;
    const temporary: string = `${target}.tmp`;
    const file = fileIo.openSync(temporary,
      fileIo.OpenMode.CREATE | fileIo.OpenMode.WRITE_ONLY | fileIo.OpenMode.TRUNC);
    try {
      fileIo.writeSync(file.fd, JSON.stringify({ 'ids': ids }));
    } finally {
      fileIo.closeSync(file);
    }
    fileIo.renameSync(temporary, target);
  } catch (err) {
    hilog.warn(DOMAIN, TAG, 'write card ids failed: %{public}s', JSON.stringify(err));
  }
}

function readText(context: common.Context, fileName: string): string {
  try {
    return fileIo.readTextSync(`${context.filesDir}/${fileName}`);
  } catch (err) {
    return '';
  }
}
