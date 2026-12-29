import 'dart:io' show Platform;

import 'package:flutter/foundation.dart';
import 'package:flutter/painting.dart' show Color, EdgeInsets;
import 'package:flutter/services.dart';

import 'i18n.dart';
import 'ohos.dart';

/// The bridge to the native iOS shell, which owns the system tab bar.
///
/// Android has no shell: Flutter draws the Material bar there, so `insets`
/// stays null and these calls do nothing, apart from the status bar's style.
class Shell {
  Shell._();
  static final instance = Shell._();

  static const _channel = MethodChannel('bowel/shell');

  bool get native => !kIsWeb && Platform.isIOS;

  /// The screen's top and the height the tab bar covers at the bottom.
  /// UIKit doesn't pass safe areas down to a child of a tab bar controller,
  /// so the shell reports them itself.
  final insets = ValueNotifier<EdgeInsets?>(null);

  void Function(int index)? onTabSelected;

  /// What this device can do, which decides only the ways to add that are
  /// offered: Android reports it at start, and elsewhere (iOS, tests) it is
  /// a phone with a camera and pickers. The layout follows the window's
  /// size, never this (frame.dart).
  bool tv = false;
  bool camera = true;

  /// Whether something answers the document picker (a YAML file) and the
  /// photo picker (a QR code's picture). A TV often has neither.
  bool files = true, images = true;

  /// Back to a phone's, for tests.
  @visibleForTesting
  void resetDevice() {
    tv = false;
    camera = files = images = true;
  }

  Future<void> start() async {
    if (!kIsWeb && isPhoneOs) {
      try {
        final m = await _channel.invokeMethod<Map>('device');
        if (m != null) {
          tv = m['tv'] == true;
          camera = m['camera'] != false;
          files = m['files'] != false;
          images = m['images'] != false;
        }
      } catch (_) {} // an older host: a phone's
    }
    if (!native) return;
    _channel.setMethodCallHandler((call) async {
      switch (call.method) {
        case 'tabSelected':
          onTabSelected?.call(call.arguments as int);
        case 'insets':
          _setInsets(call.arguments as Map);
      }
    });
    final now = await _channel.invokeMethod<Map>('getInsets');
    if (now != null) _setInsets(now);
  }

  void _setInsets(Map m) => insets.value = EdgeInsets.only(top: (m['top'] as num).toDouble(), bottom: (m['bottom'] as num).toDouble());

  void setTab(int index) {
    if (native) _channel.invokeMethod('setTab', {'index': index});
  }

  /// [bar] is the colour of Flutter's own tab bar on Android, which the
  /// system navigation bar continues.
  void setStyle(Color tint, {required bool dark, required Color paper, Color? bar}) {
    if (native) {
      _channel.invokeMethod('setStyle', {'tint': tint.toARGB32(), 'dark': dark, 'paper': paper.toARGB32()});
      return;
    }
    // Android follows the system's light or dark, not the skin, until told.
    // From Android 15 the page runs under the navigation bar and its colour
    // is ignored; before that the bar is opaque and takes the tab bar's.
    // Without the contrast scrim, three-button navigation would otherwise
    // show a grey band there.
    final icons = dark ? Brightness.light : Brightness.dark;
    SystemChrome.setSystemUIOverlayStyle(SystemUiOverlayStyle(
      statusBarIconBrightness: icons,
      systemNavigationBarColor: bar ?? paper,
      systemNavigationBarDividerColor: const Color(0x00000000),
      systemNavigationBarIconBrightness: icons,
      systemNavigationBarContrastEnforced: false,
    ));
  }

  void setBadge(int index, {required bool on, Color? color}) {
    if (native) _channel.invokeMethod('setBadge', {'index': index, 'on': on, if (color != null) 'color': color.toARGB32()});
  }

  void setTabTitles(List<String> titles) {
    if (native) _channel.invokeMethod('setTabTitles', {'titles': titles});
  }

  void setBarHidden(bool hidden) {
    if (native) _channel.invokeMethod('setBarHidden', {'hidden': hidden});
  }

  Future<Map<String, String>> loadPrefs() async {
    if (kIsWeb) return const {};
    final m = await _channel.invokeMethod<Map>('getPrefs');
    return m?.cast<String, String>() ?? const {};
  }

