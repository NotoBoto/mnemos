/// The TDLib request schema the tests hold the backend to: an excerpt of
/// `td_api.tl` of the pinned TDLib commit (`td_api_excerpt.tl`), and a
/// checker that answers requests the way TDLib's JSON interface reads them.
///
/// Why (live run 15.12.2026): TDLib ignores fields it does not know and
/// reads a missing object as null, so a request in an old format is not
/// refused when parsed but fails later («InputFile is not specified»). The
/// fake accepted any shape. Now every request the fake gets is checked
/// here: an unknown field, an object of the wrong type or a missing object
/// the schema does not allow to be null is an error.
library;

import 'dart:io';

/// TDLib commit the excerpt is cut from (`tools/tdlib.version`).
const tdlibCommit = 'b04fce43724cbbe58646f8a1966bb8fc9c3c2a6d';

/// Everything the TDLib code of `mnemos_tdlib` sends: functions and the
/// constructors of their arguments. A request that uses anything else is
/// refused by [TdSchema.check] until its line is added here and the
/// excerpt is cut again (`tool/td_api_excerpt.dart`).
const excerptNames = [
  // Constructors.
  'formattedText',
  'linkPreviewOptions',
  'inputFileLocal',
  'inputDocument',
  'inputMessageText',
  'inputMessageDocument',
  'searchMessagesFilterPinned',
  'messageSenderUser',
  'chatAdministratorRights',
  'chatMemberStatusAdministrator',
  'chatMemberStatusBanned',
  'chatListMain',
  'chatListArchive',
  'accountTtl',
  // What the fake answers and pushes (checked with checkAnswer).
  'ok',
  'error',
  'message',
  'messages',
  'foundChatMessages',
  'messageText',
  'messageDocument',
  'document',
  'file',
  'data',
  'chat',
  'chatInviteLink',
  'session',
  'sessions',
  'passwordState',
  'chatMember',
  'chatMemberStatusLeft',
  'user',
  'optionValueString',
  'messageSendingStatePending',
  'updateNewMessage',
  'updateMessageSendSucceeded',
  'updateMessageSendFailed',
  'updateAuthorizationState',
  'updateFreezeState',
  'updateConnectionState',
  'connectionStateWaitingForNetwork',
  'connectionStateConnectingToProxy',
  'connectionStateConnecting',
  'connectionStateUpdating',
  'connectionStateReady',
  'authorizationStateReady',
  'authorizationStateClosed',
  'authorizationStateLoggingOut',
  'authorizationStateWaitPhoneNumber',
  'authorizationStateWaitTdlibParameters',
  'authorizationStateWaitCode',
  'authorizationStateWaitPassword',
  'authorizationStateWaitOtherDeviceConfirmation',
  'authorizationStateWaitRegistration',
  'authorizationStateWaitEmailAddress',
  'authenticationCodeInfo',
  'authenticationCodeTypeTelegramMessage',
  'authenticationCodeTypeSms',
  'authenticationCodeTypeSmsWord',
  'resendCodeReasonUserRequest',
  'chats',
  'chatTypeSupergroup',
  'supergroup',
  // SYNC-13-d: the public names of a supergroup (review A of PR 106, 3).
  'usernames',
  'chatMemberStatusCreator',
  'chatMemberStatusMember',
  'updateChatMessageAutoDeleteTime',
  'updateChatHasProtectedContent',
  'updateSupergroup',
  // SYNC-13-d: asked for only to keep it in TDLib's memory (live check of
  // a public channel, user check 19.12.2026).
  'supergroupFullInfo',
  // Functions.
  'setTdlibParameters',
  'setAuthenticationPhoneNumber',
  'checkAuthenticationCode',
  'checkAuthenticationPassword',
  'getPasswordState',
  'logOut',
  'close',
  'getMe',
  'getChat',
  'getMessage',
  'getMessages',
  'getChatHistory',
  'searchChatMessages',
  'sendMessage',
  'forwardMessages',
  'deleteMessages',
  'editMessageMedia',
  'editMessageCaption',
  'openChat',
  'closeChat',
  'createNewSupergroupChat',
  'pinChatMessage',
  'unpinChatMessage',
  'setChatMemberStatus',
  'getChatMember',
  'createChatInviteLink',
  'downloadFile',
  'readFilePart',
  'deleteFile',
  'getActiveSessions',
  'terminateSession',
  'getOption',
  'setLogVerbosityLevel',
  'getSupergroup',
  'getSupergroupFullInfo',
  'requestQrCodeAuthentication',
  'resendAuthenticationCode',
  'getChats',
  'loadChats',
  'getAccountTtl',
  'setAccountTtl',
  'deleteChat',
];

