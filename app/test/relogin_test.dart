// «Сеанс завершён в Telegram · Войти снова» (requirements 8.4, «Сеанс
// завершён после входа»; question 4 of the product review): the same
// profile logs in again in its own TDLib folder; another account is
// refused and its session ends.

import 'dart:async';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:mnemos/src/account/relogin.dart';
import 'package:mnemos/src/core/key_vault.dart';
import 'package:mnemos/src/core/profile_keys.dart';
import 'package:mnemos/src/core/profiles.dart';
import 'package:mnemos/src/first_run/first_run.dart' show LoginMethod;
import 'package:mnemos/src/first_run/telegram_session.dart';
import 'package:mnemos_core/mnemos_core.dart';
import 'package:mnemos_tdlib/mnemos_tdlib.dart';
import 'package:sodium/sodium_sumo.dart';

import 'first_run/fakes.dart';

/// A login whose code logs in as [user].
class _AccountSession extends FakeSession {
  _AccountSession(this.user) : super({});
  final int user;

  /// [logOut] throws (Telegram unreachable mid-way).
  bool logOutThrows = false;

  @override
  Future<bool> logOut({Duration timeout = const Duration(seconds: 10)}) {
    if (logOutThrows) throw const NetworkError('offline');
    return super.logOut(timeout: timeout);
  }

  @override
  Future<void> submitCode(String code) async => emit(LoginReady(user));
}

/// Each start is a new client; the accounts its logins end in, in order.
class _Sessions implements TelegramSessions {
  _Sessions(this.users);
  final List<int> users;
  final started = <_AccountSession>[];
  final dirs = <String>[];
  final keys = <Uint8List>[];
  Object? fail;

  /// Holds the next start until completed.
  Completer<void>? gate;

  /// Made for each new client before it is returned.
  void Function(_AccountSession s)? onMake;

  @override
  Future<TelegramSession> start(String dir, Uint8List dbKey) async {
    final f = fail;
    fail = null;
    if (f != null) throw f;
    dirs.add(dir);
    keys.add(Uint8List.fromList(dbKey));
    final s = _AccountSession(users[started.length]);
    onMake?.call(s);
    started.add(s);
    await gate?.future;
    return s;
  }
}

