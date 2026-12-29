import 'dart:io' show Platform;

import 'package:flutter/services.dart' show Clipboard, ClipboardData;
import 'package:flutter/widgets.dart';

import '../app/app_list.dart';
import '../app/i18n.dart';
import '../app/shell.dart';
import '../app/state.dart';
import '../ui/atoms.dart';
import '../ui/skin.dart';
import 'frame.dart';
import 'routing.dart';
import 'rows.dart';
import 'sheet.dart';

/// One setting of the core, by its key in the settings file.
class CoreField {
  const CoreField.flag(this.key, this.title, {this.sub}) : kind = 'bool', choices = const [], unit = '';
  const CoreField.num(this.key, this.title, this.unit, {this.sub}) : kind = 'int', choices = const [];
  const CoreField.pick(this.key, this.title, this.choices) : sub = null, kind = 'pick', unit = '';
  const CoreField.text(this.key, this.title, {this.sub}) : kind = 'text', choices = const [], unit = '';
  const CoreField.lines(this.key, this.title, {this.sub}) : kind = 'list', choices = const [], unit = '';

  final String key, title, kind, unit;
  final String? sub;
  final List<(String, String)> choices;
}

List<CoreField> get _basic => [
  CoreField.pick('logLevel', tr('日志级别', 'Log level'), [('debug', 'debug'), ('info', 'info'), ('warning', 'warning'), ('error', 'error'), ('silent', 'silent')]),
  CoreField.text('testUrl', tr('默认测速地址', 'Default test URL')),
  CoreField.text('subscriptionUa', tr('订阅 User-Agent', 'Subscription User-Agent'), sub: tr('下载和更新订阅时发送；留空使用默认 clash.meta/mihomo', 'Sent when downloading or updating subscriptions; leave empty for clash.meta/mihomo')),
  CoreField.flag('ipv6', 'IPv6'),
  CoreField.flag('unifiedDelay', tr('统一延迟', 'Unified delay'), sub: tr('只算节点到目标的时间，不算握手', 'Count only node-to-target time, not the handshake')),
  CoreField.flag('tcpConcurrent', tr('TCP 并发', 'TCP concurrency'), sub: tr('同时连接域名的多个地址，用最快的', 'Connect to a domain\'s addresses at once and use the fastest')),
  CoreField.flag('disableKeepAlive', tr('关闭 TCP Keep-Alive', 'Disable TCP Keep-Alive')),
  CoreField.num('keepAliveInterval', tr('Keep-Alive 间隔', 'Keep-Alive interval'), tr('秒', 's')),
  CoreField.pick('fingerprint', tr('TLS 指纹', 'TLS fingerprint'), [('', tr('不使用', 'None')), ('chrome', 'Chrome'), ('firefox', 'Firefox'), ('safari', 'Safari'), ('ios', 'iOS'), ('android', 'Android'), ('edge', 'Edge'), ('random', tr('随机', 'Random'))]),
];

List<CoreField> get _auto => [
  CoreField.num('urlTestInterval', tr('测速间隔', 'Test interval'), tr('秒', 's'), sub: tr('自动选择节点多久测一次', 'How often automatic selection tests nodes')),
  CoreField.num('urlTestTolerance', tr('切换容差', 'Switch tolerance'), 'ms', sub: tr('另一个节点要快这么多才切换', 'Another node must be this much faster to switch')),
  CoreField.num('healthInterval', tr('Provider 检查间隔', 'Provider check interval'), tr('秒', 's')),
];

