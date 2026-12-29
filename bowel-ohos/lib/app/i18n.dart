import 'i18n_tables.dart';

/// The interface's languages, in the order the settings list them.
const languages = ['zh', 'zh-Hant', 'en', 'ja'];

/// Each language as the settings show it, in itself.
const languageNames = {'zh': '简体中文', 'zh-Hant': '繁體中文', 'en': 'English', 'ja': '日本語'};

/// The interface's language; `AppState.setLanguage` changes it.
String language = 'zh';

// A 线特有的文案（繁中、日文）。上游生成的 i18n_tables.dart 不手改。
const _local = <String, (String, String)>{
  '重连中': ('重新連線中', '再接続中'),
  '未设置探测地址': ('未設定探測位址', '確認先が未設定'),
  '自定义探测地址': ('自訂探測位址', 'カスタム確認先'),
  '默认自动检测，无需填写。自定义地址下次连接生效。': ('預設自動偵測，無須填寫。自訂位址下次連線生效。', '既定は自動確認です。入力は不要です。変更は次回の接続から有効です。'),
  '留空使用自动检测；自定义私有 HTTPS 地址须返回 204。': ('留空使用自動偵測；自訂私有 HTTPS 位址須傳回 204。', '空欄で自動確認を使用します。独自のプライベート HTTPS 確認先は 204 を返す必要があります。'),
  '正在读取出口': ('正在讀取出口', '出口を確認中'),
  '出口信息暂不可用': ('出口資訊暫時無法取得', '現在、出口情報を取得できません'),
  '等待 Provider': ('等待 Provider', 'Provider 待ち'),
  '添加或启用 Provider 后自动连接': ('新增或啟用 Provider 後自動連線', 'Provider を追加または有効にすると自動接続します'),
};

String get probeUrlNotSet => tr('未设置探测地址', 'Probe URL not set');

/// The pair's string in the interface's language. Other languages are tables
/// keyed by the Chinese, as on the desktop: a missing Japanese falls back to
/// English and a missing Traditional to Simplified. `{0}`, `{1}` take `args`.
///
/// Keep `zh` a literal so the tables can be checked against it, and call this
/// while building, never for a top-level value, so a word follows a switch.
String tr(String zh, String en, [List<Object?> args = const []]) {
  var s = switch (language) {
    'en' => en,
    'ja' => _local[zh]?.$2 ?? jaTable[zh] ?? en,
    'zh-Hant' => _local[zh]?.$1 ?? hantTable[zh] ?? zh,
    _ => zh,
  };
  for (final (i, a) in args.indexed) {
    s = s.replaceAll('{$i}', '$a');
  }
  return s;
}
