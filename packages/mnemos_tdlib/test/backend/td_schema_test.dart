import 'dart:io';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:mnemos_tdlib/mnemos_tdlib.dart';

import 'fake_telegram.dart';
import 'td_schema.dart';

/// The schema check of the fake TDLib (live run 15.12.2026: a document
/// sent in the pre-1.8.71 form passed the fake and failed in Telegram).
void main() {
  final schema = TdSchema.excerpt();

  Map<String, dynamic> send(Map<String, dynamic> content) => {
    '@type': 'sendMessage',
    'chat_id': -1001,
    'input_message_content': content,
  };

  const file = {'@type': 'inputFileLocal', 'path': 'x.bin'};

  test('the pre-1.8.71 document is refused, the 1.8.71 one taken', () {
    // What TdlibChannelBackend sent before the fix.
    expect(
      schema.check(
        send({
          '@type': 'inputMessageDocument',
          'document': file,
          'disable_content_type_detection': true,
        }),
      ),
      contains('has no field disable_content_type_detection'),
    );
    // Only the wrapper missing: the file where an inputDocument goes.
    expect(
      schema.check(send({'@type': 'inputMessageDocument', 'document': file})),
      contains('inputFileLocal is not a inputDocument'),
    );
    // The wrapper without a file: what TDLib calls «InputFile is not
    // specified».
    expect(
      schema.check(
        send({
          '@type': 'inputMessageDocument',
          'document': {'@type': 'inputDocument'},
        }),
      ),
      contains('InputFile must not be null'),
    );
    expect(
      schema.check(
        send({
          '@type': 'inputMessageDocument',
          'document': {
            '@type': 'inputDocument',
            'document': file,
            'disable_content_type_detection': true,
          },
          'caption': {
            '@type': 'formattedText',
            'text': 'c',
            'entities': <Object>[],
          },
        }),
      ),
      isNull,
    );
  });

  test('unknown functions, constructors of another type and wrong '
      'primitives are refused', () {
    expect(schema.check({'@type': 'sendMessages'}), contains('unknown'));
    expect(
      schema.check(send({'@type': 'inputMessageText', 'text': 'plain'})),
      contains('expected an object'),
    );
    expect(
      schema.check(send({'@type': 'formattedText', 'text': 'x'})),
      contains('is not a InputMessageContent'),
    );
    expect(
      schema.check({'@type': 'getMessage', 'chat_id': '1', 'message_id': 2}),
      contains('expected int53'),
    );
    expect(
      schema.check({
        '@type': 'setChatMemberStatus',
        'chat_id': 1,
        'member_id': {'@type': 'messageSenderUser', 'user_id': 2},
        'status': {
          '@type': 'chatMemberStatusAdministrator',
          'custom_title': '', // Moved to chatMember.tag before 1.8.71.
          'rights': {'@type': 'chatAdministratorRights'},
        },
      }),
      contains('has no field custom_title'),
    );
  });

  test('the backend sends documents through the checked fake the way the '
      'app does (sendPart, replaceDocument)', () async {
    final tg = FakeTelegram();
    final td = TdJson.custom(tg, () async => tg);
    final client = await td.createClient();
    final temp = await Directory.systemTemp.createTemp('mnemos-td-schema');
    final backend = await TdlibChannelBackend.open(
      client,
      chatId: tg.chatId,
      tempDir: Directory('${temp.path}${Platform.pathSeparator}upload-tmp'),
    );
    try {
      final part = Uint8List.fromList(List.filled(100, 7));
      final sent = await backend.sendPart(
        'p.bin',
        part.length,
        Stream.value(part),
        caption: () async => 'cap',
      );
      await backend.replaceDocument(sent.id, 'k.bin', part, caption: 'c2');
      expect(await backend.downloadDocument(sent.id), part);
    } finally {
      await backend.close();
      await td.dispose();
      await temp.delete(recursive: true);
    }
    expect(tg.schemaErrors, isEmpty);
  });

  test('answers of the fake are checked too: type of the result, known '
      'fields', () {
    // The fake answered readFilePart with a `filePart` before this check.
    expect(
      schema.checkAnswer({
        '@type': 'filePart',
        'data': '',
      }, function: 'readFilePart'),
      contains('unknown constructor filePart'),
    );
    expect(
      schema.checkAnswer({'@type': 'file', 'id': 1}, function: 'readFilePart'),
      contains('is not a Data'),
    );
    expect(
      schema.checkAnswer({
        '@type': 'data',
        'data': '',
      }, function: 'readFilePart'),
      isNull,
    );
    expect(
      schema.checkAnswer({
        '@type': 'error',
        'code': 400,
        'message': 'x',
      }, function: 'readFilePart'),
      isNull,
    );
    expect(
      schema.checkAnswer({'@type': 'message', 'id': 1, 'pinned': true}),
      contains('has no field pinned'),
    );
  });

  test('setTdlibParameters of a session has the 1.8.71 shape', () {
    const config = TdlibSessionConfig(
      account: DevAccount(label: 'main test', userId: 1, testDc: true),
      dataDir: 'D',
      apiId: 1,
      apiHash: 'h',
    );
    expect(schema.check(config.parameters()), isNull);
  });

  // The committed excerpt is the pinned td_api.tl, cut again: run with
  // MNEMOS_TD_API_TL=<path to td_api.tl of the pinned commit>.
  final full = Platform.environment['MNEMOS_TD_API_TL'];
  test('td_api_excerpt.tl is cut from td_api.tl of $tdlibCommit', () {
    final text = File(full!).readAsStringSync().replaceAll('\r\n', '\n');
    expect(
      excerptFile().readAsStringSync().replaceAll('\r\n', '\n'),
      cutExcerpt(text, excerptNames),
    );
  }, skip: full == null ? 'MNEMOS_TD_API_TL is not set' : false);

  test('the excerpt names its commit, the one tools/tdlib.version pins', () {
    final version = File(
      '../../tools/tdlib.version'.replaceAll('/', Platform.pathSeparator),
    ).readAsStringSync();
    expect(version, contains('TDLIB_COMMIT=$tdlibCommit'));
    expect(excerptFile().readAsStringSync(), contains(tdlibCommit));
  });
}