List<CoreField> get _dns => [
  CoreField.pick('dnsMode', tr('DNS 模式', 'DNS mode'), [('fake-ip', 'Fake IP'), ('redir-host', 'Redir Host')]),
  CoreField.lines('nameservers', tr('DNS 服务器', 'DNS servers')),
  CoreField.lines('defaultNameservers', tr('解析 DNS 服务器的 DNS', 'DNS for resolving DNS servers')),
  CoreField.lines('fallback', tr('备用 DNS', 'Fallback DNS')),
  CoreField.lines('proxyNameservers', tr('解析节点地址的 DNS', 'DNS for node addresses')),
  CoreField.lines('proxyNameserverPolicy', tr('按域名指定解析节点地址的 DNS', 'DNS for node addresses by domain'), sub: tr('每行一条：节点域名=服务器，其余节点照旧', 'One per line: node domain=server; other nodes stay as they are')),
  CoreField.lines('nameserverPolicy', tr('按域名指定 DNS', 'DNS by domain'), sub: tr('每行一条：域名=服务器', 'One per line: domain=server')),
  CoreField.text('fakeIpRange', tr('Fake IP 地址段', 'Fake IP range')),
  CoreField.lines('fakeIpFilter', tr('Fake IP 例外', 'Fake IP exceptions')),
  CoreField.lines('hosts', 'Hosts', sub: tr('每行一条：域名=IP', 'One per line: domain=IP')),
  CoreField.flag('respectRules', tr('DNS 请求也按规则走', 'Route DNS requests by rules')),
  CoreField.flag('useHosts', tr('使用 Hosts', 'Use Hosts')),
  CoreField.flag('useSystemHosts', tr('使用系统 Hosts', 'Use system Hosts')),
  CoreField.flag('preferH3', tr('优先 DoH/3', 'Prefer DoH/3')),
];

List<CoreField> get _sniff => [
  CoreField.flag('sniff', tr('域名嗅探', 'Domain sniffing'), sub: tr('从流量本身读出域名', 'Read the domain from the traffic itself')),
  CoreField.lines('sniffHttp', tr('HTTP 端口', 'HTTP ports')),
  CoreField.lines('sniffTls', tr('TLS 端口', 'TLS ports')),
  CoreField.lines('sniffQuic', tr('QUIC 端口', 'QUIC ports')),
  CoreField.flag('sniffOverride', tr('用嗅探结果覆盖目标', 'Override the target with the sniffed domain')),
  CoreField.flag('sniffForceDnsMapping', tr('嗅探 DNS 映射的连接', 'Sniff DNS-mapped connections')),
  CoreField.flag('sniffParsePureIp', tr('嗅探纯 IP 连接', 'Sniff IP-only connections')),
  CoreField.lines('sniffSkip', tr('跳过这些域名', 'Skip these domains')),
];

List<CoreField> get _geo => [
  CoreField.flag('geoAutoUpdate', tr('自动更新', 'Auto update')),
  CoreField.num('geoUpdateInterval', tr('更新间隔', 'Update interval'), tr('小时', 'h')),
  CoreField.text('geoipUrl', tr('GeoIP 地址', 'GeoIP URL')),
  CoreField.text('geositeUrl', tr('GeoSite 地址', 'GeoSite URL')),
  CoreField.text('mmdbUrl', tr('MMDB 地址', 'MMDB URL')),
];

/// The core's settings as 内核选项 shows them, section by section, for the
/// phone's settings page to show the same. [geo] when the core can update
/// its Geo data, which only then has its section.
List<(String, List<CoreField>)> coreFieldSections({required bool geo}) => [
      (tr('基本', 'Basic'), _basic),
      (tr('自动选择', 'Auto select'), _auto),
      ('DNS', _dns),
      (tr('域名嗅探', 'Domain sniffing'), _sniff),
      if (geo) (tr('Geo 数据', 'Geo data'), Platform.isIOS ? _geo.where((f) => f.key == 'geoipUrl' || f.key == 'geositeUrl').toList() : _geo),
    ];

class OptionsPage extends StatefulWidget {
  const OptionsPage({super.key, required this.app});
  final AppState app;

  @override
  State<OptionsPage> createState() => _OptionsPageState();
}

class _OptionsPageState extends State<OptionsPage> {
  Map? _s;
  bool _geoBusy = false;

  AppState get app => widget.app;

  @override
  void initState() {
    super.initState();
    _load();
  }

  Future<void> _load() async {
    final s = await app.ask('settings');
    if (s is! Map || !mounted) return;
    final target = await app.ask('getHealthTarget');
    if (mounted) setState(() => _s = {...s, 'healthTarget': target});
  }

  Future<void> _set(String key, Object? value) async {
    await app.send('setSettings', {'patch': {key: value}});
    await _load(); // what was saved, even when the core said no
  }

