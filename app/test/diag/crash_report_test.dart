// Unhandled errors and crashes of the last run in the bug report
// (requirements 8.6; INVARIANTS.md #25). The lures go the way the app
// goes: the handlers `main` installs, the app's log, the report the screen
// shows and saves.

import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:mnemos/src/core/key_vault.dart';
import 'package:mnemos/src/diag/app_diag.dart';
import 'package:mnemos/src/diag/crash_capture.dart';
import 'package:mnemos/src/diag/crash_intake.dart';
import 'package:mnemos/src/diag/diag_providers.dart';
import 'package:mnemos/src/diag/report.dart';
import 'package:mnemos_core/mnemos_core.dart';
import 'package:sodium/sodium_sumo.dart';

const _info = ReportInfo(
  appVersion: '0.0.1',
  tdlibVersion: '1.8.71 (b04fce4)',
  os: 'Windows 10 Pro 10.0 (Build 19045)',
  platform: 'windows_x64',
);

/// What must never reach the log or the report.
const _lures = [
  'ivan',
  'Pictures',
  'holiday-2024',
  'passport scan',
  '912 345',
  '345-67-89',
  '79123456789',
  'a3f1c2d4e5f60718293a4b5c6d7e8f90',
  'private-notes',
  'Qqqqwwww11112222Qqqqwwww',
  '1001234567890',
  'joinchat',
  // Names with a space or an apostrophe, which end a pattern early.
  'John',
  'photo',
  'Anna',
  'ete a',
  'Nice',
  'My Photos',
  'Photos/',
  'tax',
  'return.jpg',
  'Mes Docs',
  'Docs',
  'brouillon',
  'Olga',
  'diary',
  'Old Mail',
  'letter',
];

final _error = FileSystemException(
  "Cannot open 'passport scan.pdf' for +7 912 345-67-89 "
      '(key a3f1c2d4e5f60718293a4b5c6d7e8f90, chat -1001234567890, '
      'https://t.me/joinchat/Qqqqwwww11112222Qqqqwwww)',
  r'C:\Users\ivan\Pictures\holiday-2024.jpg',
);

final _stack = StackTrace.fromString(
  '#0      _File.openSync (dart:io/file_impl.dart:480:5)\n'
  '#1      upload (file:///C:/Users/ivan/private-notes/upload.dart:12:3)\n'
  '#2      main (/home/ivan/private-notes/main.dart:5:1)\n'
  '#3      call from 79123456789\n',
);

/// Foreign errors whose text names a file with a space or an apostrophe
/// (review of PR #130, B1): quoted text ends at the apostrophe, a path at
/// the first space.
final _spaced = <Object>[
  Exception(
    "Cannot open file, path = '/storage/emulated/0/DCIM/John's photo.jpg' "
    '(OS Error: No such file or directory, errno = 2)',
  ),
  ArgumentError(
    r"Cannot open file, path = 'C:\Users\Anna\Docs\l'ete a Nice.pdf' "
    '(OS Error: Access is denied, errno = 5)',
  ),
  PlatformException(
    code: 'error',
    message: 'Failed to open /storage/emulated/0/My Photos/tax return.jpg',
  ),
  const FormatException('Bad header in "Olga\'s diary.txt" at 3'),
  // A file error keeps its message and the OS error code, not its path.
  const PathNotFoundException(
    "/storage/emulated/0/Old Mail/Anna's letter.eml",
    OSError('No such file or directory', 2),
    'Cannot open file',
  ),
  const FileSystemException(
    'Cannot delete file',
    r"C:\Users\Anna\Mes Docs\brouillon d'ete.docx",
    OSError('Access is denied.', 5),
  ),
];

/// A stack whose locations have a space in a folder name.
final _spacedStack = StackTrace.fromString(
  '#0      save (file:///C:/Users/Anna/Mes Docs/save.dart:7:3)\n'
  '#1      main (/home/Anna/Mes Docs/brouillon/main.dart:5:1)\n',
);

