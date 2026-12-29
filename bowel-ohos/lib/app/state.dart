import 'dart:async';
import 'dart:convert';

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart' show Clipboard, ClipboardData, MissingPluginException, PlatformException;
import 'package:flutter/widgets.dart' show AppLifecycleListener, AppLifecycleState, BuildContext, Element, GlobalKey, NavigatorState, TextEditingController, Widget, WidgetsBinding;

import 'activity_logs.dart';
import 'core.dart';
import 'i18n.dart';
import 'ohos.dart';
import 'sample.dart';
import 'shell.dart';

/// 活动页保留已关闭/失败/拦截连接的时长；超过后自动从列表消失。
const int _closedRetentionMs = 2 * 60 * 1000;

class RouteCfg {
  RouteCfg(this.id, this.name, this.node, {this.auto = false}) : direct = node == null, hasNode = node != null;

  final String id;
  String name;
  bool direct; // a group other than 直连 can be sent direct, and back
  String? node;
  bool auto;
  bool hasNode;
  String terminal = '';
  String policy = 'auto';

  /// Its exit lock: it leaves by a node or not at all.
  bool locked = false;

  /// scope, order or fixed when the group has no way out; null when it has.
  String? broken;
}

/// What the 代理 page says is wrong with a running tunnel.
class Alert {
  const Alert(this.level, this.text, this.detail, this.action, this.label);

  final String level, text;
  final String? detail, action, label;
}

/// One morph's worth of change. `alias` names a shared element that should
/// start from another element's place, like a tapped node flying to the title.
typedef Morpher = void Function(VoidCallback change, {Map<String, String>? alias});

class AppState extends ChangeNotifier {
  // settings
  String skin = 'paper';
  int setup = 0;

  // navigation
  int tab = 0;

  // the board
  bool on = true, issue = false;

  /// 用户最后一次点开关的意图。宿主的 on 是滞后值，连点时拿 on 取反会把
  /// 两次点击折成一次（点两下本意仍是开，却只发了一次关），所以单独记。
  bool _want = true;
  /// 开关意图代次，包含尚未发给宿主的等待和取消。
  int _vpnRequest = 0;
  int _vpnInFlight = 0;
  String _vpn = 'off';
  bool _waitingProvider = false;
  bool get waitingProvider => _waitingProvider;
  bool _providerReady = false;
  int _imports = 0;
  int _viewRevision = 0;
  /// 进入 connecting/disconnecting 的时刻。宿主若卡在过渡态，
  /// 30 秒兜底解锁会被下一次推送打回，界面就永远转圈。
  int _transitionAt = 0;
  static const int _transitionTimeoutMs = 25000;
  /// 开关请求的看门狗：宿主不推送、也不返回时，由它主动对一次真实状态。
  static const int _switchWatchdogMs = 12000;
  static const int _switchWatchdogTries = 3;

  /// 转圈时按这个方向显示「正在接管 / 正在断开」，点下去立刻有反馈。
  bool get wantOn => _want;

  // 这些状态仍由系统接管，可以直接关，但尚不能显示为已连接。
  static const _activeHealthStates = {'verifying', 'degraded', 'target_missing'};

  /// 开关对外的唯一状态。界面各处若各自拿 on / _want / pending 拼，
  /// 就会出现顶部写「正在断开」、出口卡写「正在连接」这种自相矛盾的对照。
  String get toggle {
    if (pending == 'take') return _want ? 'turningOn' : 'turningOff';
    if (waitingProvider) return 'waitingProvider';
    if (issue) return 'issue';
    if (_activeHealthStates.contains(_vpn)) return _vpn;
    return on ? 'on' : 'off';
  }

  String get vpnLabel => switch (toggle) {
    'turningOn' => tr('正在接管', 'Connecting'),
    'turningOff' => tr('正在断开', 'Disconnecting'),
    'waitingProvider' => tr('等待 Provider', 'Waiting for Provider'),
    'verifying' => tr('连接中', 'Connecting'),
    'target_missing' => probeUrlNotSet,
    'degraded' => tr('重连中', 'Reconnecting'),
    'issue' => tr('异常', 'Problem'),
    'on' => tr('生效中', 'Active'),
    _ => tr('已关闭', 'Off'),
  };

  // 连续缺少出口只计时一次。即使核心没有下一次推送，首页也会收口。
  Timer? _exitTimer;
  bool _exitUnavailable = false;
  bool get exitUnavailable => _exitUnavailable;
  bool get missingExit => _exitTimer != null || _exitUnavailable;
  Node? _extraExit;
  Node get primaryNode {
    final name = primary.node ?? '';
    return _extraExit?.name == name ? _extraExit! : node(name);
  }

  void _trackExit(Map? exit) {
    final r = primary;
    final expectsExit = on && mode != 'direct' && !r.direct && r.terminal.isEmpty &&
        !(r.locked && r.broken != null && !r.hasNode);
    // 导入路由的实际出口可能不在 Provider 列表里。优先用同名的列表行，
    // 单独的 exit 不加进可选节点，也不拿冲突的旧出口盖住新选择。
    _extraExit = null;
    final core = exit?['name'] as String? ?? '';
    final reported = expectsExit && core.trim().isNotEmpty &&
        (!r.hasNode || (_coreNames[r.node] ?? r.node) == core);
    if (reported) {
      final display = exit!['display'] as String? ?? '';
      r.node = _nodeNames[core] ?? (display.isEmpty ? core : display);
      r.hasNode = true;
      if (!_nodeNames.containsKey(core)) _extraExit = _nodeOf(exit, r.node!);
    }
    // 离线固定策略也会带回名字，只有运行时出口或节点详情才算已读到。
    if (!expectsExit || reported || (r.hasNode && primaryNode.proto.isNotEmpty)) {
      _exitTimer?.cancel();
      _exitTimer = null;
      _exitUnavailable = false;
    } else if (!_exitUnavailable) {
      _exitTimer ??= Timer(const Duration(seconds: 4), () {
        _exitTimer = null;
        set(() => _exitUnavailable = true);
      });
    }
  }

  String? issueText;
  String? x, sub, pending;

  /// 正在切换去的节点名。`pending` 只记路由，光靠它分不清「点的是哪一行」，
  /// 「正在切换」就会贴在原出口那行上，看起来像切错了。
  String? pendingNode;
  String mode = 'rule', region = 'all', range = 'day';
  bool searching = false, testing = false;
  String nodeQuery = '';

  /// How the node picker orders its nodes: 'delay' (fastest first), 'name'
  /// or 'source' (the providers' order, then each provider's own node order).
  /// Kept while the app runs, across routes.
  String nodeSort = 'delay';

  var routes = [
    RouteCfg('default', '其他流量', '香港 03 IPLC', auto: true),
    RouteCfg('ai', 'AI 服务', '洛杉矶 VPS'),
    RouteCfg('media', '流媒体', '新加坡 01', auto: true),
    RouteCfg('dev', '开发', '东京 01', auto: true),
    RouteCfg('direct', '直连', null),
  ];

  RouteCfg? reject;
  Alert? alert;

  /// Every route a rule can send traffic to.
  List<RouteCfg> get ruleTargets => [...routes, ?reject];

  // the sheet over the page, and the settings' own stack of pages
  Widget Function(BuildContext)? sheet;
  int sheetId = 0;
  final settingsNav = GlobalKey<NavigatorState>();
  void Function(String routeId, {String? service})? openGroupPage;
  VoidCallback? openRoutesPage;

  // routing and settings, while their pages are up
  Map? routing;

  /// Each route's part of today's traffic.
  Map<String, double> todayShare = const {};
  bool vpnOnDemand = false;
  String vpnExcluded = '';
  String vpnIncluded = '';
  /// 'all': every app uses Bowel; 'exclude': the listed apps skip it;
  /// 'include': only the listed apps use it.
  String vpnAppMode = 'exclude';
  /// Bundle name → the name shown for it, kept with the split.
  Map<String, String> vpnAppLabels = const {};
  int vpnAppSavedAt = 0;
  bool vpnAppSaving = false;
  bool vpnAppSaveFailed = false;

  // activity
  bool showLog = false, paused = false;
  String filter = 'all', routeFilter = '', netFilter = '', sortBy = 'time', logFilter = 'all';
  int? openConn;
  String? toast;
  Timer? _closedSweep;
  final _delayed = <Timer>{};
  bool _disposed = false;
  void Function(String, Object?)? _coreEvents;

  // providers
  int? openProvider;
  final openRegions = <String>{};
  bool providerTesting = false;
  String providerQuery = '';

  // first run
  String setupLink = '';
  final setupField = TextEditingController();
  final providerField = TextEditingController();
  bool addBusy = false;
  String? setupError;
  bool setupBusy = false;

  // from the core
  int userRules = 6;

  /// Whether a rule can name an app: on Android 10 and later.
  bool appRules = false;

  /// The port the proxy is shared with the LAN on; 0 when it isn't.
  int lan = 0;

  /// The provider whose own routing is in use, without its groups (the
  /// 路由组 page has those); null with bowel's.
  Map? imported;
  String coreText = 'mihomo · 运行中';
  bool _seenView = false;

  /// A node's name in these pages → its name in the core.
  final _coreNames = <String, String>{};

  bool get _live => Core.instance.live;

  /// Set by the board while it's on screen.
  Morpher? morpher;

  RouteCfg route(String id) => routes.firstWhere((r) => r.id == id);

  /// 「其他流量」那条路由（id 为 default）。界面上一律按它取，不按位置取：
  /// 以前主页用 routes.first、列表用 skip(1)，配置顺序一变两边就各说各的。
  RouteCfg get primary => routes.firstWhere((r) => r.id == 'default', orElse: () => routes.first);
  List<RouteCfg> get proxied => routes.where((r) => !r.direct).toList();
  List<RouteCfg> get mapRoutes => proxied.where((r) => r.terminal.isEmpty && r.hasNode).toList();

  /// system, light or dark.
  String appearance = 'system';

  /// The theme color; '' keeps the skin's own.
  String accent = '';

  /// Whether the board's lines bend, as the logo's do.
  bool twisted = false;

  /// 皮肤动效 off: what moves in a skin, Christmas's snow and lights, holds
  /// still. The desktop's skinStill; like it, this phone's own, in no backup.
  bool skinStill = false;

