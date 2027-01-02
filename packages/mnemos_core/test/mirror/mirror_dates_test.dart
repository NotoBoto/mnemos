// SYNC-12.2-d, CRYPTO-9-c: the records of dates of a mirror, and what is
// left of a restore without the map when some of them are missing, damaged
// or foreign.
import 'dart:convert';
import 'dart:typed_data';

import 'package:mnemos_core/mnemos_core.dart';
import 'package:test/test.dart';

import '../support/crypto_env.dart';
import '../support/lost_map.dart';
import '../support/sync_sim.dart';

const day = 24 * 3600;

void main() {
  setUpAll(initCrypto);

  late SimNet net;
  late SimDevice a, b;
  late Uint8List d, f, o1;

  Future<void> run(SimDevice x, List<KnownOp> ops) async {
    await x.run(ops);
    await a.settle();
    await b.settle();
  }

  setUp(() async {
    net = SimNet(seed: 11);
    a = SimDevice(net, 'A');
    b = SimDevice(net, 'B');
    addTearDown(a.dispose);
    addTearDown(b.dispose);
    d = net.id();
    f = net.id();
    o1 = net.id();
    await run(a, [register(a)]);
    await run(b, [register(b)]);
    await run(a, [folder(d, null, 'D'), objectAdd(net, o1)]);
    await run(a, [fileNode(f, d, 'f.txt', o1)]);
  });

  KnownOp node(String type, Uint8List n, [Map<String, Object?>? v]) =>
      op('node.$type', {'node_id': n, ...?v});

  /// The purge is empty in the channel: the term is not over. Without its
  /// date the file is in the bin of an approximate state all the same.
  Future<void> purgeTooEarly() async {
    await run(a, [node('trash', d)]);
    net.clock += 5 * day;
    await run(b, [
      node('purge', d, {'expired': true}),
    ]);
  }

  /// A real purge by the term: with stand-in dates [f] is in the bin.
  Future<void> purgeByTerm() async {
    await run(a, [node('trash', d)]);
    net.clock += 31 * day;
    await run(b, [
      node('purge', d, {'expired': true}),
    ]);
  }

  Future<RestoredState> check(
    SimMirror m, {
    bool exact = true,
    bool missing = false,
  }) async {
    final (e, r) = await m.restore();
    addTearDown(e.dispose);
    expect(r.emergency, isTrue);
    expect(r.approximate, !exact);
    expect(r.recordsMissing, missing);
    expect(e.engine.readOnly, isFalse);
    if (exact && !missing) {
      expect(e.hash, a.hash);
    }
    return r;
  }

  Future<void> plant(SimMirror m, String text) async {
    if (m.account) {
      m.copies.post(text);
    } else {
      final n = hexOf(crypto.randomBytes(16));
      m.fs.files['meta/dates/$n.txt'] = utf8.encode(text);
    }
  }

  String forged(KeyRing keys, int epoch, List<DatesRow> rows) =>
      sealMirrorDates(
        crypto: crypto,
        keys: keys,
        mirrorId: crypto.randomBytes(16),
        epoch: epoch,
        rows: rows,
      );

  /// Every journal record, as if posted long ago: the purge would be empty
  /// or real the other way round.
  List<DatesRow> wrong() => [
    for (final m in net.messages)
      if (m.text?.startsWith('μj1:') ?? false)
        (
          id: m.id,
          date: 1000 + m.id,
          kind: MirrorKind.journal,
          mark: mirrorMark(crypto, m.text, null),
        ),
  ];

  group('rows that name one id twice', () {
    late KeyRing old, ring;
    setUp(() {
      old = KeyRing(crypto, currentVersion: 1)
        ..addMaster(1, crypto.secureCopy(Uint8List(32)..fillRange(0, 32, 1)));
      ring = KeyRing(crypto, currentVersion: 2)
        ..addMaster(1, crypto.secureCopy(Uint8List(32)..fillRange(0, 32, 1)))
        ..addMaster(2, crypto.secureCopy(Uint8List(32)..fillRange(0, 32, 2)));
      addTearDown(old.dispose);
      addTearDown(ring.dispose);
    });
    late final mark = mirrorMark(crypto, 'μj1:T', null);
    DatesRow row(int id, int date) =>
        (id: id, date: date, kind: MirrorKind.journal, mark: mark);
    DatedCopy copy(Object loc, {int? id, String? dates}) => DatedCopy(
      loc: loc,
      kind: dates == null ? MirrorKind.journal : MirrorKind.service,
      mark: mark,
      dates: dates,
      origMsg: id,
    );

    test('a disk: rows of one key that differ cancel each other', () {
      int? dateOf(List<int> dates) {
        final list = [
          for (final d in dates)
            copy('$d', dates: forged(ring, 0, [row(5, d)])),
          copy('journal/5.mnj', id: 5),
        ];
        return MirrorDates.read(crypto, ring, list)!.of('journal/5.mnj')?.date;
      }

      expect(dateOf([10]), 10);
      expect(dateOf([10, 20]), isNull);
      expect(dateOf([20, 10]), isNull);
    });

    test('a channel: a message copied again under a new key leaves its row to '
        'the first copy', () {
      final list = [
        copy(1, dates: forged(old, 0, [row(5, 10), row(7, 20)])),
        copy(2),
        copy(3),
        copy(4, dates: forged(ring, 0, [row(5, 10)])),
        copy(5),
      ];
      final dates = MirrorDates.read(crypto, ring, list)!;
      expect(
        [for (final c in list) dates.of(c.loc)?.id],
        [null, 5, 7, null, null],
      );
      expect(list.last.repeated, isTrue);
    });

    test('a channel: a copy that may be a message of a record before the last '
        'one has no date', () {
      final list = [
        copy(1, dates: forged(ring, 0, [row(5, 10), row(7, 20)])),
        copy(2), // 5 or 7
        copy(3, dates: forged(ring, 0, [row(9, 30)])),
        copy(4),
        copy(5, dates: forged(ring, 0, [row(9, 30)])),
        copy(6),
      ];
      final dates = MirrorDates.read(crypto, ring, list)!;
      expect([for (final c in list) dates.of(c.loc)?.id], everyElement(isNull));
      expect(list.last.repeated, isFalse);
    });

    test('copies without a row take the latest ids: the earliest are missing '
        '(SYNC-12.1-b)', () {
      final dates = MirrorDates.read(crypto, ring, [
        copy(1, dates: forged(ring, 0, [row(5, 10), row(7, 20), row(9, 30)])),
        copy(2),
      ])!;
      expect(dates.journalWithout({mark: 1}), [5, 7]);
      expect(dates.journalWithout({}), [5, 7, 9]);
    });

    test('a channel: no date where the copies may be those of other rows', () {
      List<int?> ids(List<DatedCopy> list) {
        final dates = MirrorDates.read(crypto, ring, list)!;
        return [
          for (final c in list)
            if (c.dates == null) dates.of(c.loc)?.id,
        ];
      }

      String dates(int id) => forged(ring, 0, [row(id, id)]);
      // Two leaders wrote their dates one after the other.
      expect(
        ids([copy(1, dates: dates(5)), copy(2, dates: dates(9)), copy(3)]),
        [null],
      );
      // The ids of one text go back.
      expect(
        ids([
          copy(1, dates: dates(9)),
          copy(2),
          copy(3, dates: dates(5)),
          copy(4),
        ]),
        [9, null],
      );
    });
  });

  test('the sealed bytes are fixed, a full block fits one message', () {
    final keys = KeyRing(crypto, currentVersion: 1)
      ..addMaster(1, crypto.secureCopy(Uint8List(32)..fillRange(0, 32, 7)));
    addTearDown(keys.dispose);
    String seal(List<DatesRow> rows) => sealMirrorDates(
      crypto: crypto,
      keys: keys,
      mirrorId: Uint8List(16),
      epoch: 3,
      nonce: Uint8List(24),
      rows: rows,
    );
    final row = (
      id: 5 << 20,
      date: 1765700000,
      kind: MirrorKind.journal,
      mark: mirrorMark(crypto, 'μj1:abc', null),
    );
    final text = seal([row]);
    expect(row.mark, '61f3aefb26d397b6');
    expect(
      hexOf(crypto.blake2b(utf8.encode(text))),
      'cecd226638b433eb4418999719268d73e43332bf6ea9d470bf514daf0bb2c0e3',
    );
    final r = openMirrorDates(crypto: crypto, keys: keys, text: text)!;
    expect((r.keyVersion, r.epoch, r.rows.single), (1, 3, row));

    final full = seal([
      for (var i = 0; i < StorageChannel.batch; i++)
        (id: (1 << 52) + i, date: 1 << 31, kind: row.kind, mark: row.mark),
    ]);
    expect(full.length, lessThanOrEqualTo(4096));
    expect(
      openMirrorDates(crypto: crypto, keys: keys, text: full)!.rows,
      hasLength(StorageChannel.batch),
    );
    for (final bad in [
      '',
      'μd1:',
      'μd1:AAAA',
      text.substring(0, text.length - 4),
      text.replaceFirst('μd1:', 'μj1:'),
      '${text.substring(0, 40)}${text[40] == 'A' ? 'B' : 'A'}'
          '${text.substring(41)}',
      '$text${'A' * 4096}',
    ]) {
      expect(openMirrorDates(crypto: crypto, keys: keys, text: bad), isNull);
    }
  });

  for (final account in [false, true]) {
    final where = account ? 'second account' : 'disk';

    test('one record of dates before each block, none kept in the map '
        '($where)', () async {
      final m = SimMirror(net, a, account: account);
      await m.copy();
      expect(m.dates, hasLength(1));
      await run(a, [
        node('rename', f, {'name': 'g.txt'}),
      ]);
      await m.copy();
      expect(m.dates, hasLength(2));
      if (account) {
        expect(m.copies.messages.first.text, startsWith('μd1:'));
      }
      final intact = await readMirror(
        crypto: crypto,
        keys: a.ring,
        store: m.store,
      );
      expect(intact.emergency, isFalse);
      expect(
        intact.entries.where((e) => e.copy?.text?.startsWith('μd1:') ?? false),
        isEmpty,
      );
    });

    test(
      'no dates written: nothing is copied; a copying cut off after them '
      'or after the copies goes on, and all dates are there ($where)',
      () async {
        await purgeByTerm();
        final m = SimMirror(net, a, account: account);
        for (final at in ['dates', 'copy', 'map']) {
          await expectLater(m.copy(_Cut(m.store, at)), throwsA(isA<_Off>()));
          if (at == 'dates') {
            expect(m.fs.files.length + m.copies.messages.length, 0);
          }
        }
        await check(m); // copied, without a map batch
        await m.copy(); // in a channel every copy is there twice now
        await m.loseMap();
        await check(m);
      },
    );

    test('all dates lost: approximate, as before ($where)', () async {
      await purgeByTerm();
      final m = SimMirror(net, a, account: account);
      await m.copy();
      await m.loseMap();
      await m.loseDates();
      final (e, r) = await m.restore();
      addTearDown(e.dispose);
      expect((r.emergency, r.approximate), (true, true));
      expect(nodeRow(e.engine.sql, f)!['purged'], 0);
      expect(nodeRow(a.engine.sql, f)!['purged'], 2);
    });

    test('dates of older blocks lost (a mirror begun before them): '
        'approximate until a snapshot holds those records ($where)', () async {
      final m = SimMirror(net, a, account: account);
      await m.copy();
      await m.loseDates();
      await purgeByTerm();
      await m.copy();
      await m.loseMap();
      await check(m, exact: false);
      await a.snapshots.publish();
      await m.copy();
      await m.loseMap();
      await check(m);
    });

    test(
      'damaged and foreign texts and repeats take nothing away ($where)',
      () async {
        await purgeByTerm();
        final m = SimMirror(net, a, account: account);
        await m.copy();
        await m.loseMap();
        final good = m.dates.single;
        await plant(m, good); // repeated
        await plant(m, 'μd1:мусор');
        await plant(m, good.substring(0, good.length - 8));
        await check(m);
        if (!account) return;
        // A repeated record is known by its text; junk is told, as with an
        // intact map (SYNC-12.2-c), but keeps the dates.
        m.copies.post(net.messages.firstWhere((x) => x.text != null).text);
        await check(m);
        m.copies.post('μj1:AAAA');
        await check(m, missing: true);
      },
    );

    test('an old key cannot replace a date or put another epoch in its place '
        '($where)', () async {
      await purgeTooEarly();
      final old = net.ringFor(1);
      addTearDown(old.dispose);
      net.masters[2] = net.bytes(32);
      a.enterPassword();
      final m = SimMirror(net, a, account: account);
      await m.copy();
      await m.loseMap();
      await plant(m, forged(old, 0, wrong()));
      await plant(m, forged(old, 7, wrong()));
      await check(m);
    });

    test('an old key gives no date to a record sealed with a newer one '
        '($where)', () async {
      final old = net.ringFor(1);
      addTearDown(old.dispose);
      net.masters[2] = net.bytes(32);
      await a.run([
        op('keys.rotate', {'new_version': 2, 'keys_hash': net.bytes(32)}),
      ]);
      a.enterPassword();
      await a.settle();
      await a.run([
        node('rename', f, {'name': 'g.txt'}),
      ]);
      expect(journalKeyVersionOf(net.messages.last.text!), 2);
      final m = SimMirror(net, a, account: account);
      await m.copy();
      await m.loseMap();
      await check(m);
      await m.loseDates();
      // In a channel only what lies before the copies can date them.
      final copies = [
        for (final x in m.copies.messages) (x, m.copies.documents[x.id]),
      ];
      await m.copies.deleteMessages([for (final (x, _) in copies) x.id]);
      await plant(m, forged(old, 0, wrong()));
      for (final (x, bytes) in copies) {
        m.copies.post(
          x.text,
          fileName: x.fileName,
          caption: x.caption,
          bytes: bytes,
        );
      }
      await check(m, exact: false);
    });

    test('a record of the journal gone with the map: the user is told by its '
        'date ($where)', () async {
      final m = SimMirror(net, a, account: account);
      await purgeByTerm();
      await m.copy();
      await m.loseMap();
      Future<void> drop(String? text) async {
        m.fs.files.removeWhere(
          (k, v) => k.startsWith('journal/') && utf8.decode(v) == text,
        );
        await m.copies.deleteMessages([
          for (final x in m.copies.messages)
            if (x.text == text) x.id,
        ]);
      }

      await drop(net.messages.last.text);
      await check(m, missing: true);
    });

    test(
      'a record gone with its date: a later checkpoint tells ($where)',
      () async {
        final m = SimMirror(net, a, account: account);
        await run(b, [
          node('rename', f, {'name': 'g.txt'}),
        ]);
        final renamed = net.messages.last;
        await run(a, [
          node('rename', d, {'name': 'E'}),
        ]);
        await run(a, [a.engine.makeCheckpoint()]);
        await m.copy();
        await m.loseMap();
        await m.loseDates();
        for (final c in await m.store.enumerate()) {
          if (c.text == renamed.text) await m.store.remove([c.loc]);
        }
        // In a channel the dates lie before the copies (SYNC-12.2-d).
        final copies = [...m.copies.messages];
        // The dates again, without the lost record.
        await plant(
          m,
          forged(a.ring, 0, [
            for (final x in net.messages)
              if (x.id != renamed.id && (x.text ?? x.fileName) != null)
                (
                  id: x.id,
                  date: x.date,
                  kind: x.text?.startsWith('μj1:') ?? false
                      ? MirrorKind.journal
                      : MirrorKind.part,
                  mark: mirrorMark(crypto, x.text, x.fileName),
                ),
          ]),
        );
        for (final c in copies) {
          m.copies.post(c.text, fileName: c.fileName, caption: c.caption);
        }
        await m.copies.deleteMessages([for (final c in copies) c.id]);
        final (e, r) = await m.restore();
        addTearDown(e.dispose);
        expect((r.approximate, r.recordsMissing), (false, true));
        expect(nodeRow(e.engine.sql, f)!['name'], 'f.txt');
      },
    );
  }

  test('a junk document named like a part does not replace it (second '
      'account)', () async {
    await a.snapshots.publish();
    await a.settle();
    final m = SimMirror(net, a, account: true);
    await m.copy();
    await m.loseMap();
    final part = m.copies.messages.firstWhere((x) => x.fileName != null);
    await m.copies.sendDocument(
      part.fileName!,
      Uint8List(10),
      caption: part.caption,
    );
    final r = await check(m);
    expect(r.snapshot, isNotNull);
  });
}

final class _Off implements Exception {}

/// [store] that fails at one step of a block: before the dates or the
/// copies are written, or before the map batch.
final class _Cut implements MirrorStore {
  _Cut(this.store, this.at);
  final MirrorStore store;
  final String at;

  @override
  Future<void> putDates(String name, String text) =>
      at == 'dates' ? throw _Off() : store.putDates(name, text);
  @override
  Future<int> stamp() => store.stamp();
  @override
  Future<List<MirrorCopy>> enumerate() => store.enumerate();
  @override
  Future<List<Object?>> copy(
    List<ChannelEntry> entries, {
    required Stream<List<int>> Function(ChannelEntry, Stream<List<int>>)
    checked,
  }) => at == 'copy' ? throw _Off() : store.copy(entries, checked: checked);
  @override
  Future<void> putMap(List<PartFile> parts) => throw _Off();

  @override
  Future<List<(String, String, Future<Uint8List> Function())>> mapParts() =>
      store.mapParts();

  @override
  dynamic noSuchMethod(Invocation i) => super.noSuchMethod(i);
}