/// The excerpt file next to this one.
File excerptFile() => File(
  '${Directory.current.path}/test/backend/td_api_excerpt.tl'.replaceAll(
    '/',
    Platform.pathSeparator,
  ),
);

final class TdField {
  TdField(this.name, this.type, {required this.nullable});
  final String name;
  final String type;

  /// The docs allow null («pass null», «may be null», «can be null»).
  final bool nullable;
}

final class TdConstructor {
  TdConstructor(this.name, this.fields, this.result, {required this.function});
  final String name;
  final List<TdField> fields;
  final String result;
  final bool function;
}

/// One declaration with its doc lines, as written in `td_api.tl`.
final class _Block {
  _Block(this.name, this.text, {required this.function});
  final String name;
  final String text;
  final bool function;
}

List<_Block> _blocks(String tl) {
  final out = <_Block>[];
  var docs = <String>[];
  var functions = false;
  for (final raw in tl.split('\n')) {
    final line = raw.trimRight();
    if (line == '---functions---') {
      functions = true;
      docs = [];
    } else if (line == '---types---') {
      functions = false;
      docs = [];
    } else if (line.startsWith('//')) {
      docs.add(line);
    } else if (line.isEmpty || line.startsWith('#')) {
      docs = [];
    } else {
      final name = line.split(' ').first;
      out.add(_Block(name, [...docs, line].join('\n'), function: functions));
      docs = [];
    }
  }
  return out;
}

/// Cuts the blocks of [names] out of the full `td_api.tl` [full], in the
/// order of the file, types first.
String cutExcerpt(String full, List<String> names) {
  final wanted = names.toSet();
  final blocks = [
    for (final b in _blocks(full))
      if (wanted.contains(b.name)) b,
  ];
  final missing = wanted.difference({for (final b in blocks) b.name});
  if (missing.isNotEmpty) {
    throw StateError('not in td_api.tl: ${missing.join(', ')}');
  }
  final sb = StringBuffer()
    ..writeln('# Excerpt of td/generate/scheme/td_api.tl, TDLib commit')
    ..writeln('# $tdlibCommit (Boost Software License 1.0).')
    ..writeln(
      '# Cut by packages/mnemos_tdlib/tool/td_api_excerpt.dart; read by',
    )
    ..writeln('# test/backend/td_schema.dart. Do not edit by hand.')
    ..writeln();
  for (final b in blocks.where((b) => !b.function)) {
    sb
      ..writeln(b.text)
      ..writeln();
  }
  sb
    ..writeln('---functions---')
    ..writeln();
  for (final b in blocks.where((b) => b.function)) {
    sb
      ..writeln(b.text)
      ..writeln();
  }
  return sb.toString();
}

/// Param docs of a block: `@name text` pairs of its `//` lines.
Map<String, String> _paramDocs(String block) {
  final docs = block
      .split('\n')
      .where((l) => l.startsWith('//'))
      .map((l) => l.substring(2))
      .join(' ');
  return {
    for (final m in RegExp(r'@(\w+) ([^@]*)').allMatches(docs))
      m.group(1)!: m.group(2)!,
  };
}

final _nullableDoc = RegExp(r'pass null|may be null|can be null');

const _primitives = {
  'int32',
  'int53',
  'int64',
  'double',
  'string',
  'bytes',
  'Bool',
};

final class TdSchema {
  TdSchema._(this.byName);

  final Map<String, TdConstructor> byName;

