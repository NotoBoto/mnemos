/// The second Telegram account of a mirror (INDEX_SYNC_SPEC.md 12.4,
/// SYNC-12.4-a; INVARIANTS.md #36). The second account is logged in only
/// for the setup and for a restore; its session is not kept on the device
/// while it only holds the mirror: every step here ends with `logOut`.
library;

import 'dart:typed_data';

import 'package:mnemos_core/mnemos_core.dart';

import '../client.dart';
import 'td_errors.dart';
import 'tdlib_channel_backend.dart';

/// The second account has no cloud password (2FA): no mirror is made
/// (INVARIANTS.md #36).
final class MirrorNeedsCloudPassword implements Exception {
  const MirrorNeedsCloudPassword();
  @override
  String toString() => 'MirrorNeedsCloudPassword';
}

/// The main account did not get exactly the right to post.
final class MirrorRightsMismatch implements Exception {
  const MirrorRightsMismatch();
  @override
  String toString() => 'MirrorRightsMismatch';
}

/// Rights of the main account in the mirror channel: posting only.
const TdObject postOnlyRights = {
  '@type': 'chatAdministratorRights',
  'can_manage_chat': false,
  'can_change_info': false,
  'can_post_messages': true,
  'can_edit_messages': false,
  'can_delete_messages': false,
  'can_invite_users': false,
  'can_restrict_members': false,
  'can_pin_messages': false,
  'can_manage_topics': false,
  'can_promote_members': false,
  'can_manage_video_chats': false,
  'can_post_stories': false,
  'can_edit_stories': false,
  'can_delete_stories': false,
  'can_manage_direct_messages': false,
  'can_manage_tags': false,
  'can_send_welcome_messages': false,
  'is_anonymous': false,
};

/// Requests of the second account on its own TDLib [client] (logged in
/// by the user: codes and passwords are typed by the user).
final class MirrorAccount {
  MirrorAccount(this.client);

  final TdClient client;

  Future<TdObject> _call(TdObject request) async {
    try {
      return await client.send(request);
    } on TdError catch (e) {
      throw channelErrorOf(e);
    }
  }

  /// Whether the account has a cloud password.
  Future<bool> hasCloudPassword() async =>
      (await _call({'@type': 'getPasswordState'}))['has_password'] == true;

  TdObject _member(int userId) => {
    '@type': 'messageSenderUser',
    'user_id': userId,
  };

  /// The status of [userId] in [chatId].
  Future<TdObject> memberStatus(int chatId, int userId) async =>
      (await _call({
            '@type': 'getChatMember',
            'chat_id': chatId,
            'member_id': _member(userId),
          }))['status']
          as TdObject;

  /// Whether [userId] is an administrator of [chatId] with exactly
  /// [postOnlyRights]: every right the server reports counts, also one
  /// [postOnlyRights] does not name yet (a newer TDLib), so any right
  /// other than posting makes it false (SYNC-12.4-a).
  Future<bool> isPostOnlyAdmin(int chatId, int userId) async {
    final s = await memberStatus(chatId, userId);
    if (s['@type'] != 'chatMemberStatusAdministrator') return false;
    final rights = (s['rights'] as Map?) ?? const {};
    for (final key in {...postOnlyRights.keys, ...rights.keys}) {
      if (key == '@type') continue;
      if ((rights[key] ?? false) != (postOnlyRights[key] ?? false)) {
        return false;
      }
    }
    return true;
  }

  /// Whether [userId] is no longer an administrator of [chatId].
  Future<bool> isNotAdmin(int chatId, int userId) async {
    final s = (await memberStatus(chatId, userId))['@type'];
    return s != 'chatMemberStatusAdministrator' &&
        s != 'chatMemberStatusCreator';
  }

  /// Removes [userId] from the administrators and bans it from [chatId]
  /// (SYNC-12.6-c: a stolen old account must not come back in).
  Future<void> removeMember(int chatId, int userId) => _call({
    '@type': 'setChatMemberStatus',
    'chat_id': chatId,
    'member_id': _member(userId),
    'status': {'@type': 'chatMemberStatusBanned', 'banned_until_date': 0},
  });

  Future<void> logOut() async {
    try {
      await client.send({'@type': 'logOut'});
    } on TdError {
      // Already logged out or closed: the session is gone either way.
    }
  }

  /// SYNC-12.4-a, the setup in order: cloud password → a new channel →
  /// the main account [mainUserId] its administrator with posting only →
  /// checked with `getChatMember` → `logOut`, also when a step fails.
  /// Returns the target of `mirror.set` (CBOR `{chat: id}`).
  Future<Uint8List> setUp({
    required int mainUserId,
    String title = 'Mnemos mirror',
  }) async {
    try {
      if (!await hasCloudPassword()) throw const MirrorNeedsCloudPassword();
      final chatId = await createStorageChannel(client, title);
      await _call({
        '@type': 'setChatMemberStatus',
        'chat_id': chatId,
        'member_id': _member(mainUserId),
        'status': {
          '@type': 'chatMemberStatusAdministrator',
          'can_be_edited': true,
          'rights': postOnlyRights,
        },
      });
      if (!await isPostOnlyAdmin(chatId, mainUserId)) {
        throw const MirrorRightsMismatch();
      }
      return cborEncode({'chat': chatId});
    } finally {
      await logOut();
    }
  }

  /// SYNC-12.6-c, before a switch into the mirror channel: the old main
  /// account [oldUserId] is removed and the removal is checked. Returns
  /// whether it is out (then `ChannelSwitch.oldAdminRemoved` is true).
  /// The session stays: the restore goes on with it.
  Future<bool> removeOldMain({
    required int chatId,
    required int oldUserId,
  }) async {
    await removeMember(chatId, oldUserId);
    return isNotAdmin(chatId, oldUserId);
  }
}

/// The chat id of a `mirror.set` target (`{chat: id}`), or null.
int? mirrorTargetChat(Uint8List? target) {
  if (target == null) return null;
  try {
    final v = cborDecode(target);
    if (v is Map && v.length == 1 && v['chat'] is int) return v['chat'] as int;
  } on MnemosCryptoException {
    return null;
  }
  return null;
}
