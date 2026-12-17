import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:is_account_vocabulary/is_account_vocabulary.dart';
import 'package:checked_json/checked_json.dart';
import 'package:is_chat_gpt_driver/is_chat_gpt_driver.dart';
import 'package:is_model_vocabulary/is_model_vocabulary.dart';
import 'package:is_outcome_vocabulary/is_outcome_vocabulary.dart';
import 'package:test/test.dart';

import 'package:is_chat_gpt_driver/src/plan_socket.dart' show PlanSocket;
import 'package:is_chat_gpt_driver/src/responses_request.dart' show toolOutput;

import 'token_reply_for_tests.dart';

/// What the fake does with the [frame]th frame a socket sent it: each event
/// to send back in turn, where null closes the socket.
typedef Answers = List<Map<String, Object?>?> Function(int frame);

void main() {
  late HttpServer server;
  late Directory dir;
  late ChatGptPlans plans;
  final frames = <Map<String, Object?>>[];
  var posts = 0;
  var upgrades = 0;
  var closedByDriver = 0;
  final logged = <String>[];
  late Answers answers;
  // Holds the context-window lookup open, which keeps a call between its
  // last event and covering its reply.
  Completer<void>? modelsHeld;
  final cam = Account.parse('cam-chatgpt')!;
  final model = ModelName.parse('gpt-6.1-sol')!;

  Map<String, Object?> completed(String id, List<Map<String, Object?>> out) => {
    'type': 'response.completed',
    'response': {
      'id': id,
      'output': out,
      'usage': {'input_tokens': 10, 'output_tokens': 2},
    },
  };
  Map<String, Object?> said(String text) => {
    'type': 'message',
    'content': [
      {'type': 'output_text', 'text': text},
    ],
  };

  setUp(() async {
    frames.clear();
    posts = 0;
    upgrades = 0;
    closedByDriver = 0;
    modelsHeld = null;
    server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    server.listen((request) async {
      // wire-ok: the fake routes by the path the driver asks for.
      if (request.uri.path == '/v1/models') {
        await modelsHeld?.future;
        request.response.write('{"models":[]}');
        await request.response.close();
        return;
      }
      if (!WebSocketTransformer.isUpgradeRequest(request)) {
        posts++;
        await request.drain<void>();
        request.response.write(
          'data: ${jsonEncode(completed('resp_http', [said('by POST')]))}\n\n',
        );
        await request.response.close();
        return;
      }
      upgrades++;
      final socket = await WebSocketTransformer.upgrade(request);
      socket.listen((data) {
        frames.add(
          jsonDecode(data as String) // cast-ok: the driver sends text frames
              as Map<String, Object?>, // cast-ok: each frame is an object
        );
        for (final event in answers(frames.length - 1)) {
          if (event == null) {
            unawaited(socket.close());
            return;
          }
          socket.add(jsonEncode(event));
        }
      }, onDone: () => closedByDriver++);
    });
    dir = await Directory.systemTemp.createTemp('sockets');
    logged.clear();
    plans = ChatGptPlans(
      {
        cam: CredentialFile(
          File('${dir.path}/cam-chatgpt'),
          credentialFor(access: 'the-access-token', now: DateTime.now()),
          refresh: (_) => fail('refreshed'),
        ),
      },
      endpoint: Uri.parse('http://127.0.0.1:${server.port}/v1/responses'),
      log: logged.add,
    );
  });

  tearDown(() async {
    plans.close();
    await server.close(force: true);
    await dir.delete(recursive: true);
  });

  Future<Outcome<ModelOutput>> ask(ModelRequest request) =>
      plans.ask(cam, model, 'You are Cam.', request, effort: null);

  ModelRequest turns(List<ModelInputItem> turns) =>
      ModelRequest(tools: const [], items: turns);

  List<Object?> inputOf(Map<String, Object?> frame) =>
      frame['input']! as List<Object?>; // cast-ok: the driver's own frame

  test('a first call goes over a socket, whole, and not by POST', () async {
    answers = (_) => [
      completed('resp_1', [said('Hello')]),
    ];
    final outcome = await ask(turns([const UserSaid('Hi')]));
    expect((outcome as Ran<ModelOutput>).output.text, 'Hello');
    expect(posts, 0);
    expect(frames.single['type'], 'response.create');
    expect(frames.single.containsKey('stream'), isFalse);
    expect(frames.single.containsKey('previous_response_id'), isFalse);
    expect(inputOf(frames.single), [
      {'role': 'user', 'content': 'Hi'},
    ]);
  });

  test('a turn that only adds to the conversation continues from the '
      'previous response, sending only what is new', () async {
    answers = (n) => [
      completed('resp_${n + 1}', [said(n == 0 ? 'Hello' : 'More')]),
    ];
    await ask(turns([const UserSaid('Hi')]));
    final outcome = await ask(
      turns([
        const UserSaid('Hi'),
        const AgentSaid('Hello'),
        const UserSaid('And?'),
      ]),
    );
    expect((outcome as Ran<ModelOutput>).output.text, 'More');
    expect(logged, [
      'cam-chatgpt gpt-6.1-sol: over a socket, whole',
      'cam-chatgpt gpt-6.1-sol: 2 output tokens, reasoning not reported',
      'cam-chatgpt gpt-6.1-sol: over its socket, continuing',
      'cam-chatgpt gpt-6.1-sol: 2 output tokens, reasoning not reported',
    ]);
    expect(upgrades, 1, reason: 'one socket for the conversation');
    expect(frames[1]['previous_response_id'], 'resp_1');
    expect(inputOf(frames[1]), [
      {'role': 'user', 'content': 'And?'},
    ]);
  });

  test('tool calls and their answers continue too', () async {
    answers = (n) => [
      n == 0
          ? completed('resp_1', [
              {
                'type': 'reasoning',
                'id': 'rs_1',
                'summary': <Object>[],
                'encrypted_content': 'gAAAA…',
              },
              {
                'type': 'function_call',
                'call_id': 'call_1',
                'name': 'fetch_page',
                'arguments': '{"url":"https://example.com"}',
              },
            ])
          : completed('resp_2', [said('Done')]),
    ];
    final first = await ask(turns([const UserSaid('Look it up')]));
    final reply = (first as Ran<ModelOutput>).output as ProposedToolCalls;
    await ask(
      turns([
        const UserSaid('Look it up'),
        AgentCalledTools(
          text: reply.text,
          calls: reply.calls,
          continuation: reply.continuation,
        ),
        ToolAnswered(
          callId: reply.calls.single.id,
          result: const ToolRan('a page'),
        ),
      ]),
    );
    expect(frames[1]['previous_response_id'], 'resp_1');
    expect(inputOf(frames[1]), [
      {
        'type': 'function_call_output',
        'call_id': 'call_1',
        'output': toolOutput(const ToolRan('a page')),
      },
    ]);
  });

  test('a conversation whose history changed is sent whole', () async {
    answers = (n) => [
      completed('resp_${n + 1}', [said('Hello')]),
    ];
    await ask(turns([const UserSaid('Hi')]));
    await ask(
      turns([
        const UserSaid('Hi'),
        const AgentSaid('Hello, edited'),
        const UserSaid('And?'),
      ]),
    );
    expect(frames[1].containsKey('previous_response_id'), isFalse);
    expect(inputOf(frames[1]), hasLength(3));
  });

  test('a continuation the server lost is resent whole before anyone sees '
      'the error', () async {
    answers = (n) => switch (n) {
      0 => [
        completed('resp_1', [said('Hello')]),
      ],
      1 => [
        {
          'type': 'error',
          'error': {
            'code': 'previous_response_not_found',
            'message': 'Previous response with id resp_1 not found.',
          },
        },
      ],
      _ => [
        completed('resp_2', [said('More')]),
      ],
    };
    await ask(turns([const UserSaid('Hi')]));
    final outcome = await ask(
      turns([
        const UserSaid('Hi'),
        const AgentSaid('Hello'),
        const UserSaid('And?'),
      ]),
    );
    expect((outcome as Ran<ModelOutput>).output.text, 'More');
    expect(frames[1]['previous_response_id'], 'resp_1');
    expect(frames[2].containsKey('previous_response_id'), isFalse);
    expect(inputOf(frames[2]), hasLength(3));
  });

  test('a socket closed before any event stops the call partway, unsent '
      'again, and the next call opens a new socket', () async {
    answers = (n) => switch (n) {
      0 => [
        completed('resp_1', [said('Hello')]),
      ],
      1 => [null],
      _ => [
        completed('resp_2', [said('More')]),
      ],
    };
    await ask(turns([const UserSaid('Hi')]));
    final outcome = await ask(
      turns([
        const UserSaid('Hi'),
        const AgentSaid('Hello'),
        const UserSaid('And?'),
      ]),
    );
    expect(outcome, isA<StoppedPartway<ModelOutput>>());
    expect(frames, hasLength(2), reason: 'it may have run, so not resent');
    final next = await ask(
      turns([
        const UserSaid('Hi'),
        const AgentSaid('Hello'),
        const UserSaid('And?'),
      ]),
    );
    expect((next as Ran<ModelOutput>).output.text, 'More');
    expect(upgrades, 2);
    expect(frames[2].containsKey('previous_response_id'), isFalse);
    expect(inputOf(frames[2]), hasLength(3));
  });

  test('a socket closed mid-reply stops the call partway', () async {
    answers = (_) => [
      {'type': 'response.output_text.delta', 'delta': 'Hel'},
      null,
    ];
    final outcome = await ask(turns([const UserSaid('Hi')]));
    expect(outcome, isA<StoppedPartway<ModelOutput>>());
    expect(upgrades, 1, reason: 'a reply already begun is not resent');
  });

  Future<void> untilLogged(String part) async {
    while (!logged.any((line) => line.contains(part))) {
      await Future<void>.delayed(const Duration(milliseconds: 5));
    }
  }

  test('a call for a conversation whose socket another call holds goes by '
      'POST, even after the first has read its last event', () async {
    answers = (n) => [
      completed('resp_${n + 1}', [said('Hello')]),
    ];
    modelsHeld = Completer<void>();
    final first = ask(turns([const UserSaid('Hi')]));
    await untilLogged('output tokens');
    final second = await ask(turns([const UserSaid('Hi')]));
    expect((second as Ran<ModelOutput>).output.text, 'by POST');
    modelsHeld!.complete();
    expect(await first, isA<Ran<ModelOutput>>());
    expect(frames, hasLength(1), reason: 'the second never touched it');
    expect(posts, 1);
    expect(logged, contains(contains('mid-call, so over HTTP')));

    // The first call's own reply is what the socket now holds.
    await ask(
      turns([
        const UserSaid('Hi'),
        const AgentSaid('Hello'),
        const UserSaid('And?'),
      ]),
    );
    expect(frames.last['previous_response_id'], 'resp_1');
    expect(inputOf(frames.last), [
      {'role': 'user', 'content': 'And?'},
    ]);
  });

  test('two first calls at once open one socket between them', () async {
    answers = (n) => [
      completed('resp_${n + 1}', [said('Hello')]),
    ];
    final both = await Future.wait([
      ask(turns([const UserSaid('Hi')])),
      ask(turns([const UserSaid('Hi')])),
    ]);
    expect(both, everyElement(isA<Ran<ModelOutput>>()));
    expect(upgrades, 1);
    expect(posts, 1);
  });

  Future<void> until(bool Function() done) async {
    while (!done()) {
      await Future<void>.delayed(const Duration(milliseconds: 5));
    }
  }

  test('a socket no call takes within its idle time is closed, and the next '
      'call opens a new one', () async {
    plans.close();
    plans = ChatGptPlans(
      {
        cam: CredentialFile(
          File('${dir.path}/cam-chatgpt'),
          credentialFor(access: 'the-access-token', now: DateTime.now()),
          refresh: (_) => fail('refreshed'),
        ),
      },
      endpoint: Uri.parse('http://127.0.0.1:${server.port}/v1/responses'),
      socketIdle: const Duration(milliseconds: 50),
    );
    answers = (n) => [
      completed('resp_${n + 1}', [said('Hello')]),
    ];
    await ask(turns([const UserSaid('Hi')]));
    await until(() => closedByDriver == 1);
    await ask(
      turns([
        const UserSaid('Hi'),
        const AgentSaid('Hello'),
        const UserSaid('And?'),
      ]),
    );
    expect(upgrades, 2);
    expect(frames.last.containsKey('previous_response_id'), isFalse);
  });

  test('a handshake that finishes after the open gave up is closed', () async {
    final url = Uri.parse('ws://127.0.0.1:${server.port}/v1/responses');
    final opened = await PlanSocket.open(url, 'the-access-token', (
      url,
      headers,
      client,
    ) async {
      // Handshake on a client the open does not close, then answer late.
      final late = await connectDirectly(url, headers, HttpClient());
      await Future<void>.delayed(const Duration(milliseconds: 100));
      return late;
    }, limit: const Duration(milliseconds: 20));
    expect(opened, isNull);
    await until(() => closedByDriver == 1);
    expect(upgrades, 1);
  });

  test('a server that will not upgrade is asked by POST', () async {
    await server.close(force: true);
    server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    server.listen((request) async {
      // wire-ok: the fake routes by the path the driver asks for.
      if (request.uri.path == '/v1/models' ||
          WebSocketTransformer.isUpgradeRequest(request)) {
        request.response.statusCode = HttpStatus.notFound;
        await request.response.close();
        return;
      }
      posts++;
      await request.drain<void>();
      request.response.write(
        'data: ${jsonEncode(completed('resp_http', [said('by POST')]))}\n\n',
      );
      await request.response.close();
    });
    plans = ChatGptPlans({
      cam: CredentialFile(
        File('${dir.path}/cam-chatgpt'),
        credentialFor(access: 'the-access-token', now: DateTime.now()),
        refresh: (_) => fail('refreshed'),
      ),
    }, endpoint: Uri.parse('http://127.0.0.1:${server.port}/v1/responses'));
    final outcome = await ask(turns([const UserSaid('Hi')]));
    expect((outcome as Ran<ModelOutput>).output.text, 'by POST');
    expect(posts, 1);
  });

  test('the socket is opened with the bearer token and the beta header, '
      'never through a proxy, and pings', () async {
    final seen = <Map<String, Object>>[];
    final opened = <WebSocket>[];
    plans = ChatGptPlans(
      {
        cam: CredentialFile(
          File('${dir.path}/cam-chatgpt'),
          credentialFor(access: 'the-access-token', now: DateTime.now()),
          refresh: (_) => fail('refreshed'),
        ),
      },
      endpoint: Uri.parse('http://127.0.0.1:${server.port}/v1/responses'),
      connectSocket: (url, headers, client) {
        seen.add(headers);
        expect(url.scheme, 'ws');
        return connectDirectly(url, headers, client)
          ..then(opened.add, onError: (_) {});
      },
    );
    answers = (_) => [
      completed('resp_1', [said('Hello')]),
    ];
    await ask(turns([const UserSaid('Hi')]));
    expect(opened.single.pingInterval, const Duration(seconds: 30));
    expect(seen.single, {
      'authorization': 'Bearer the-access-token',
      'OpenAI-Beta': 'responses_websockets=2026-02-06',
    });
    expect(JsonObject.of(frames.single).raw('model'), 'gpt-6.1-sol');
  });
}