  Widget _field(Look l, CoreField f) {
    final s = _s!;
    final v = s[f.key];
    switch (f.kind) {
      case 'bool':
        return toggleRow(l, f.title, v == true, () => _set(f.key, v != true), sub: f.sub);
      case 'int':
        return navRow(l, f.title, '$v ${f.unit}', sub: f.sub, onTap: () => inputSheet(app, f.title, (t) {
              final n = int.tryParse(t);
              if (n != null) _set(f.key, n);
            }, initial: '$v', keyboard: TextInputType.number));
      case 'pick':
        final shown = f.choices.where((c) => c.$1 == v);
        return navRow(l, f.title, shown.isEmpty ? '$v' : shown.first.$2, sub: f.sub, onTap: () => pickSheet<String>(app, f.title, [for (final c in f.choices) PickOption(c.$1, c.$2)], (x) => _set(f.key, x), value: v as String?));
      case 'list':
        final list = ((v as List?) ?? const []).cast<String>();
        return navRow(l, f.title, list.isEmpty ? tr('无', 'None') : tr('{0} 条', '{0}', [list.length]), onTap: () => inputSheet(app, f.title, (t) => _set(f.key, [for (final x in t.split('\n')) if (x.trim().isNotEmpty) x.trim()]), initial: list.join('\n'), maxLines: 8, note: f.sub ?? tr('每行一条', 'One per line')));
      default:
        return navRow(l, f.title, '${v ?? ''}', sub: f.sub, onTap: () => inputSheet(app, f.title, (t) => _set(f.key, t), initial: '${v ?? ''}', keyboard: TextInputType.url));
    }
  }

  @override
  Widget build(BuildContext context) {
    final l = Skin.of(context);
    if (_s == null) return SubPage(title: tr('内核选项', 'Core options'), children: []);
    final canGeo = _s!['canUpdateGeo'] == true;
    final target = _s!['healthTarget'];
    final title = tr('自定义探测地址', 'Custom probe URL');
    final note = tr('默认自动检测，无需填写。自定义地址下次连接生效。', 'Automatic by default. Custom changes apply on the next connection.');
    return SubPage(
      title: tr('内核选项', 'Core options'),
      actions: [
        Btn(tr('恢复默认', 'Reset'), minH: 44, kind: BtnKind.plain, onTap: () => confirmSheet(app, tr('把内核选项恢复默认', 'Reset core options'), tr('恢复', 'Reset'), () async {
              await app.send('resetCore');
              await _load();
            }, body: tr('路由组和规则不受影响。', 'Route groups and rules stay as they are.'))),
      ],
      children: [
        section(l, tr('基本', 'Basic'), top: 4, [
          for (final f in _basic) _field(l, f),
          if (target is String)
            navRow(l, title, target.isEmpty ? tr('自动', 'Automatic') : target, sub: note, onTap: () => inputSheet(app, title, (text) async {
              if (await app.send('setHealthTarget', {'input': text})) await _load();
            }, initial: target, note: tr('留空使用自动检测；自定义私有 HTTPS 地址须返回 204。', 'Leave empty for automatic detection. A custom private HTTPS endpoint must return 204.'), keyboard: TextInputType.url)),
        ]),
        section(l, tr('自动选择', 'Auto select'), [for (final f in _auto) _field(l, f)]),
        section(l, 'DNS', [
          for (final f in _dns) _field(l, f),
          navRow(l, tr('清除 DNS 缓存', 'Flush DNS cache'), '', sub: tr('VPN 开启时可用', 'Available while VPN is on'), onTap: () async {
            if (await app.send('flushDNS')) app.say(tr('已清除', 'Cleared'));
          }),
        ]),
        section(l, tr('域名嗅探', 'Domain sniffing'), [for (final f in _sniff) _field(l, f)]),
        if (canGeo)
          section(l, tr('Geo 数据', 'Geo data'), [
            // iOS has no core running to refresh or read MMDB: only the two lists.
            for (final f in Platform.isIOS ? _geo.where((f) => f.key == 'geoipUrl' || f.key == 'geositeUrl') : _geo) _field(l, f),
            Padding(
              padding: const EdgeInsets.only(top: 8),
              child: Btn(tr('立即更新', 'Update now'), minH: 40, onTap: _geoBusy ? null : () async {
                setState(() => _geoBusy = true);
                app.say(tr('正在更新', 'Updating'), ms: 0);
                if (await app.send('updateGeo')) app.say(Platform.isIOS ? tr('已更新，下次打开 VPN 时生效', 'Updated. Takes effect the next time VPN turns on') : tr('已更新', 'Updated'));
                if (mounted) setState(() => _geoBusy = false);
              }),
            ),
          ]),
        const SizedBox(height: 18),
      ],
    );
  }
}

