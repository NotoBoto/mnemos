/// The fragment of a share link (SHARING_SPEC.md 5.1, SHARE-5.1-a):
/// `<invite>.<msg_id>.k.<MfK>` or
/// `<invite>.<msg_id>.p.<salt>.<opslimit>.<memlimit>.<wrapped>`.
///
/// Parsing is strict (one text form per link) and checks the password
/// parameters before anything else can run Argon2id (CRYPTO-11-b,
/// INVARIANTS.md rule 2).
library;

import 'dart:typed_data';

import '../crypto/envelope.dart' show decodeBase64UrlStrict;
import '../crypto/errors.dart';
import '../crypto/link_key.dart';
import '../format/cbor.dart' show cborMaxInt;

final _invite = RegExp(r'^[A-Za-z0-9_-]{1,64}$');
final _decimal = RegExp(r'^(0|[1-9][0-9]*)$');

/// A parsed link fragment. Exactly one of [manifestKey] and [password] is
/// set.
final class ShareLinkFragment {
  ShareLinkFragment.plain({
    required this.invite,
    required this.msgId,
    required Uint8List this.manifestKey,
  }) : password = null {
    _check();
  }

  ShareLinkFragment.password({
    required this.invite,
    required this.msgId,
    required PasswordLinkPart this.password,
  }) : manifestKey = null {
    _check();
  }

  final String invite;
  final int msgId;

  /// MfK of a plain link (32 bytes).
  final Uint8List? manifestKey;

  /// Parameters and wrapped MfK of a password link.
  final PasswordLinkPart? password;

  void _check() {
    if (!_invite.hasMatch(invite)) _bad('invite');
    if (msgId < 1 || msgId > cborMaxInt) _bad('msg_id');
    if (manifestKey != null && manifestKey!.length != 32) _bad('key');
  }

  /// The fragment text (without `#`).
  String encode() {
    final head = '$invite.$msgId';
    final p = password;
    if (p == null) return '$head.k.${_b64(manifestKey!)}';
    return '$head.p.${_b64(p.params.salt)}.${p.params.opsLimit}.'
        '${p.params.memLimitKiB}.${_b64(p.wrapped)}';
  }

  /// Strict parsing (SHARE-5.1-a). Throws [MalformedDataException].
  static ShareLinkFragment parse(String fragment) {
    final f = fragment.split('.');
    if (f.length < 4) _bad('field count');
    final invite = f[0];
    final msgId = _number(f[1], 'msg_id');
    switch (f[2]) {
      case 'k':
        if (f.length != 4) _bad('field count');
        final key = _unb64(f[3], 32, 'key');
        return ShareLinkFragment.plain(
          invite: invite,
          msgId: msgId,
          manifestKey: key,
        );
      case 'p':
        if (f.length != 7) _bad('field count');
        final salt = _unb64(f[3], 16, 'salt');
        final ops = _number(f[4], 'opslimit', digits: 10);
        final mem = _number(f[5], 'memlimit', digits: 10);
        // CRYPTO-11-b: bounds before anything else (LinkKdfParams checks).
        final params = LinkKdfParams(
          salt: salt,
          opsLimit: ops,
          memLimitKiB: mem,
        );
        final wrapped = _unb64(f[6], 72, 'wrapped');
        return ShareLinkFragment.password(
          invite: invite,
          msgId: msgId,
          password: PasswordLinkPart(params, wrapped),
        );
      default:
        _bad('key kind');
    }
  }
}

/// `p.` part of a password link.
final class PasswordLinkPart {
  PasswordLinkPart(this.params, this.wrapped) {
    if (wrapped.length != 72) _bad('wrapped');
  }

  final LinkKdfParams params;
  final Uint8List wrapped;
}

Never _bad(String what) => throw MalformedDataException('link fragment: $what');

/// Decimal without sign or leading zeros, at most 2^53 − 1 (16 digits);
/// `opslimit` and `memlimit` at most 10 digits (SHARE-5.1-a).
int _number(String s, String what, {int digits = 16}) {
  if (s.length > digits || !_decimal.hasMatch(s)) _bad(what);
  final v = int.parse(s);
  if (v > cborMaxInt) _bad(what);
  return v;
}

Uint8List _unb64(String s, int length, String what) {
  final Uint8List b;
  try {
    b = decodeBase64UrlStrict(s);
  } on MalformedDataException {
    _bad(what);
  }
  if (b.length != length) _bad(what);
  return b;
}

String _b64(Uint8List b) {
  const a = 'ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-_';
  final out = StringBuffer();
  for (var i = 0; i < b.length; i += 3) {
    final n = b.length - i;
    final x =
        (b[i] << 16) | ((n > 1 ? b[i + 1] : 0) << 8) | (n > 2 ? b[i + 2] : 0);
    out
      ..write(a[(x >> 18) & 63])
      ..write(a[(x >> 12) & 63]);
    if (n > 1) out.write(a[(x >> 6) & 63]);
    if (n > 2) out.write(a[x & 63]);
  }
  return out.toString();
}
