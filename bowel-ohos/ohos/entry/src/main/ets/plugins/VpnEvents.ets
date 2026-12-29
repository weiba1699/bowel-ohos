/** VPN 扩展与主进程共用的三条广播事件；单独成文件，避免卡片入口为了拿
 *  事件名去加载扩展/Flutter 模块。 */
export const EVENT_VPN_TUN_CREATED = 'com.oboo.bowel.ohos.VPN_TUN_CREATED';
export const EVENT_VPN_START_FAILED = 'com.oboo.bowel.ohos.VPN_START_FAILED';
export const EVENT_VPN_STOPPED = 'com.oboo.bowel.ohos.VPN_STOPPED';
