import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:is_airlock_api/is_airlock_api.dart';
import 'package:is_content_id/is_content_id.dart';
import 'package:is_shapes/is_shapes.dart';
import 'package:is_chat_gpt_driver/is_chat_gpt_driver.dart';
import 'package:is_driver_version_check/is_driver_version_check.dart'
    show TakeBody, TakeNonce;
import 'package:is_logbook_client/is_logbook_client.dart';
import 'package:is_logbook_format/is_logbook_format.dart' show Kind;
import 'package:is_model_vocabulary/is_model_vocabulary.dart';
import 'package:is_outcome_vocabulary/is_outcome_vocabulary.dart';
import 'package:is_relative_path_vocabulary/is_relative_path_vocabulary.dart';
import 'package:is_unix_socket_user_check/is_unix_socket_user_check.dart'
    show UserId;
import 'package:test/test.dart';

import 'decisions_for_tests.dart';
import 'token_reply_for_tests.dart';

ObjectId objectOf(String seed) => ObjectId.of(utf8.encode(seed));
EntryId entryIdOf(String seed) => EntryId.parse(objectOf(seed).hex)!;
TrajectoryId trajectoryOf(String seed) =>
    TrajectoryId.parse(objectOf(seed).hex)!;

/// An entry as the logbook hands it over: header, then [body].
Entry entryOf(
  Kind kind,
  List<int> body, {
  TrajectoryId? trajectory,
  ObjectId? previous,
}) {
  final recorded = Uint8List.fromList([
    ...utf8.encode('$kind\n${previous?.hex ?? '-'}\n'),
    ...body,
  ]);
  return Entry(
    id: ObjectId.of(recorded),
    kind: kind,
    previous: previous,
    trajectory: trajectory,
    recorded: recorded,
  );
}

final driver = chatGptDriver;
final cam = ModelSignInName.parse('cam-chatgpt')!;
final gpt = ModelName.parse('gpt-6.1-sol')!;
final trajectory = trajectoryOf('trajectory');
final requestId = entryIdOf('request');
final rules = entryIdOf('rules');
final run = UnitRun.parse('0123456789abcdef0123456789abcdef')!;
final me = UserId.parse(1001)!;
final someoneElse = UserId.parse(1002)!;

final startingModel = CallGoesAsStartingModel(
  ModelAndSignIn(signIn: cam, model: gpt),
  rules: rules,
);

/// The decision [body] as an entry on [trajectory]'s chain, or [on]'s, or
/// on none.
Entry decisionEntry(Uint8List body, {TrajectoryId? on, bool onAChain = true}) =>
    entryOf(
      Kind.airlockDecisionOnAction,
      body,
      trajectory: onAChain ? (on ?? trajectory) : null,
    );

/// The call of [request] allowed as [granted] to [to].
({Uint8List body, EntryId proposed}) allowToCall({
  ModelDriver? to,
  EntryId? request,
  CallSettingsGranted? granted,
}) => decidedModelCall(
  request ?? requestId,
  trajectory: trajectory,
  granted: granted ?? startingModel,
  modelDriver: to,
);