class AboutPage extends StatelessWidget {
  const AboutPage({super.key, required this.app});
  final AppState app;

  @override
  Widget build(BuildContext context) {
    final l = Skin.of(context);
    final p = l.text(13.5, color: l.ink2, lh: 20);
    return SubPage(title: tr('关于', 'About'), children: [
      Padding(
        padding: const EdgeInsets.fromLTRB(4, 8, 4, 18),
        child: Row(children: [
          const LogoTile(size: 60),
          const SizedBox(width: 14),
          Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
            Text('Bowel', style: l.text(23, weight: 700, display: true, lh: 29)),
            Text(app.versionText, style: l.text(13.5, color: l.mute, lh: 19)),
          ]),
        ]),
      ),
      section(l, tr('版本', 'Version'), top: 4, [
        navRow(l, tr('内核', 'Core'), app.coreText),
      ]),
      section(l, tr('开源许可', 'Open source licenses'), [
        const SizedBox(height: 8),
        Text(tr('Bowel 按 PolyForm Noncommercial 1.0.0 授权，可用于非商业用途。', 'Bowel is licensed under PolyForm Noncommercial 1.0.0 for noncommercial use.'), style: p),
        const SizedBox(height: 8),
        Text(tr('内核 mihomo 按 GNU GPL 3.0 授权，源代码见 github.com/MetaCubeX/mihomo。', 'The mihomo core is licensed under GNU GPL 3.0. Source: github.com/MetaCubeX/mihomo.'), style: p),
        const SizedBox(height: 8),
        Text(tr('本产品包含 MaxMind 制作的 GeoLite2 数据，来自 https://www.maxmind.com。', 'This product includes GeoLite2 data created by MaxMind, available from https://www.maxmind.com.'), style: p),
      ]),
    ]);
  }
}

/// Which apps stay outside the VPN, on Android.
class AppsPage extends StatefulWidget {
  const AppsPage({super.key, required this.app});
  final AppState app;

  @override
  State<AppsPage> createState() => _AppsPageState();
}

class _AppsPageState extends State<AppsPage> {
  List<({String id, String name})>? _installed;
  bool _loading = true;
  String _q = '';
  bool _onlyPicked = false;

  @override
  void initState() {
    super.initState();
    _load();
    // Which apps have rules of their own, to say what turning one off does.
    if (widget.app.routing == null) widget.app.refreshRouting();
  }

  Future<void> _load() async {
    // Prove the saved split survived: this reads the file back, not memory.
    await widget.app.reloadAppSplit();
    try {
      final list = await Shell.instance.listApps();
      widget.app.rememberApps(list);
      if (mounted) {
        setState(() {
          _installed = list;
          _loading = false;
        });
      }
    } catch (_) {
      if (mounted) {
        setState(() {
          _installed = const [];
          _loading = false;
        });
      }
    }
  }

  /// Turns off the apps named on the clipboard, added to the ones already off
  /// or in place of them. Names not on this phone stay, for once installed.
  Future<void> _import() async {
    final app = widget.app;
    final text = await Shell.instance.readClipboard();
    final got = parsePackages(text);
    if (got.isEmpty) {
      app.say(text.trim().isEmpty ? tr('剪贴板是空的', 'The clipboard is empty') : tr('剪贴板里没有包名', 'No package names on the clipboard'), ms: 2600);
      return;
    }
    final had = app.vpnSelectedApps;
    void take(Set<String> next) {
      app.setExcluded(next).then((_) {
        if (!mounted) return;
        _load(); // 让系统解析已安装应用的名字并刷新列表
      });
      final known = {for (final a in _rows(app)) a.id};
      final missing = got.where((id) => !known.contains(id)).length;
      app.say(
        missing == 0
            ? tr('已导入 {0} 个，下次开启 VPN 时生效', 'Imported {0}. Applies the next time VPN turns on.', [got.length])
            : tr('已导入 {0} 个，其中 {1} 个本机没有，装上后生效', "Imported {0}. {1} aren't on this phone and apply once installed.", [got.length, missing]),
        ms: 4000,
      );
    }

    if (had.isEmpty || had.containsAll(got)) return take({...had, ...got});
    pickSheet<bool>(
      app,
      app.vpnAppMode == 'include'
        ? tr('导入 {0} 个要代理的 App', 'Import {0} apps to proxy', [got.length])
        : tr('导入 {0} 个不走 Bowel 的 App', 'Import {0} apps that skip Bowel', [got.length]),
      [
        PickOption(true, tr('加到现有的里', 'Add to the current ones'), sub: tr('现在有 {0} 个', '{0} now', [had.length])),
        PickOption(false, tr('替换现有的', 'Replace the current ones'), sub: tr('现有的 {0} 个会恢复走 Bowel', 'The {0} now will go through Bowel again', [had.length])),
      ],
      (add) => take(add ? {...had, ...got} : got),
    );
  }

