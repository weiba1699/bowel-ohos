import 'dart:convert';

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';

import 'i18n.dart';

Map<String, dynamic>? _decodeDiagnosticReport(String text) {
  final decoded = jsonDecode(text);
  return decoded is Map<String, dynamic> ? decoded : null;
}

/// The bridge to the native host, which runs the Go side and the VPN.
///
/// [live] stays false where there is no host (or with
/// `--dart-define=BOWEL_SAMPLE=true`); the app then shows its sample values.
class Core {
  Core._();
  static final instance = Core._();

  static const _channel = MethodChannel('bowel/core');
  static const _sample = bool.fromEnvironment('BOWEL_SAMPLE');

  bool live = false;

  /// Go's pushes, already decoded: "view", "tick", "conns".
  void Function(String name, Object? value)? onEmit;

  Future<void> start() async {
    if (_sample) return;
    _channel.setMethodCallHandler((call) async {
      if (call.method != 'emit') return;
      final m = call.arguments as Map;
      final name = m['name'] as String;
      final value = jsonDecode(m['payload'] as String);
      onEmit?.call(name, value);
    });
    try {
      await _channel.invokeMethod('start');
      live = true;
    } on MissingPluginException {
      debugPrint('core: no native host');
    } on PlatformException catch (e) {
      debugPrint('core: ${e.message}');
    }
  }

  Future<Object?> call(String method, [Map<String, Object?> args = const {}]) async {
    final out = await _channel.invokeMethod<String>('call', {'method': method, 'payload': jsonEncode(args)});
    return out == null || out.isEmpty ? null : jsonDecode(out);
  }

  /// ArkTS 侧写的诊断日志（接管判断、自检回执）。没有宿主时为空。
  Future<String> diagLog() async {
    if (!live) return '';
    final out = await _channel.invokeMethod<String>('diagLog');
    return out ?? '';
  }

  Future<void> diagClear() async {
    if (!live) throw StateError('diagnostics unavailable');
    final cleared = await _channel.invokeMethod<bool>('diagClear');
    if (cleared != true) throw StateError('diagnostic log clear failed');
  }

  /// The summary skips log collection; full reports decode away from the UI.
  Future<Map<String, dynamic>?> diagReport({bool summary = false}) async {
    if (!live) return null;
    final out = await _channel.invokeMethod<String>('diagReport', summary ? {'summary': true} : null);
    if (out == null || out.isEmpty) return null;
    return summary ? _decodeDiagnosticReport(out) : compute(_decodeDiagnosticReport, out);
  }

  Future<String> selfCheck() async {
    if (!live) return '';
    final out = await _channel.invokeMethod<String>('selfCheck');
    return out ?? '';
  }

  /// Asks the host to turn the VPN on or off. Answers whether the request
  /// went ahead: false when the user declined the consent dialog, so the
  /// caller can leave its pending state instead of waiting forever.
  Future<bool> setVPN(bool on) async {
    final r = await _channel.invokeMethod('setVPN', {'on': on});
    return r as bool? ?? true;
  }

  /// What a failed call says, for a toast.
  ///
  /// HarmonyOS and the Go bridge surface English system errors, which read as
  /// noise next to a Chinese interface. Translate the known ones here, where
  /// the current interface language is available; anything unrecognised keeps
  /// its original text rather than pretending to know what it means.
  static String message(Object e) {
    final raw = e is PlatformException ? (e.message ?? e.code) : '$e';
    return _translateError(raw);
  }

