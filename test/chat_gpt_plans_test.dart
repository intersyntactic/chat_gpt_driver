import 'dart:convert';
import 'dart:io';

import 'package:is_chat_gpt_driver/is_chat_gpt_driver.dart';
import 'package:is_model_vocabulary/is_model_vocabulary.dart';
import 'package:is_outcome_vocabulary/is_outcome_vocabulary.dart';
import 'package:test/test.dart';

import 'token_reply_for_tests.dart';

void main() {
  test('a whole reply is kept when the context-window lookup outlasts the '
      'call\'s limit', () async {
    final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    addTearDown(() => server.close(force: true));
    server.listen((request) async {
      // wire-ok: the fake routes by the path the driver asks for.
      if (request.uri.path == '/v1/models') {
        await Future<void>.delayed(const Duration(seconds: 3));
        request.response.write(
          '{"models":[{"slug":"gpt-6.1-sol","context_window":500000}]}',
        );
        await request.response.close();
        return;
      }
      await request.drain<void>();
      final event = {
        'type': 'response.completed',
        'response': {
          'output': [
            {
              'type': 'message',
              'content': [
                {'type': 'output_text', 'text': 'Hello'},
              ],
            },
          ],
        },
      };
      request.response.write('data: ${jsonEncode(event)}\n\n');
      await request.response.close();
    });
    final dir = await Directory.systemTemp.createTemp('plans');
    addTearDown(() => dir.delete(recursive: true));
    final cam = ModelSignInName.parse('cam-chatgpt')!;
    final plans = ChatGptPlans(
      {
        cam: SignInFile(
          File('${dir.path}/cam-chatgpt'),
          signInFor(access: 'the-access-token', now: DateTime.now()),
          refresh: (_) => fail('refreshed'),
        ),
      },
      endpoint: Uri.parse('http://127.0.0.1:${server.port}/v1/responses'),
      limit: const Duration(seconds: 1),
    );
    final outcome = await plans.ask(
      cam,
      ModelName.parse('gpt-6.1-sol')!,
      'You are Cam.',
      '[{"role":"user","content":"Hi"}]',
      effort: null,
    );
    final reply = (outcome as Ran<ModelReply>).output;
    expect(reply.text, 'Hello');
  });

  test('a failed call is answered without waiting for the context-window '
      'lookup', () async {
    final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    addTearDown(() => server.close(force: true));
    server.listen((request) async {
      // wire-ok: the fake routes by the path the driver asks for.
      if (request.uri.path == '/v1/models') {
        await Future<void>.delayed(const Duration(seconds: 5));
        request.response.write('{"models":[]}');
        await request.response.close();
        return;
      }
      await request.drain<void>();
      request.response
        ..statusCode = 429
        ..write('{"error":{"code":"rate_limited","message":"slow down"}}');
      await request.response.close();
    });
    final dir = await Directory.systemTemp.createTemp('plans');
    addTearDown(() => dir.delete(recursive: true));
    final cam = ModelSignInName.parse('cam-chatgpt')!;
    final plans = ChatGptPlans({
      cam: SignInFile(
        File('${dir.path}/cam-chatgpt'),
        signInFor(access: 'the-access-token', now: DateTime.now()),
        refresh: (_) => fail('refreshed'),
      ),
    }, endpoint: Uri.parse('http://127.0.0.1:${server.port}/v1/responses'));
    final clock = Stopwatch()..start();
    final outcome = await plans.ask(
      cam,
      ModelName.parse('gpt-6.1-sol')!,
      'You are Cam.',
      '[{"role":"user","content":"Hi"}]',
      effort: null,
    );
    expect((outcome as StoppedPartway).why, contains('HTTP 429'));
    expect(clock.elapsed, lessThan(const Duration(seconds: 3)));
  });
}
