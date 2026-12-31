import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:material_ui/material_ui.dart';
import 'package:media_kit_video/media_kit_video.dart';
import 'package:sodium/sodium_sumo.dart';

import 'lab_android.dart';
import 'lab_checks.dart';
import 'lab_env.dart';
import 'lab_log.dart';
import 'lab_long.dart';
import 'lab_memory.dart';
import 'lab_session.dart';
import 'lab_video.dart';

/// All checks of session 1a (plan/STAGE_01.md).
const List<LabCheck> labChecks = [
  LoginCheck(),
  PinEditCheck(),
  BigUploadCheck(),
  PartialReadCheck(),
  VideoCheck(),
  CryptoSpeedCheck(),
  BatchCheck(),
  CopyCheck(),
  LongCheck(),
  ReadFromZeroCheck(),
  OldEditCheck(),
  SpeedCheck(),
  OriginalPhotoCheck(),
  KeepAliveCheck(),
  ContainerMemoryCheck(),
];

/// Command line of the Lab (Windows: process arguments; Android: the
/// `lab_args` intent extra):
/// `--lab` opens the Lab, `--lab-run=<id>[,<id>]` runs checks once ready,
/// `--lab-param=<key>=<value>` passes parameters, `--lab-exit` quits after.
final class LabArgs {
  LabArgs(List<String> args)
    : open = args.any((a) => a.startsWith('--lab')),
      run = [
        for (final a in args)
          if (a.startsWith('--lab-run=')) ...a.substring(10).split(','),
      ],
      exit = args.contains('--lab-exit'),
      params = {
        for (final a in args)
          if (a.startsWith('--lab-param=') && a.substring(12).contains('='))
            a.substring(12).split('=').first: a
                .substring(12)
                .split('=')
                .skip(1)
                .join('='),
      };

  final bool open;
  final List<String> run;
  final bool exit;
  final Map<String, String> params;
}

/// Debug and profile builds only: never reachable in release (main.dart).
class LabScreen extends StatefulWidget {
  const LabScreen({super.key, required this.args});
  final LabArgs args;

  @override
  State<LabScreen> createState() => _LabScreenState();
}

class _LabScreenState extends State<LabScreen> {
  LabContext? _c;
  LabLog? _log;
  Object? _error;
  String? _running;
  BackgroundProbe? _probe;
  final _input = TextEditingController();
  StreamSubscription<String>? _logSub;
  StreamSubscription<AuthStep>? _authSub;

  /// The test account: `--lab-param=account=...`, else the one used last.
  /// The phone Lab is often reopened from the launcher, without the intent
  /// extras; it must not fall back to the first account then.
  Future<String> _account(LabPaths paths) async {
    final last = File('${paths.lab.path}${Platform.pathSeparator}account');
    final given = widget.args.params['account'];
    if (given != null) {
      await last.writeAsString(given);
      return given;
    }
    if (await last.exists()) {
      final saved = (await last.readAsString()).trim();
      if (saved.isNotEmpty) return saved;
    }
    return prodAccount;
  }

  @override
  void initState() {
    super.initState();
    unawaited(_init());
  }

  Future<void> _init() async {
    try {
      if (!LabConfig.hasApiKey) {
        throw StateError(
          'no TG_API_ID/TG_API_HASH: build with tools/lab/run.sh',
        );
      }
      final paths = await LabPaths.resolve();
      final log = LabLog(paths.logFile);
      _log = log;
      _logSub = log.changes.listen((_) => mounted ? setState(() {}) : null);
      final account = await _account(paths);
      log('account: $account');
      final state = await LabState.load(paths, account);
      final sodium = await SodiumSumoInit.init();
      final c = LabContext(
        log: log,
        state: state,
        paths: paths,
        sodium: sodium,
        params: widget.args.params,
      );
      c.video.addListener(() => mounted ? setState(() {}) : null);
      // Checks without Telegram run without TDLib (another Lab process may
      // hold the TDLib database).
      final run = widget.args.run;
      if (run.isNotEmpty && run.every(_isLocal)) {
        setState(() => _c = c);
        for (final id in run) {
          await _run(id);
        }
        await log.flush();
        if (widget.args.exit) exit(0);
        return;
      }
      final session = await LabSession.open(paths, log, account: account);
      c
        ..session = session
        ..online = true;
      setState(() => _c = c);
      _authSub = session.authSteps.listen((_) => setState(() {}));
      await session.waitStep((s) => s == AuthStep.ready);
      if (!mounted) return;
      setState(() {});
      final bg = widget.args.params['bg'];
      if (bg != null && session.whitelisted) {
        _probe = BackgroundProbe(c, closeMode: bg == 'close')..start();
      }
      for (final id in widget.args.run) {
        await _run(id);
      }
      if (widget.args.exit) {
        await c.session.close();
        await log.flush();
        exit(0);
      }
    } on Object catch (e, s) {
      _log?.call('error: $e\n$s');
      if (mounted) setState(() => _error = e);
      if (widget.args.exit) {
        await _log?.flush();
        exit(1);
      }
    }
  }

