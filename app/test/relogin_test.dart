// «Сеанс завершён в Telegram · Войти снова» (requirements 8.4, «Сеанс
// завершён после входа»; question 4 of the product review): the same
// profile logs in again in its own TDLib folder; another account is
// refused and its session ends.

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

  @override
  Future<TelegramSession> start(String dir, Uint8List dbKey) async {
    final f = fail;
    fail = null;
    if (f != null) throw f;
    dirs.add(dir);
    keys.add(Uint8List.fromList(dbKey));
    final s = _AccountSession(users[started.length]);
    started.add(s);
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
