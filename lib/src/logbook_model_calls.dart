import 'dart:convert';
import 'dart:typed_data';

import 'package:is_airlock_api/is_airlock_api.dart';
import 'package:is_allowed_action_taker/is_allowed_action_taker.dart';
import 'package:is_driver_release_check/is_driver_release_check.dart'
    show TakeBody, TakeNonce;
import 'package:is_logbook_client/is_logbook_client.dart';
import 'package:is_logbook_format/is_logbook_format.dart'
    show DecisionBody, DenyHead, Kind;
import 'package:is_model_vocabulary/is_model_vocabulary.dart';
import 'package:is_outcome_vocabulary/is_outcome_vocabulary.dart';
import 'package:is_unix_socket_user_check/is_unix_socket_user_check.dart'
    show UserId;

import 'chat_gpt_plans.dart';

/// A model call the airlock allowed this driver's pool, as its decision
/// entry holds it. It's small on purpose: the taker keeps every allow it
/// sees for the life of the process, so the texts are read only when the
/// call is acted on.
final class AllowedModelCall {
  const AllowedModelCall._({
    required this.trajectory,
    required this.proposed,
    required this.request,
    required this.granted,
  });

  /// The trajectory whose chain the decision is on, as the logbook says,
  /// never as the decision's body says.
  final TrajectoryId trajectory;

  /// The proposal the decision answers, which the outcome names.
  final EntryId proposed;

  /// The [ModelRequestFromPieces] entry that holds what is sent.
  final EntryId request;

  /// The sign-in, model and effort the call goes out as.
  final CallSettingsGranted granted;

  /// [entry] read as a model call allowed to [pool]. Null when it is not a
  /// decision, is a deny, or is an allow to another pool, all of which are
  /// ordinary; also null, with why given to [log], when it is an allow to
  /// [pool] that can't be read as a model call, since the driver can do
  /// nothing with it and the airlock ends it at its valid-until.
  ///
  /// The one place a decision is read, so a change to the decision's shape
  /// changes only this.
  static AllowedModelCall? read(
    Entry entry,
    DriverPoolName pool, {
    required void Function(String line) log,
  }) {
    if (entry.kind != Kind.airlockDecisionOnAction) return null;
    // The head is read first, so denies and other pools' allows, most of
    // the backlog, skip the JSON.
    switch (DecisionBody.parse(entry.body)?.head) {
      case null || DenyHead():
        return null;
      case AllowHead(pool: final to) when to != pool:
        return null;
      case AllowHead():
        break;
    }
    final AirlockDecisionOnAction<({Object? json})> decided;
    try {
      decided = AirlockDecisionOnAction.fromEntryBody(
        entry.body,
        (json) => (json: json),
      );
    } on FormatException catch (e) {
      log(
        'decision ${entry.id.hex}: not a decision the driver reads: '
        '${e.message}',
      );
      return null;
    }
    final trajectory = entry.trajectory;
    return switch ((decided.decision, decided.reach, trajectory)) {
      (Deny(), _, _) => null,
      // The pool is checked again here, where a call is made, so nothing
      // but this arm decides what this pool acts on.
      (Allow(addressedTo: AllowHead(pool: final to)), _, _) when to != pool =>
        null,
      (
        Allow(grantedCall: final granted?),
        CallsTheModel(:final call),
        final trajectory?,
      ) =>
        AllowedModelCall._(
          trajectory: trajectory,
          proposed: decided.proposed,
          request: call.request,
          granted: granted,
        ),
      (Allow(), _, _) => () {
        log(
          'decision ${entry.id.hex}: an allow to $pool that is not a '
          'model call with call settings on a trajectory\'s chain',
        );
        return null;
      }(),
    };
  }
}

/// Reads the entry an id names, as [LogbookReader.get] does.
typedef GetsEntry = Future<Got> Function(ObjectId entry);