  factory TdSchema.parse(String tl) {
    final byName = <String, TdConstructor>{};
    for (final b in _blocks(tl)) {
      final docs = _paramDocs(b.text);
      final decl = b.text.split('\n').last;
      final eq = decl.lastIndexOf(' = ');
      final parts = decl.substring(0, eq).split(' ');
      final result = decl.substring(eq + 3).replaceAll(';', '').trim();
      byName[b.name] = TdConstructor(
        b.name,
        [
          for (final p in parts.skip(1))
            TdField(
              p.substring(0, p.indexOf(':')),
              p.substring(p.indexOf(':') + 1),
              nullable: _nullableDoc.hasMatch(
                docs[p.substring(0, p.indexOf(':'))] ?? '',
              ),
            ),
        ],
        result,
        function: b.function,
      );
    }
    return TdSchema._(byName);
  }

  static TdSchema? _excerpt;

  /// The schema of the committed excerpt.
  static TdSchema excerpt() =>
      _excerpt ??= TdSchema.parse(excerptFile().readAsStringSync());

  /// What is wrong with [request] as a TDLib function call, or null.
  String? check(Map<String, dynamic> request) {
    final type = request['@type'];
    final f = byName[type];
    if (f == null || !f.function) {
      return 'unknown function $type (not in td_api_excerpt.tl)';
    }
    return _object(request, f, type as String, strict: true);
  }

  /// What is wrong with [object], an answer to [function] (null: an
  /// update) the fake gives back: its constructor must be in the schema,
  /// of the result type of [function] (or `error`), with only fields the
  /// schema has. Missing fields are fine: the fake fills in what the code
  /// reads.
  String? checkAnswer(Map<String, dynamic> object, {String? function}) {
    final type = object['@type'] as String?;
    final c = byName[type];
    if (c == null || c.function) {
      return 'answer: unknown constructor $type (not in td_api_excerpt.tl)';
    }
    if (function != null && type != 'error') {
      final f = byName[function];
      if (f != null && f.result != c.result) {
        return 'answer: $type is not a ${f.result} ($function)';
      }
    }
    return _object(object, c, 'answer $type', strict: false);
  }

  String? _object(
    Map<String, dynamic> o,
    TdConstructor c,
    String path, {
    required bool strict,
  }) {
    final names = {for (final f in c.fields) f.name};
    for (final key in o.keys) {
      if (key == '@type' || key == '@extra' || key == '@client_id') continue;
      if (!names.contains(key)) {
        return '$path: ${c.name} has no field $key';
      }
    }
    for (final f in c.fields) {
      final e = _value(
        o[f.name],
        f.type,
        '$path.${f.name}',
        f.nullable || !strict,
        strict,
      );
      if (e != null) return e;
    }
    return null;
  }

  String? _value(
    Object? v,
    String type,
    String path,
    bool nullable,
    bool strict,
  ) {
    if (type.startsWith('vector<')) {
      if (v == null) return null; // An empty vector.
      if (v is! List) return '$path: expected a list';
      final inner = type.substring(7, type.length - 1);
      for (var i = 0; i < v.length; i++) {
        final e = _value(v[i], inner, '$path[$i]', !strict, strict);
        if (e != null) return e;
      }
      return null;
    }
    if (_primitives.contains(type)) {
      if (v == null) return null; // TDLib reads the default.
      final ok = switch (type) {
        'Bool' => v is bool,
        'string' || 'bytes' => v is String,
        'int64' => v is int || (v is String && int.tryParse(v) != null),
        'double' => v is num,
        _ => v is int,
      };
      return ok ? null : '$path: expected $type, got ${v.runtimeType}';
    }
    // An object: a bare type names its constructor (lowercase), a boxed
    // type (uppercase) takes any constructor of that result type.
    if (v == null) {
      return nullable ? null : '$path: $type must not be null';
    }
    if (v is! Map<String, dynamic>) return '$path: expected an object';
    final bare = type[0] == type[0].toLowerCase();
    final t = (v['@type'] ?? (bare ? type : null)) as String?;
    if (t == null) return '$path: $type without @type';
    final c = byName[t];
    if (c == null || c.function) {
      return '$path: unknown constructor $t (not in td_api_excerpt.tl)';
    }
    if (bare ? t != type : c.result != type) {
      return '$path: $t is not a $type';
    }
    return _object(v, c, '$path($t)', strict: strict);
  }
}
