import 'dart:convert';
import 'dart:io';

import 'package:is_account_vocabulary/is_account_vocabulary.dart';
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
    final cam = Account.parse('cam-chatgpt')!;
    final plans = ChatGptPlans(
      {
        cam: CredentialFile(
          File('${dir.path}/cam-chatgpt'),
          credentialFor(access: 'the-access-token', now: DateTime.now()),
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
      ModelRequest(tools: const [], items: const [UserSaid('Hi')]),
      effort: null,
    );
    final reply = (outcome as Ran<ModelOutput>).output;
    expect(reply.text, 'Hello');
    expect(reply.planUsage, isNull, reason: 'no rate-limit headers came');
  });

  test('a reply carries the plan usage its response headers report', () async {
    final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    addTearDown(() => server.close(force: true));
    server.listen((request) async {
      // wire-ok: the fake routes by the path the driver asks for.
      if (request.uri.path == '/v1/models') {
        request.response.write('{"models":[]}');
        await request.response.close();
        return;
      }
      await request.drain<void>();
      request.response.headers
        ..set('x-codex-primary-used-percent', '12.5')
        ..set('x-codex-primary-window-minutes', '300')
        ..set('x-codex-primary-reset-at', '1765700000')
        ..set('x-codex-secondary-used-percent', '40')
        ..set('x-codex-secondary-window-minutes', '10080');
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
    final cam = Account.parse('cam-chatgpt')!;
    final plans = ChatGptPlans({
      cam: CredentialFile(
        File('${dir.path}/cam-chatgpt'),
        credentialFor(access: 'the-access-token', now: DateTime.now()),
        refresh: (_) => fail('refreshed'),
      ),
    }, endpoint: Uri.parse('http://127.0.0.1:${server.port}/v1/responses'));
    final outcome = await plans.ask(
      cam,
      ModelName.parse('gpt-6.1-sol')!,
      'You are Cam.',
      ModelRequest(tools: const [], items: const [UserSaid('Hi')]),
      effort: null,
    );
    final reply = (outcome as Ran<ModelOutput>).output;
    expect(
      reply.planUsage,
      PlanUsage.of(
        status: null,
        windows: [
          PlanWindow.of(
            length: const Duration(hours: 5),
            used: 0.125,
            resetsAt: DateTime.fromMillisecondsSinceEpoch(
              1765700000 * 1000,
              isUtc: true,
            ),
          ),
          PlanWindow.of(
            length: const Duration(days: 7),
            used: 0.4,
            resetsAt: null,
          ),
        ],
      ),
    );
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
    final cam = Account.parse('cam-chatgpt')!;
    final plans = ChatGptPlans({
      cam: CredentialFile(
        File('${dir.path}/cam-chatgpt'),
        credentialFor(access: 'the-access-token', now: DateTime.now()),
        refresh: (_) => fail('refreshed'),
      ),
    }, endpoint: Uri.parse('http://127.0.0.1:${server.port}/v1/responses'));
    final clock = Stopwatch()..start();
    final outcome = await plans.ask(
      cam,
      ModelName.parse('gpt-6.1-sol')!,
      'You are Cam.',
      ModelRequest(tools: const [], items: const [UserSaid('Hi')]),
      effort: null,
    );
    expect((outcome as StoppedPartway).why, contains('HTTP 429'));
    expect(clock.elapsed, lessThan(const Duration(seconds: 3)));
  });
}
