import 'dart:convert';
import 'dart:typed_data';

import 'package:checked_json/checked_json.dart';
import 'package:is_agent_loop_entries/is_agent_loop_entries.dart'
    show ModelRequestFromPieces, ModelRequestPiece, TextFromPieces;
import 'package:is_content_id/is_content_id.dart';
import 'package:is_driver_unit_take_loop/is_driver_unit_take_loop.dart';
import 'package:is_driver_vocabulary/is_driver_vocabulary.dart';
import 'package:is_flight_director_entries/is_flight_director_entries.dart';
import 'package:is_logbook_client/is_logbook_client.dart';
import 'package:is_logbook_vocabulary/is_logbook_vocabulary.dart'
    show DriverName, Kind, TakeBody, TakeNonce, UserId;
import 'package:is_model_vocabulary/is_model_vocabulary.dart';
import 'package:is_node_vocabulary/is_node_vocabulary.dart'
    show EntryId, TrajectoryId;
import 'package:is_outcome_vocabulary/is_outcome_vocabulary.dart';

import 'chat_gpt_plans.dart';
import 'model_text_stream.dart';

/// The one driver this program serves. It asks only ChatGPT plans, so it
/// never takes a call allowed to another model driver.
final chatGptDriver = ModelDriver.declared(
  DriverName.parse('chat-gpt-driver')!,
)!;

/// A model call the flight director allowed [chatGptDriver], as its decision
/// entry holds it. It's small on purpose: the take loop keeps every allow it
/// sees for the life of the process, so the texts are read only when the
/// call is acted on.
final class ModelCallToTake {
  const ModelCallToTake._({
    required this.trajectory,
    required this.decision,
    required this.proposed,
    required this.request,
    required this.granted,
    required this.mayStreamText,
  });

  /// The trajectory whose chain the decision is on, as the logbook says,
  /// never as the decision's body says.
  final TrajectoryId trajectory;

  /// The decision itself, which the call's streamed text attaches to.
  final EntryId decision;

  /// The proposal the decision answers, which the outcome names.
  final EntryId proposed;

  /// The [ModelRequestFromPieces] entry that holds what is sent.
  final EntryId request;

  /// The account, model and effort the call goes out as.
  final CallSettingsGranted granted;

  /// Whether the call's text may be written while the model answers: the
  /// allow has a stream grant. The grant itself is for the flight director.
  final bool mayStreamText;

  /// [entry] read as a model call allowed to [chatGptDriver]. Null when it is
  /// not a decision, is a deny, or is an allow to another driver, all of which
  /// are ordinary; also null, with why given to [log], when it is a decision
  /// that can't be read, or an allow to [chatGptDriver] that is not a model
  /// call on a trajectory's chain, since the driver can do nothing with either and
  /// the flight director ends an allow at its valid-until.
  ///
  /// The one place a decision is read, so a change to the decision's shape
  /// changes only this.
  static ModelCallToTake? read(
    Entry entry, {
    required void Function(String line) log,
  }) {
    if (entry.kind != Kind.flightDirectorDecisionOnAction) return null;
    final ReadForDriver decided;
    try {
      decided = FlightDirectorDecisionOnAction.readForDriver(
        entry.body,
        chatGptDriver,
      );
    } on FormatException catch (e) {
      log('decision ${entry.id.hex}: unreadable: ${e.message}');
      return null;
    }
    return switch ((decided, entry.trajectory)) {
      (NotForThisDriver(), _) => null,
      (
        ForThisDriver(
          entry: FlightDirectorDecisionOnAction(:final proposed),
          allow: AllowedModelCall(:final call, :final granted, :final stream),
        ),
        final trajectory?,
      ) =>
        ModelCallToTake._(
          trajectory: trajectory,
          decision: entry.entryId,
          proposed: proposed,
          request: call.request,
          granted: granted,
          mayStreamText: stream != null,
        ),
      (ForThisDriver(), _) => () {
        log(
          'decision ${entry.id.hex}: an allow to ${chatGptDriver.name} that is not a '
          'model call on a trajectory\'s chain',
        );
        return null;
      }(),
    };
  }
}

/// Reads the entry an id names, as [LogbookReader.get] does.
typedef GetsEntry = Future<Got> Function(ObjectId entry);