  Future<void> _export(Set<String> out) async {
    if (out.isEmpty) {
      widget.app.say(widget.app.vpnAppMode == 'include'
          ? tr('还没有要代理的 App', 'No apps to proxy yet')
          : tr('还没有不走 Bowel 的 App', 'No apps skip Bowel yet'));
      return;
    }
    await Clipboard.setData(ClipboardData(text: packagesText(out)));
    widget.app.say(tr('已复制 {0} 个包名', 'Copied {0} package names', [out.length]));
  }

  /// One sheet for "name|bundle" lines, whether the names come from a phone's
  /// app info page, another client, or the system picker being unavailable.
  void _addByName() {
    final app = widget.app;
    inputSheet(
      app,
      tr('添加 App', 'Add apps'),
      _addText,
      hint: 'com.example.app',
      maxLines: 6,
      note: tr('每行一个包名，也可以写「名称|包名」。鸿蒙包名在应用信息里能看到。',
          'One bundle name per line; “Name|bundle” also works. HarmonyOS shows the bundle name on the app info page.'),
    );
  }

  void _addText(String text) {
    final app = widget.app;
    final entries = <({String id, String name})>[];
    for (final line in text.split(RegExp(r'[\r\n]+'))) {
      final raw = line.trim();
      if (raw.isEmpty) continue;
      var id = raw;
      var name = '';
      final parts = raw.split('|');
      if (parts.length >= 2) {
        final a = parts[0].trim(), b = parts.sublist(1).join('|').trim();
        if (isPackage(b)) {
          id = b;
          name = a;
        } else if (isPackage(a)) {
          id = a;
          name = b;
        }
      }
      if (!isPackage(id)) {
        final m = RegExp(r'[A-Za-z][A-Za-z0-9_]*(?:\.[A-Za-z0-9_]+)+').firstMatch(raw);
        if (m != null) {
          id = m[0]!;
          name = raw.replaceAll(m[0]!, '').trim();
        }
      }
      if (!isPackage(id)) continue;
      entries.add((id: id, name: name.isEmpty ? id : name));
    }
    if (entries.isEmpty) {
      app.say(tr('没有找到完整的包名', 'No complete bundle name found'), ms: 3000);
      return;
    }
    app.rememberApps(entries);
    app.setExcluded({...app.vpnSelectedApps, for (final e in entries) e.id}).then((_) {
      if (mounted) _load();
    });
    app.say(tr('已加入 {0} 个，正在保存', '{0} added. Saving.', [entries.length]));
  }

  void _rename(({String id, String name}) a) {
    final app = widget.app;
    inputSheet(
      app,
      tr('显示名称', 'Display name'),
      (v) => app.renameApp(a.id, v),
      initial: a.name == a.id ? '' : a.name,
      hint: a.id,
      note: tr('留空恢复显示包名；只改本机显示，不影响分流。', 'Leave empty to show the bundle name again; this only changes the display.'),
    );
  }

  void _toggleApp(AppState app, ({String id, String name}) a) {
    final adding = !app.vpnDisplayedApps.contains(a.id);
    app.toggleApp(a.id);
    // Its rule sees none of its traffic once it skips bowel.
    final group = app.appRuleGroup(a.id);
    if (adding && app.vpnAppMode == 'exclude' && group != null) {
      app.say(tr('{0} 有一条走「{1}」的规则。重新连接 VPN 后它不经过 Bowel，这条规则不再生效。', '{0} has a rule to {1}. Once the VPN reconnects it skips Bowel and that rule stops matching.', [a.name, group]), ms: 4000);
    }
  }