  /// What each route carried in the last 7 and 30 days. Sample data has none.
  Map<String, int>? weekBytes, monthBytes;

  /// The totals of the chosen range; null for today, which comes with each tick.
  Map<String, int>? get rangeBytes => switch (range) { 'week' => weekBytes, 'month' => monthBytes, _ => null };

  /// Where the phone itself is on the map, once that has been measured.
  Place? you = sampleYou;

  static bool _placed(Map where) => ((where['country'] as String?) ?? '').isNotEmpty || ((where['city'] as String?) ?? '').isNotEmpty;

  Future<void> load() async {
    final prefs = await Shell.instance.loadPrefs();
    skin = prefs['skin'] ?? skin;
    appearance = prefs['appearance'] ?? appearance;
    accent = prefs['accent'] ?? accent;
    twisted = prefs['borders'] == 'twisted';
    skinStill = prefs['skinStill'] == '1';
    vpnOnDemand = prefs['vpnOnDemand'] == '1';
    vpnExcluded = prefs['vpnExcluded'] ?? '';
    vpnIncluded = prefs['vpnIncluded'] ?? '';
    final mode = prefs['vpnAppMode'] ?? '';
    vpnAppMode = mode == 'all' || mode == 'include' ? mode : 'exclude';
    vpnAppLabels = _splitLabels(prefs['vpnAppLabels']);
    vpnAppSavedAt = int.tryParse(prefs['vpnAppSavedAt'] ?? '') ?? 0;
    updateDismissed = prefs['updateDismissed'] ?? '';
    appVersion = await Shell.instance.appVersion();
    setup = prefs['setupDone'] == '1' ? 0 : 1;
    notifyListeners();
  }

  void _morph(VoidCallback change, {Map<String, String>? alias}) {
    if (_disposed) return;
    final m = morpher;
    if (m != null) {
      m(() {
        if (_disposed) return;
        change();
        notifyListeners();
      }, alias: alias);
    } else {
      change();
      notifyListeners();
    }
  }

  void set(VoidCallback change) {
    if (_disposed) return;
    change();
    notifyListeners();
  }

  void _later(int ms, VoidCallback fn) {
    if (_disposed) return;
    late final Timer timer;
    timer = Timer(Duration(milliseconds: ms), () {
      _delayed.remove(timer);
      fn();
    });
    _delayed.add(timer);
  }

  void selectTab(int i, {bool fromShell = false}) {
    if (!fromShell) Shell.instance.setTab(i);
    if (tab == i) {
      // the tab you're already on: back to the board as it first opens
      if (x != null) collapse();
      return;
    }
    set(() {
      tab = i;
      x = null;
      sub = null;
    });
  }

  void open(String id) {
    if (pending != null) return;
    _morph(() {
      x = id;
      sub = null;
      region = 'all';
      searching = false;
      nodeQuery = '';
    });
  }

  void collapse() => _morph(() {
        x = null;
        sub = null;
      });

  void openSub(String routeId) {
    if (pending != null) return;
    _morph(() {
      x = 'routes';
      sub = routeId;
      region = 'all';
      searching = false;
      nodeQuery = '';
    });
  }

  void subBack() => _morph(() => sub = null);

  void toggleTake() {
    if (_live) {
      // 在飞的那一轮照样可以再点：宿主按 epoch 作废旧轮，只跑最后一次
      // 意图。以前 pending 期间直接吞掉点击，用户只会越点越急。
      // 空闲时以界面上的真实状态取反——pending 被兜底超时清掉后 _want
      // 可能已经跟不上 on，照 _want 翻会点反方向。
      _setVPN(waitingProvider || pending == 'take' ? !_want : !on);
      return;
    }
    if (pending != null) return;
    set(() => pending = 'take');
    _later(850, () {
      _morph(() {
        on = !on;
        issue = false;
        pending = null;
      });
    });
  }

  void retake() {
    if (_live) {
      _setVPN(true);
      return;
    }
    if (pending != null) return;
    set(() => pending = 'take');
    _later(850, () {
      _morph(() {
        on = true;
        issue = false;
        pending = null;
      });
    });
  }

  bool get _canConnect => !on && pending != 'take' && _vpnInFlight == 0 &&
      (_vpn == 'off' || _vpn == 'error');

  void _waitForProvider() {
    _vpnRequest++;
    _vpnInFlight = 0;
    set(() {
      _want = true;
      _waitingProvider = true;
      if (pending == 'take') pending = null;
    });
    // 首次添加可能先返回成功再推 view，只补读一次，不启动开关看门狗。
    if (_imports == 0) unawaited(_syncView());
  }

  void _resumeConnection() {
    if (!waitingProvider || !_providerReady || _imports != 0 || !_canConnect) return;
    _waitingProvider = false;
    unawaited(_setVPN(true));
  }

  Future<void> _setVPN(bool want) async {
    if (_disposed || (_vpnInFlight != 0 && _want == want)) return;
    if (waitingProvider) {
      if (!want) {
        // 尚未请求宿主，取消也只在本地完成，作废仍在路上的导入回执。
        _vpnRequest++;
        set(() {
          _waitingProvider = false;
          _want = false;
        });
      }
      return;
    }
    if (want && (pending == 'take' ? _want && _vpn == 'connecting' : on)) return;
    if (want && !_providerReady) {
      _waitForProvider();
      return;
    }
    final request = ++_vpnRequest;
    _want = want;
    _vpnInFlight = request;
    set(() => pending = 'take');
    // 兜底：宿主的开关请求有可能永远不回来（队列被上一轮卡住、通道丢了），
    // 那时既没有终态推送、也没有过渡态推送，界面就一直停在「正在断开」，
    // 而 VPN 其实还在跑、通知栏图标也还在。到点主动问一次真实状态再收口。
    _watchSwitch(want, 1, request);
    try {
      final started = await Core.instance.setVPN(want);
      if (request != _vpnRequest || _disposed) return;
      _vpnInFlight = 0;
      if (!started) {
        // 宿主没有执行这一轮（被后续点击作废/队列到点放行/端口不在）。
        // 不要按旧值猜：问一次宿主的真实状态，界面照它显示。
        await _settleSwitchFromHost(request, announce: want);
        return;
      }
      if (pending == 'take') await _settleSwitchFromHost(request);
    } catch (e) {
      if (request != _vpnRequest || _disposed) return;
      _vpnInFlight = 0;
      await _settleSwitchFromHost(request);
      if (request == _vpnRequest) _toast(Core.message(e));
    }
  }

  /// 开关这一轮没被执行或抛错时，用宿主的 `view` 收口。
  /// 宿主仍在过渡（另有一轮在跑）时保留 pending，让 [_watchSwitch] 接着回查，
  /// 不在这里替它拍一个终态。
  ///
  /// [announce] 为 true 时，若这一轮明确停在 off 且宿主给了原因（比如系统
  /// VPN 通道被别的 VPN 占着），把原因提示出来：用户点了开关失败，不该
  /// 只看到它自己弹回去。
  Future<void> _settleSwitchFromHost(int request, {bool announce = false}) async {
    Map? view;
    try {
      final r = await Core.instance.call('view');
      if (r is Map) view = r;
    } catch (_) {}
    if (request != _vpnRequest || _disposed) return;
    final state = view == null ? '' : (view['vpn'] as String? ?? '');
    final moving = state == 'connecting' || state == 'disconnecting';
    final why = view == null || moving ? '' : (view['vpnError'] as String? ?? '');
    set(() {
      if (view != null) _applyView(view);
      if (!moving) {
        pending = null;
        _want = on;
        _transitionAt = 0;
      }
    });
    if (announce && !moving && state == 'off' && why.isNotEmpty) {
      _toast(Core.message(why));
    }
  }

  /// 开关没收敛时，用宿主的 `view` 收口。宿主的真实状态是唯一权威：
  /// 它说还在过渡就再等一轮（最多三轮），说已开/已关就照它显示。
  /// 不这么做的话，「勾选已经取消、界面转圈、VPN 还开着」会一直挂着。
  void _watchSwitch(bool want, int round, int request) {
    _later(_switchWatchdogMs, () async {
      if (!_live || _disposed || request != _vpnRequest || pending != 'take' || _want != want) return;
      Map? view;
      try {
        final r = await Core.instance.call('view');
        if (r is Map) view = r;
      } catch (_) {}
      if (_disposed || request != _vpnRequest) return;
      final state = view == null ? '' : (view['vpn'] as String? ?? '');
      final moving = state == 'connecting' || state == 'disconnecting';
      if (state == 'connecting' && (view?['vpnError'] as String? ?? '').startsWith('vpn_recovering:')) {
        set(() => _applyView(view!));
        return;
      }
      if (moving && round < _switchWatchdogTries) {
        _watchSwitch(want, round + 1, request);
        return;
      }
      set(() {
        _vpnInFlight = 0;
        // 过渡态不要写回界面：_applyView 会重新挂上 pending，开关就又转
        // 起来，而这一轮兜底已经用完了。只把终态（或问不到时保持现状）
        // 写回去，然后解锁。
        if (view != null && !moving) _applyView(view);
        pending = null;
        _want = on;
        _transitionAt = 0;
      });
      _toast(tr('开关状态没有收敛，已按当前连接状态显示',
          'The switch state did not settle; showing the actual connection state.'));
    });
  }

  void setMode(String m) {
    if (mode == m || pending != null) return;
    _morph(() {
      mode = m;
      if (_live) _trackExit(null);
    });
    // 切全局/直连会改分流与出口的实际走向：详情页读 routing，主页读 view，
    // 两份都要重取，否则又是“改了主页不动”。
    () async {
      await _send('setMode', {'mode': m});
      await refreshRouting();
      await _syncView();
    }();
  }