/// The decision, take, serving and outcome entries of one ChatGPT driver
/// process: [run] of a unit of [chatGptDriver], running as [user].
final class ModelCallTakeEntries
    implements ReadsAndWritesTakeEntries<ModelCallToTake, ModelOutput> {
  /// [log] gets why a decision, or an allow to [chatGptDriver], couldn't be
  /// read.
  ModelCallTakeEntries(UnitRun run, this.user, this._log)
    : _serving = OtherDriverProcessServing.of(
        chatGptDriver.name,
        run,
        streamsModelText: true,
      )!; // a model driver is no program driver

  final OtherDriverProcessServing _serving;

  /// The user this process runs as, which every take names.
  final UserId user;

  final void Function(String line) _log;

  @override
  EntryToWrite get serving =>
      (kind: Kind.driverProcessServing, body: _serving.toEntryBody());

  @override
  Set<Kind> get kinds => {
    Kind.flightDirectorDecisionOnAction,
    Kind.take,
    Kind.outcomeOfProposedAction,
  };

  @override
  ModelCallToTake? allowed(Entry entry) =>
      ModelCallToTake.read(entry, log: _log);

  /// A model call changes nothing in the world, so a later life finishes an
  /// earlier life's unfinished call by asking again, rather than recording
  /// that it may have run. Model calls are never sealed, for the same
  /// reason. The cost is the plan's allowance for a second ask.
  @override
  bool onlyReads(ModelCallToTake action) => true;

  @override
  EntryToWrite take(TakeNonce nonce) =>
      (kind: Kind.take, body: TakeBody(user, nonce).encode());

  @override
  ({bool byThisUnit, TakeNonce nonce})? readTake(Entry entry) {
    if (entry.kind != Kind.take) return null;
    final take = TakeBody.parse(entry.body);
    if (take == null) return null;
    return (byThisUnit: take.user == user, nonce: take.nonce);
  }

  @override
  EntryToWrite outcome(ModelCallToTake action, Outcome<ModelOutput> outcome) =>
      (
        kind: Kind.outcomeOfProposedAction,
        body: utf8.encode(
          jsonEncode(
            outcomeOfProposedActionToJson(
              action.proposed,
              outcome.toJson((reply) => reply.toJson()),
            ),
          ),
        ),
      );
}

/// Carries out [call]: reads its system prompt and request from the
/// logbook through [get] ([readModelRequestTexts]), then asks through
/// [plans] as its grant says. [report] gets each piece of the reply's text
/// as it streams; the outcome carries the whole reply.
Future<Outcome<ModelOutput>> askAsAllowed(
  ModelCallToTake call, {
  required GetsEntry get,
  required ChatGptPlans plans,
  void Function(String text) report = _dropText,
}) async {
  switch (await readModelRequestTexts(call, get)) {
    case Ran(output: (:final systemPrompt, :final request)):
      final settings = call.granted.settings;
      return plans.ask(
        settings.account,
        settings.model,
        systemPrompt,
        request,
        effort: call.granted.effort,
        report: report,
      );
    case NothingRan(:final why) || StoppedPartway(:final why):
      return NothingRan(why);
  }
}

void _dropText(String _) {}

/// The most a call's piece entries may hold together, counted as their
/// JSON bodies after each is fetched. The same figure as the socket's limit
/// on a whole call, though not the same bytes; a single piece is bounded
/// only by the logbook's own write limit.
const maxTexts = 16 << 20;

/// The system prompt and request [call] sends, read through [get]: its
/// [ModelRequestFromPieces] entry, then each piece, each on [call]'s own
/// trajectory's chain as the logbook says, each text joined and checked
/// against its sha256, and the request read as a `{tools, items}`
/// [ModelRequest], the only form the logbook carries. [NothingRan] with why
/// when any of that fails, since nothing has been sent.
///
/// This check does not rely on the flight director having made it: it is the last
/// one before the call leaves the machine.
Future<Outcome<({String systemPrompt, ModelRequest request})>>
readModelRequestTexts(ModelCallToTake call, GetsEntry get) async {
  try {
    final Uint8List requestBytes;
    switch (await _bodyOnChain(
      call.request,
      _modelRequestKind,
      call.trajectory,
      get,
    )) {
      case Ran(:final output):
        requestBytes = output;
      case NothingRan(:final why) || StoppedPartway(:final why):
        return NothingRan(why);
    }
    final ModelRequestFromPieces request;
    try {
      request = ModelRequestFromPieces.fromJson(
        JsonObject.decode(utf8.decode(requestBytes)),
      );
    } on FormatException catch (e) {
      return NothingRan('model request ${call.request.hex}: ${e.message}');
    }
    var size = 0;
    Future<Outcome<String>> textOf(TextFromPieces text) async {
      final texts = <String>[];
      for (final id in text.pieces) {
        switch (await _bodyOnChain(
          id,
          _modelRequestPieceKind,
          call.trajectory,
          get,
        )) {
          case Ran(output: final body):
            size += body.length;
            if (size > maxTexts) return const NothingRan('call too large');
            try {
              texts.add(
                ModelRequestPiece.fromJson(JsonObject.decode(utf8.decode(body)))
                    .text,
              );
            } on FormatException catch (e) {
              return NothingRan('piece ${id.hex}: ${e.message}');
            }
          case NothingRan(:final why) || StoppedPartway(:final why):
            return NothingRan(why);
        }
      }
      return text.join(texts);
    }

    final String systemPrompt;
    switch (await textOf(request.systemPrompt)) {
      case Ran(:final output):
        systemPrompt = output;
      case NothingRan(:final why) || StoppedPartway(:final why):
        return NothingRan('system prompt: $why');
    }
    final String requestText;
    switch (await textOf(request.request)) {
      case Ran(:final output):
        requestText = output;
      case NothingRan(:final why) || StoppedPartway(:final why):
        return NothingRan('request: $why');
    }
    final ModelRequest modelRequest;
    try {
      modelRequest = ModelRequest.decode(requestText);
    } on FormatException catch (e) {
      return NothingRan('request: not a {tools, items} request: ${e.message}');
    }
    return Ran((systemPrompt: systemPrompt, request: modelRequest));
  } on ReadFailure catch (e) {
    return NothingRan('could not read the model request: $e');
  }
}