void _expectClean(String report) {
  for (final lure in _lures) {
    expect(report, isNot(contains(lure)), reason: 'lure «$lure»');
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late CryptoPrimitives crypto;
  late Directory tmp;
  late String dir;
  final sep = Platform.pathSeparator;

  setUpAll(() async {
    crypto = CryptoPrimitives(await SodiumSumoInit.init());
  });
  setUp(() {
    tmp = Directory.systemTemp.createTempSync('mnemos-crash-');
    dir = '${tmp.path}${sep}diag';
  });
  tearDown(() => tmp.deleteSync(recursive: true));

  /// The handlers as `main` installs them, over the test's own (which
  /// would fail the test) replaced by silent ones.
  CrashCapture installed(AppDiag diag) {
    final flutterBefore = FlutterError.onError;
    final platformBefore = PlatformDispatcher.instance.onError;
    FlutterError.onError = (_) {};
    PlatformDispatcher.instance.onError = (_, _) => true;
    final capture = CrashCapture(diag)..dir = dir;
    final restore = capture.install();
    addTearDown(() {
      restore();
      FlutterError.onError = flutterBefore;
      PlatformDispatcher.instance.onError = platformBefore;
    });
    return capture;
  }

  File marker(String name) => File('$dir$sep$name');

  test('lures in the text and the stack of an unhandled error reach neither '
      'the log on disk nor the report', () async {
    final diag = AppDiag(echo: false);
    installed(diag);
    // Before the log is open (the entries wait) and after.
    FlutterError.onError!(
      FlutterErrorDetails(exception: _error, stack: _stack, library: 'test'),
    );
    final vault = MemoryKeyVault();
    await diag.open(vault: vault, crypto: crypto, dir: dir, limitKib: 256);
    addTearDown(diag.dispose);
    PlatformDispatcher.instance.onError!(
      StateError(
        'no access to /storage/emulated/0/DCIM/holiday-2024.jpg '
        'and content://media/external/images/media/79123456789',
      ),
      _stack,
    );
    // Each with a stack of its own: the same error is written once.
    for (final (i, e) in _spaced.indexed) {
      PlatformDispatcher.instance.onError!(
        e,
        StackTrace.fromString('#0      f$i (dart:core/f.dart:$i:1)\n'),
      );
    }
    FlutterError.onError!(
      FlutterErrorDetails(exception: StateError('save'), stack: _spacedStack),
    );
    expect(diag.entries().length, 3 + _spaced.length);

    final report = buildReport(_info, diag).text('');
    expect(report, contains('FileSystemException'));
    expect(report, contains('StateError'));
    expect(report, contains('PlatformException'));
    expect(report, contains('PathNotFoundException'));
    expect(report, contains('Cannot open file (OS error 2)'));
    expect(report, contains('Cannot delete file (OS error 5)'));
    expect(report, contains('Failed to open <path>…'));
    expect(report, contains('#0      save (<uri>…'));
    expect(report, contains('_File.openSync'));
    expect(report, contains('<path>'));
    _expectClean(report);

    // What the next start reads from the disk is the same.
    final next = AppDiag(echo: false);
    await next.open(vault: vault, crypto: crypto, dir: dir, limitKib: 256);
    addTearDown(next.dispose);
    final again = buildReport(_info, next).text('');
    expect(again, contains('FileSystemException'));
    _expectClean(again);
  });

  test('a framework error is written by its first line only (the rest is '
      'a dump of widgets and their texts)', () {
    final diag = AppDiag(echo: false);
    installed(diag);
    FlutterError.onError!(
      FlutterErrorDetails(
        exception: FlutterError(
          'A RenderFlex overflowed by 12 pixels on the right.\n'
          'The relevant error-causing widget was: Text(holiday.jpg)',
        ),
      ),
    );
    final report = buildReport(_info, diag).text('');
    expect(report, contains('A RenderFlex overflowed by 12 pixels'));
    expect(report, isNot(contains('holiday')));
  });

  test('an error leaves a mark; a silent one and a repeated one do not '
      'fill the log', () {
    final diag = AppDiag(echo: false);
    final capture = installed(diag);
    FlutterError.onError!(
      FlutterErrorDetails(
        exception: Exception('image'),
        stack: _stack,
        silent: true,
      ),
    );
    expect(diag.entries().length, 1);
    expect(marker(CrashCapture.markerName).existsSync(), isFalse);
    for (var i = 0; i < 100; i++) {
      PlatformDispatcher.instance.onError!(StateError('each frame'), _stack);
    }
    expect(diag.entries().length, 2);
    expect(marker(CrashCapture.markerName).existsSync(), isTrue);
    expect(marker(CrashCapture.markerName).lengthSync(), 0);
    for (var i = 0; i < 2 * CrashCapture.maxPerRun; i++) {
      capture.record(
        CrashSource.platform,
        StateError('x'),
        StackTrace.fromString('#$i'),
      );
    }
    expect(diag.entries().length, CrashCapture.maxPerRun);
  });

  group('the next start', () {
    const channel = CrashIntake.diagChannel;
    final calls = <MethodCall>[];
    List<Map<String, Object?>> exits = const [];

    setUp(() {
      calls.clear();
      exits = const [];
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(channel, (call) async {
            calls.add(call);
            return switch (call.method) {
              'exitReasons' => exits,
              'setCrashFile' => true,
              _ => null,
            };
          });
    });
    tearDown(
      () => TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(channel, null),
    );

    CrashIntake intake(
      AppDiag diag, {
      bool android = false,
      bool windows = false,
      int now = 9000,
    }) => CrashIntake(
      dir: dir,
      diag: diag,
      android: android,
      windows: windows,
      nowMs: () => now,
    );

    test('nothing left by the last run: nothing found', () async {
      final diag = AppDiag(echo: false);
      expect(await intake(diag).run(), isFalse);
      expect(diag.entries(), isEmpty);
      expect(calls, isEmpty);
    });

    test('the mark of a Dart error: found once, then deleted', () async {
      final diag = AppDiag(echo: false);
      installed(diag);
      PlatformDispatcher.instance.onError!(_error, _stack);
      final next = AppDiag(echo: false);
      expect(await intake(next).run(), isTrue);
      expect(next.entries().single.event, 'last run: dart error');
      expect(marker(CrashCapture.markerName).existsSync(), isFalse);
      expect(await intake(next).run(), isFalse);
    });

    test(
      'the log was never opened: the marks stay for the next start',
      () async {
        Directory(dir).createSync(recursive: true);
        marker(CrashCapture.markerName).writeAsStringSync('');
        marker(CrashIntake.nativeMarkerName).writeAsStringSync(
          'mnemos-crash 1 java\nex java.lang.IllegalStateException\n',
        );
        final diag = AppDiag(echo: false);
        expect(diag.opened, isFalse);
        expect(await intake(diag).runIfLogOpen(), isFalse);
        expect(diag.entries(), isEmpty);
        expect(marker(CrashCapture.markerName).existsSync(), isTrue);
        expect(marker(CrashIntake.nativeMarkerName).existsSync(), isTrue);

        // The key store failed: the log is open in memory, the marks go in.
        await diag.open(
          vault: MemoryKeyVault(),
          crypto: crypto,
          dir: dir,
          limitKib: 256,
        );
        addTearDown(diag.dispose);
        expect(diag.opened, isTrue);
        expect(await intake(diag).runIfLogOpen(), isTrue);
        expect(diag.entries().map((e) => e.event), [
          'last run: dart error',
          'last run: native crash',
        ]);
        expect(marker(CrashIntake.nativeMarkerName).existsSync(), isFalse);
      },
    );

    test('Android: the mark of an uncaught exception — class names and '
        'frames; any other line is left out', () async {
      Directory(dir).createSync(recursive: true);
      marker(CrashIntake.nativeMarkerName).writeAsStringSync(
        'mnemos-crash 1 java\n'
        'ex java.lang.IllegalStateException\n'
        'at io.github.notoboto.mnemos.MainActivity.onCreate:42\n'
        r'at io.github.notoboto.mnemos.MainActivity$screenOff$1.onReceive:-2'
        '\n'
        'cause java.io.IOException\n'
        'at java.io.FileOutputStream.<init>:236\n'
        // Not what CrashGuard writes: a message with a path.
        'msg /storage/emulated/0/DCIM/holiday-2024.jpg (Permission denied)\n'
        'at open file passport scan.pdf\n',
      );
      final diag = AppDiag(echo: false);
      expect(await intake(diag, android: true).run(), isTrue);
      final e = diag.entries().single;
      expect(e.event, 'last run: native crash');
      expect(e.level, DiagLevel.error);
      expect(e.fields['kind'], 'java');
      expect(e.fields['dropped'], 2);
      final report = buildReport(_info, diag).text('');
      expect(report, contains('ex java.lang.IllegalStateException'));
      expect(
        report,
        contains('at io.github.notoboto.mnemos.MainActivity.onCreate:42'),
      );
      expect(report, contains('cause java.io.IOException'));
      expect(report, contains('at java.io.FileOutputStream.<init>:236'));
      _expectClean(report);
      expect(marker(CrashIntake.nativeMarkerName).existsSync(), isFalse);
    });

    test('Windows: the mark of an unhandled exception, and the file is '
        'named to the native side for the next one', () async {
      Directory(dir).createSync(recursive: true);
      marker(CrashIntake.nativeMarkerName).writeAsStringSync(
        'mnemos-crash 1 seh\n'
        'code=C0000005 offset=00000000001234567 module=flutter\n'
        'code=C0000005 offset=0000000000123456 module=flutter\n',
      );
      final diag = AppDiag(echo: false);
      // First thing at the start, before the log is open: the last run's
      // mark is left for run().
      await intake(diag, windows: true).arm();
      expect(marker(CrashIntake.nativeMarkerName).existsSync(), isTrue);
      expect(diag.entries(), isEmpty);
      expect(await intake(diag, windows: true).run(), isTrue);
      final e = diag.entries().single;
      expect(e.fields['kind'], 'seh');
      // The line with a 17-digit offset is not of the handler's form.
      expect(e.fields['dropped'], 1);
      expect(
        e.fields['trace'],
        'code=C000:0005 offset=0000:0000:0012:3456 module=flutter',
      );
      expect(calls.single.method, 'setCrashFile');
      expect(calls.single.arguments, '$dir$sep${CrashIntake.nativeMarkerName}');
    });

    test('a file that is not a mark is still a crash, with nothing of its '
        'text in the log', () async {
      Directory(dir).createSync(recursive: true);
      marker(CrashIntake.nativeMarkerName)
          .writeAsStringSync(r'C:\Users\ivan\Pictures\holiday-2024.jpg');
      final diag = AppDiag(echo: false);
      expect(await intake(diag).run(), isTrue);
      expect(diag.entries().single.fields['kind'], 'unreadable');
      _expectClean(buildReport(_info, diag).text(''));
    });

    test('Android: exit reasons — the first start only remembers the time; '
        'later ones take what is newer, once', () async {
      final diag = AppDiag(echo: false);
      exits = [
        {'reason': 5, 'status': 11, 'timestamp': 8000},
      ];
      expect(await intake(diag, android: true, now: 9000).run(), isFalse);
      expect(calls, isEmpty);
      expect(marker(CrashIntake.exitSeenName).readAsStringSync(), '9000');

      exits = [
        {'reason': 5, 'status': 11, 'timestamp': 9500},
        {'reason': 6, 'status': 0, 'timestamp': 9700},
        {'reason': 4, 'status': 0, 'timestamp': 8000}, // seen already
        {'reason': 10, 'status': 0, 'timestamp': 9800}, // the user's request
        {'reason': 4, 'description': 'holiday-2024.jpg', 'timestamp': 9600},
      ];
      expect(await intake(diag, android: true).run(), isTrue);
      expect(calls.single.arguments, {'sinceMs': 9000});
      expect(diag.entries().map((e) => '${e.event} ${e.fields}'), [
        'last run: process exit '
            '{reason: crash_native, status: 11, at_ms: 9500}',
        'last run: process exit {reason: anr, status: 0, at_ms: 9700}',
        'last run: process exit {reason: crash, at_ms: 9600}',
      ]);
      _expectClean(buildReport(_info, diag).text(''));
      expect(marker(CrashIntake.exitSeenName).readAsStringSync(), '9700');

      exits = const [];
      expect(await intake(diag, android: true).run(), isFalse);
    });

    test(
      'no native side (another platform, an old build): nothing thrown',
      () async {
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
            .setMockMethodCallHandler(channel, null);
        Directory(dir).createSync(recursive: true);
        marker(CrashIntake.exitSeenName).writeAsStringSync('1');
        final diag = AppDiag(echo: false);
        await intake(diag, android: true, windows: true).arm();
        expect(await intake(diag, android: true, windows: true).run(), isFalse);
      },
    );
  });

  test('the report: versions, platform, steps as typed, every entry', () {
    var now = DateTime.utc(2026, 12, 20, 10).millisecondsSinceEpoch;
    final diag = AppDiag(echo: false, nowMs: () => now);
    diag.line('profile open refused: ChannelError 400 (CHANNEL_PRIVATE)');
    now += 1000;
    diag.event(DiagLevel.error, 'dart error', {
      'type': const SafeText('StateError'),
      'stack': const SafeText('#0 a (package:mnemos/a.dart:1)\n#1 b'),
    });
    final content = buildReport(_info, diag);
    expect(
      content.text('  Opened «Файлы»,\npressed Back  '),
      'Mnemos bug report\n'
      'App: 0.0.1\n'
      'TDLib: 1.8.71 (b04fce4)\n'
      'OS: Windows 10 Pro 10.0 (Build 19045)\n'
      'Platform: windows_x64\n'
      '\n'
      'Steps:\n'
      'Opened «Файлы»,\npressed Back\n'
      '\n'
      'Log (2):\n'
      '2026-12-20T10:00:00.000Z info profile open refused: ChannelError 400 '
      '(CHANNEL_PRIVATE)\n'
      '2026-12-20T10:00:01.000Z error dart error\n'
      '  type: StateError\n'
      '  stack: #0 a (package:mnemos/a.dart:1)\n'
      '    #1 b\n',
    );
    // The steps are the user's own words: in the report, never in the log.
    expect(diag.entries().length, 2);
    final none = buildReport(
      const ReportInfo(
        appVersion: '0.0.1',
        tdlibVersion: null,
        os: 'Android 16 (SDK 36)',
        platform: 'android_arm64',
      ),
      AppDiag(echo: false),
    ).text('');
    expect(none, contains('TDLib: unavailable\n'));
    expect(none, contains('Steps:\n(not described)\n'));
    expect(none, endsWith('Log (0):\n(empty)\n'));
  });

  group('the OS line of the report', () {
    // What Dart gives on the user's phone: the firmware's build id only.
    const buildId = 'BP2A.250605.031.A3.A536BXXSPGZK2';

    test('Android: the release and the API level, then the build id', () {
      expect(
        describeOs(
          'android',
          buildId,
          android: const AndroidVersion(release: '16', sdk: 36),
        ),
        'Android 16 (SDK 36), build $buildId',
      );
    });

    test('Android without the native answer says so, never a bare id', () {
      expect(
        describeOs('android', buildId),
        'Android (version unknown), build $buildId',
      );
      expect(describeOs('android', ''), 'Android (version unknown)');
    });

    test('Windows: the name without quotes; 11 by its build', () {
      expect(
        describeOs('windows', '"Windows 10 Pro" 10.0 (Build 19045)'),
        'Windows 10 Pro 10.0 (Build 19045)',
      );
      expect(
        describeOs('windows', '"Windows 10 Home" 10.0 (Build 22631)'),
        'Windows 11 Home 10.0 (Build 22631)',
      );
      expect(describeOs('windows', '10.0'), 'Windows 10.0');
      // The first build of Windows 11; servers keep their own names.
      expect(
        describeOs('windows', '"Windows 10 Pro" 10.0 (Build 22000)'),
        'Windows 11 Pro 10.0 (Build 22000)',
      );
      expect(
        describeOs('windows', '"Windows 10 Pro" 10.0 (Build 21999)'),
        'Windows 10 Pro 10.0 (Build 21999)',
      );
      expect(
        describeOs(
          'windows',
          '"Windows Server 2025 Standard" 10.0 (Build 26100)',
        ),
        'Windows Server 2025 Standard 10.0 (Build 26100)',
      );
      expect(
        describeOs(
          'windows',
          '"Windows Server 2022 Standard" 10.0 (Build 20348)',
        ),
        'Windows Server 2022 Standard 10.0 (Build 20348)',
      );
    });

    test('other systems as Dart names them, on one line', () {
      expect(
        describeOs('linux', 'Linux 6.8.0\n#1 SMP'),
        'linux Linux 6.8.0 #1 SMP',
      );
    });

    test('the native answer: only a short version and a level pass', () {
      final ok = AndroidVersion.parse({'release': '8.1.0', 'sdk': 27});
      expect((ok?.release, ok?.sdk), ('8.1.0', 27));
      for (final bad in <Object?>[
        null,
        'text',
        {'release': '16'},
        {'release': 16, 'sdk': 36},
        {'release': '16', 'sdk': '36'},
        {'release': '16', 'sdk': 0},
        {'release': '', 'sdk': 36},
        {'release': '16\nOS: x', 'sdk': 36},
        {'release': '/data/user/0/name', 'sdk': 36},
        {'release': '1' * 21, 'sdk': 36},
      ]) {
        expect(AndroidVersion.parse(bad), isNull, reason: '$bad');
      }
    });

    test('the diag channel is asked for osVersion; no answer: null', () async {
      TestWidgetsFlutterBinding.ensureInitialized();
      const channel = MethodChannel('io.github.notoboto.mnemos/diag');
      final messenger =
          TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
      final asked = <String>[];
      messenger.setMockMethodCallHandler(channel, (call) async {
        asked.add(call.method);
        return {'release': '16', 'sdk': 36};
      });
      addTearDown(() => messenger.setMockMethodCallHandler(channel, null));
      final got = await fetchAndroidVersion(channel);
      expect(asked, ['osVersion']);
      expect((got?.release, got?.sdk), ('16', 36));

      messenger.setMockMethodCallHandler(channel, (call) async {
        throw PlatformException(code: 'x');
      });
      expect(await fetchAndroidVersion(channel), isNull);
      messenger.setMockMethodCallHandler(channel, null);
      expect(await fetchAndroidVersion(channel), isNull);
    });
  });
}