  void pickNode(String routeId, String name) async {
    if (imported != null) {
      // An imported config's groups hold the config's own nodes, not the
      // Provider list this picker shows: the right place to choose is 路由组.
      _toast(tr('这份配置的节点请到「路由组」里选',
          'Pick nodes in Routes for this config'));
      showRoutes();
      return;
    }
    final r = route(routeId);
    if (r.node == name || pending != null) return;
    final oldNode = r.node, oldAuto = r.auto, oldPolicy = r.policy;
    _morph(() {
      r.node = name;
      r.auto = false;
      r.policy = 'fixed';
      pending = 'node:$routeId';
      pendingNode = name;
    }, alias: {'exit-$routeId': 'pick-$name'});
    if (_live) {
      final ok = await _send('select', {'route': routeId, 'node': _coreNames[name] ?? name});
      if (!ok) {
        // The core refused the pick: put the route back where it was instead
        // of leaving the card showing a node that is not actually in use.
        set(() {
          r.node = oldNode;
          r.auto = oldAuto;
          r.policy = oldPolicy;
          pending = null;
          pendingNode = null;
        });
        return;
      }
    }
    // 选完把主页那份 view 取回来，别让卡片停在旧节点上。
    // 不 await：界面已经按点击乐观更新过了，这里只负责校正，不该拖住交互。
    _syncView();
    _later(800, () => set(() {
      pending = null;
      pendingNode = null;
    }));
  }

  /// How the group picks its node: auto, order or fixed.
  void setStrategy(String routeId, String mode) {
    final r = route(routeId);
    if (r.policy == mode) return;
    set(() {
      r.policy = mode;
      r.auto = mode != 'fixed';
    });
    if (_live) routeOp('setStrategy', {'id': routeId, 'mode': mode});
  }

  void toggleAuto(String routeId) => setStrategy(routeId, route(routeId).auto ? 'fixed' : 'auto');

  void test() async {
    set(() => testing = true);
    if (_live) {
      await _send('testRoute', {'route': sub ?? 'default'});
      set(() => testing = false);
      return;
    }
    _later(1000, () => set(() => testing = false));
  }

  /// Tests every node of an imported config's group. The results arrive with
  /// the 'routing' event when the background tests finish.
  Future<void> testGroup(String group) async {
    if (testing) return;
    set(() => testing = true);
    if (!_live) {
      _later(1000, () => set(() => testing = false));
      return;
    }
    final ok = await _send('testGroup', {'name': group});
    if (!ok && !_disposed) set(() => testing = false);
  }

  void testProvider() async {
    set(() => providerTesting = true);
    final i = openProvider;
    if (_live && i != null && i < providers.length) {
      await _send('testProvider', {'id': providers[i].id});
      set(() => providerTesting = false);
      return;
    }
    _later(1100, () => set(() => providerTesting = false));
  }

  void showSheet(Widget Function(BuildContext) builder) => set(() {
        sheet = builder;
        sheetId++;
      });

  void closeSheet() {
    if (sheet != null) set(() => sheet = null);
  }

  /// Runs a core call, showing a failure; null then, and for "null" answers.
  Future<Object?> ask(String method, [Map<String, Object?> args = const {}]) async {
    final importing = method == 'importBundleFile' || method == 'webdavRestore';
    final request = _vpnRequest;
    final connectAfterImport = method == 'importBundleFile' && _canConnect;
    if (importing) _imports++;
    try {
      final result = await Core.instance.call(method, args);
      // 导入期间的 view 可能随后回滚。文件导入成功保留原自动连接意图，
      // WebDAV 仅继续用户已经请求的连接。两者都等最后一次导入后的快照。
      if (connectAfterImport && result is Map && result['ok'] == true &&
          !_disposed && request == _vpnRequest && _canConnect && !waitingProvider) {
        _waitForProvider();
      }
      return result;
    } catch (e) {
      _toast(Core.message(e), ms: 4000);
      return null;
    } finally {
      if (importing && --_imports == 0 && !_disposed) {
        _viewRevision++; // 导入前发起、尚未返回的补读失效。
        _providerReady = false;
        unawaited(_syncView());
      }
    }
  }

  Future<bool> send(String method, [Map<String, Object?> args = const {}]) => _send(method, args);

  void say(String text, {int ms = 1600}) => _toast(text, ms: ms);

  void _syncTabTitles() => Shell.instance.setTabTitles([tr('代理', 'Proxy'),tr('活动', 'Activity'), 'Provider', tr('设置', 'Settings')]);

  /// Switches the interface. Every element rebuilds, because a word on
  /// screen can come from anywhere, and what the core wrote is asked for again.
  Future<void> setLanguage(String code) async {
    if (code == language) return;
    final unconnected = tr('未连接', 'Not connected');
    language = code;
    for (final r in routes) {
      if (r.node == unconnected) r.node = tr('未连接', 'Not connected');
    }
    _syncTabTitles();
    void mark(Element e) {
      e.markNeedsBuild();
      e.visitChildren(mark);
    }

    WidgetsBinding.instance.rootElement?.visitChildren(mark);
    if (!Core.instance.live) return;
    await _send('setLanguage', {'name': code});
    final view = await Core.instance.call('view');
    if (view is Map) _applyView(view);
    await refreshRouting();
    notifyListeners();
  }

  Future<void> refreshRouting() async {
    final r = await ask('routing');
    if (r is Map) set(() => routing = r);
  }

  /// 改完路由/节点补一次 `view`。
  ///
  /// 宿主只在“状态”变化时推 view：选了节点、改了策略，详情页读的 `routing`
  /// 是新的，主页卡片读的 `routes` 却还是上一份 view 里的旧值——这就是
  /// 「TG 固定了新加坡最快、主页没改回来」。改完自己再取一次即可。
  /// 同一时刻只发一次 `view`。
  ///
  /// 选节点、改策略、换分组常常在几百毫秒内连着触发，每次都全量取一次
  /// view + 全量重建，主界面就会一顿一顿的。这里把并发请求合并：在飞时
  /// 只记一个“还要再取一次”，回来后再补一趟。
  bool _syncingView = false;
  bool _viewAgain = false;

  Future<void> _syncView() async {
    if (!_live) return;
    if (_syncingView) {
      _viewAgain = true;
      return;
    }
    _syncingView = true;
    try {
      do {
        _viewAgain = false;
        final revision = _viewRevision;
        final view = await Core.instance.call('view');
        // 补读若和推送交错，旧快照不能重新启用已停用的 Provider 或抹掉新出口。
        if (view is Map && revision == _viewRevision) set(() => _applyView(view));
      } while (_viewAgain && !_disposed);
    } catch (_) {
      // 取不到就等下一次推送：不要因此把界面改成“未知”
    } finally {
      _syncingView = false;
    }
  }

  Future<bool> routeOp(String op, Map<String, Object?> args) async {
    final ok = await _send('routeOp', {'op': op, ...args});
    // routing 与 view 互不依赖，并行取；串行要多等一个来回。
    await Future.wait([refreshRouting(), _syncView()]);
    return ok;
  }

  /// Adds a rule. A failure comes back for the sheet to show: the service
  /// that already holds the rule, or what's wrong with it.
  Future<({String? conflict, String? error})> addServiceRule(Map<String, Object?> args) => _ruleOp('addRule', args);

  /// Changes a rule of the user's: `old` is the rule as listed, the rest what
  /// it becomes. Refused the way [addServiceRule] is.
  Future<({String? conflict, String? error})> editServiceRule(Map<String, Object?> args) => _ruleOp('editRule', args);

  Future<({String? conflict, String? error})> _ruleOp(String op, Map<String, Object?> args) async {
    try {
      await Core.instance.call('routeOp', {'op': op, ...args});
    } catch (e) {
      final m = Core.message(e);
      return m.startsWith('conflict:') ? (conflict: m.substring(9), error: null) : (conflict: null, error: m);
    }
    await refreshRouting();
    return (conflict: null, error: null);
  }

  /// What a rule being typed would become. Null when it can't be asked.
  Future<Map?> previewRule(String kind, String text) async {
    try {
      final out = await Core.instance.call('parseRule', {'kind': kind, 'text': text});
      return out is Map ? out : null;
    } catch (_) {
      return null;
    }
  }

  /// Looks at a rule-set source: a link or a picked file, and for a whole
  /// config the target chosen. Nothing is saved; a failure is for the sheet.
  Future<({Map? out, String? error})> checkRuleSet(Map<String, Object?> args) async {
    try {
      final out = await Core.instance.call('checkRuleSet', args);
      return (out: out is Map ? out : null, error: null);
    } catch (e) {
      return (out: null, error: Core.message(e));
    }
  }

  /// Makes the source a service of `args['route']`, and returns its id.
  Future<({String? id, String? error})> importRuleSet(Map<String, Object?> args) async {
    try {
      final out = await Core.instance.call('importRuleSet', args);
      await refreshRouting();
      return (id: out is Map ? out['id'] as String? : null, error: null);
    } catch (e) {
      return (id: null, error: Core.message(e));
    }
  }

  /// Fetches a rule set again, and returns what went wrong. A download that
  /// failed also stays on the set's row, with the rules it had.
  Future<String?> updateRuleSet(String id) async {
    String? error;
    try {
      await Core.instance.call('updateRuleSet', {'id': id});
    } catch (e) {
      error = Core.message(e);
    }
    await refreshRouting();
    return error;
  }

  /// A file the user picks, as a path the core can read; null when none was.
  Future<String?> pickFile() => _pick(Shell.instance.pickFile);

  /// Where a connection's rule lives. Null when it's in no service.
  Future<({String group, String service})?> ruleHome(String ruleType, String payload) async {
    try {
      final out = await Core.instance.call('ruleHome', {'kind': ruleType, 'text': payload});
      if (out is Map && out['group'] != null) return (group: out['group'] as String, service: out['service'] as String? ?? '');
    } catch (_) {
      // no link then; the rule's words are still on the row
    }
    return null;
  }

  /// Opens a service in 路由组, from any tab.
  void showService(String group, String service) {
    selectTab(3);
    openGroupPage?.call(group, service: service);
  }

  /// Opens 路由组 from any tab.
  void showRoutes() {
    selectTab(3);
    openRoutesPage?.call();
  }

  /// Opens a route group's services and rules, from any tab.
  void showGroup(String id) {
    selectTab(3);
    openGroupPage?.call(id);
  }

  void setOnDemand(bool want) {
    Shell.instance.setPref('vpnOnDemand', want ? '1' : '0');
    set(() => vpnOnDemand = want);
  }

  Set<String> _ids(String text) => {for (final s in text.split(',')) if (s.isNotEmpty) s};

  Set<String> get vpnExcludedApps => _ids(vpnExcluded);
  Set<String> get vpnIncludedApps => _ids(vpnIncluded);

