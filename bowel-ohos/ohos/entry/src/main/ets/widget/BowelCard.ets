/**
 * Bowel 1x2 极简桌面接管卡片。
 *
 * 只显示图标与当前状态，不承载点击功能；预览出现时发送无窗口 keepalive call，
 * 让 TempAbility 接管后台长时任务。断开走主界面。
 * 首次没有 config.yaml 时 TempAbility 会回落到 EntryAbility。
 *
 * 硬约定：只写 `@Entry`，不给 @Entry 传模块级 LocalStorage；卡片不输出调试日志，
 * 预览出现时发送无窗口 keepalive call。
 */
@Entry
@Component
struct BowelCard {
  @LocalStorageProp('headline') headlineText: string = '尚未连接';

  build() {
    Row() {
      Image($r('app.media.icon'))
        .width(26)
        .height(26)
        .borderRadius(8)
        .objectFit(ImageFit.Cover)

      Text(this.headlineText)
        .maxFontSize(15)
        .minFontSize(10)
        .fontWeight(FontWeight.Bold)
        .fontColor('#121815')
        .maxLines(1)
        .textOverflow({ overflow: TextOverflow.Ellipsis })
        .margin({ left: 10 })
        .layoutWeight(1)
    }
    .width('100%')
    .height('100%')
    .padding({ left: 14, right: 14, top: 8, bottom: 8 })
    .backgroundColor('#FFFFFF')
    .borderRadius(16)
    .alignItems(VerticalAlign.Center)
    .onAppear(() => {
      postCardAction(this, {
        action: 'call',
        bundleName: 'com.oboo.bowel.ohos',
        moduleName: 'entry',
        abilityName: 'TempAbility',
        params: { method: 'keepalive' }
      });
    })
  }
}