  Widget _appRow(Look l, AppState app, ({String id, String name}) a, bool on) {
    final unknown = a.name == a.id;
    return hairBottom(
      l,
      Container(
        constraints: const BoxConstraints(minHeight: 48),
        padding: const EdgeInsets.symmetric(vertical: 6),
        child: Row(children: [
          Expanded(
            child: Tap(
              label: tr('修改 {0} 的显示名称', 'Rename {0}', [a.name]),
              onTap: () => _rename(a),
              child: rowLabel(l, a.name, unknown ? tr('{0} · 点按设置名称', '{0} · tap to name', [a.id]) : a.id),
            ),
          ),
          const SizedBox(width: 12),
          Toggle(on: on, onTap: () => _toggleApp(app, a), scale: .82, label: a.name),
        ]),
      ),
    );
  }

  /// The system's app picker (HarmonyOS antifraud picker). Works only when
  /// the signing profile grants USE_FRAUD_APP_PICKER; otherwise it throws
  /// and this says what to use instead.
  Future<void> _pick() async {
    final app = widget.app;
    try {
      final picked = await Shell.instance.pickApps();
      if (picked.isEmpty) {
        app.say(tr('系统选择器没有返回 App；可以用「手动添加」或从剪贴板导入。',
            'The system picker returned no app; use Add or clipboard import.'), ms: 5000);
        return;
      }
      app.rememberApps(picked);
      app.setExcluded({...app.vpnSelectedApps, for (final a in picked) a.id});
      app.say(tr('已加入 {0} 个 App，正在保存', '{0} apps added. Saving.', [picked.length]));
      if (mounted) {
        final have = {for (final a in _installed ?? const <({String id, String name})>[]) a.id};
        setState(() => _installed = [...?_installed, ...picked.where((p) => !have.contains(p.id))]);
      }
    } catch (_) {
      app.say(tr('系统选择器需要签名授予「使用防诈应用选择器」权限；可以先用「手动添加」或剪贴板导入。',
          'The system picker needs the app-picker permission in the signing profile; use Add or clipboard import for now.'), ms: 6000);
    }
  }

  /// HarmonyOS doesn't expose the full installed list. These are the common
  /// apps (a built-in catalogue) so the page is never blank;
  /// a missing app can still be added by bundle name.
  List<({String id, String name})> _presets() => [
        (id: 'com.tencent.wechat', name: tr('微信', 'WeChat')),
        (id: 'com.ss.hm.ugc.aweme', name: tr('抖音', 'Douyin')),
        (id: 'com.alipay.mobile.client', name: tr('支付宝', 'Alipay')),
        (id: 'com.amap.hmapp', name: tr('高德地图', 'Amap')),
        (id: 'com.cmbchina.harmony', name: tr('招商银行', 'China Merchants Bank')),
        (id: 'com.taobao.taobao4hmos', name: tr('淘宝', 'Taobao')),
        (id: 'com.taobao.idlefish4ohos', name: tr('闲鱼', 'Xianyu')),
        (id: 'com.sina.weibo.stage', name: tr('微博', 'Weibo')),
        (id: 'app.huawei.hmos.motor', name: tr('鸿蒙智行', 'HIMA')),
        (id: 'com.sankuai.hmeituan', name: tr('美团', 'Meituan')),
        (id: 'com.jd.hm.mall', name: tr('京东', 'JD')),
        (id: 'com.sdu.didi.hmos.psnger', name: tr('滴滴出行', 'DiDi')),
      ];

  /// Installed apps (when the system answers), the saved lists, and the
  /// catalogue; saved names win over the fallback.
  List<({String id, String name})> _rows(AppState app) {
    final found = <String, String>{};
    if (Platform.isOhos) {
      for (final p in _presets()) {
        found[p.id] = app.vpnAppLabels[p.id] ?? p.name;
      }
    }
    for (final a in _installed ?? const <({String id, String name})>[]) {
      found[a.id] = app.vpnAppLabels[a.id] ?? a.name;
    }
    for (final id in [...app.vpnExcludedApps, ...app.vpnIncludedApps]) {
      found.putIfAbsent(id, () => app.appLabel(id));
    }
    final q = _q.trim().toLowerCase();
    return [
      for (final e in found.entries)
        if ((!_onlyPicked || app.vpnDisplayedApps.contains(e.key)) &&
            (q.isEmpty || e.value.toLowerCase().contains(q) || e.key.toLowerCase().contains(q)))
          (id: e.key, name: e.value)
    ]..sort((a, b) => a.name.compareTo(b.name));
  }

