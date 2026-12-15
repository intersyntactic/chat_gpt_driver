import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:is_airlock_api/is_airlock_api.dart';
import 'package:is_content_id/is_content_id.dart';
import 'package:is_shapes/is_shapes.dart';
import 'package:is_chat_gpt_driver/is_chat_gpt_driver.dart';
import 'package:is_logbook/is_logbook.dart';
import 'package:is_logbook/service.dart';
import 'package:is_logbook_client/is_logbook_client.dart';
import 'package:is_logbook_format/is_logbook_format.dart' show Kind;
import 'package:is_model_vocabulary/is_model_vocabulary.dart';
import 'package:is_unix_socket_user_check/is_unix_socket_user_check.dart'
    show UserId;
import 'package:test/test.dart';

import 'decisions_for_tests.dart';
import 'token_reply_for_tests.dart';

/// The driver against a real logbook service: the loop's trajectory, its
/// model request in pieces, the airlock's allow, then the driver's serving
/// entry, take and outcome, each written and read over the sockets.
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
    // The driver reads only by its driver: and driver-reads: grant. The
    // reads: line is for this test's own check of the serving entry, a kind
    // the driver never reads, since test and driver share one user.
    service = await LogbookService.start(
      Logbook.open(Directory('${dir.path}/j')..createSync())!,
      SenderTable.parse(
        utf8.encode(
          '$me users-assigned-to-trajectory model-request model-request-piece '
          'action-proposed-by-agent-loop airlock-decision-on-action take '
          'outcome-of-proposed-action driver-process-serving\n'
          'driver: chat-gpt-driver $me=intersyntactic-chat-gpt-driver.service\n'
          'driver-reads: chat-gpt-driver model-request model-request-piece\n'
          'reads: $me driver-process-serving\n',
        ),
      ),
      File('${dir.path}/w.sock'),
      readSocket: File('${dir.path}/r.sock'),
    );
    writer = LogbookWriter('${dir.path}/w.sock');
    reader = LogbookReader('${dir.path}/r.sock');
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

  Future<ObjectId> write(String kind, List<int> body, {ObjectId? after}) async {
    final result = await writer.write(Kind.parse(kind)!, body, previous: after);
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
      'users-assigned-to-trajectory',
      utf8.encode(
        '{"trajectory":"$trajectory","mission":"${'b1' * 32}",'
        '"loopUser":"${myUid.number}","suit":"5004"}',
      ),
    );
    Future<TextFromPieces> text(String t) async {
      tip = await write(
        ModelRequestPiece.kind,
        utf8.encode(jsonEncode(ModelRequestPiece(t).toJson())),
        after: tip,
      );
      return TextFromPieces(
        pieces: [EntryId.parse(tip.hex)!],
        sha256: ObjectId.of(utf8.encode(t)),
      );
    }

    final systemPrompt = await text('You are Cam.');
    final request = await text(
      ModelRequest(tools: const [], turns: const [UserSaid('Hi')]).encode(),
    );
    final requestEntry = tip = await write(
      ModelRequestFromPieces.kind,
      utf8.encode(
        jsonEncode(
          ModelRequestFromPieces(
            systemPrompt: systemPrompt,
            request: request,
          ).toJson(),
        ),
      ),
      after: tip,
    );

    // The loop's proposal to send it, then the airlock's allow of it.
    final callOf = ModelRequestEntryId(
      request: EntryId.parse(requestEntry.hex)!,
    );
    final proposal = await write(
      ActionProposedByAgentLoop.kind,
      utf8.encode(proposalBody(Program.askTheModel, callOf)),
      after: requestEntry,
    );
    final allow = decidedModelCall(
      callOf.request,
      trajectory: TrajectoryId.parse(trajectory)!,
      granted: CallGoesAsStartingModel(
        ModelAndSignIn(signIn: cam, model: gpt),
        rules: EntryId.parse('c1' * 32)!,
      ),
      modelDriver: driver,
      previous: requestEntry,
    );
    expect(allow.proposed, EntryId.parse(proposal.hex));
    await write(AirlockDecisionOnAction.kind, allow.body);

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