  /// The apps the page ticks, whatever the mode means for them.
  Set<String> get vpnSelectedApps => vpnAppMode == 'include' ? vpnIncludedApps : vpnExcludedApps;

  /// What the page shows as ticked: in 全部代理 no app is singled out.
  Set<String> get vpnDisplayedApps => vpnAppMode == 'all' ? <String>{} : vpnSelectedApps;

  /// The apps that skip the VPN: only meaningful in exclude mode.
  Set<String> get excludedApps => vpnAppMode == 'exclude' ? vpnExcludedApps : <String>{};

  String appLabel(String id) => vpnAppLabels[id] ?? id;

  static Map<String, String> _splitLabels(String? raw) {
    if (raw == null || raw.isEmpty) return const {};
    try {
      final m = jsonDecode(raw);
      if (m is Map) {
        return {for (final e in m.entries) if (e.value is String) '${e.key}': '${e.value}'};
      }
    } catch (_) {}
    return const {};
  }

  /// Keeps the names of apps added by the system picker, for the list.
  void rememberApps(Iterable<({String id, String name})> apps) {
    if (apps.isEmpty) return;
    final next = {...vpnAppLabels};
    for (final a in apps) {
      if (a.name.isNotEmpty && a.name != a.id) next[a.id] = a.name;
    }
    if (!mapEquals(next, vpnAppLabels)) set(() => vpnAppLabels = next);
  }

  /// Saves a custom display name for an app; blank or the bundle itself
  /// clears it. Only the label changes, so the VPN need not reconnect.
  Future<void> renameApp(String id, String name) async {
    final label = name.trim();
    final next = {...vpnAppLabels};
    if (label.isEmpty || label == id) {
      next.remove(id);
    } else {
      next[id] = label;
    }
    if (mapEquals(next, vpnAppLabels)) return;
    set(() => vpnAppLabels = next);
    await _saveSplit(restart: false);
  }

  /// The name of the route group a rule of the user's sends app `id` to, by
  /// the routing last read; null when there is none.
  String? appRuleGroup(String id) {
    for (final g in ((routing?['groups'] as List?) ?? const []).cast<Map>()) {
      for (final s in ((g['services'] as List?) ?? const []).cast<Map>()) {
        for (final r in ((s['rules'] as List?) ?? const []).cast<Map>()) {
          if (r['kind'] == 'app' && r['value'] == id) return g['name'] as String? ?? '';
        }
      }
    }
    return null;
  }

  void setAppMode(String mode) {
    final next = mode == 'all' || mode == 'include' ? mode : 'exclude';
    if (next == vpnAppMode) return;
    set(() => vpnAppMode = next);
    unawaited(_saveSplit());
  }

  Future<void> setExcluded(Set<String> ids) async {
    // In 全部代理 adding a name means the user wants it out of the VPN.
    final mode = vpnAppMode == 'all' ? 'exclude' : vpnAppMode;
    final text = ids.join(',');
    set(() {
      vpnAppMode = mode;
      if (mode == 'include') {
        vpnIncluded = text;
      } else {
        vpnExcluded = text;
      }
    });
    await _saveSplit();
  }

  void toggleApp(String id) {
    final next = {...vpnDisplayedApps};
    next.contains(id) ? next.remove(id) : next.add(id);
    unawaited(setExcluded(next));
  }

  /// Writes are serialized: a later tap can't be overwritten by an earlier
  /// in-flight write; only the newest revision may update the page.
  Future<void> _splitQueue = Future<void>.value();
  int _splitRevision = 0;

  Future<void> _saveSplit({bool restart = true}) {
    final revision = ++_splitRevision;
    final payload = jsonEncode({
      'mode': vpnAppMode,
      'exclude': vpnExcludedApps.toList()..sort(),
      'include': vpnIncludedApps.toList()..sort(),
      'labels': vpnAppLabels,
    });
    set(() {
      vpnAppSaving = true;
      vpnAppSaveFailed = false;
    });
    final task = _splitQueue.then((_) async {
      String? stored;
      if (isOhos) {
        stored = await Shell.instance.saveAppSplit(payload, restart: restart);
      } else {
        var ok = await Shell.instance.setPref('vpnExcluded', vpnExcluded);
        ok = await Shell.instance.setPref('vpnIncluded', vpnIncluded) && ok;
        ok = await Shell.instance.setPref('vpnAppMode', vpnAppMode) && ok;
        ok = await Shell.instance.setPref('vpnAppLabels', jsonEncode(vpnAppLabels)) && ok;
        if (ok) stored = payload;
      }
      if (revision != _splitRevision) return;
      if (stored == null) {
        set(() {
          vpnAppSaving = false;
          vpnAppSaveFailed = true;
        });
        _toast(tr('应用分流没有保存成功；点「重试」再存一次', 'The app split could not be saved. Tap Retry.'), ms: 5000);
        return;
      }
      _applySplit(stored);
      set(() => vpnAppSaving = false);
    });
    _splitQueue = task.then((_) {}, onError: (_) {});
    return task;
  }

  Future<void> retryAppSplit() => _saveSplit();

  /// Reads back what is on disk: entering the page proves it survived.
  Future<void> reloadAppSplit() async {
    if (!isOhos || vpnAppSaving || vpnAppSaveFailed) return;
    final raw = await Shell.instance.loadAppSplit();
    if (raw != null) _applySplit(raw);
  }

  void _applySplit(String raw) {
    try {
      final m = jsonDecode(raw);
      if (m is! Map) return;
      final mode = m['mode'];
      final exclude = m['exclude'];
      final include = m['include'];
      final labels = m['labels'];
      final at = m['savedAt'];
      set(() {
        vpnAppMode = mode == 'all' || mode == 'include' ? mode as String : 'exclude';
        if (exclude is List) vpnExcluded = exclude.whereType<String>().join(',');
        if (include is List) vpnIncluded = include.whereType<String>().join(',');
        if (labels is Map) {
          vpnAppLabels = {for (final e in labels.entries) if (e.value is String) '${e.key}': '${e.value}'};
        }
        vpnAppSavedAt = at is int ? at : int.tryParse('$at') ?? vpnAppSavedAt;
        vpnAppSaveFailed = false;
      });
    } catch (_) {}
  }

  /// Takes the user to whatever fixes the issue on 代理.
  void followAlert() {
    final action = alert?.action;
    if (action == null) return;
    if (action == 'providers') {
      selectTab(2);
    } else if (action == 'activity') {
      selectTab(1);
    } else if (action.startsWith('fix:')) {
      selectTab(3);
      openGroupPage?.call(action.substring(4));
    } else if (action.startsWith('site:')) {
      _openSite(action.substring(5));
    }
  }

  /// Opens a provider's website to renew; Android opens only https, so
  /// another link is copied for the user to paste into a browser.
  Future<void> _openSite(String url) async {
    try {
      await Shell.instance.openURL(url);
    } catch (_) {
      await Clipboard.setData(ClipboardData(text: url));
      _toast(tr('已复制官网地址', 'Website address copied'));
    }
  }

  void addRule(RouteCfg r) async {
    final i = openConn;
    final c = i != null && i < conns.length ? conns[i] : null;
    set(() => openConn = null);
    if (_live && c != null) {
      final ok = await _send('addRule', {'host': c.host, 'route': r.id});
      if (!ok) {
        // 以前这里直接 return，宿主拒绝也不出声：用户看到的就是“点了没反应”。
        _toast(tr('规则没有加上，稍后再试', 'The rule was not added; try again'));
        return;
      }
    }
    // 规则变了：详情页读 routing（规则列表），主页读 view（userRules 那条
    // 计数）。宿主不会为这个推 view，两份都要自己重取，否则「加了规则，
    // 主页还写着 6 条」。
    await refreshRouting();
    await _syncView();
    _toast(tr('已添加规则，走 {0}', 'Rule added, via {0}', [r.name]));
  }

  Future<void> closeMany(List<Conn> list) => _send('closeConns', {'ids': [for (final c in list) c.id]});

  void closeConn(Conn c) {
    set(() => openConn = null);
    if (_live) _send('closeConn', {'id': c.id});
  }

  int _toastId = 0;

  /// `ms` 0 keeps it up until the next toast replaces it.
  void _toast(String text, {int ms = 1600}) {
    if (_disposed) return;
    final id = ++_toastId;
    set(() => toast = text);
    if (ms > 0) {
      _later(ms, () {
        if (id == _toastId) set(() => toast = null);
      });
    }
  }

  /// Runs a core call, showing a failure instead of throwing.
  Future<bool> _send(String method, Map<String, Object?> args) async {
    try {
      await Core.instance.call(method, args);
      return true;
    } catch (e) {
      _toast(Core.message(e));
      return false;
    }
  }

  // ---- Providers ----

  Future<bool> addProvider(String input) async => await addLink(input) == null;

  /// Shows what a bowel://add-provider link asks to add, and adds it with
  /// addLink once confirmed (pages/providers.dart linkSheet); set by main.
  void Function(String url, String host)? onAddLink;

  /// The bowel:// link Android opened the app with, if any. Any web page can
  /// open one, so it is only shown here: nothing is added until confirmed.
  Future<void> takeLink() async {
    final raw = await Shell.instance.takeLink();
    if (raw == null || raw.isEmpty) return;
    final out = await ask('parseLink', {'input': raw});
    if (out is! Map) return;
    final why = out['error'] as String?;
    if (why != null) {
      _toast(why, ms: 5000);
      return;
    }
    onAddLink?.call(out['url'] as String, out['host'] as String? ?? '');
  }

  /// addProvider, saying why not: null when it was added.
  Future<String?> addLink(String input) async {
    final text = input.trim();
    if (text.isEmpty) return tr('内容为空', 'The content is empty');
    if (addBusy) return tr('正在添加上一个链接，请稍等', 'Still adding the last link. Wait a moment.');
    if (!_live) {
      final why = tr('内核没有启动，暂时不能添加', 'The core isn\'t running, so this can\'t be added yet');
      _toast(why, ms: 5000);
      return why;
    }
    addBusy = true;
    _toast(tr('正在添加', 'Adding'), ms: 0);
    try {
      await Core.instance.call('addProvider', {'input': text});
      if (!_disposed) providerField.clear();
      if (waitingProvider && !_disposed) unawaited(_syncView());
      _toast(tr('已添加', 'Added'));
      return null;
    } catch (e) {
      // The link stays in the field so it can be read and retried.
      final why = Core.message(e);
      _toast(why, ms: 6000);
      return why;
    } finally {
      addBusy = false;
    }
  }

