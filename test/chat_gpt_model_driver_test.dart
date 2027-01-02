import 'dart:convert';
import 'dart:io';

import 'package:is_account_vocabulary/is_account_vocabulary.dart';
import 'package:is_chat_gpt_driver/is_chat_gpt_driver.dart';
import 'package:is_model_vocabulary/is_model_vocabulary.dart';
import 'package:is_outcome_vocabulary/is_outcome_vocabulary.dart';
import 'package:test/test.dart';

import 'token_reply_for_tests.dart';

void main() {
  final cam = Account.parse('cam-chatgpt')!;
  late HttpServer server;
  late Directory dir;
  late ChatGptPlans plans;
  final bodies = <String>[];

  setUp(() async {
    bodies.clear();
    server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    server.listen((request) async {
      // wire-ok: the fake routes by the path the driver asks for.
      if (request.uri.path == '/v1/models') {
        request.response.write('{"models":[]}');
        await request.response.close();
        return;
      }
      // This fake speaks HTTP only, so the driver falls back from a socket.
      if (WebSocketTransformer.isUpgradeRequest(request)) {
        request.response.statusCode = HttpStatus.notFound;
        await request.response.close();
        return;
      }
      bodies.add(await utf8.decoder.bind(request).join());
      for (final event in [
        {'type': 'response.output_text.delta', 'delta': 'Hel'},
        {'type': 'response.output_text.delta', 'delta': 'lo'},
        {
          'type': 'response.completed',
          'response': {'output': <Object>[]},
        },
      ]) {
        request.response.write('data: ${jsonEncode(event)}\n\n');
      }
      await request.response.close();
    });
    dir = await Directory.systemTemp.createTemp('model-driver');
    plans = ChatGptPlans({
      cam: CredentialFile(
        File('${dir.path}/cam-chatgpt'),
        credentialFor(access: 'the-access-token', now: DateTime.now()),
        refresh: (_) => fail('refreshed'),
      ),
    }, endpoint: Uri.parse('http://127.0.0.1:${server.port}/v1/responses'));
  });

  tearDown(() async {
    plans.close();
    await server.close(force: true);
    await dir.delete(recursive: true);
  });

  /// Asks at [effort]: what came of it, and each text handed on.
  Future<(Outcome<ModelOutput>, List<String>)> ask(Effort? effort) async {
    final texts = <String>[];
    final outcome = await asksThrough(plans)(
      cam,
      ModelName.parse('gpt-6.1-sol')!,
      'You are Cam.',
      ModelRequest(tools: const [], items: const [UserSaid('Hi')]),
      effort: effort,
      onText: texts.add,
      onTextRetracted: () => fail('took text back'),
    );
    return (outcome, texts);
  }

  test('sends the model, the effort and the texts, and hands on each part of '
      'the reply', () async {
    final (outcome, texts) = await ask(Effort.xhigh);
    expect((outcome as Ran<ModelOutput>).output.text, 'Hello');
    expect(texts, ['Hel', 'lo']);
    expect(bodies, hasLength(1));
    expect(bodies.single, contains('"model":"gpt-6.1-sol"'));
    expect(bodies.single, contains('"instructions":"You are Cam."'));
    expect(bodies.single, contains('"reasoning":{"effort":"xhigh"}'));
  });

  test('sends no effort when given none', () async {
    await ask(null);
    expect(bodies.single, isNot(contains('reasoning"')));
  });
}
