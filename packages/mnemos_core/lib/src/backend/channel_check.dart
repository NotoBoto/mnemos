/// Checks of the storage channel (INDEX_SYNC_SPEC.md 13, SYNC-13-b;
/// docs/ARCHITECTURE.md, section 2): a channel with auto-delete, protected
/// content, an active public name or without the rights Mnemos needs must
/// not receive writes.
library;

/// What is wrong with the channel.
enum ChannelProblem {
  /// A group or a forum, not a channel.
  notChannel,

  /// `message_auto_delete_time` is set: Telegram would erase the data.
  autoDelete,

  /// `has_protected_content`: no copies (mirror) and no saving.
  protectedContent,

  /// An active public name (SYNC-13-d): `keys.bin` is open to anyone, and
  /// the password to offline guessing by all. Fixed by making the channel
  /// private again.
  public,

  /// No right to post messages.
  cannotPost,

  /// No right to edit messages (captions, re-sealing; in a channel this
  /// right also pins).
  cannotEdit,

  /// No right to delete messages.
  cannotDelete,

  /// No right to pin. Writes go on; pinning is skipped and `keys.bin` and
  /// snapshots are found through the history (CRYPTO-4.3-f).
  cannotPin;

  /// Problems that stop writes; only [cannotPin] does not.
  bool get holdsWrites => this != cannotPin;
}

/// The state of the channel as the account sees it.
final class ChannelCheck {
  const ChannelCheck({
    this.isChannel = true,
    this.autoDeleteSeconds = 0,
    this.protectedContent = false,
    this.isPublic = false,
    this.canPost = true,
    this.canEdit = true,
    this.canDelete = true,
    this.canPin = true,
    this.isOwner = true,
  });

  /// A channel Mnemos made: everything allowed.
  static const fine = ChannelCheck();

  final bool isChannel;
  final int autoDeleteSeconds;
  final bool protectedContent;

  /// At least one active public name (`usernames.active_usernames`).
  final bool isPublic;
  final bool canPost;
  final bool canEdit;
  final bool canDelete;
  final bool canPin;

  /// The account owns the channel. Not a problem, but the owner of a
  /// foreign channel can delete it or take the rights away (requirements
  /// 3.2): the interface warns.
  final bool isOwner;

  /// SYNC-13-b, in a fixed order.
  List<ChannelProblem> get problems => [
    if (!isChannel) ChannelProblem.notChannel,
    if (autoDeleteSeconds != 0) ChannelProblem.autoDelete,
    if (protectedContent) ChannelProblem.protectedContent,
    if (isPublic) ChannelProblem.public,
    if (!canPost) ChannelProblem.cannotPost,
    if (!canEdit) ChannelProblem.cannotEdit,
    if (!canDelete) ChannelProblem.cannotDelete,
    if (!canPin) ChannelProblem.cannotPin,
  ];

  /// Writes must wait (SYNC-13-b).
  bool get holdsWrites => problems.any((p) => p.holdsWrites);
}

/// Backends that can check their channel implement this next to
/// `ChannelBackend` (like `AccountStatusSource`).
/// A [ChannelCheckSource] that checks again on its own (on signals of the
/// chat's settings or rights) lets the profile pace those checks through
/// its scheduler, so they wait out a FLOOD_WAIT pause (SYNC-13-f).
abstract interface class PacedChannelChecks {
  set checkPacer(
    Future<ChannelCheck> Function(Future<ChannelCheck> Function() check)? pacer,
  );
}

abstract interface class ChannelCheckSource {
  /// Asks Telegram now.
  Future<ChannelCheck> checkChannel();

  /// A new check after every change of the chat's settings or of the
  /// account's rights in it.
  Stream<ChannelCheck> get channelChecks;
}
