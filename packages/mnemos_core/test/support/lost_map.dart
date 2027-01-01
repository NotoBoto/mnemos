/// A mirror whose map is lost, and the restore from it (SYNC-12.2-b,
/// SYNC-12.2-d).
library;

import 'dart:convert';
import 'dart:typed_data';

import 'package:mnemos_core/mnemos_core.dart';
import 'package:sqlite3/sqlite3.dart';

import 'crypto_env.dart';
import 'sync_sim.dart';

/// A mirror of the channel [net] led by [a]: in a second account, where the
/// original ids are not in the names, or on a disk.
final class SimMirror {
  SimMirror(
    this.net,
    this.a, {
    this.account = false,
    InMemoryChannelBackend? copies,
  }) : copies = copies ?? InMemoryChannelBackend(chatId: -1003) {
    net.peers[this.copies.chatId] = this.copies;
    store = account
        ? ChannelMirrorStore(
            mirror: this.copies,
            source: net,
            mirrorChatId: this.copies.chatId,
          )
        : DiskMirrorStore(fs, source: net);
  }

  final SimNet net;
  final SimDevice a;
  final bool account;
  final Uint8List id = crypto.randomBytes(16);
  final fs = MemoryMirrorFileSystem();
  final InMemoryChannelBackend copies;
  late final MirrorStore store;

  Future<void> copy([MirrorStore? to]) async {
    await a.settle();
    copies.clock = net.clock;
    await MirrorCopier(
      engine: a.engine,
      source: net,
      store: to ?? (account ? store : DiskMirrorStore(fs, source: net)),
      mirrorId: id,
    ).run();
  }

  Future<void> _lose(bool Function(ChannelMessage) which, String dir) async {
    fs.files.removeWhere((k, _) => k.startsWith(dir));
    await copies.deleteMessages([
      for (final m in copies.messages)
        if (which(m)) m.id,
    ]);
  }

  Future<void> loseMap() => _lose(
    (m) =>
        openPartCaption(
          crypto: crypto,
          keys: a.ring,
          entry: ChannelEntry(
            id: m.id,
            date: m.date,
            fileName: m.fileName,
            caption: m.caption,
          ),
        )?.caption.type ==
        ObjectType.mirrorMap,
    'meta/map/',
  );

  Future<void> loseDates() =>
      _lose((m) => m.text?.startsWith('μd1:') ?? false, 'meta/dates/');

  /// The texts of the records of dates, oldest first (a disk: any order).
  List<String> get dates => [
    for (final m in copies.messages)
      if (m.text?.startsWith('μd1:') ?? false) m.text!,
    for (final MapEntry(:key, :value) in fs.files.entries)
      if (key.startsWith('meta/dates/')) utf8.decode(value),
  ];

  /// A new device restored from what is left.
  Future<(SimDevice, RestoredState)> restore() async {
    final (e, r, _) = await restoreView();
    return (e, r);
  }

  /// [keys]: of an older keys.bin, if the mirror has no newer one.
  Future<(SimDevice, RestoredState, MirrorView)> restoreView({
    KeyRing? keys,
  }) async {
    // Not the one the test has changed the files under (SYNC-12.2-c).
    final store = account ? this.store : DiskMirrorStore(fs);
    final contents = await readMirror(
      crypto: crypto,
      keys: keys ?? a.ring,
      store: store,
      lastKnownDate: net.clock,
    );
    final e = SimDevice(net, 'E');
    if (keys == null) e.enterPassword();
    final view = MirrorView(store, contents);
    final r = await restoreFromMirror(
      engine: e.engine,
      view: view,
      sqlite: sqlite3,
    );
    return (e, r, view);
  }
}