  Future<void> _run(String id) async {
    final c = _c!;
    final check = labChecks.where((k) => k.id == id).firstOrNull;
    if (check == null) {
      c.log('unknown check $id');
      return;
    }
    setState(() => _running = id);
    c.log('── check ${check.id}: ${check.title}');
    final sw = Stopwatch()..start();
    Map<String, Object?> result;
    try {
      if (!_isLocal(id)) c.session.requireWhitelisted();
      result = await check.run(c);
    } on Object catch (e, s) {
      c.log('check $id failed: $e\n$s');
      result = {'error': '$e', 'passed': false};
    }
    final entry = {
      'check': id,
      'at': DateTime.now().toIso8601String(),
      'platform': Platform.operatingSystem,
      'account': c.hasSession && c.session.testDc
          ? 'test-dc (не зачёт)'
          : 'production',
      'lab_account': c.hasSession ? c.session.account : prodAccount,
      'build': kDebugMode ? 'debug' : (kProfileMode ? 'profile' : 'release'),
      'elapsed_s': sw.elapsed.inSeconds,
      'params': c.params,
      ...result,
    };
    c.log('result $id: ${jsonEncode(entry)}');
    debugPrint('MNEMOS_LAB result ${jsonEncode(entry)}');
    final file = c.paths.resultFile(
      c.hasSession ? c.session.account : prodAccount,
      id,
    );
    await file.parent.create(recursive: true);
    final history = await file.exists()
        ? (jsonDecode(await file.readAsString()) as List<dynamic>)
        : <dynamic>[];
    history.add(entry);
    await file.writeAsString(
      const JsonEncoder.withIndent(' ').convert(history),
    );
    if (mounted) setState(() => _running = null);
  }

  @override
  void dispose() {
    _probe?.dispose();
    unawaited(_logSub?.cancel());
    unawaited(_authSub?.cancel());
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final c = _c;
    return Scaffold(
      appBar: AppBar(title: const Text('Mnemos — Лаборатория')),
      body: Padding(
        padding: const EdgeInsets.all(12),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            if (_error != null)
              Text(
                'Ошибка: $_error',
                style: const TextStyle(color: Colors.red),
              ),
            if (c != null && c.hasSession) _status(c),
            if (c?.video.value case final VideoController v)
              SizedBox(height: 240, child: Video(controller: v)),
            if (c != null && c.hasSession && c.session.step == AuthStep.ready)
              _checks(c),
            const SizedBox(height: 8),
            Expanded(child: _logView()),
          ],
        ),
      ),
    );
  }

  Widget _status(LabContext c) {
    final s = c.session;
    switch (s.step) {
      case AuthStep.phone:
        return _prompt('Номер телефона тестового аккаунта', s.submitPhone);
      case AuthStep.code:
        return _prompt('Код из Telegram', s.submitCode);
      case AuthStep.password:
        return _prompt(
          'Облачный пароль (2FA)',
          s.submitPassword,
          obscure: true,
        );
      case AuthStep.ready:
        return Text(
          s.whitelisted
              ? 'Вход выполнен, аккаунт в белом списке'
              : 'Аккаунт НЕ в белом списке: проверки запрещены '
                    '(user_id записан в lab.log)',
        );
      default:
        return Text('TDLib: ${s.step.name}');
    }
  }

  Widget _prompt(
    String label,
    Future<void> Function(String) submit, {
    bool obscure = false,
  }) => Row(
    children: [
      Expanded(
        child: TextField(
          controller: _input,
          obscureText: obscure,
          decoration: InputDecoration(labelText: label),
          onSubmitted: (_) => _submit(submit),
        ),
      ),
      const SizedBox(width: 8),
      FilledButton(
        onPressed: () => _submit(submit),
        child: const Text('Далее'),
      ),
    ],
  );

  Future<void> _submit(Future<void> Function(String) submit) async {
    final value = _input.text.trim();
    _input.clear();
    try {
      await submit(value);
    } on Object catch (e) {
      _log?.call('login: $e');
    }
  }

  Widget _checks(LabContext c) => Wrap(
    spacing: 6,
    runSpacing: 6,
    children: [
      for (final k in labChecks)
        OutlinedButton(
          onPressed: _running == null ? () => _run(k.id) : null,
          child: Text(
            '${k.id}${_running == k.id ? ' …' : ''}',
            semanticsLabel: '${k.id}: ${k.title}',
          ),
        ),
      if (Platform.isAndroid) ...[
        OutlinedButton(
          onPressed: () async => c.log('${await keepAlive('startKeepAlive')}'),
          child: const Text('specialUse старт'),
        ),
        OutlinedButton(
          onPressed: () async => c.log('${await keepAlive('keepAliveStatus')}'),
          child: const Text('specialUse статус'),
        ),
        OutlinedButton(
          onPressed: () async => c.log('${await keepAlive('stopKeepAlive')}'),
          child: const Text('specialUse стоп'),
        ),
      ],
    ],
  );

  Widget _logView() {
    final lines = _log?.lines ?? const [];
    return DecoratedBox(
      decoration: BoxDecoration(border: Border.all(color: Colors.white24)),
      child: ListView.builder(
        reverse: true,
        itemCount: lines.length,
        itemBuilder: (_, i) => Text(
          lines[lines.length - 1 - i],
          style: const TextStyle(fontFamily: 'monospace', fontSize: 12),
        ),
      ),
    );
  }
}

/// Checks 6 (crypto speed), 17 (MediaStore) and 19s (foreground service) do
/// not touch Telegram.
bool _isLocal(String id) => const {'6', '17', '19s', 'mem'}.contains(id);