  static String _translateError(String raw) {
    final text = raw.toLowerCase();
    if (text.contains('vpn_slot_busy') || text.contains('system vpn is still in use') ||
        text.contains('vpn exist already') || text.contains('2203002')) {
      return _say('系统 VPN 已被占用，请先关闭其他 VPN 后重试',
          'The system VPN slot is occupied. Turn off other VPNs and try again.',
          '系統 VPN 已被佔用，請先關閉其他 VPN 後重試',
          'システム VPN は使用中です。他の VPN を切断してから再試行してください。');
    }
    if (text.contains('vpn_slot_unverified')) {
      return _say('系统已有 VPN 通道，无法确认属于 Bowel。请先关闭其他 VPN 后重试',
          'A VPN is active, but Bowel could not confirm ownership. Turn off other VPNs and try again.',
          '系統已有 VPN 通道，無法確認屬於 Bowel。請先關閉其他 VPN 後重試',
          'VPN は有効ですが、Bowel の接続と確認できません。他の VPN を切断して再試行してください。');
    }
    if (text.contains('physical_network_unavailable')) {
      return _say('当前没有可用网络，请连接 Wi-Fi 或蜂窝网络后重试',
          'No network is available. Connect to Wi-Fi or cellular and try again.',
          '目前沒有可用網路，請連線 Wi-Fi 或行動網路後重試',
          '利用できるネットワークがありません。Wi-Fi またはモバイル通信に接続して再試行してください。');
    }
    if (text.contains('vpn_state_unknown')) {
      return _say('无法确认系统 VPN 状态，请稍后重试',
          'Could not check the system VPN state. Try again in a moment.',
          '無法確認系統 VPN 狀態，請稍後重試',
          'システム VPN の状態を確認できません。しばらくして再試行してください。');
    }
    if (text.contains('proxy not exist') || text.contains('selector update error')) {
      return _say('这个路由组里没有选中的节点，请换一个试试',
          'That route group has no such node. Pick another one.',
          '這個路由組裡沒有選中的節點，請換一個試試',
          'このルートグループには選択したノードがありません。別のノードを選んでください。');
    }
    if (text.contains('system internal error') || text.contains('2200003')) {
      return _say('系统 VPN 尚未完全释放，请稍后重试',
          'The system VPN is still shutting down. Try again in a moment.',
          '系統 VPN 尚未完全釋放，請稍後重試',
          'システム VPN の解放待ちです。しばらくして再試行してください。');
    }
    if (text.contains('timed out waiting for authorization') || text.contains('tun creation')) {
      return _say('等待系统授权或 VPN 建立超时，请重试',
          'Timed out waiting for system authorization or the VPN tunnel.',
          '等待系統授權或 VPN 建立逾時，請重試',
          'システム認証または VPN 接続がタイムアウトしました。再試行してください。');
    }
    if (text.contains('extension did not report stopped')) {
      return _say('上一次 VPN 尚未退出，正在清理，请稍后重试',
          'The previous VPN session is still shutting down. Try again in a moment.',
          '上一次 VPN 尚未結束，正在清理，請稍後重試',
          '前回の VPN がまだ終了しています。しばらくして再試行してください。');
    }
    if (text.contains('tunnel did not start')) {
      return _say('VPN 隧道启动失败，请重试或切换节点',
          'The VPN tunnel failed to start. Retry or switch nodes.',
          'VPN 通道啟動失敗，請重試或切換節點',
          'VPN トンネルの起動に失敗しました。再試行するかノードを切り替えてください。');
    }
    if (text.contains('invalid tun fd')) {
      return _say('VPN 扩展没有返回有效的通道，请重试',
          'The VPN extension returned an invalid tunnel. Try again.',
          'VPN 擴充沒有回傳有效的通道，請重試',
          'VPN 拡張が有効なトンネルを返しませんでした。再試行してください。');
    }
    if (text.contains('transfer tun fd failed')) {
      return _say('VPN 扩展传递通道失败，请重试',
          'The VPN extension could not hand over the tunnel. Try again.',
          'VPN 擴充傳遞通道失敗，請重試',
          'VPN 拡張がトンネルを渡せませんでした。再試行してください。');
    }
    if (text.contains('listentun')) {
      return _say('VPN 通道创建失败，请重试',
          'Could not create the VPN tunnel. Try again.',
          'VPN 通道建立失敗，請重試',
          'VPN トンネルを作成できませんでした。再試行してください。');
    }
    if (text.contains('preparetunnel')) {
      return _say('VPN 配置准备失败，请检查节点或订阅',
          'Could not prepare the VPN configuration. Check the node or subscription.',
          'VPN 設定準備失敗，請檢查節點或訂閱',
          'VPN 設定の準備に失敗しました。ノードまたは購読を確認してください。');
    }
    if (text.contains('vpn start failed') || text.contains('failed to start vpn')) {
      return _say('VPN 启动失败，请重试', 'Could not start the VPN. Try again.',
          'VPN 啟動失敗，請重試', 'VPN を起動できませんでした。再試行してください。');
    }
    if (text.contains('uiabilitycontext unavailable')) {
      return _say('应用上下文不可用，请重启应用', 'App context unavailable. Restart the app.',
          '應用程式內容不可用，請重新啟動應用程式', 'アプリのコンテキストが利用できません。アプリを再起動してください。');
    }
    if (text.contains('startbridge returned')) {
      return _say('核心启动失败，请重启应用', 'The core failed to start. Restart the app.',
          '核心啟動失敗，請重新啟動應用程式', 'コアの起動に失敗しました。アプリを再起動してください。');
    }
    if (text.contains('bridge not started')) {
      return _say('核心尚未启动，请重启应用', 'The core is not running. Restart the app.',
          '核心尚未啟動，請重新啟動應用程式', 'コアが起動していません。アプリを再起動してください。');
    }
    if ((text.contains('permission denied') || text.contains('not authorized'))
      && text.contains('vpn')) {
      return _say('没有 VPN 权限，请在系统设置中允许 Bowel 使用 VPN',
          'VPN permission denied. Allow Bowel to use VPN in system settings.',
          '沒有 VPN 權限，請在系統設定中允許 Bowel 使用 VPN',
          'VPN の権限がありません。システム設定で Bowel に VPN を許可してください。');
    }
    if (text.contains('timeout') || text.contains('timed out')) {
      return _say('操作超时，请重试', 'The operation timed out. Try again.',
          '操作逾時，請重試', '操作がタイムアウトしました。再試行してください。');
    }
    return raw;
  }

  /// 报错文案不放进 i18n_tables（那是生成文件），直接按当前语言给四种文本。
  static String _say(String zh, String en, String hant, String ja) {
    switch (language) {
      case 'en':
        return en;
      case 'zh-Hant':
        return hant;
      case 'ja':
        return ja;
      default:
        return zh;
    }
  }
}
