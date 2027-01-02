import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:is_account_vocabulary/is_account_vocabulary.dart';
import 'package:is_action_vocabulary/is_action_vocabulary.dart';
import 'package:is_agent_loop_entries/is_agent_loop_entries.dart';
import 'package:is_chat_gpt_driver/is_chat_gpt_driver.dart';
import 'package:is_content_id/is_content_id.dart';
import 'package:is_driver_unit_take_loop/is_driver_unit_take_loop.dart'
    show
        DriverProcessServing,
        DriverUnitTakeLoop,
        OutcomeUnencodable,
        TakeLoopProblem,
        UnitRun;
import 'package:is_driver_version_check/is_driver_version_check.dart';
import 'package:is_flight_director_entries/is_flight_director_entries.dart';
import 'package:is_logbook_service/is_logbook_service.dart';
import 'package:is_logbook_client/is_logbook_client.dart';
import 'package:is_logbook_vocabulary/is_logbook_vocabulary.dart'
    show
        AllowHead,
        DecisionBody,
        DriverName,
        Kind,
        SenderWritableKind,
        TakeBody,
        TakeNonce,
        UserId;
import 'package:is_model_driver_loop/is_model_driver_loop.dart';
import 'package:is_model_vocabulary/is_model_vocabulary.dart';
import 'package:is_node_vocabulary/is_node_vocabulary.dart'
    show EntryId, TrajectoryId;
import 'package:is_outcome_vocabulary/is_outcome_vocabulary.dart'
    show Ran, readOutcomeOfProposedAction;