  Widget _modeBar(Look l, AppState app) {
    final items = [
      ('all', tr('全部代理', 'All apps')),
      ('exclude', tr('跳过所选', 'Skip selected')),
      ('include', tr('只代理所选', 'Only selected')),
    ];
    return Container(
      padding: const EdgeInsets.all(3),
      decoration: BoxDecoration(color: l.paper2, borderRadius: l.br(12)),
      child: Row(children: [
        for (final (i, (mode, label)) in items.indexed) ...[
          if (i > 0) const SizedBox(width: 3),
          Expanded(
            child: Tap(
              onTap: () => app.setAppMode(mode),
              radius: 9,
              child: AnimatedContainer(
                duration: const Duration(milliseconds: 160),
                constraints: const BoxConstraints(minHeight: 38),
                alignment: Alignment.center,
                decoration: BoxDecoration(
                  color: app.vpnAppMode == mode ? l.card : const Color(0x00000000),
                  borderRadius: l.br(9),
                  boxShadow: app.vpnAppMode == mode
                      ? const [BoxShadow(color: Color(0x14000000), offset: Offset(0, 1), blurRadius: 2)]
                      : const [],
                ),
                child: Text(
                  label,
                  maxLines: 1,
                  style: l.text(12.5, weight: app.vpnAppMode == mode ? 600 : 500, color: app.vpnAppMode == mode ? l.ink : l.ink2),
                ),
              ),
            ),
          ),
        ],
      ]),
    );
  }