final _modelRequestKind = ModelRequestFromPieces.kind;
final _modelRequestPieceKind = ModelRequestPiece.kind;

/// The body of the entry [id] names, when it is of [kind] and on
/// [trajectory]'s chain; else [NothingRan] with why.
Future<Outcome<Uint8List>> _bodyOnChain(
  EntryId id,
  Kind kind,
  TrajectoryId trajectory,
  GetsEntry get,
) async => switch (await get(ObjectId.parse(id.hex)!)) {
  GotEntry(:final entry) when entry.kind != kind => NothingRan(
    '${id.hex} is a ${entry.kind}, not a $kind',
  ),
  GotEntry(:final entry) when entry.trajectory != trajectory => NothingRan(
    '${id.hex} is not on the call\'s trajectory',
  ),
  GotEntry(:final entry) => Ran(entry.body),
  GotEntryWithoutHeader() => NothingRan('${id.hex} is in no chain'),
  // The logbook answers a read it doesn't grant this driver as it answers
  // an entry it doesn't hold.
  GotNone() => NothingRan('no entry ${id.hex} held or granted to this driver'),
  GotUnreadable(:final why) => NothingRan('${id.hex} is ${why.name}'),
  GotFailed(:final why) => NothingRan('${id.hex}: $why'),
};

/// [get], asked again after a wait when its answer may be brief: the read
/// socket unreached ([ReadUnreachable]) or the service failing to read the
/// bytes ([GotFailed]). Whatever the outcome of a call, the take loop records it
/// for good, so a hiccup must not become "nothing ran". After [attempts]
/// the last answer stands. Refusals, missing entries and wrong ones are
/// answered at once: asking again would not change them.
GetsEntry retryingBriefFailures(
  GetsEntry get, {
  Future<void> Function(Duration delay) wait = waitFor,
  int attempts = 4,
}) => (entry) async {
  for (var attempt = 1; ; attempt++) {
    final last = attempt >= attempts;
    try {
      final got = await get(entry);
      if (got is! GotFailed || last) return got;
    } on ReadUnreachable {
      if (last) rethrow;
    }
    await wait(Duration(seconds: attempt));
  }
};

/// The take loop that carries out every model call the flight director allows
/// [chatGptDriver], asking through [plans] and reading each call's texts
/// through [get], retrying its brief failures ([retryingBriefFailures]). A
/// call whose allow lets it stream has its text written as it arrives
/// ([ModelTextStream]); [log] gets why such a stream stopped early.
DriverUnitTakeLoop<ModelCallToTake, ModelOutput> takeLoopOfAllowedModelCalls({
  required ModelCallTakeEntries entries,
  required SubscribesToEntries subscribe,
  required WritesEntry write,
  required GetsEntry get,
  required ChatGptPlans plans,
  void Function(TakeLoopProblem problem) onProblem = writeProblemToStderr,
  void Function(String line) log = _dropText,
}) {
  late final DriverUnitTakeLoop<ModelCallToTake, ModelOutput> loop;
  return loop = DriverUnitTakeLoop(
    entries: entries,
    subscribe: subscribe,
    write: write,
    perform: (call) async {
      final stream = call.mayStreamText
          ? ModelTextStream.start(
              proposed: call.proposed,
              decision: call.decision,
              nonce: loop.nonce,
              write: write,
              log: log,
            )
          : null;
      try {
        return await askAsAllowed(
          call,
          get: retryingBriefFailures(get),
          plans: plans,
          report: stream?.add ?? _dropText,
        );
      } finally {
        stream?.close();
      }
    },
    onProblem: onProblem,
  );
}