import 'package:is_unix_socket_user_check/is_unix_socket_user_check.dart';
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
  final cam = Account.parse('cam-chatgpt')!;
  final gpt = ModelName.parse('gpt-6.1-sol')!;
  final trajectory = 'a1' * 32;
  final run = UnitRun.parse('0123456789abcdef0123456789abcdef')!;

  // Where systemd runs the driver, which neither CI nor a Mac does.
  final version = DriverVersion.parse(
    '0::/system.slice/system-version_${'a' * 40}_${'b' * 12}.slice/'
    'intersyntactic-chat-gpt-driver.service',
  )!;

  // The driver that shows live text, played by the test.
  final xflowDriver = DriverName.parse('xflow-driver')!;
  final xflowUser = UserId.parse(myUid.number + 1)!;
  final xflowVersion = DriverVersion.parse(
    '0::/system.slice/system-version_${'a' * 40}_${'b' * 12}.slice/'
    'intersyntactic-xflow-driver.service',
  )!;

  late Directory dir;
  late LogbookService service;
  late LogbookWriter writer;
  late LogbookReader reader;
  late HttpServer chatGpt;
  final asked = <String>[];
  // What the fake plan streams back for each call, by its number.
  late String Function(int call) answer;
  // What it streams before [answer], and what it then waits for.
  late String begins;
  late Future<void> Function() untilRead;

  /// The logbook service on [dir]. It reads from the kernel which user a
  /// connection is, unless [connecting] says so in the kernel's place.
  ///
  /// The driver reads its request and pieces only by its driver-reads: line
  /// and the allow's reads lines. The reads: line is for this test's own
  /// check of the serving entry, a kind the driver never reads, since test
  /// and driver share one user.
  Future<LogbookService> startLogbook({UserId Function()? connecting}) =>
      LogbookService.start(
        Directory('${dir.path}/j')..createSync(),
        SenderTable.parse(
          utf8.encode(
            '$me users-assigned-to-trajectory model-request '
            'model-request-piece action-proposed-by-agent-loop '
            'flight-director-decision-on-action take '
            'outcome-of-proposed-action driver-process-serving '
            'driver-version-expected\n'
            '${xflowUser.number} take\n'
            'driver: chat-gpt-driver '
            '$me=intersyntactic-chat-gpt-driver.service\n'
            'driver: xflow-driver '
            '${xflowUser.number}=intersyntactic-xflow-driver.service\n'
            'driver-reads: chat-gpt-driver model-request model-request-piece\n'
            'reads: $me driver-process-serving\n',
          ),
        ),
        File('${dir.path}/w.sock'),
        readSocket: File('${dir.path}/r.sock'),
        socketUserReader: connecting == null
            ? null
            : SocketUserReader(
                kernel: Kernel.linux,
                readOption: (_, _) => Uint8List(12)
                  ..buffer.asByteData().setUint32(
                    4,
                    connecting().number,
                    Endian.host,
                  ),
                overflowUid: () => 65534,
              ),
        readDriverProcess: (_) => DriverProcessRead.of(
          const _ThisProcess(),
          connecting?.call() == xflowUser ? xflowVersion : version,
        )!,
      );

  setUp(() async {
    asked.clear();
    begins = '';
    untilRead = () async {};
    answer = (_) => sse([
      {
        'type': 'response.completed',
        'response': {
          'output': [said('Hello from the plan')],
        },
      },
    ]);
    // Unix socket paths are short (about 104 bytes on macOS).
    dir = Directory('/tmp').createTempSync('cgl');
    service = await startLogbook();
    writer = LogbookWriter('${dir.path}/w.sock');
    reader = LogbookReader('${dir.path}/r.sock');
    // As a deploy writes it: a take from any other version is refused.
    for (final (driver, version) in [
      (chatGptDriver.name, version),
      (xflowDriver, xflowVersion),
    ]) {
      expect(
        await writer.write(
          Kind.driverVersionExpected,
          DriverVersionExpectedBody(driver, version).encode(),
          previous: null,
        ),
        isA<Written>(),
      );
    }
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
      request.response
        ..bufferOutput = false
        ..write(begins);
      await untilRead();
      request.response.write(answer(asked.length - 1));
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

  /// The first [count] entries of [kind] in the logbook, waiting for them if
  /// need be.
  Future<List<Entry>> firstOf(Kind kind, {int count = 1}) async {
    final found = <Entry>[];
    await for (final item in reader.subscribe(kinds: {kind})) {
      if (item case final Entry entry) found.add(entry);
      if (found.length == count) return found;
    }
    throw StateError('the subscription to $kind ended');
  }

  /// The loop's trajectory, whose chain each call's entries extend.
  Future<ObjectId> startTrajectory() => write(
    Kind.parse('users-assigned-to-trajectory')!,
    utf8.encode(
      '{"trajectory":"$trajectory","mission":"${'b1' * 32}",'
      '"loopUser":"${myUid.number}","suit":"5004"}',
    ),
  );

  /// Writes a call saying [userSaid] after [after], as a loop writes it:
  /// its model request in pieces, then its proposal. Then the flight
  /// director's allow of it, its text let out live when [streams] says so.
  /// The proposal is the chain's new tip.
  Future<ObjectId> allowedCall(
    String userSaid, {
    required ObjectId after,
    bool streams = false,
  }) async {
    var tip = after;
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
      ModelRequest(tools: const [], items: [UserSaid(userSaid)]).encode(),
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
    final call = ModelRequestEntryId(request: EntryId.parse(requestEntry.hex)!);
    final allow = allowedModelCall(
      call,
      stored,
      trajectory: TrajectoryId.parse(trajectory)!,
      granted: CallGoesAsStartingModel(
        ModelAndAccount(account: cam, model: gpt),
        rules: EntryId.parse('c1' * 32)!,
      ),
      streams: streams,
      previous: requestEntry,
    );
    final proposal = await extend(
      ActionProposedByAgentLoop.kind,
      proposalOf(call),
    );
    expect(allow.proposed, EntryId.parse(proposal.hex));
    await write(FlightDirectorDecisionOnAction.kind, allow.body);
    return proposal;
  }

  /// The plans, holding cam's credential, asking the fake plan.
  ChatGptPlans plans() {
    final credentialDir = Directory('${dir.path}/credentials')..createSync();
    return ChatGptPlans({
      cam: CredentialFile(
        File('${credentialDir.path}/cam-chatgpt'),
        credentialFor(access: 'the-access-token', now: DateTime.now()),
        refresh: (_) => fail('refreshed'),
      ),
    }, endpoint: Uri.parse('http://127.0.0.1:${chatGpt.port}/v1/responses'));
  }

  test('takes an allowed model call, asks the plan, and records the reply '
      'after its take', () async {
    final proposal = await allowedCall('Hi', after: await startTrajectory());
    final logged = <String>[];
    final takeLoop = takeLoopOfAllowedModelCalls(
      entries: ModelCallTakeEntries(chatGptDriver, run, myUid, logged.add),
      subscribe: reader.subscribe,
      write: writer.write,
      passLiveText: writer.passLiveText,
      get: reader.get,
      ask: asksThrough(plans()),
      log: logged.add,
      onProblem: (p) => fail('$p'),
    );
    final running = takeLoop.run();

    // The outcome, as the loop would find it.
    final [outcome] = await firstOf(Kind.outcomeOfProposedAction)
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
      ModelCallTakeEntries(
        chatGptDriver,
        run,
        myUid,
        (_) {},
      ).readTake(take.entry)!.byThisUnit,
      isTrue,
    );

    // The driver's serving entry came first, naming this run.
    final [serving] = await firstOf(Kind.driverProcessServing)
        .timeout(const Duration(seconds: 5));
    expect(DriverProcessServing.fromEntryBody(serving.body).run, run);
    expect(logged, isEmpty);
  });

  group('live text', () {
    late UserId connecting;

    setUp(() async {
      await service.close();
      connecting = myUid;
      service = await startLogbook(connecting: () => connecting);
    });

    /// What the driver that shows it hears of a call whose allow lets its
    /// text out live when [streams] says so, and the call's outcome. The plan
    /// says `One. `, and once [until] that is heard, [then]. The empty text a
    /// run starts with is left out: whether it is heard depends on which side
    /// is quicker.
    Future<(List<String>, Entry)> heardOf(
      List<Object> then, {
      required bool streams,
      required Future<void> Function(Future<void> heard) until,
    }) async {
      await allowedCall('Hi', after: await startTrajectory(), streams: streams);
      final [call] = await firstOf(FlightDirectorDecisionOnAction.kind);
      final permission = await write(
        FlightDirectorDecisionOnAction.kind,
        DecisionBody(
          call.id,
          AllowHead(
            xflowDriver,
            DateTime.utc(2099),
            reads: const {},
            liveText: true,
          ),
          utf8.encode('where it goes'),
        ).encode(),
      );
      connecting = xflowUser;
      await write(
        Kind.take,
        TakeBody(xflowUser, TakeNonce.generate()).encode(),
        after: permission,
      );
      final heard = <String>[];
      final listening = Completer<void>();
      final first = Completer<void>();
      final ended = reader.listenForLiveText(permission).forEach((item) {
        switch (item) {
          case ListeningForLiveText():
            listening.complete();
          case LiveTextArrived(:final text):
            if (heard.isEmpty && text.text.isEmpty) return;
            heard.add(text.text);
            if (!first.isCompleted) first.complete();
          case LiveTextEnded():
            heard.add('ended');
        }
      });
      await listening.future;
      connecting = myUid;

      begins = sse([
        {'type': 'response.output_text.delta', 'delta': 'One. '},
      ]);
      untilRead = () => until(first.future);
      answer = (_) => sse(then);
      final takeLoop = takeLoopOfAllowedModelCalls(
        entries: ModelCallTakeEntries(chatGptDriver, run, myUid, fail),
        subscribe: reader.subscribe,
        write: writer.write,
        passLiveText: writer.passLiveText,
        get: reader.get,
        ask: asksThrough(plans()),
        log: fail,
        onProblem: (p) => fail('$p'),
      );
      final running = takeLoop.run();
      final [outcome] = await firstOf(Kind.outcomeOfProposedAction)
          .timeout(const Duration(seconds: 15));
      await ended.timeout(const Duration(seconds: 5));
      await takeLoop.close();
      await running;
      return (heard, outcome);
    }

    final whole = [
      {'type': 'response.output_text.delta', 'delta': 'Two.'},
      {
        'type': 'response.completed',
        'response': {
          'output': [said('One. Two.')],
        },
      },
    ];

    test('is heard while the plan is still answering', () async {
      final (heard, outcome) = await heardOf(
        whole,
        streams: true,
        until: (heard) => heard,
      );
      expect(heard.first, 'One. ');
      expect(heard.last, 'ended');
      expect(utf8.decode(outcome.body), contains('One. Two.'));
    });

    test('is taken back when the plan fails partway', () async {
      final (heard, outcome) = await heardOf(
        [
          {
            'type': 'response.failed',
            'response': {
              'error': {'code': 'server_error', 'message': 'overloaded'},
            },
          },
        ],
        streams: true,
        until: (heard) => heard,
      );
      expect(heard, ['One. ', '', 'ended']);
      expect(utf8.decode(outcome.body), contains('overloaded'));
    });

    test('is not sent when the allow does not say so', () async {
      final (heard, outcome) = await heardOf(
        whole,
        streams: false,
        until: (_) => Future.delayed(const Duration(milliseconds: 200)),
      );
      expect(heard, ['ended']);
      expect(utf8.decode(outcome.body), contains('One. Two.'));
    });
  });

  group('text from the plan that JSON can\'t carry', () {
    // U+FDD0 raw, U+FDD0 as an escape, and a lone surrogate, which can only
    // arrive as an escape; written into the event's JSON as they came.
    const bad = '\u{FDD0}\\ufdd0\\udead';
    const replaced = '\u{FFFD}\u{FFFD}\u{FFFD}';

    for (final (name, events, recorded) in [
      (
        'an answer',
        [
          '{"type":"response.output_text.delta","delta":"a $bad b"}',
          '{"type":"response.completed","response":{"output":[{"type":'
              '"message","content":[{"type":"output_text","text":"a $bad b"}'
              ']}]}}',
        ],
        'a $replaced b',
      ),
      (
        'a tool call\'s arguments, as an escape inside them',
        [
          '{"type":"response.completed","response":{"output":[{"type":'
              '"function_call","call_id":"call_1","name":"fetch_page",'
              '"arguments":"{\\"q\\":\\"\\\\udead $bad\\"}"}]}}',
        ],
        '\u{FFFD} $replaced',
      ),
      (
        'a failure\'s message',
        [
          '{"type":"response.failed","response":{"error":{"code":"x",'
              '"message":"no $bad"}}}',
        ],
        'no $replaced',
      ),
    ]) {
      test('in $name still records its outcome, and the same process answers '
          'the next call', () async {
        answer = (call) => call == 0
            ? [for (final e in events) 'data: $e\n\n'].join()
            : sse([
                {
                  'type': 'response.completed',
                  'response': {
                    'output': [said('Still here')],
                  },
                },
              ]);
        final takeLoop = takeLoopOfAllowedModelCalls(
          entries: ModelCallTakeEntries(chatGptDriver, run, myUid, (_) {}),
          subscribe: reader.subscribe,
          write: writer.write,
          passLiveText: writer.passLiveText,
          get: reader.get,
          ask: asksThrough(plans()),
          log: fail,
          onProblem: (p) => fail('$p'),
        );
        final running = takeLoop.run();

        final first = await allowedCall('Hi', after: await startTrajectory());
        await firstOf(Kind.outcomeOfProposedAction)
            .timeout(const Duration(seconds: 10));
        final second = await allowedCall('Still there?', after: first);
        final outcomes = [
          for (final entry in await firstOf(
            Kind.outcomeOfProposedAction,
            count: 2,
          ).timeout(const Duration(seconds: 10)))
            readOutcomeOfProposedAction(utf8.decode(entry.body))!,
        ];
        await takeLoop.close();
        await running;

        expect(
          [for (final outcome in outcomes) outcome.proposed.hex],
          [first.hex, second.hex],
        );
        expect(jsonEncode(outcomes.first.result), contains(recorded));
        expect(jsonEncode(outcomes.last.result), contains('Still here'));
      });
    }

    test('in an outcome the driver let through is recorded as a fixed one, '
        'and the loop goes on', () async {
      final problems = <TakeLoopProblem>[];
      final takeLoop = DriverUnitTakeLoop<ModelCallToTake, ModelOutput>(
        entries: ModelCallTakeEntries(chatGptDriver, run, myUid, (_) {}),
        subscribe: reader.subscribe,
        write: writer.write,
        perform: (_) async =>
            const Ran(FinishedModelOutput(text: '\u{FDD0}', usage: null)),
        onProblem: problems.add,
      );
      final running = takeLoop.run();

      final first = await allowedCall('Hi', after: await startTrajectory());
      final second = await allowedCall('Again', after: first);
      final outcomes = await firstOf(
        Kind.outcomeOfProposedAction,
        count: 2,
      ).timeout(const Duration(seconds: 10));
      await takeLoop.close();
      await running;

      expect(
        {
          for (final entry in outcomes)
            readOutcomeOfProposedAction(utf8.decode(entry.body))!.proposed.hex,
        },
        {first.hex, second.hex},
      );
      expect(problems, [isA<OutcomeUnencodable>(), isA<OutcomeUnencodable>()]);
    });
  });
}

/// [events] as a server-sent event stream.
String sse(List<Object> events) =>
    [for (final e in events) 'data: ${jsonEncode(e)}\n\n'].join();

/// A message output item saying [text].
Map<String, Object> said(String text) => {
  'type': 'message',
  'content': [
    {'type': 'output_text', 'text': text},
  ],
};