void main() {
  late CryptoPrimitives crypto;
  late ProfileKeyStore keys;
  late Uint8List tdKey;
  final record = ProfileRecord(
    id: 'p1',
    name: 'Личное',
    chatId: -100,
    storageId: Uint8List(16),
    deviceId: Uint8List(16),
    userId: 777,
  );
  final sep = Platform.pathSeparator;

  setUpAll(() async {
    crypto = CryptoPrimitives(await SodiumSumoInit.init());
  });

  setUp(() async {
    keys = ProfileKeyStore(MemoryKeyVault(), crypto);
    tdKey = await keys.tdlibKey(record.id, create: true);
  });

  Relogin make(_Sessions tg, {Future<void> Function()? beforeStart}) => Relogin(
    record: record,
    telegram: tg,
    keys: keys,
    supportDir: 'S',
    beforeStart: beforeStart,
  );

  Future<void> login(Relogin r) async {
    await r.session!.submitPhone('+99966');
    await r.session!.submitCode('22222');
    // The check after the login runs on its own.
    await pumpEventQueue();
  }

  test(
    'the same account: the profile closes first, the login runs in its '
    'own folder with its own key, the session stays for the profile',
    () async {
      final tg = _Sessions([777]);
      final order = <String>[];
      final r = make(
        tg,
        beforeStart: () async {
          order.add('closed');
          expect(tg.started, isEmpty);
        },
      );
      await r.start();
      expect(order, ['closed']);
      expect(r.stage, ReloginStage.login);
      expect(tg.dirs, ['S${sep}profiles${sep}p1${sep}tdlib']);
      // Its own TDLib key, not a new one: the profile's data stay.
      expect(tg.keys.single, tdKey);
      expect(r.loginMethods.first, LoginMethod.phone);
      await login(r);
      expect(r.stage, ReloginStage.done);
      expect(r.otherAccount, isFalse);
      final s = tg.started.single;
      expect(s.closed, isTrue);
      expect(s.loggedOut, isFalse);
      expect(s.logOuts, 0);
      r.dispose();
    },
  );

  test('another account: «Это другой аккаунт Telegram», its session logs '
      'out, the login starts again; then the right one', () async {
    final tg = _Sessions([555, 777]);
    final r = make(tg);
    await r.start();
    await login(r);
    expect(r.stage, ReloginStage.login);
    expect(r.otherAccount, isTrue);
    expect(tg.started.first.logOuts, 1);
    expect(tg.started, hasLength(2));
    expect(r.session, same(tg.started.last));
    // Same folder again: the profile is not changed.
    expect(tg.dirs.toSet(), hasLength(1));
    await login(r);
    expect(r.stage, ReloginStage.done);
    expect(r.otherAccount, isFalse);
    expect(tg.started.last.logOuts, 0);
    r.dispose();
  });

  test('a start that fails says so; «Повторить» starts again', () async {
    final tg = _Sessions([777])..fail = const NetworkError('offline');
    final r = make(tg);
    await r.start();
    expect(r.failed, isTrue);
    expect(r.session, isNull);
    await r.retry();
    expect(r.failed, isFalse);
    expect(r.stage, ReloginStage.login);
    r.dispose();
  });

  test('a missing TDLib key is a failure, never a new key', () async {
    final bare = ProfileKeyStore(MemoryKeyVault(), crypto);
    final tg = _Sessions([777]);
    final r = Relogin(
      record: record,
      telegram: tg,
      keys: bare,
      supportDir: 'S',
    );
    await r.start();
    expect(r.failed, isTrue);
    expect(tg.started, isEmpty);
    expect(
      await bare.vault.read('${ProfileKeyStore.prefix('p1')}tdlib'),
      isNull,
    );
    r.dispose();
  });

  test('review of this branch, 2: another account whose logout fails: '
      'its client is closed all the same, «Повторить» is offered', () async {
    final tg = _Sessions([555, 777])
      ..onMake = (s) => s.logOutThrows = s.user == 555;
    final r = make(tg);
    await r.start();
    await login(r);
    expect(tg.started.first.closed, isTrue);
    expect(r.failed, isTrue);
    expect(r.busy, isFalse);
    expect(r.session, isNull);
    await r.retry();
    expect(r.stage, ReloginStage.login);
    expect(r.session, same(tg.started.last));
    r.dispose();
  });

  test('review of this branch, 1: leaving while the client starts — '
      '[Relogin.shutdown] ends only once that client is closed', () async {
    final tg = _Sessions([777])..gate = Completer<void>();
    final r = make(tg);
    final started = r.start();
    await pumpEventQueue();
    expect(tg.started, hasLength(1));
    var down = false;
    final shut = r.shutdown().then((_) => down = true);
    await pumpEventQueue();
    expect(down, isFalse, reason: 'the client is still starting');
    tg.gate!.complete();
    await started;
    await shut;
    expect(tg.started.single.closed, isTrue);
    expect(tg.started.single.loggedOut, isFalse);
    expect(r.session, isNull);
    // Nothing is said once left.
    r.dispose();
  });

  test('a saved session that answers at once is checked inside the start: '
      'done when [Relogin.start] returns, busy until then', () async {
    final tg = _Sessions([777])..onMake = (s) => s.step = const LoginReady(777);
    final r = make(tg);
    final seen = <bool>[];
    r.addListener(() => seen.add(r.busy));
    await r.start();
    expect(r.stage, ReloginStage.done);
    expect(r.busy, isFalse);
    expect(seen.last, isFalse);
    expect(seen.where((b) => !b), hasLength(1), reason: 'busy only at the end');
    expect(tg.started.single.closed, isTrue);
    r.dispose();
  });

  test('while a request runs, the cards and «Изменить» wait', () async {
    final tg = _Sessions([777])..gate = Completer<void>();
    final r = make(tg);
    unawaited(r.start());
    await pumpEventQueue();
    expect(r.busy, isTrue);
    r.chooseLogin(LoginMethod.qr);
    r.changePhone();
    expect(r.loginMethod, isNull);
    expect(r.changingPhone, isFalse);
    tg.gate!.complete();
    await pumpEventQueue();
    r.chooseLogin(LoginMethod.qr);
    expect(r.loginMethod, LoginMethod.qr);
    r.dispose();
  });

  test('leaving the screen ends an unfinished login without a logout; '
      '«Начать заново» starts a new client', () async {
    final tg = _Sessions([777, 777]);
    final r = make(tg);
    await r.start();
    await r.restart();
    expect(tg.started, hasLength(2));
    expect(tg.started.first.closed, isTrue);
    expect(tg.started.first.loggedOut, isFalse);
    r.dispose();
    await pumpEventQueue();
    expect(tg.started.last.closed, isTrue);
    expect(tg.started.last.loggedOut, isFalse);
  });
}