  /// Adds a link another device sent (the receive sheet), as a pasted one is
  /// added: into the add bar, or on the setup's first step into its field.
  /// Null when it was added, otherwise why not.
  Future<String?> receiveLink(String link) async {
    if (setup == 1) {
      set(() {
        setupField.text = link;
        setupLink = link;
      });
      await submitSetupLink();
      return setup == 1 ? setupError ?? tr('正在添加上一个链接，请稍等', 'Still adding the last link. Wait a moment.') : null;
    }
    providerField.text = link;
    return addLink(link);
  }

  void updateProvider(ProviderInfo p) async {
    if (!_live) return;
    // The core downloads in the background: its row says when it landed,
    // and why it didn't.
    _toast(tr('正在后台更新，完成后这一行会刷新', 'Updating in the background; the row refreshes itself'), ms: 2500);
    await _send('updateProvider', {'id': p.id});
  }

  void updateAllProviders() async {
    // The core downloads in the background: rows land one by one, and a
    // failure is on its Provider's row.
    _toast(tr('正在后台更新全部订阅，列表会自动刷新', 'Updating every subscription in the background; the list refreshes itself'), ms: 3000);
    await _send('updateAll', const {});
  }

  void deleteProvider(ProviderInfo p) async {
    if (!_live) return;
    set(() => openProvider = null);
    if (!await _send('deleteProvider', {'id': p.id})) return;
    // 删掉一份订阅会连带它的节点与它自己的路由：主页那份 view 必须重取，
    // 否则列表里还留着已经删掉的 Provider / 节点。
    await _syncView();
  }

  /// Removes node from its Provider. It stays out through the Provider's
  /// updates and comes back from the Provider's list of removed nodes, so
  /// this doesn't ask first.
  void hideNode(Node n) async {
    if (!_live) return;
    final picked = await ask('hideNode', {'node': _coreNames[n.name] ?? n.name});
    if (picked is! List) return;
    // 节点从列表里消失，而主页那份 view 还带着它：自己重取一次。
    await _syncView();
    var msg = tr('已移除 {0}，订阅更新后也不会回来', 'Removed {0}; it stays removed when the subscription updates', [n.name]);
    if (picked.isNotEmpty) {
      msg += tr('。手动选了它的路由组：{0}', '. Route groups that picked it by hand: {0}', [picked.join(tr('、', ', '))]);
    }
    _toast(msg, ms: picked.isEmpty ? 2600 : 5000);
  }

  /// Brings back the node p's content calls name.
  void restoreNode(ProviderInfo p, String name) async {
    if (!_live) return;
    if (!await _send('restoreNode', {'id': p.id, 'name': name})) return;
    await _syncView();
  }

  void setProviderEnabled(ProviderInfo p, bool on) async {
    if (!await _send('setProviderEnabled', {'id': p.id, 'on': on})) return;
    // 停用的订阅，它的节点也不再参与分流：nodes/providers 两份都在 view 里。
    await _syncView();
  }

  void setProviderAuto(ProviderInfo p, int hours) async {
    if (!await _send('setAutoUpdate', {'id': p.id, 'hours': hours})) return;
    // 自动更新的「下次更新时间」也来自 view（updatedText 读它）。
    await _syncView();
  }

  /// Routes by p's own groups and rules, or by bowel's again for null.
  Future<bool> useRouting(ProviderInfo? p) async {
    final ok = await _send('useRouting', {'id': p?.id ?? ''});
    if (ok) {
      await refreshRouting();
      // 换了一套路由，主页的 routes/imported 也跟着变，两份都要重取。
      await _syncView();
      _toast(p == null ? tr('已改回 Bowel 路由', "Back on Bowel's routing") : tr('正在按它的路由分流', 'Routing by this config'));
    }
    return ok;
  }

  /// Points a group of the config in use, one the user chooses in, at member.
  Future<bool> selectMember(String group, String member) async {
    final ok = await _send('selectMember', {'name': group, 'node': member});
    if (ok) {
      await refreshRouting();
      await _syncView();
    }
    return ok;
  }

  /// Makes a composite node of chain, or with id changes that one; link is
  /// its landing when chain takes none from a provider ('' keeps the link a
  /// changed one has). Null when it's done, otherwise why not.
  Future<String?> saveComposite(Map<String, String> chain, String link, {String? id}) async {
    if (!_live) return tr('内核没有启动，暂时不能添加', 'The core isn\'t running, so this can\'t be added yet');
    try {
      if (id == null) {
        await Core.instance.call('addComposite', {'chain': chain, 'input': link});
        _toast(tr('已添加', 'Added'));
      } else {
        await Core.instance.call('editComposite', {'id': id, 'chain': chain, 'input': link});
        _toast(tr('已保存', 'Saved'));
      }
      return null;
    } catch (e) {
      return Core.message(e);
    }
  }

  Future<bool> renameProvider(ProviderInfo p, String name) async {
    final ok = await _send('renameProvider', {'id': p.id, 'name': name});
    // 节点名是按「名字 · Provider」拼的：改名之后旧名字在 view 里就成了孤儿。
    if (ok) await _syncView();
    return ok;
  }

  /// Gives p the place of the provider at `to`, the ones between shifting by
  /// one, as on the desktop: their order is that of the nodes everywhere. The
  /// list changes at once, and comes back as it was if the core refuses.
  Future<void> moveProvider(ProviderInfo p, int to) async {
    final from = providers.indexWhere((q) => identical(q, p) || q.id.isNotEmpty && q.id == p.id);
    if (from < 0 || to < 0 || to >= providers.length || from == to) return;
    final target = providers[to].id;
    final open = openProvider != null && openProvider! < providers.length ? openProvider : null;
    final old = providers;
    set(() {
      providers = [...old]..removeAt(from);
      providers.insert(to, old[from]);
      if (open != null) openProvider = providers.indexWhere((q) => identical(q, old[open]));
    });
    if (!_live) return;
    if (!await _send('moveProvider', {'id': p.id, 'to': target})) {
      final view = await ask('view');
      if (view is Map) set(() => _applyView(view));
    } else {
      // 顺序变了，节点在各处的先后也变了：拿宿主的版本对齐一次，
      // 别让本地这次乐观重排成为界面的唯一依据。
      await _syncView();
    }
  }

  /// Adds the YAML file the user picks.
  Future<void> addFile() async {
    final path = await _pick(Shell.instance.pickFile);
    if (path == null) return;
    if (setup == 1) {
      set(() => setupBusy = true);
      final ok = await _send('addFile', {'path': path});
      set(() {
        setupBusy = false;
        if (ok) setup = 2;
      });
      return;
    }
    _toast(tr('正在添加', 'Adding'), ms: 0);
    if (await _send('addFile', {'path': path})) {
      _toast(tr('已添加', 'Added'));
      if (waitingProvider && !_disposed) unawaited(_syncView());
    }
  }

  /// Adds what the QR code in a picture says.
  Future<void> addFromImage() async {
    final path = await _pick(Shell.instance.pickImage, image: true);
    if (path == null) return;
    final out = await ask('decodeQR', {'path': path});
    if (out is! Map) return;
    if (out['error'] != null) {
      _toast(out['error'] as String, ms: 4000);
      return;
    }
    await addProvider(out['text'] as String);
  }

  Future<void> addFromClipboard() async {
    final text = (await Shell.instance.readClipboard()).trim();
    if (_disposed) return;
    if (text.isEmpty) {
      _toast(tr('剪贴板是空的', 'The clipboard is empty'));
      return;
    }
    providerField.text = text;
    await addProvider(text);
  }

  /// A file, or with [image] a picture, the user picks; null, said, when
  /// none came back. A device with nothing that picks (Android TV answers
  /// with a stub that closes at once) says so and stops offering it.
  Future<String?> _pick(Future<String?> Function() pick, {bool image = false}) async {
    try {
      final path = await pick();
      if (path == null) _toast(image ? tr('没有选择图片', 'No picture was chosen') : tr('没有选择文件', 'No file was chosen'));
      return path;
    } on MissingPluginException {
      _toast(tr('这台设备暂时不能选择文件', 'This device can\'t choose files yet'));
      return null;
    } on PlatformException catch (e) {
      if (e.code != 'nopicker') {
        _toast(Core.message(e), ms: 4000);
        return null;
      }
      set(() => image ? Shell.instance.images = false : Shell.instance.files = false);
      _toast(image ? tr('这台设备没有可以选择图片的应用', 'No app on this device can choose pictures') : tr('这台设备没有可以选择文件的应用', 'No app on this device can choose files'), ms: 4000);
      return null;
    } catch (e) {
      _toast(Core.message(e), ms: 4000);
      return null;
    }
  }

  /// Reads a QR code and adds it the same way a pasted link is added.
  Future<void> scanLink() async {
    final String? code;
    try {
      code = await Shell.instance.scanQR();
    } on MissingPluginException {
      if (setup == 1) {
        set(() => setupError = tr('这台设备暂时不能扫码，请粘贴链接', 'This device can\'t scan yet. Paste the link instead.'));
      } else {
        _toast(tr('这台设备暂时不能扫码', 'This device can\'t scan yet'));
      }
      return;
    }
    if (code == null || _disposed) return;
    if (setup == 1) {
      setupField.text = code;
      setupLink = code;
      await submitSetupLink();
    } else {
      providerField.text = code;
      await addProvider(code);
    }
  }

  Future<void> submitSetupLink() async {
    if (setupBusy) return;
    final text = setupLink.trim();
    if (text.isEmpty || !_live) {
      set(() {
        setupError = null;
        setup = 2;
      });
      return;
    }
    set(() {
      setupBusy = true;
      setupError = null;
    });
    try {
      await Core.instance.call('addProvider', {'input': text});
      set(() {
        setupBusy = false;
        setup = 2;
      });
    } catch (e) {
      set(() {
        setupBusy = false;
        setupError = Core.message(e);
      });
    }
  }

  // ---- Updates ----

