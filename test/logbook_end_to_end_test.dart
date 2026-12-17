import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:is_action_vocabulary/is_action_vocabulary.dart';
import 'package:is_agent_loop_entries/is_agent_loop_entries.dart';
import 'package:is_chat_gpt_driver/is_chat_gpt_driver.dart';
import 'package:is_content_id/is_content_id.dart';
import 'package:is_driver_unit_take_loop/is_driver_unit_take_loop.dart'
    show DriverProcessServing, UnitRun;
import 'package:is_driver_version_check/is_driver_version_check.dart';
import 'package:is_flight_director_entries/is_flight_director_entries.dart';
import 'package:is_logbook/is_logbook.dart';
import 'package:is_logbook/service.dart';
import 'package:is_logbook_client/is_logbook_client.dart';
import 'package:is_logbook_vocabulary/is_logbook_vocabulary.dart'
    show Kind, SenderWritableKind, UserId;
import 'package:is_model_vocabulary/is_model_vocabulary.dart';
import 'package:is_node_vocabulary/is_node_vocabulary.dart'
    show EntryId, TrajectoryId;
import 'package:is_outcome_vocabulary/is_outcome_vocabulary.dart'
    show readOutcomeOfProposedAction;
import 'package:test/test.dart';

import 'decisions_for_tests.dart';
import 'token_reply_for_tests.dart';

/// This test's own process, which lives as long as the logbook it runs.
final class _ThisProcess implements DriverProcess {
  const _ThisProcess();

  @override
  ProcessLife life() => Alive(pid);

  @override
  void close() {}
}