  /// Opens the camera; the first QR code it reads, or null if cancelled.
  Future<String?> scanQR() => _channel.invokeMethod<String>('scanQR', {
        'aim': tr('对准订阅或节点的二维码', 'Point at a subscription or node QR code'),
        'settings': tr('打开系统设置', 'Open Settings'),
        'cancel': tr('取消', 'Cancel'),
        'denied': tr('相机权限已关闭，请在系统设置中允许 Bowel 使用相机', 'Camera access is off. Allow Bowel to use the camera in Settings.'),
        'noCamera': tr('这台设备没有可用的相机', 'This device has no usable camera'),
      });

  /// A bowel:// link Android opened the app with, once: null when there is
  /// none, and on other platforms.
  Future<String?> takeLink() async {
    if (kIsWeb || !isPhoneOs) return null;
    try {
      return await _channel.invokeMethod<String>('takeLink');
    } catch (_) {
      return null; // an older host
    }
  }

  /// A document the user picks, copied somewhere the app can read; null if cancelled.
  Future<String?> pickFile() => _channel.invokeMethod<String>('pickFile');

  /// A picture from the photo library, copied likewise.
  Future<String?> pickImage() => _channel.invokeMethod<String>('pickImage');

  /// Asks where a file goes, then copies [path] there. The name it got, or
  /// null if the user chose nowhere.
  Future<String?> saveFile(String name, String path) =>
      _channel.invokeMethod<String>('saveFile', {'name': name, 'path': path});

  /// Saves UTF-8 text through the host's document picker.
  Future<String?> saveTextFile(String name, String text) =>
      _channel.invokeMethod<String>('saveTextFile', {'name': name, 'text': text});

  /// An https page in the browser, such as Tailscale's login. With [http],
  /// an http one too: a self-hosted control server (Headscale) may have no TLS.
  Future<void> openURL(String url, {bool http = false}) => _channel.invokeMethod('openURL', {'url': url, if (http) 'http': true});

  /// This copy's version on Android, where the app looks for updates itself.
  Future<String> appVersion() async {
    if (kIsWeb || !isPhoneOs) return '';
    try {
      return await _channel.invokeMethod<String>('appVersion') ?? '';
    } catch (_) {
      return ''; // a host without the update check
    }
  }

  /// The apps that can be left out of the VPN, on Android.
  Future<List<({String id, String name})>> listApps() async {
    final list = await _channel.invokeMethod<List>('listApps') ?? const [];
    return [for (final raw in list) (id: (raw as Map)['id'] as String, name: raw['name'] as String)];
  }

  /// The system's own app picker (HarmonyOS antifraud picker). Only answers
  /// when the signing profile grants USE_FRAUD_APP_PICKER; otherwise the
  /// platform call throws and the page says to use a bundle name instead.
  Future<List<({String id, String name})>> pickApps() async {
    final list = await _channel.invokeMethod<List>('pickApps') ?? const [];
    return [for (final raw in list) (id: (raw as Map)['id'] as String, name: raw['name'] as String)];
  }

  /// Clipboard text. HarmonyOS asks for READ_PASTEBOARD first; elsewhere
  /// Flutter's own clipboard is enough.
  Future<String> readClipboard() async {
    if (Platform.isOhos) {
      try {
        final text = await _channel.invokeMethod<String>('readClipboard');
        if (text != null) return text;
      } catch (_) {}
    }
    return (await Clipboard.getData('text/plain'))?.text ?? '';
  }

  /// Whether bowel can see package `id` on this phone, which a rule for it
  /// needs: not when it isn't installed, nor when Android keeps it from
  /// other apps. Null where that can't be asked.
  Future<bool?> canSeeApp(String id) async {
    try {
      return await _channel.invokeMethod<bool>('canSeeApp', {'id': id});
    } catch (_) {
      return null;
    }
  }

  Future<bool> setPref(String key, String value) async {
    if (kIsWeb) return false;
    try {
      await _channel.invokeMethod('setPref', {'key': key, 'value': value});
      return true;
    } catch (_) {
      return false;
    }
  }

  /// 应用分流的真源（鸿蒙）：文件持久化，返回盘上实际存下的 JSON。
  Future<String?> loadAppSplit() async {
    if (kIsWeb || !isPhoneOs) return null;
    try {
      return await _channel.invokeMethod<String>('getAppSplit');
    } catch (_) {
      return null;
    }
  }

  /// 保存应用分流；返回 null 表示没有写成功。原生侧会回读校验。
  /// [restart] 为 false 时只持久化（如改显示名），不触发 VPN 重连。
  Future<String?> saveAppSplit(String json, {bool restart = true}) async {
    if (kIsWeb || !isPhoneOs) return null;
    try {
      return await _channel.invokeMethod<String>('saveAppSplit', {'json': json, 'restart': restart});
    } catch (_) {
      return null;
    }
  }

}
