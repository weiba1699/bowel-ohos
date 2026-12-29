/**
 * Bowel 桌面保活卡片扩展。
 *
 * 状态与刷新逻辑在 CardState：承载只作为候选，已连接状态由主界面或
 * TempAbility 确认后推送；Form 扩展不凭通用 TUN 地址认定应用归属。
 *
 * 这里额外记住每个卡片的 formId，主界面才能在 VPN 状态变化时主动推送；
 * 关闭系统定时刷新（updateEnabled=false、
 * isDynamic=true），状态只靠手动 updateForm / publishCard 推送。
 * 应用更新不会重建桌面旧卡片：旧卡片只能删卡重加，或等待 updateForm 覆盖。
 */
import { FormExtensionAbility, formBindingData, formInfo } from '@kit.FormKit';
import type Want from '@ohos.app.ability.Want';
import { hilog } from '@kit.PerformanceAnalysisKit';
import { addCardId, readCardData, refreshCard, removeCardId, CardData } from './CardState';

const DOMAIN: number = 0x0001;
const TAG: string = 'BowelForm';
let oldCardWarned: boolean = false;

function warnOldCardOnce(): void {
  if (oldCardWarned) {
    return;
  }
  oldCardWarned = true;
  hilog.warn(DOMAIN, TAG,
    '应用更新不会自动替换桌面旧卡片；旧卡片需要删卡重加，或等待 updateForm 刷新');
}

export default class BowelFormAbility extends FormExtensionAbility {
  onAcquireFormState(_want: Want): formInfo.FormState {
    return formInfo.FormState.READY;
  }

  onAddForm(want: Want): formBindingData.FormBindingData {
    const rawFormId: Object | undefined = want.parameters?.['ohos.extra.param.key.form_identity'];
    const formId: string = typeof rawFormId === 'string' ? rawFormId as string : '';
    warnOldCardOnce();
    if (formId.length > 0) {
      addCardId(this.context, formId);
    }
    const card: CardData = readCardData(this.context);
    hilog.info(DOMAIN, TAG, 'onAddForm id=%{public}s status=%{public}s',
      formId, card.statusText);
    if (formId.length > 0) {
      refreshCard(this.context, formId);
    }
    return formBindingData.createFormBindingData(card);
  }

  onRemoveForm(formId: string): void {
    removeCardId(this.context, formId);
  }

  /** 系统主动要求刷新时推一份当前状态；正常靠主界面 publishCard。 */
  onUpdateForm(formId: string): void {
    warnOldCardOnce();
    if (formId.length > 0) {
      addCardId(this.context, formId);
    }
    refreshCard(this.context, formId);
  }

  /** 卡片内没有 form 事件；点击由 BowelCard 的 postCardAction 直接处理。 */
  onFormEvent(_formId: string, _message: string): void {
  }
}