/// The driver against a real logbook service: the loop's trajectory, its
/// model request in pieces, the flight director's allow, then the driver's
/// serving entry, take and outcome, each written and read over the sockets.
void main() {
  final me = Process.runSync('id', ['-un']).stdout.toString().trim();
  final myUid = UserId.parse(
    int.parse(Process.runSync('id', ['-u']).stdout.toString().trim()),
  )!;
  final driver = chatGptDriver;
  final cam = ModelSignInName.parse('cam-chatgpt')!;
  final gpt = ModelName.parse('gpt-6.1-sol')!;
  final trajectory = 'a1' * 32;
  final run = UnitRun.parse('0123456789abcdef0123456789abcdef')!;

  // Where systemd runs the driver, which neither CI nor a Mac does.
  final version = DriverVersion.parse(
    '0::/system.slice/system-version_${'a' * 40}_${'b' * 12}.slice/'
    'intersyntactic-chat-gpt-driver.service',
  )!;

  late Directory dir;
  late LogbookService service;
  late LogbookWriter writer;
  late LogbookReader reader;
  late HttpServer chatGpt;
  final asked = <String>[];

  setUp(() async {
    asked.clear();
    // Unix socket paths are short (about 104 bytes on macOS).
    dir = Directory('/tmp').createTempSync('cgl');
    // The driver reads its request and pieces only by its driver-reads:
    // line and the allow's reads lines. The reads: line is for this test's own check of the serving
    // entry, a kind the driver never reads, since test and driver share one
    // user.
    service = await LogbookService.start(
      Logbook.open(Directory('${dir.path}/j')..createSync())!,
      SenderTable.parse(
        utf8.encode(
          '$me users-assigned-to-trajectory model-request model-request-piece '
          'action-proposed-by-agent-loop flight-director-decision-on-action '
          'take outcome-of-proposed-action driver-process-serving '
          'driver-version-expected\n'
          'driver: chat-gpt-driver $me=intersyntactic-chat-gpt-driver.service\n'
          'driver-reads: chat-gpt-driver model-request model-request-piece\n'
          'reads: $me driver-process-serving\n',
        ),
      ),
      File('${dir.path}/w.sock'),
      readSocket: File('${dir.path}/r.sock'),
      readDriverProcess: (_) =>
          DriverProcessRead.of(const _ThisProcess(), version)!,
    );
    writer = LogbookWriter('${dir.path}/w.sock');
    reader = LogbookReader('${dir.path}/r.sock');
    // As a deploy writes it: a take from any other version is refused.
    expect(
      await writer.write(
        Kind.driverVersionExpected,
        DriverVersionExpectedBody(chatGptDriver.name, version).encode(),
        previous: null,
      ),
      isA<Written>(),
    );
    chatGpt = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    chatGpt.listen((request) async {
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
      asked.add(await utf8.decoder.bind(request).join());
      final event = {
        'type': 'response.completed',
        'response': {
          'output': [
            {
              'type': 'message',
              'content': [
                {'type': 'output_text', 'text': 'Hello from the plan'},
              ],
            },
          ],
        },
      };
      request.response.write('data: ${jsonEncode(event)}\n\n');
      await request.response.close();
    });
  });

  tearDown(() async {
    await chatGpt.close(force: true);
    await service.close();
    dir.deleteSync(recursive: true);
  });

  Future<ObjectId> write(
    SenderWritableKind kind,
    List<int> body, {
    ObjectId? after,
  }) async {
    final result = await writer.write(kind, body, previous: after);
    return switch (result) {
      Written(:final entry) => entry,
      final other => throw StateError('$kind: $other'),
    };
  }

  /// The first entry of [kind] in the logbook, waiting for one if need be.
  Future<Entry> firstOf(Kind kind) async {
    await for (final item in reader.subscribe(kinds: {kind})) {
      if (item case final Entry entry) return entry;
    }
    throw StateError('the subscription to $kind ended');
  }

  test('takes an allowed model call, asks the plan, and records the reply '
      'after its take', () async {
    // The loop's trajectory, its proposal and its model request, in order
    // on one chain.
    var tip = await write(
      Kind.parse('users-assigned-to-trajectory')!,
      utf8.encode(
        '{"trajectory":"$trajectory","mission":"${'b1' * 32}",'
        '"loopUser":"${myUid.number}","suit":"5004"}',
      ),
    );
    final stored = <Uint8List>[];
    Future<ObjectId> extend(SenderWritableKind kind, String body) async {
      stored.add(utf8.encode('$kind\n${tip.hex}\n$body'));
      return tip = await write(kind, utf8.encode(body), after: tip);
    }

    Future<TextFromPieces> text(String t) async {
      final piece = await extend(
        ModelRequestPiece.kind,
        jsonEncode(ModelRequestPiece.of(t)!.toJson()),
      );
      return TextFromPieces.of(
        pieces: [EntryId.parse(piece.hex)!],
        sha256: ObjectId.of(utf8.encode(t)),
      )!;
    }

    final systemPrompt = await text('You are Cam.');
    final request = await text(
      ModelRequest(tools: const [], items: const [UserSaid('Hi')]).encode(),
    );
    final requestEntry = await extend(
      ModelRequestFromPieces.kind,
      jsonEncode(
        ModelRequestFromPieces(
          systemPrompt: systemPrompt,
          request: request,
        ).toJson(),
      ),
    );

    // The loop's proposal to send it, then the flight director's allow.
    final callOf = ModelRequestEntryId(
      request: EntryId.parse(requestEntry.hex)!,
    );
    final proposal = await write(
      ActionProposedByAgentLoop.kind,
      utf8.encode(
        AskTheModelAction(callOf).proposal(at: ProposedForTheModelCall.at(0)),
      ),
      after: requestEntry,
    );
    final allow = decidedModelCall(
      callOf,
      stored,
      trajectory: TrajectoryId.parse(trajectory)!,
      granted: CallGoesAsStartingModel(
        ModelAndSignIn(signIn: cam, model: gpt),
        rules: EntryId.parse('c1' * 32)!,
      ),
      modelDriver: driver,
      previous: requestEntry,
    );
    expect(allow.proposed, EntryId.parse(proposal.hex));
    await write(FlightDirectorDecisionOnAction.kind, allow.body);

    final signInDir = Directory('${dir.path}/signins')..createSync();
    final logged = <String>[];
    final takeLoop = takeLoopOfAllowedModelCalls(
      entries: ModelCallTakeEntries(run, myUid, logged.add),
      subscribe: reader.subscribe,
      write: writer.write,
      get: reader.get,
      plans: ChatGptPlans({
        cam: SignInFile(
          File('${signInDir.path}/cam-chatgpt'),
          signInFor(access: 'the-access-token', now: DateTime.now()),
          refresh: (_) => fail('refreshed'),
        ),
      }, endpoint: Uri.parse('http://127.0.0.1:${chatGpt.port}/v1/responses')),
      onProblem: (p) => fail('$p'),
    );
    final running = takeLoop.run();

    // The outcome, as the loop would find it.
    final outcome = await firstOf(Kind.outcomeOfProposedAction)
        .timeout(const Duration(seconds: 10));
    await takeLoop.close();
    await running;

    final read = readOutcomeOfProposedAction(utf8.decode(outcome.body))!;
    expect(read.proposed, EntryId.parse(proposal.hex));
    expect(jsonEncode(read.result), contains('Hello from the plan'));
    expect(asked, hasLength(1));
    expect(asked.single, contains('"instructions":"You are Cam."'));

    // Its previous is this driver's take, which extends the decision.
    final take = (await reader.get(outcome.previous!)) as GotEntry;
    expect(take.entry.kind, Kind.take);
    expect(
      ModelCallTakeEntries(run, myUid, (_) {}).readTake(take.entry)!.byThisUnit,
      isTrue,
    );

    // The driver's serving entry came first, naming this run.
    final serving = await firstOf(Kind.driverProcessServing)
        .timeout(const Duration(seconds: 5));
    expect(DriverProcessServing.fromEntryBody(serving.body).run, run);
    expect(logged, isEmpty);
  });
}