  /// This copy's version, where the app looks for a newer one itself: on
  /// Android. '' elsewhere, as the store updates the app on iOS.
  String appVersion = '';

  /// The version as 设置 and 关于 print it. Only Android reports its own.
  String get versionText => appVersion.isEmpty ? '0.1.0' : appVersion;

  /// A newer release, and the link that gets it.
  ({String version, String url})? update;
  bool updateChecking = false;

  /// 去下载 was tapped and the link is being made sure of.
  bool updateOpening = false;

  /// When a check last got an answer.
  DateTime? updateCheckedAt;

  /// The check under way.
  Future<bool>? _updateCheck;

  /// The version whose notice on 代理 was closed. 设置 goes on offering it.
  String updateDismissed = '';

  bool get updateNotice => update != null && update!.version != updateDismissed;

  // As the desktop's updateFirstCheck, updateEvery and updateRetry. The first
  // waits for the core, so that the check can go out through its nodes.
  static const updateFirstCheck = Duration(seconds: 20), updateEvery = Duration(hours: 6), updateRetry = Duration(minutes: 30);

  /// How old an answer may be and still be the one 去下载 opens, and the one
  /// the app keeps showing when it comes back to the front. Releases can
  /// come hours apart, and a link found before the newer one goes on
  /// getting the older file (#371).
  static const updateFresh = Duration(minutes: 5), updateStale = Duration(hours: 1);
  Timer? _updateTimer;

  /// Looks for a newer version for as long as the app is open.
  void scheduleUpdateChecks([Duration wait = updateFirstCheck]) {
    _updateTimer?.cancel();
    if (!_live || _disposed || appVersion.isEmpty || isOhos) return;
    _updateTimer = Timer(wait, () async => scheduleUpdateChecks(await checkUpdate() ? updateEvery : updateRetry));
  }

  /// Asks whether a newer version is out; false if that could not be asked.
  /// Only a check the user asked for says how it went: offline is no news.
  /// A check asked for while one is under way waits for that one's answer.
  Future<bool> checkUpdate({bool manual = false}) => _updateCheck ??= _checkUpdate(manual).whenComplete(() => _updateCheck = null);

  Future<bool> _checkUpdate(bool manual) async {
    if (isOhos) return false; // the release's file is the Android app's
    set(() => updateChecking = true);
    try {
      final out = await Core.instance.call('checkUpdate', {'version': appVersion});
      update = out is Map ? (version: out['version'] as String, url: out['url'] as String) : null;
      updateCheckedAt = DateTime.now();
      if (manual) _toast(update == null ? tr('已是最新版本 {0}', '{0} is the latest version', [appVersion]) : tr('新版本 {0}', 'Version {0}', [update!.version]));
      return true;
    } catch (e) {
      if (manual) _toast(tr('检查更新失败：{0}', 'Could not check for updates: {0}', [Core.message(e)]), ms: 4000);
      return false;
    } finally {
      set(() => updateChecking = false);
    }
  }

  /// Opens the newest version's file in the browser, which downloads it.
  /// What was found some time ago is asked again first, as a newer release
  /// may be out since; when that can't be asked, what was found is opened.
  Future<void> openUpdate() async {
    if (update == null || updateOpening) return;
    final checked = updateCheckedAt;
    if (checked == null || DateTime.now().difference(checked) > updateFresh) {
      set(() => updateOpening = true);
      try {
        if (await checkUpdate() && update == null) {
          _toast(tr('已是最新版本 {0}', '{0} is the latest version', [appVersion]));
          return;
        }
      } finally {
        set(() => updateOpening = false);
      }
    }
    final found = update;
    if (found != null) Shell.instance.openURL(found.url);
  }

  /// Back in front after a while: what was found may be out of date.
  void _updateOnResume() {
    final checked = updateCheckedAt;
    if (checked != null && DateTime.now().difference(checked) > updateStale) scheduleUpdateChecks(Duration.zero);
  }

  void dismissUpdate() {
    final found = update;
    if (found == null) return;
    Shell.instance.setPref('updateDismissed', found.version);
    set(() => updateDismissed = found.version);
  }

  @override
  void dispose() {
    _disposed = true;
    _vpnRequest++;
    _logsEpoch++;
    _updateTimer?.cancel();
    _exitTimer?.cancel();
    _closedSweep?.cancel();
    for (final timer in _delayed) { timer.cancel(); }
    _delayed.clear();
    _lifecycle?.dispose();
    if (identical(Core.instance.onEmit, _coreEvents)) Core.instance.onEmit = null;
    _coreEvents = null;
    setupField.dispose();
    providerField.dispose();
    super.dispose();
  }

  // ---- What is on screen ----

  /// The rows on screen and how many show each: a node's delay on a route,
  /// or with no node the route's other sites. The core keeps these tested
  /// while the app is in front.
  final _shown = <(String, String), int>{};
  bool _front = true, _telling = false;
  String _told = '';
  AppLifecycleListener? _lifecycle;

  void show((String, String) row) {
    _shown[row] = (_shown[row] ?? 0) + 1;
    _tellShown();
  }

  void unshow((String, String) row) {
    final left = (_shown[row] ?? 1) - 1;
    left > 0 ? _shown[row] = left : _shown.remove(row);
    _tellShown();
  }

  /// The route whose other sites are on screen; '' when none are.
  String get _shownSites => !_front ? '' : _shown.keys.where((r) => r.$1.isEmpty).map((r) => r.$2).firstOrNull ?? '';

  /// Tells the core what is on screen, once for all a frame brought and
  /// took away, and only when that differs from what it was last told.
  void _tellShown() {
    if (!_live || _telling || _disposed) return;
    _telling = true;
    scheduleMicrotask(() {
      _telling = false;
      if (_disposed) return;
      final args = {
        'nodes': [
          if (_front)
            for (final (node, route) in _shown.keys)
              if (node.isNotEmpty) {'node': _coreNames[node] ?? node, 'route': route},
        ],
        'sites': _shownSites,
        // Off screen nothing is drawn: the core can slow its polling down.
        'front': _front,
      };
      if ('$args' == _told) return;
      _told = '$args';
      Core.instance.call('viewing', args).then((_) {}, onError: (_) {
        _told = ''; // not told, then: the next change says it all again
      });
    });
  }

  // ---- What the core pushes ----

  /// Connects to the native host and starts from its current state.
  Future<void> attachCore() async {
    final core = Core.instance;
    _coreEvents = (name, value) {
      if (_disposed) return;
      switch (name) {
        case 'view':
          _applyView(value as Map);
          // a route's other sites come with its page's data, which is asked for
          if (_shownSites.isNotEmpty) refreshRouting();
        case 'routing':
          if (testing && !_disposed) set(() => testing = false);
          refreshRouting();
        case 'tick':
          _applyTick(value as Map);
        case 'conns':
          _applyConns(value as List);
        case 'link':
          if (_live) takeLink();
      }
    };
    core.onEmit = _coreEvents;
    await core.start();
    if (!core.live || _disposed) return;
    _tellShown();
    _lifecycle?.dispose();
    _lifecycle = AppLifecycleListener(onStateChange: (state) {
      _front = state == AppLifecycleState.resumed;
      _tellShown();
      if (_front) {
        _sweepClosedConns();
        _refreshLogs();
        _updateOnResume();
        takeLink();
      } else {
        _closedSweep?.cancel();
        _closedSweep = null;
      }
    });
    _clearSamples();
    await core.call('conns', {'on': true});
    if (_disposed) return;
    final view = await core.call('view');
    if (_disposed) return;
    if (view is Map) {
      language = view['language'] as String? ?? 'zh';
      _syncTabTitles();
      _applyView(view);
    }
    scheduleUpdateChecks();
    takeLink();
  }

  void _clearSamples() {
    nodes = const [];
    conns = const [];
    _logsEpoch++;
    _logsExpireAt = _logsExpireCheckAt = 0;
    _activityLogs.clear();
    logs = const [];
    providers = const [];
    _providerReady = false;
    topApps = const [];
    trafficStack = const [];
    stats = const Stats();
    userRules = 0;
    coreText = '';
    share = {for (final r in routes) r.id: 0.0};
    trafficRoutes = [for (final r in routes) r.id];
    on = false;
    openProvider = null;
    pending = null;
  }