void main() {
  late List<String> logged;
  late ModelCallTakeEntries entries;

  setUp(() {
    logged = [];
    entries = ModelCallTakeEntries(run, me, logged.add);
  });

  group('an allow is read as a model call', () {
    test('when it is a model call to this driver, on a trajectory', () {
      final allow = allowToCall();
      final call = entries.allowed(decisionEntry(allow.body))!;
      expect(call.trajectory, trajectory);
      expect(call.proposed, allow.proposed);
      expect(call.request, requestId);
      expect(call.granted.settings.signIn, cam);
      expect(call.granted.settings.model, gpt);
      expect(call.granted.effort, isNull);
      expect(logged, isEmpty);
    });

    test('its trajectory is the logbook\'s, not the body\'s', () {
      final elsewhere = trajectoryOf('elsewhere');
      final call = entries.allowed(
        decisionEntry(allowToCall().body, on: elsewhere),
      )!;
      expect(call.trajectory, elsewhere);
    });

    test('never when it is another model driver\'s, a file driver\'s, a deny, '
        'or another kind, and nothing is logged for those', () {
      expect(
        entries.allowed(decisionEntry(allowToCall(to: claudeCodeDriver).body)),
        isNull,
      );
      expect(
        entries.allowed(
          decisionEntry(
            decided(
              Program.read,
              RelativePath.parse('notes.txt')!,
              trajectory: trajectory,
            ).body,
          ),
        ),
        isNull,
      );
      expect(
        entries.allowed(
          decisionEntry(
            decidedModelCall(
              requestId,
              trajectory: trajectory,
              refused: const RefusedByRules('no'),
            ).body,
          ),
        ),
        isNull,
      );
      expect(entries.allowed(entryOf(Kind.take, utf8.encode('x'))), isNull);
      expect(logged, isEmpty);
    });

    test('an unreadable decision, or an allow to this driver off any chain, '
        'is logged', () {
      expect(
        entries.allowed(decisionEntry(utf8.encode('not a decision'))),
        isNull,
      );
      expect(
        entries.allowed(decisionEntry(allowToCall().body, onAChain: false)),
        isNull,
      );
      expect(logged, hasLength(2));
      expect(logged.first, contains('unreadable'));
      expect(logged.last, contains('not a model call on a trajectory'));
    });
  });

  test(
    'a take names this user and nonce, and reads back as this member\'s',
    () {
      final nonce = TakeNonce.generate();
      final take = entries.take(nonce);
      expect(take.kind, Kind.take);
      expect(TakeBody.parse(take.body), TakeBody(me, nonce));
      final read = entries.readTake(entryOf(take.kind, take.body))!;
      expect(read.byThisUnit, isTrue);
      expect(read.nonce, nonce);
      final theirs = TakeBody(someoneElse, nonce).encode();
      expect(entries.readTake(entryOf(Kind.take, theirs))!.byThisUnit, isFalse);
      expect(entries.readTake(entryOf(Kind.take, utf8.encode('junk'))), isNull);
    },
  );

  test('serving names this driver and run, as is_airlock_api reads it', () {
    final serving = entries.serving;
    expect(serving.kind, Kind.driverProcessServing);
    final read = DriverProcessServing.fromEntryBody(serving.body);
    expect(read.driver, driver.name);
    expect(read.run, run);
  });

  test('the outcome is the body the airlock writes, naming the proposal', () {
    final allow = allowToCall();
    final call = entries.allowed(decisionEntry(allow.body))!;
    const outcome = Ran<ModelReply>(FinishedReply(text: 'Hi', usage: null));
    final written = entries.outcome(call, outcome);
    expect(written.kind, Kind.outcomeOfProposedAction);
    expect(
      utf8.decode(written.body),
      jsonEncode(
        outcomeOfProposedActionToJson(
          allow.proposed,
          outcome.toJson((r) => r.toJson()),
        ),
      ),
    );
    final read = readOutcomeOfProposedAction(utf8.decode(written.body))!;
    expect(read.proposed, allow.proposed);
  });

  test('every model call is one a later life asks again', () {
    final call = entries.allowed(decisionEntry(allowToCall().body))!;
    expect(entries.onlyReads(call), isTrue);
  });

  group('the texts', () {
    late Map<ObjectId, Got> logbook;
    late ModelCallToTake call;

    Future<Got> get(ObjectId id) async => logbook[id] ?? const GotNone();

    /// Writes each of [pieces] as a piece entry on [on] and returns the
    /// text that names them.
    TextFromPieces textOf(List<String> pieces, {TrajectoryId? on}) {
      final ids = <EntryId>[];
      for (final p in pieces) {
        final e = entryOf(
          Kind.parse(ModelRequestPiece.kind)!,
          utf8.encode(jsonEncode(ModelRequestPiece(p).toJson())),
          trajectory: on ?? trajectory,
          previous: objectOf('${ids.length}$p'),
        );
        logbook[e.id] = GotEntry(e);
        ids.add(e.entryId);
      }
      return TextFromPieces(
        pieces: ids,
        sha256: ObjectId.of(utf8.encode(pieces.join())),
      );
    }

    /// Writes the request entry naming [systemPrompt] and [request], and
    /// the allowed call for it.
    void requestFor(TextFromPieces systemPrompt, TextFromPieces request) {
      final e = entryOf(
        Kind.parse(ModelRequestFromPieces.kind)!,
        utf8.encode(
          jsonEncode(
            ModelRequestFromPieces(
              systemPrompt: systemPrompt,
              request: request,
            ).toJson(),
          ),
        ),
        trajectory: trajectory,
        previous: objectOf('tip'),
      );
      logbook[e.id] = GotEntry(e);
      call = entries.allowed(
        decisionEntry(allowToCall(request: e.entryId).body),
      )!;
    }

    setUp(() => logbook = {});

    test('are each piece joined in order', () async {
      final turns = ModelRequest(
        tools: const [],
        turns: const [UserSaid('Hi')],
      ).encode();
      final cut = turns.length ~/ 2;
      requestFor(
        textOf(['You are ', 'Cam.']),
        textOf([turns.substring(0, cut), turns.substring(cut)]),
      );
      final read = await readModelRequestTexts(call, get);
      final output =
          (read as Ran<({String systemPrompt, ModelRequest request})>).output;
      expect(output.systemPrompt, 'You are Cam.');
      expect(output.request.encode(), turns);
    });

    test(
      'refuse an input array, which would go without the granted effort',
      () async {
        requestFor(textOf(['You are Cam.']), textOf(['[{"role":"user"}]']));
        final read = await readModelRequestTexts(call, get);
        expect(
          (read as NothingRan).why,
          contains('not a {tools, turns} request'),
        );
      },
    );

    test('refuse a piece on another trajectory\'s chain', () async {
      requestFor(
        textOf(['You are Cam.']),
        textOf(['secret'], on: trajectoryOf('another')),
      );
      final read = await readModelRequestTexts(call, get);
      expect(
        (read as NothingRan).why,
        contains('not on the call\'s trajectory'),
      );
    });

    test('refuse pieces that don\'t join to the hash', () async {
      final real = textOf(['Hi']);
      requestFor(
        textOf(['You are Cam.']),
        TextFromPieces(pieces: real.pieces, sha256: objectOf('other')),
      );
      final read = await readModelRequestTexts(call, get);
      expect((read as NothingRan).why, contains('do not join'));
    });

    test('refuse an entry of the wrong kind, or one that is missing', () async {
      final take = entryOf(Kind.take, utf8.encode('x'), trajectory: trajectory);
      logbook[take.id] = GotEntry(take);
      requestFor(
        textOf(['You are Cam.']),
        TextFromPieces(pieces: [take.entryId], sha256: objectOf('x')),
      );
      expect(
        ((await readModelRequestTexts(call, get)) as NothingRan).why,
        contains('not a model-request-piece'),
      );
      requestFor(
        textOf(['You are Cam.']),
        TextFromPieces(pieces: [entryIdOf('nowhere')], sha256: objectOf('x')),
      );
      expect(
        ((await readModelRequestTexts(call, get)) as NothingRan).why,
        contains('no entry'),
      );
    });

    test('refuse a piece in no chain, unreadable, or that the service '
        'failed to read', () async {
      final cases = {
        'in no chain': GotEntryWithoutHeader(
          objectOf('headless'),
          Uint8List(0),
        ),
        'is corrupt': const GotUnreadable(Unreadable.corrupt),
        'disk on fire': const GotFailed('disk on fire'),
      };
      for (final MapEntry(key: why, value: got) in cases.entries) {
        final id = entryIdOf(why);
        logbook[ObjectId.parse(id.hex)!] = got;
        requestFor(
          textOf(['You are Cam.']),
          TextFromPieces(pieces: [id], sha256: objectOf('x')),
        );
        expect(
          ((await readModelRequestTexts(call, get)) as NothingRan).why,
          allOf(contains(id.hex), contains(why)),
          reason: why,
        );
      }
    });

    test('a refused read is nothing run, not a crash', () async {
      requestFor(textOf(['You are Cam.']), textOf(['Hi']));
      final read = await readModelRequestTexts(
        call,
        (_) async => throw const ReadRefused('not yours'),
      );
      expect((read as NothingRan).why, contains('not yours'));
    });
  });

  group('a read', () {
    final id = objectOf('any');
    final waits = <Duration>[];
    Future<void> noWait(Duration d) async => waits.add(d);
    setUp(waits.clear);

    test('is asked again after a brief failure, until it answers', () async {
      var calls = 0;
      final got = await retryingBriefFailures((_) async {
        calls++;
        if (calls == 1) throw const ReadUnreachable('socket: gone');
        if (calls == 2) return const GotFailed('busy');
        return const GotNone();
      }, wait: noWait)(id);
      expect(got, isA<GotNone>());
      expect(calls, 3);
      expect(waits, [const Duration(seconds: 1), const Duration(seconds: 2)]);
    });

    test('gives the last answer after its attempts', () async {
      var calls = 0;
      final got = await retryingBriefFailures((_) async {
        calls++;
        return const GotFailed('busy');
      }, wait: noWait)(id);
      expect(got, isA<GotFailed>());
      expect(calls, 4);
      await expectLater(
        retryingBriefFailures(
          (_) async => throw const ReadUnreachable('gone'),
          wait: noWait,
        )(id),
        throwsA(isA<ReadUnreachable>()),
      );
    });

    test('is not asked again when refused or missing', () async {
      var calls = 0;
      await expectLater(
        retryingBriefFailures((_) async {
          calls++;
          throw const ReadRefused('not yours');
        }, wait: noWait)(id),
        throwsA(isA<ReadRefused>()),
      );
      expect(
        await retryingBriefFailures((_) async {
          calls++;
          return const GotNone();
        }, wait: noWait)(id),
        isA<GotNone>(),
      );
      expect(calls, 2);
      expect(waits, isEmpty);
    });
  });

  group('asking as allowed', () {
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
      dir = await Directory.systemTemp.createTemp('logbook-calls');
      plans = ChatGptPlans({
        cam: SignInFile(
          File('${dir.path}/cam-chatgpt'),
          signInFor(access: 'the-access-token', now: DateTime.now()),
          refresh: (_) => fail('refreshed'),
        ),
      }, endpoint: Uri.parse('http://127.0.0.1:${server.port}/v1/responses'));
    });

    tearDown(() async {
      await server.close(force: true);
      await dir.delete(recursive: true);
    });

    /// A logbook holding one request of [request], allowed as [granted].
    (ModelCallToTake, Future<Got> Function(ObjectId)) allowedRequest(
      String request,
      CallSettingsGranted granted,
    ) {
      final logbook = <ObjectId, Got>{};
      EntryId put(Kind kind, Object? json, String previous) {
        final e = entryOf(
          kind,
          utf8.encode(jsonEncode(json)),
          trajectory: trajectory,
          previous: objectOf(previous),
        );
        logbook[e.id] = GotEntry(e);
        return e.entryId;
      }

      final pieceKind = Kind.parse(ModelRequestPiece.kind)!;
      TextFromPieces text(String t) => TextFromPieces(
        pieces: [put(pieceKind, ModelRequestPiece(t).toJson(), t)],
        sha256: ObjectId.of(utf8.encode(t)),
      );
      final requestEntry = put(
        Kind.parse(ModelRequestFromPieces.kind)!,
        ModelRequestFromPieces(
          systemPrompt: text('You are Cam.'),
          request: text(request),
        ).toJson(),
        'request',
      );
      final call = ModelCallTakeEntries(run, me, (_) {}).allowed(
        decisionEntry(
          allowToCall(request: requestEntry, granted: granted).body,
        ),
      )!;
      return (call, (id) async => logbook[id] ?? const GotNone());
    }

    test('sends the granted model and effort, and the texts read', () async {
      final chosen = CallGoesAsChoice.of(
        AirlockAllowedCallSettingsChoice(
          trajectoryId: trajectory,
          choice: entryIdOf('choice'),
          chooser: ActorId.parse('slack:U1')!,
          person: PersonName.parse('nick')!,
          row: RuleName.parse('models')!,
          rules: rules,
          settings: ModelAndSignIn(signIn: cam, model: gpt),
          effortChosen: Effort.xhigh,
        ),
        decision: entryIdOf('allowed choice'),
        rules: rules,
      );
      final (call, get) = allowedRequest(
        ModelRequest(tools: const [], turns: const [UserSaid('Hi')]).encode(),
        chosen,
      );
      final outcome = await askAsAllowed(call, get: get, plans: plans);
      expect((outcome as Ran<ModelReply>).output.text, 'Hello');
      expect(bodies, hasLength(1));
      expect(bodies.single, contains('"model":"gpt-6.1-sol"'));
      expect(bodies.single, contains('"instructions":"You are Cam."'));
      expect(bodies.single, contains('"reasoning":{"effort":"xhigh"}'));
    });

    test('sends no effort when the grant has none', () async {
      final (call, get) = allowedRequest(
        ModelRequest(tools: const [], turns: const [UserSaid('Hi')]).encode(),
        startingModel,
      );
      await askAsAllowed(call, get: get, plans: plans);
      expect(bodies.single, isNot(contains('reasoning"')));
    });

    test('asks nothing when the texts can\'t be read', () async {
      final (call, _) = allowedRequest('[]', startingModel);
      final outcome = await askAsAllowed(
        call,
        get: (_) async => const GotNone(),
        plans: plans,
      );
      expect(outcome, isA<NothingRan>());
      expect(bodies, isEmpty);
    });
  });
}