/// The decision, take, serving and outcome entries of one ChatGPT driver
/// process: a member of [serving]'s pool, running as [user].
final class ModelCallTakeEntries
    implements ReadsAndWritesTakeEntries<AllowedModelCall, ModelReply> {
  /// [log] gets why an allow to this pool couldn't be read.
  ModelCallTakeEntries(this._serving, this.user, this._log);

  final PoolServing _serving;

  /// The user this process runs as, which every take names.
  final UserId user;

  final void Function(String line) _log;

  @override
  EntryToWrite get serving =>
      (kind: Kind.driverPoolServing, body: _serving.toEntryBody());

  @override
  Set<Kind> get kinds => {
    Kind.airlockDecisionOnAction,
    Kind.take,
    Kind.outcomeOfProposedAction,
  };

  @override
  AllowedModelCall? allowed(Entry entry) =>
      AllowedModelCall.read(entry, _serving.pool, log: _log);

  /// A model call changes nothing in the world, so a later life finishes an
  /// earlier life's unfinished call by asking again, rather than recording
  /// that it may have run. Model calls are never sealed, for the same
  /// reason. The cost is the plan's allowance for a second ask.
  @override
  bool onlyReads(AllowedModelCall action) => true;

  @override
  EntryToWrite take(TakeNonce nonce) =>
      (kind: Kind.take, body: TakeBody(user, nonce).encode());

  @override
  ({bool byThisMember, TakeNonce nonce})? readTake(Entry entry) {
    if (entry.kind != Kind.take) return null;
    final take = TakeBody.parse(entry.body);
    if (take == null) return null;
    return (byThisMember: take.user == user, nonce: take.nonce);
  }

  @override
  EntryToWrite outcome(AllowedModelCall action, Outcome<ModelReply> outcome) =>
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
/// [plans] as its grant says. Pieces of the reply as it streams are
/// dropped: the outcome carries the whole reply.
Future<Outcome<ModelReply>> askAsAllowed(
  AllowedModelCall call, {
  required GetsEntry get,
  required ChatGptPlans plans,
}) async {
  switch (await readModelRequestTexts(call, get)) {
    case Ran(output: (:final systemPrompt, :final request)):
      final settings = call.granted.settings;
      return plans.ask(
        settings.signIn,
        settings.model,
        systemPrompt,
        request,
        effort: call.granted.effort,
      );
    case NothingRan(:final why) || StoppedPartway(:final why):
      return NothingRan(why);
  }
}

/// The most a call's piece entries may hold together, counted as their
/// JSON bodies after each is fetched. The same figure as the socket's limit
/// on a whole call, though not the same bytes; a single piece is bounded
/// only by the logbook's own write limit.
const maxTexts = 16 << 20;

/// The system prompt and request [call] sends, read through [get]: its
/// [ModelRequestFromPieces] entry, then each piece, each on [call]'s own
/// trajectory's chain as the logbook says, each text joined and checked
/// against its sha256. [NothingRan] with why when any of that fails, since
/// nothing has been sent.
///
/// The airlock checks the same before it allows; this is the driver's own
/// check of what it is about to send.
Future<Outcome<({String systemPrompt, String request})>> readModelRequestTexts(
  AllowedModelCall call,
  GetsEntry get,
) async {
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
    return Ran((systemPrompt: systemPrompt, request: requestText));
  } on ReadFailure catch (e) {
    return NothingRan('could not read the model request: $e');
  }
}

final _modelRequestKind = Kind.parse(ModelRequestFromPieces.kind)!;
final _modelRequestPieceKind = Kind.parse(ModelRequestPiece.kind)!;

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
  GotNone() => NothingRan('no entry ${id.hex}'),
  GotUnreadable(:final why) => NothingRan('${id.hex} is ${why.name}'),
  GotFailed(:final why) => NothingRan('${id.hex}: $why'),
};

/// [get], asked again after a wait when its answer may be brief: the read
/// socket unreached ([ReadUnreachable]) or the service failing to read the
/// bytes ([GotFailed]). Whatever the outcome of a call, the taker records it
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

/// The taker that carries out every model call the airlock allows
/// [entries]' pool, asking through [plans] and reading each call's texts
/// through [get], retrying its brief failures ([retryingBriefFailures]).
AllowedActionTaker<AllowedModelCall, ModelReply> takerOfAllowedModelCalls({
  required ModelCallTakeEntries entries,
  required SubscribesToEntries subscribe,
  required WritesEntry write,
  required GetsEntry get,
  required ChatGptPlans plans,
  void Function(TakerProblem problem) onProblem = writeProblemToStderr,
}) => AllowedActionTaker(
  entries: entries,
  subscribe: subscribe,
  write: write,
  perform: (call) =>
      askAsAllowed(call, get: retryingBriefFailures(get), plans: plans),
  onProblem: onProblem,
);