  void _applyView(Map v) {
    _viewRevision++;
    final vpn = v['vpn'] as String;
    final wasOn = on;
    final nowOn = vpn == 'on' || _activeHealthStates.contains(vpn);
    final recovering = vpn == 'connecting' && (v['vpnError'] as String? ?? '').startsWith('vpn_recovering:');

    mode = v['mode'] as String? ?? mode;
    final raised = v['issue'] as Map?;
    alert = raised == null ? null : Alert(raised['level'] as String? ?? 'warn', raised['text'] as String? ?? '', raised['detail'] as String?, raised['action'] as String?, raised['label'] as String?);
    userRules = v['userRules'] as int? ?? 0;
    appRules = v['appRules'] as bool? ?? false;
    lan = v['lan'] as int? ?? 0;
    imported = v['imported'] as Map?;
    final at = v['you'] as Map?;
    you = at == null ? null : Place((at['lat'] as num).toDouble(), (at['lon'] as num).toDouble(), at['city'] as String? ?? '');
    coreText = v['core'] as String? ?? '';
    _applyNodes(v['nodes'] as List? ?? const []);
    _applyProviders(v['providers'] as List? ?? const []);
    _applyRoutes(v['routes'] as List? ?? const [], nowOn);
    final count = v['ruleCount'] as int? ?? 0;
    modes = [
      ('rule', tr('规则', 'Rules'), tr('按规则把流量分到不同路由。日常就用这个。', 'Splits traffic across routes by rules. The everyday choice.'), tr('{0} 条规则 · {1} 条路由', '{0} rules · {1} routes', [count, routes.length])),
      ('global', tr('全局', 'Global'), tr('所有流量都走节点，规则暂停。', 'All traffic goes through a node. Rules pause.'), tr('所有流量走节点', 'All traffic through a node')),
      ('direct', tr('直连', 'Direct'), tr('所有流量直接连接，不经过任何节点。', 'All traffic connects directly, through no node.'), tr('不经过任何节点', 'Through no node')),
    ];

    void status() {
      _vpn = vpn;
      on = nowOn;
      _trackExit(v['exit'] as Map?);
      // The VPN just came up: let the built-in Tailscale bring itself up too
      // (the bridge checks that it is on and AutoLogin is set), so 登录 is not
      // needed on the Tailscale page each time.
      if (nowOn && !wasOn) _send('tailnetKick', {});
      issue = vpn == 'error';
      issueText = issue ? Core.message(v['vpnError'] as String? ?? '') : null;
      if (nowOn || vpn == 'connecting' || vpn == 'disconnecting') {
        // 系统已经接管或正在处理别的开关，不再补发等待中的连接。
        _waitingProvider = false;
      }
      if (nowOn && _want && pending == 'take') {
        // 接管确认可早于 setVPN 返回。健康状态立即可见，旧回执不能再覆盖它。
        _vpnRequest++;
        _vpnInFlight = 0;
      }
      if (recovering) {
        _transitionAt = 0;
        if (_vpnInFlight == 0) _want = true;
        pending = 'take';
      } else if (vpn == 'connecting' || vpn == 'disconnecting') {
        // 过渡态只在刚开始时把 pending 打回 'take'：收尾抛错等情况下宿主
        // 会一直推 disconnecting，若每次都重置，兜底解锁永远失效，界面就
        // 停在「正在断开」。超过阈值仍未收敛，就按宿主的真实连接状态收口。
        final nowMs = DateTime.now().millisecondsSinceEpoch;
        if (_transitionAt == 0) _transitionAt = nowMs;
        if (nowMs - _transitionAt > _transitionTimeoutMs && _vpnInFlight == 0) {
          if (pending == 'take') {
            pending = null;
            _want = nowOn;
            _toast(tr('开关状态没有收敛，已按当前连接状态显示',
                'The switch state did not settle; showing the actual connection state.'));
          }
          _transitionAt = 0;
        } else {
          pending = 'take';
        }
      } else {
        _transitionAt = 0;
        // 状态推送没有请求代次；当前调用未返回前不能覆盖新的开关意图。
        if (_vpnInFlight == 0) {
          if (pending == 'take') pending = null;
          _want = waitingProvider || nowOn;
        }
      }
      // the opened hero stays: its big button is how you turn it back on
      if (wasOn && !nowOn && x != 'hero') {
        x = null;
        sub = null;
      }
    }

    if (wasOn != nowOn) {
      _morph(status);
    } else {
      status();
      notifyListeners();
    }
    _resumeConnection();
    _refreshLogs();
  }

  /// A page name for a node whose own is taken. A pasted link's node already
  /// goes by its Provider's name, so naming the Provider again says nothing.
  String _distinctName(String name, String provider) {
    final out = name == provider ? name : '$name · $provider';
    if (!_coreNames.containsKey(out)) return out;
    var i = 2;
    while (_coreNames.containsKey('$out $i')) {
      i++;
    }
    return '$out $i';
  }

  void _applyNodes(List list) {
    _coreNames.clear();
    final names = <String, String>{}; // the core's name → the page's
    final out = <Node>[];
    for (final raw in list) {
      final n = raw as Map;
      final core = n['name'] as String;
      final providerName = n['providerName'] as String? ?? '';
      var name = n['display'] as String? ?? core;
      if (_coreNames.containsKey(name)) name = _distinctName(name, providerName);
      _coreNames[name] = core;
      names[core] = name;
      out.add(_nodeOf(n, name));
    }
    nodes = out;
    _nodeNames = names;
  }

  Node _nodeOf(Map n, String name) {
    final where = n['where'] as Map? ?? const {};
    final bars = (n['h'] as List? ?? const []).cast<int>();
    return Node(
      name,
      (where['country'] as String? ?? '').toLowerCase(),
      where['city'] as String? ?? '',
      n['source'] as String? ?? '未知',
      n['type'] as String? ?? '',
      n['providerName'] as String? ?? '',
      n['tested'] == true ? n['delay'] as int? ?? 0 : -1,
      [...List.filled(10 - bars.length.clamp(0, 10), 2), ...bars],
      providerId: n['provider'] as String? ?? '',
      routes: (n['routes'] as Map?)?.cast<String, int>(),
      refused: {...(n['refused'] as List? ?? const []).cast<String>()},
      lat: _placed(where) ? (where['lat'] as num?)?.toDouble() : null,
      lon: _placed(where) ? (where['lon'] as num?)?.toDouble() : null,
      ip: n['ip'] as String? ?? '',
      asn: n['asn'] as int? ?? 0,
      org: n['org'] as String? ?? '',
    );
  }

  Map<String, String> _nodeNames = const {};

  /// A node's name in these pages, from its name in the core.
  String shownNode(String core) => _nodeNames[core] ?? core;

  void _applyProviders(List list) {
    final open = openProvider;
    final openId = open != null && open < providers.length ? providers[open].id : null;
    final tones = <String, List<int>>{};
    for (final node in nodes) {
      (tones[node.providerId] ??= []).add(latTone(node.delay));
    }
    providers = [
      for (final raw in list) _providerOf(raw as Map, tones[raw['id']] ?? const []),
    ];
    // 只相信本次核心快照。订阅更新失败也可能仍有缓存节点，不能按 warn 一概禁用。
    // 启用中的完整配置可把远程节点交给内核启动后下载。
    _providerReady = providers.any((p) {
      if (p.id.trim().isEmpty || !p.enabled) return false;
      final routing = p.routing;
      if (routing != null && routing.inUse && routing.remote > 0 && routing.problem == null) return true;
      return p.nodes > 0 && (p.chain == null || p.tones.isNotEmpty);
    });
    // The open one stays open where it went: providers move.
    final at = openId == null || openId.isEmpty ? -1 : providers.indexWhere((p) => p.id == openId);
    if (at >= 0) {
      openProvider = at;
    } else if (open != null && open >= providers.length) {
      openProvider = null;
    }
  }

  ProviderInfo _providerOf(Map p, List<int> tones) {
    final name = p['name'] as String;
    final kind = switch (p['kind']) { 'subscription' => tr('订阅', 'Subscription'), 'link' => tr('节点链接', 'Node link'), 'composite' => tr('复合节点', 'Composite node'), _ => tr('文件', 'File') };
    final count = p['nodes'] as int? ?? 0;
    final used = p['used'] as int? ?? 0, total = p['total'] as int? ?? 0, expire = p['expire'] as int? ?? 0;
    final enabled = p['enabled'] as bool? ?? true;
    final warnKind = switch (p['warnKind']) {
      'expired' => tr('已过期', 'Expired'),
      'spent' => tr('流量用完了', 'Out of data'),
      'quota' => tr('流量快用完了', 'Almost out of data'),
      'expire' => tr('快到期了', 'Expires soon'),
      _ => null,
    };
    return ProviderInfo(
      id: p['id'] as String,
      name: name,
      kind: kind,
      long: count > 20 && enabled,
      nodes: count,
      used: total > 0 ? (used * 100 / total).round().clamp(0, 100) : null,
      usage: total > 0 ? tr('已用 {0} / {1}', '{0} of {1} used', [sizeText(used), sizeText(total)]) : null,
      expires: expire > 0 ? tr('{0} 到期', 'Expires {0}', [DateTime.fromMillisecondsSinceEpoch(expire * 1000).toString().substring(0, 10)]) : null,
      updated: updatedText(p['updated'] as int? ?? 0),
      tones: tones,
      warn: (p['error'] as String?) ?? warnKind,
      enabled: enabled,
      autoUpdate: p['autoUpdate'] as int? ?? 0,
      source: p['source'] as String? ?? '',
      usedBy: (p['usedBy'] as List? ?? const []).cast<String>(),
      hidden: (p['hidden'] as List? ?? const []).cast<String>(),
      subscription: p['kind'] == 'subscription',
      shareable: p['kind'] == 'subscription' || p['kind'] == 'link',
      routing: p['routing'] is Map ? ProviderRouting.from(p['routing'] as Map) : null,
      chain: p['chain'] is Map ? ProviderChain.from(p['chain'] as Map) : null,
    );
  }

  /// How long ago something was fetched: 2 小时前更新.
  String updatedText(int ms) {
    if (ms <= 0) return '';
    final ago = DateTime.now().difference(DateTime.fromMillisecondsSinceEpoch(ms));
    if (ago.inMinutes < 1) return tr('刚刚更新', 'Updated just now');
    if (ago.inHours < 1) return tr('{0} 分钟前更新', 'Updated {0} min ago', [ago.inMinutes]);
    if (ago.inDays < 1) return tr('{0} 小时前更新', 'Updated {0} h ago', [ago.inHours]);
    return ago.inDays == 1 ? tr('昨天更新', 'Updated yesterday') : tr('{0} 天前更新', 'Updated {0} days ago', [ago.inDays]);
  }

  void _applyRoutes(List list, bool nowOn) {
    // 空快照不能继续把样例或上一轮的出口当作本次选择。
    if (list.isEmpty) list = const [{'id': 'default', 'auto': true}];
    final rules = <String, String>{};
    final next = <RouteCfg>[];
    RouteCfg? blocked;
    for (final raw in list) {
      final v = raw as Map;
      final id = v['id'] as String;
      final detail = v['detail'] as String? ?? '';
      final count = v['rules'] as int? ?? 0;
      final ruleWord = tr('{0} 条规则', count == 1 ? '{0} rule' : '{0} rules', [count]);
      rules[id] = count > 0 ? (detail.isEmpty ? ruleWord : '$ruleWord · $detail') : detail;
      final known = routes.where((r) => r.id == id);
      final isDirect = v['direct'] as bool? ?? false;
      final r = known.isNotEmpty ? known.first : RouteCfg(id, v['name'] as String? ?? id, isDirect ? null : tr('未连接', 'Not connected'), auto: true);
      r.name = v['name'] as String? ?? r.name;
      final policy = v['policy'] as String? ?? '';
      r.policy = policy.isEmpty ? 'auto' : policy;
      r.broken = v['broken'] as String?;
      r.locked = v['locked'] == true;
      if (v['reject'] == true) {
        blocked = r;
        continue;
      }
      next.add(r);
      r.direct = isDirect;
      r.terminal = v['terminal'] as String? ?? '';
      r.auto = v['auto'] as bool? ?? r.auto;
      final core = v['node'] as String? ?? '';
      r.hasNode = core.trim().isNotEmpty && !r.direct && r.terminal.isEmpty;
      if (r.direct) continue;
      if (r.terminal.isNotEmpty) {
        r.node = r.terminal == 'DIRECT' ? tr('直接连接', 'Direct') : tr('已拦截', 'Blocked');
      } else if (r.hasNode) {
        r.node = _nodeNames[core] ?? core;
      } else if (r.locked && r.broken != null) {
        r.node = nowOn ? tr('没有可用节点，正在拦下', 'No usable node, refusing') : tr('未连接', 'Not connected');
      } else if (!_seenView || r.node == null || id == 'default') {
        r.node = tr('未连接', 'Not connected');
      }
    }
    final same = next.length == routes.length && next.indexed.every((e) => routes[e.$1].id == e.$2.id);
    routes = next;
    reject = blocked;
    if (!same) {
      trafficStack = const [];
      trafficRoutes = [for (final r in routes) r.id];
      if (sub != null && !routes.any((r) => r.id == sub)) sub = null;
    }
    share = {for (final r in routes) r.id: share[r.id] ?? 0};
    rulesOf = {for (final r in routes) r.id: rules[r.id] ?? ''};
    _seenView = true;
  }

