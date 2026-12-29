import 'package:flutter/widgets.dart';

import '../app/core.dart';
import '../app/diagnostics.dart';
import '../app/i18n.dart';
import '../app/sample.dart' as data;
import '../app/shell.dart';
import '../app/state.dart';
import '../app/time.dart';
import '../ui/atoms.dart';
import '../ui/skin.dart';
import 'frame.dart';
import 'routing.dart' show routeOf;
import 'rows.dart';
import 'sheet.dart';

/// Readable diagnostics in the same settings stack and theme as the other pages.
class DiagPage extends StatefulWidget {
  const DiagPage({super.key, required this.app});

  final AppState app;

  @override
  State<DiagPage> createState() => _DiagPageState();
}

class _DiagPageState extends State<DiagPage> {
  late final AppLifecycleListener _life;
  Map<String, dynamic>? _report;
  DateTime? _updatedAt;
  bool _busy = true;

  @override
  void initState() {
    super.initState();
    _life = AppLifecycleListener(onResume: _resume);
    _load().whenComplete(() {
      if (mounted) setState(() => _busy = false);
    });
  }

  @override
  void dispose() {
    _life.dispose();
    super.dispose();
  }

  Future<void> _resume() async {
    if (_busy || ModalRoute.of(context)?.isCurrent != true) return;
    setState(() => _busy = true);
    try {
      await _load();
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  Future<void> _load() async {
    final snapshot = await _capture(summary: true);
    if (!mounted) return;
    setState(() {
      _report = snapshot.report;
      _updatedAt = DateTime.now();
    });
  }

  void _chooseExport() => pickSheet<bool>(
    widget.app,
    tr('导出诊断报告', 'Export diagnostic report'),
    [
      PickOption(true, tr('脱敏报告（推荐）', 'Redacted report (recommended)'),
        sub: tr('隐藏地址、节点和凭据', 'Hides addresses, node names and credentials')),
      PickOption(false, tr('完整报告', 'Full report'),
        sub: tr('包含完整日志和敏感信息', 'Includes full logs and sensitive information')),
    ],
    (redact) => _export(redact: redact),
  );

  Future<void> _export({required bool redact}) async {
    if (_busy) return;
    setState(() => _busy = true);
    try {
      final snapshot = await _capture();
      if (!mounted) return;
      final at = DateTime.now();
      setState(() {
        _report = snapshot.report;
        _updatedAt = at;
      });
      final text = await prepareDiagnosticText(snapshot.report ?? const {}, snapshot.raw,
        at: at, redact: redact, names: _diagnosticNames(widget.app));
      if (!mounted) return;
      final stamp = beijingFileStamp(at);
      final kind = redact ? 'redacted' : 'full';
      final saved = await Shell.instance.saveTextFile('bowel-diagnostics-$kind-$stamp.txt', text);
      if (!mounted) return;
      if (saved != null && saved.isNotEmpty) widget.app.say(tr('报告已保存', 'Report saved'));
    } catch (_) {
      if (mounted) widget.app.say(tr('导出失败，请重试', 'Export failed. Try again.'));
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  Future<void> _openDetails() async {
    if (_busy) return;
    setState(() => _busy = true);
    Future<void>? clearing;
    try {
      await Navigator.of(context).push(routeOf(_DiagnosticDetails(app: widget.app,
        clear: () => clearing = Core.instance.diagClear())));
      // Returning during a host clear must not allow an overlapping export.
      try { await clearing; } catch (_) {}
      if (mounted) await _load();
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    final look = Skin.of(context);
    final report = _report;
    final exit = diagnosticLastExit(report ?? const {});
    final unavailable = tr('状态未知', 'Unknown');
    return SubPage(
      title: tr('诊断', 'Diagnostics'),
      actions: [
        Expanded(child: Btn(tr('导出诊断报告', 'Export diagnostic report'), kind: BtnKind.outline,
          minH: 44, padH: 8, expand: true, onTap: _busy ? null : _chooseExport,
          child: Flexible(child: FittedBox(fit: BoxFit.scaleDown,
            child: Text(tr('导出诊断报告', 'Export diagnostic report'), style: look.text(13, weight: 600, lh: 19)))))),
      ],
      children: [
        Padding(
          padding: const EdgeInsets.fromLTRB(16, 12, 16, 0),
          child: Text(
            _updatedAt == null
                ? tr('正在读取状态…', 'Loading status…')
                : tr('更新时间：{0}', 'Updated: {0}', [_time(_updatedAt!)]),
            style: look.text(12.5, color: look.mute, lh: 18),
          ),
        ),
        if (!_busy && report == null)
          Padding(
            padding: const EdgeInsets.fromLTRB(16, 12, 16, 0),
            child: Text(tr('无法读取诊断信息', 'Could not load diagnostics'),
              style: look.text(14, color: look.signalT, lh: 21)),
          ),
        section(look, tr('基本状态', 'Status'), [
          _status(look, tr('连接状态', 'Connection status'), report == null ? unavailable : diagnosticConnectionState(report)),
          _status(look, tr('后台运行', 'Background activity'), report == null ? unavailable : diagnosticBackgroundState(report)),
          _status(look, tr('上次退出', 'Previous exit'), report == null ? unavailable : exit.value,
            note: exit.at == null ? null : _time(exit.at!)),
        ]),
        section(look, tr('诊断报告', 'Diagnostic report'), [
          navRow(look, tr('技术详情', 'Technical details'), '', onTap: _busy ? null : _openDetails),
        ]),
        const SizedBox(height: 18),
      ],
    );
  }
}

List<String> _diagnosticNames(AppState app) => [
  for (final route in app.routes) if (route.node != null) route.node!,
  for (final node in data.nodes) ...[node.name, node.provider],
  for (final provider in data.providers) provider.name,
];

Future<({Map<String, dynamic>? report, String raw})> _capture({bool summary = false}) async {
  Map<String, dynamic>? report;
  var raw = '';
  try {
    report = await Core.instance.diagReport(summary: summary);
  } catch (_) {
    // A failed read is unavailable, never a disconnected VPN.
  }
  if (!summary) {
    try {
      raw = await Core.instance.diagLog();
    } catch (_) {}
  }
  return (report: report, raw: raw);
}

Widget _status(Look look, String label, String value, {String? note}) => hairBottom(
  look,
  Padding(
    padding: const EdgeInsets.symmetric(vertical: 12),
    child: SizedBox(width: double.infinity, child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
      Text(label, style: look.text(12.5, color: look.mute, lh: 18)),
      const SizedBox(height: 3),
      Text(value, style: look.text(16, lh: 23)),
      if (note != null) Text(note, style: look.text(12.5, color: look.mute, lh: 18)),
    ])),
  ),
);

String _time(DateTime at) => beijingDisplay(at);

class _DiagnosticDetails extends StatefulWidget {
  const _DiagnosticDetails({required this.app, required this.clear});

  final AppState app;
  final Future<void> Function() clear;

  @override
  State<_DiagnosticDetails> createState() => _DiagnosticDetailsState();
}

class _DiagnosticDetailsState extends State<_DiagnosticDetails> {
  late final AppLifecycleListener _life;
  bool _busy = true;
  DiagnosticPreview _details = (logs: '', faults: '', build: '', truncated: false);

  @override
  void initState() {
    super.initState();
    _life = AppLifecycleListener(onResume: _resume);
    _load().whenComplete(() {
      if (mounted) setState(() => _busy = false);
    });
  }

  @override
  void dispose() {
    _life.dispose();
    super.dispose();
  }

  Future<void> _resume() async {
    if (_busy || ModalRoute.of(context)?.isCurrent != true) return;
    setState(() => _busy = true);
    try {
      await _load();
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  Future<void> _load() async {
    final snapshot = await _capture();
    if (!mounted) return;
    final report = snapshot.report ?? const <String, dynamic>{};
    final details = await prepareDiagnosticPreview(report, snapshot.raw,
      names: _diagnosticNames(widget.app));
    if (mounted) setState(() => _details = details);
  }

  Future<void> _clear() async {
    if (_busy) return;
    setState(() => _busy = true);
    try {
      await widget.clear();
      if (!mounted) return;
      await _load();
      if (!mounted) return;
      widget.app.say(tr('已清除', 'Cleared'));
    } catch (_) {
      if (mounted) widget.app.say(tr('无法清除日志', 'Could not clear the log'));
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    final look = Skin.of(context);
    Widget content(String text) => Padding(
      padding: const EdgeInsets.symmetric(vertical: 12),
      child: Text(text, style: look.text(12, color: look.ink2, lh: 18)),
    );
    return SubPage(
      title: tr('技术详情', 'Technical details'),
      children: [
        section(look, tr('日志', 'Logs'), top: 12, [
          navRow(look, tr('清除诊断日志', 'Clear diagnostic log'), '', onTap: _busy ? null : () {
            confirmSheet(widget.app, tr('清除诊断日志', 'Clear diagnostic log'), tr('清除', 'Clear'), _clear,
              body: tr('仅清除日志，连接状态和系统退出记录会保留。', 'Only logs are cleared. Connection status and system exit records are kept.'));
          }),
          if (_details.truncated)
            Padding(
              padding: const EdgeInsets.only(top: 10),
              child: Text(tr('仅显示最近部分，导出报告包含全部已采集信息。', 'Showing recent entries. Export includes all collected information.'),
                style: look.text(12.5, color: look.mute, lh: 18)),
            ),
          if (_busy)
            content(tr('正在读取状态…', 'Loading status…'))
          else if (_details.logs.isEmpty && _details.faults.isEmpty)
            content(tr('没有记录', 'No record'))
          else if (_details.logs.isNotEmpty)
            content(_details.logs),
        ]),
        if (!_busy && _details.faults.isNotEmpty)
          section(look, tr('系统故障日志', 'System fault logs'), [content(_details.faults)]),
        if (!_busy && _details.build.isNotEmpty)
          section(look, tr('构建信息', 'Build information'), [content(_details.build)]),
        const SizedBox(height: 18),
      ],
    );
  }
}