  Widget _infoCard(Look l, AppState app) {
    final n = app.vpnDisplayedApps.length;
    final (title, body) = switch (app.vpnAppMode) {
      'all' => (
          tr('所有 App 都走 Bowel', 'Every app uses Bowel'),
          tr('规则照常生效。要排除或只代理部分 App，选上面另两种方式。', 'Rules apply as usual. Pick another mode above to exclude apps or proxy only some.'),
        ),
      'include' => (
          tr('只代理 {0} 个 App', '{0} apps use Bowel', [n]),
          n == 0
              ? tr('名单为空时全部 App 都走 Bowel。', 'With an empty list every app uses Bowel.')
              : tr('只有列表里的 App 走 Bowel，其余直接联网。', 'Only the listed apps use Bowel; the rest connect directly.'),
        ),
      _ => (
          tr('已跳过 {0} 个 App', '{0} apps skip Bowel', [n]),
          n == 0
              ? tr('还没有跳过任何 App，全部走 Bowel。', 'No app skips Bowel yet; every app uses it.')
              : tr('这些 App 直接联网，规则管不到；其余走 Bowel。', 'These apps connect directly and no rule sees them; the rest use Bowel.'),
        ),
    };
    return Container(
      padding: const EdgeInsets.fromLTRB(14, 12, 14, 12),
      decoration: BoxDecoration(color: l.paper2, borderRadius: l.br(14), border: Border.all(color: l.hair)),
      child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
        Text(title, style: l.text(15, weight: 700, lh: 21)),
        const SizedBox(height: 3),
        Text(body, style: l.text(12.5, color: l.mute, lh: 18)),
        const SizedBox(height: 7),
        Row(children: [
          Text(tr('改动在重新连接 VPN 后生效', 'Applies after the VPN reconnects'), style: l.text(11.5, color: l.mute, lh: 16)),
          const Spacer(),
          if (!Platform.isOhos)
            Tap(
              onTap: () => pushPage(context, RoutesPage(app: app)),
              radius: 8,
              child: Text(tr('按 App 选节点 →', 'Node per app →'), style: l.text(11.5, color: l.accent, lh: 16)),
            ),
        ]),
      ]),
    );
  }

  Widget _savedLine(Look l, AppState app) {
    final at = app.vpnAppSavedAt;
    final when = at > 0
        ? DateTime.fromMillisecondsSinceEpoch(at).toIso8601String().substring(11, 19)
        : '';
    final text = app.vpnAppSaving
        ? tr('正在保存…', 'Saving…')
        : app.vpnAppSaveFailed
            ? tr('没有保存成功', 'Not saved')
            : at > 0
                ? tr('已保存到本机 · {0}', 'Saved on this phone · {0}', [when])
                : tr('尚未保存', 'Not saved yet');
    return Row(children: [
      Text(text, style: l.text(11.5, color: app.vpnAppSaveFailed ? l.signalT : l.mute, lh: 16)),
      const Spacer(),
      if (app.vpnAppSaveFailed)
        Tap(
          onTap: app.retryAppSplit,
          radius: 8,
          child: Text(tr('重试', 'Retry'), style: l.text(12, weight: 600, color: l.accent, lh: 16)),
        )
      else if (at > 0)
        Tap(
          onTap: app.reloadAppSplit,
          radius: 8,
          child: Text(tr('重新读取', 'Reload'), style: l.text(11.5, color: l.mute, lh: 16)),
        ),
    ]);
  }

  @override
  Widget build(BuildContext context) {
    final app = widget.app;
    return ListenableBuilder(
      listenable: app,
      builder: (context, _) {
        final l = Skin.of(context);
        final out = app.vpnDisplayedApps;
        final rows = _rows(app);
        return SubPage(
          title: tr('应用分流', 'App routing'),
          dockChild: SearchField(hint: tr('搜索 App', 'Search apps'), label: tr('搜索 App', 'Search apps'), onChanged: (v) => setState(() => _q = v)),
          children: [
            Padding(
              padding: const EdgeInsets.fromLTRB(16, 4, 16, 8),
              child: _modeBar(l, app),
            ),
            Padding(
              padding: const EdgeInsets.fromLTRB(16, 0, 16, 6),
              child: _infoCard(l, app),
            ),
            Padding(
              padding: const EdgeInsets.fromLTRB(16, 4, 16, 2),
              child: _savedLine(l, app),
            ),
            Padding(
              padding: const EdgeInsets.fromLTRB(16, 10, 16, 6),
              child: Column(children: [
                if (Platform.isOhos) ...[
                  Btn(tr('系统选择应用', 'Pick from system'), kind: BtnKind.accent, expand: true, minH: 40, onTap: _pick),
                  const SizedBox(height: 8),
                ],
                Row(children: [
                  Expanded(child: Btn(tr('手动添加', 'Add'), minH: 38, fontSize: 12.5, onTap: _addByName)),
                  const SizedBox(width: 8),
                  Expanded(child: Btn(tr('剪贴板导入', 'Import'), minH: 38, fontSize: 12.5, onTap: _import)),
                  const SizedBox(width: 8),
                  Expanded(child: Btn(tr('导出', 'Export'), minH: 38, fontSize: 12.5, onTap: () => _export(out))),
                ]),
              ]),
            ),
            Padding(
              padding: const EdgeInsets.fromLTRB(16, 4, 16, 2),
              child: Row(children: [
                Text(tr('{0} 个 App', '{0} apps', [rows.length]), style: l.text(12, color: l.mute, lh: 17)),
                const Spacer(),
                Chip(
                  text: tr('只看已选', 'Selected'),
                  on: _onlyPicked,
                  count: out.length,
                  onTap: () => setState(() => _onlyPicked = !_onlyPicked),
                ),
              ]),
            ),
            Padding(
              padding: const EdgeInsets.symmetric(horizontal: 16),
              child: Column(children: [
                if (_loading)
                  Padding(
                    padding: const EdgeInsets.symmetric(vertical: 24),
                    child: Text(tr('正在读取本机的 App…', 'Reading apps on this phone…'), style: l.text(13, color: l.mute, lh: 18)),
                  )
                else if (rows.isEmpty)
                  Padding(
                    padding: const EdgeInsets.fromLTRB(0, 18, 0, 18),
                    child: Text(
                      _q.trim().isEmpty
                          ? tr('这里还没有 App。点「手动添加」或从剪贴板导入。', 'No apps here yet. Use Add or clipboard import.')
                          : tr('没有匹配的 App。', 'No app matches.'),
                      style: l.text(13, color: l.mute, lh: 18),
                    ),
                  )
                else
                  for (final a in rows) _appRow(l, app, a, out.contains(a.id)),
              ]),
            ),
          ],
        );
      },
    );
  }
}