  void _applyTick(Map t) {
    if (!_front) return;
    final now = DateTime.now().millisecondsSinceEpoch;
    if (_front && _logsExpireAt > 0 && now >= _logsExpireAt && now >= _logsExpireCheckAt && !paused && !_refreshingLogs) {
      _logsExpireCheckAt = now + 5000;
      _refreshLogs();
    }
    final byRoute = (t['byRoute'] as Map? ?? const {}).cast<String, Object?>();
    final rates = [for (final r in routes) (byRoute[r.id] as int?) ?? 0];
    final total = rates.fold(0, (a, b) => a + b);
    if (total > 0) {
      share = {for (final (i, r) in routes.indexed) r.id: rates[i] / total};
    }
    trafficStack = [
      ...trafficStack.skip(trafficStack.length >= 46 ? 1 : 0),
      [for (final b in rates) b.toDouble()],
    ];
    final ranges = t['ranges'] as Map?;
    if (ranges != null) {
      weekBytes = (ranges['week'] as Map).cast<String, int>();
      monthBytes = (ranges['month'] as Map).cast<String, int>();
    }
    final today = t['today'] as Map?;
    if (today != null) todayShare = {for (final e in today.entries) e.key as String: (e.value as num).toDouble()};
    stats = Stats(
      down: t['down'] as int? ?? 0,
      up: t['up'] as int? ?? 0,
      today: (t['todayDown'] as int? ?? 0) + (t['todayUp'] as int? ?? 0),
      month: t['monthDown'] as int? ?? 0,
      active: t['active'] as int? ?? 0,
    );
    notifyListeners();
  }

  void _applyConns(List list) {
    if (!_front || openConn != null || paused) return; // an open row doesn't move under the finger
    final cutoff = DateTime.now().millisecondsSinceEpoch - _closedRetentionMs;
    final next = <Conn>[];
    for (final raw in list) {
      final c = _connOf(raw as Map);
      // 活跃连接永远保留；已结束的连接只留最近两分钟，避免“已关闭”越积越多。
      if (c.status == 'active' || c.endedAt <= 0 || c.endedAt >= cutoff) {
        next.add(c);
      }
    }
    conns = next;
    final byRate = conns.where((c) => c.status == 'active').toList();
    final rates = {for (final raw in list) (raw as Map)['id'] as String: (raw['downRate'] as int? ?? 0) + (raw['upRate'] as int? ?? 0)};
    byRate.sort((a, b) => rates[b.id]!.compareTo(rates[a.id]!));
    // 同一个 host 的多条连接只占一行：以前一个 IP 会重复出现两三次。
    final seen = <String>{};
    final rows = <(String, String, String, String)>[];
    for (final c in byRate) {
      if (!seen.add(c.host)) continue;
      rows.add((_site(c.host), c.host, c.route, c.rate));
      if (rows.length >= 5) break;
    }
    topApps = rows;
    _scheduleClosedSweep();
  }

  /// 只在下一条“已关闭”到期时醒一次；没有已关闭记录就完全不设定时器。
  void _scheduleClosedSweep() {
    _closedSweep?.cancel();
    _closedSweep = null;
    if (conns.isEmpty || paused || !_front || _disposed) return;
    int? next;
    for (final c in conns) {
      if (c.status == 'active' || c.endedAt <= 0) continue;
      final at = c.endedAt + _closedRetentionMs;
      if (next == null || at < next) next = at;
    }
    if (next == null) return;
    if (openConn != null) {
      _closedSweep = Timer(const Duration(seconds: 10), () {
        _closedSweep = null;
        _sweepClosedConns();
      });
      return;
    }
    final wait = next - DateTime.now().millisecondsSinceEpoch;
    _closedSweep = Timer(Duration(milliseconds: wait > 0 ? wait + 200 : 200), () {
      _closedSweep = null;
      _sweepClosedConns();
    });
  }

  void _sweepClosedConns() {
    _closedSweep = null;
    if (conns.isEmpty || paused || !_front || _disposed) return;
    if (openConn != null) {
      _scheduleClosedSweep();
      return;
    }
    final cutoff = DateTime.now().millisecondsSinceEpoch - _closedRetentionMs;
    final kept = [
      for (final c in conns)
        if (c.status == 'active' || c.endedAt <= 0 || c.endedAt >= cutoff) c,
    ];
    if (kept.length != conns.length) {
      set(() => conns = kept);
    }
    _scheduleClosedSweep();
  }

  String _site(String host) {
    // IP 不是域名：截两段只会得到「171.5」这种看不懂的碎片，原样给出。
    if (RegExp(r'^\d{1,3}(\.\d{1,3}){3}$').hasMatch(host)) return host;
    final parts = host.split('.');
    return parts.length > 1 ? parts.sublist(parts.length - 2).join('.') : host;
  }

  Conn _connOf(Map c) {
    final routeId = c['route'] as String? ?? '';
    final known = ruleTargets.where((r) => r.id == routeId);
    final status = c['status'] as String? ?? 'closed';
    final down = c['downRate'] as int? ?? 0, up = c['upRate'] as int? ?? 0;
    final start = c['start'] as int? ?? 0, end = c['end'] as int? ?? 0;
    final host = c['host'] as String? ?? '';
    final span = Duration(milliseconds: (end > 0 ? end : DateTime.now().millisecondsSinceEpoch) - start);
    final node = c['node'] as String? ?? '';
    return Conn(
      id: c['id'] as String? ?? '',
      host: host,
      app: _site(host),
      route: known.isEmpty ? 'direct' : routeId,
      routeName: known.isEmpty ? tr('直连', 'Direct') : known.first.name,
      node: node == 'DIRECT' ? '' : node,
      rate: switch (status) { 'failed' => tr('失败', 'Failed'), 'closed' => tr('已关闭', 'Closed'), 'blocked' => tr('已拦截', 'Blocked'), _ => '${sizeText(down + up)}/s' },
      dur: status == 'failed' || status == 'blocked' ? '' : '${span.inMinutes}:${(span.inSeconds % 60).toString().padLeft(2, '0')}',
      status: status,
      rule: c['rule'] as String? ?? '',
      ruleType: c['ruleType'] as String? ?? '',
      payload: c['payload'] as String? ?? '',
      ip: c['ip'] as String? ?? '',
      net: c['net'] as String? ?? '',
      port: c['port'] as int? ?? 0,
      total: status == 'blocked' ? '—' : '↓ ${sizeText(c['down'] as int? ?? 0)} · ↑ ${sizeText(c['up'] as int? ?? 0)}',
      err: c['err'] as String?,
      speed: down + up,
      bytes: (c['down'] as int? ?? 0) + (c['up'] as int? ?? 0),
      endedAt: end,
    );
  }

  final _activityLogs = ActivityLogs();
  bool _refreshingLogs = false, _logsAgain = false;
  int _logsEpoch = 0, _logsExpireAt = 0, _logsExpireCheckAt = 0;

  Future<void> _refreshLogs() async {
    if (paused || !_front || _disposed) return;
    if (_refreshingLogs) {
      _logsAgain = true;
      return;
    }
    _refreshingLogs = true;
    try {
      do {
        _logsAgain = false;
        final epoch = _logsEpoch;
        try {
          final delta = await Core.instance.call('logsDelta', _activityLogs.cursor);
          if (epoch != _logsEpoch || paused || !_front || _disposed) continue;
          if (delta is Map) {
            final changed = _activityLogs.merge(delta);
            _logsExpireAt = delta['expiresAt'] as int? ?? 0;
            _logsExpireCheckAt = 0;
            if (changed) {
              logs = _activityLogs.rows;
              notifyListeners();
            }
          }
        } catch (_) {
          // A failed read leaves both the visible rows and cursor intact.
        }
      } while (_logsAgain && !paused && _front && !_disposed);
    } finally {
      _refreshingLogs = false;
    }
  }

  /// A skin brings its own theme color, as it does on the desktop.
  void setSkin(String id) {
    Shell.instance.setPref('skin', id);
    Shell.instance.setPref('accent', '');
    set(() {
      skin = id;
      accent = '';
    });
  }

  void setAppearance(String v) {
    Shell.instance.setPref('appearance', v);
    set(() => appearance = v);
  }

  void setAccent(String v) {
    Shell.instance.setPref('accent', v);
    set(() => accent = v);
  }

  void setSkinStill(bool v) {
    Shell.instance.setPref('skinStill', v ? '1' : '0');
    set(() => skinStill = v);
  }

  void setTwisted(bool v) {
    Shell.instance.setPref('borders', v ? 'twisted' : 'straight');
    set(() => twisted = v);
  }

  /// Whether to draw in dark, given what the system is set to.
  bool wantsDark(Brightness system) => appearance == 'system' ? system == Brightness.dark : appearance == 'dark';

  void finishSetup({required bool take}) {
    Shell.instance.setPref('setupDone', '1');
    if (_live) {
      set(() => setup = 0);
      if (take) _setVPN(true);
      return;
    }
    set(() {
      setup = 0;
      on = take;
    });
  }
}
