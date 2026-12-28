import 'dart:convert';
import 'dart:typed_data';

import 'package:checked_json/checked_json.dart';
import 'package:is_account_vocabulary/is_account_vocabulary.dart';
import 'package:is_action_vocabulary/is_action_vocabulary.dart';
import 'package:is_agent_loop_entries/is_agent_loop_entries.dart';
import 'package:is_chat_gpt_driver/is_chat_gpt_driver.dart' show chatGptDriver;
import 'package:is_content_id/is_content_id.dart';
import 'package:is_conversation_vocabulary/is_conversation_vocabulary.dart';
import 'package:is_driver_vocabulary/is_driver_vocabulary.dart'
    show FileDriver, ModelDriver;
import 'package:is_flight_director_entries/is_flight_director_entries.dart';
import 'package:is_flight_rules/is_flight_rules.dart'
    show AllowedByRow, DenialReason;
import 'package:is_logbook_vocabulary/is_logbook_vocabulary.dart'
    show DriverName, Kind;
import 'package:is_node_vocabulary/is_node_vocabulary.dart'
    show EntryId, RuleName, TrajectoryId;
import 'package:is_relative_path_vocabulary/is_relative_path_vocabulary.dart';
import 'package:is_trajectory_os_user_vocabulary/is_trajectory_os_user_vocabulary.dart'
    show FileDriverUser, NumberedSuit;
import 'package:test/test.dart';

/// A model driver other than the one this program serves.
final claudeCodeDriver = ModelDriver.declared(
  DriverName.parse('claude-code-driver')!,
)!;

final _suit = NumberedSuit.parse('test-suit-1')!;
final PlaceInTrajectory _place = ProposedForTheModelCall.at(0);
final _until = DateTime.utc(2099);

/// A decision entry's body, and the id of the proposal it answers.
typedef Decided = ({Uint8List body, EntryId proposed});

/// An entry of [kind] holding [body], as the logbook stores it with no
/// entry before it.
Uint8List storedEntry(Kind kind, String body) => utf8.encode('$kind\n-\n$body');

/// [stored]'s id, as the logbook names it: the sha256 of its bytes.
EntryId idOfStored(Uint8List stored) =>
    EntryId.parse(ObjectId.of(stored).hex)!; // same digest

/// A model request whose system prompt is [systemPrompt] and whose request
/// is [request], one piece entry each, all stored as the logbook stores
/// them: the call naming it, and every entry, the request first.
({ModelRequestEntryId call, List<Uint8List> stored}) storedModelRequest(
  String systemPrompt,
  String request,
) {
  final systemPromptPiece = storedEntry(
    ModelRequestPiece.kind,
    jsonEncode(ModelRequestPiece.of(systemPrompt)!.toJson()),
  );
  final requestPiece = storedEntry(
    ModelRequestPiece.kind,
    jsonEncode(ModelRequestPiece.of(request)!.toJson()),
  );
  TextFromPieces textOf(Uint8List piece, String text) => TextFromPieces.of(
    pieces: [idOfStored(piece)],
    sha256: ObjectId.of(utf8.encode(text)),
  )!;
  final stored = storedEntry(
    ModelRequestFromPieces.kind,
    jsonEncode(
      ModelRequestFromPieces(
        systemPrompt: textOf(systemPromptPiece, systemPrompt),
        request: textOf(requestPiece, request),
      ).toJson(),
    ),
  );
  return (
    call: ModelRequestEntryId(request: idOfStored(stored)),
    stored: [stored, systemPromptPiece, requestPiece],
  );
}

/// [decision] on the proposal of [action], made as the flight director
/// makes it: from the bytes the logbook stores for the proposal, after
/// [previous], on [trajectory].
Decided _answering(
  Action<Object> action,
  Decision decision, {
  required TrajectoryId trajectory,
  ObjectId? previous,
}) {
  final decided = FlightDirectorDecisionOnAction.answering(
    utf8.encode(
      '${ActionProposedByAgentLoop.kind}\n${previous?.hex ?? '-'}\n'
      '${action.proposal(at: _place)}',
    ),
    trajectory: trajectory,
    place: _place,
    decision: decision,
  );
  return (body: decided.toEntryBody(), proposed: decided.proposed);
}

/// Lets a call's text go out while it runs, through xflow's driver.
final GrantToStreamModelText streamGrant = () {
  PostShape shape(Map<String, Object?> body) => PostShape.fromJson(
    JsonValue.parse({
      'platform': 'xflow',
      'driver': 'xflow-driver',
      'toConversation': {'pinned': 'conversation'},
      'escapeTables': {'plain': <String, Object?>{}},
      'templates': {
        'body': {
          'object': {
            ...body,
            'at': {'streamPosition': <String, Object?>{}},
          },
        },
      },
      'body': 'body',
      'maxRequestsPerPost': 1,
    }),
  );
  PostShape saying(String word) => shape({
    'kind': {'literal': word},
  });
  return GrantToStreamModelText.of(
    piece: saying('piece'),
    retraction: saying('retraction'),
    end: saying('end'),
    to: PostEndpoint.of(PlatformName.parse('xflow')!, {
      PinName.parse('conversation')!: 'c',
    })!,
    asAccount: Account.parse('hart')!,
    by: AllowedByRow(
      RuleName.parse('stream')!,
      rules: EntryId.parse('c1' * 32)!,
    ),
  )!;
}();

/// The model call naming [call], whose entries the logbook stores as
/// [stored], decided on [trajectory]: denied with [refused] when given,
/// else allowed to [modelDriver] ([chatGptDriver] by default) as
/// [granted].
Decided decidedModelCall(
  ModelRequestEntryId call,
  Iterable<Uint8List> stored, {
  required TrajectoryId trajectory,
  CallSettingsGranted? granted,
  ModelDriver? modelDriver,
  GrantToStreamModelText? stream,
  DenialReason? refused,
  ObjectId? previous,
}) {
  final action = AskTheModelAction(call);
  if (refused != null) {
    return _answering(
      action,
      Deny.of(action, refused, const []),
      trajectory: trajectory,
      previous: previous,
    );
  }
  final asRead = switch (ModelRequestAsRead.of(call, stored)) {
    final ModelRequestAsRead read => read,
    ModelRequestReadNotAsNamed(:final why) => fail('not as named: $why'),
  };
  return _answering(
    action,
    AllowedModelCall.of(
      asRead,
      granted ?? (throw ArgumentError('a granted call needs its settings')),
      driver: modelDriver ?? chatGptDriver,
      stream: stream,
      validUntil: _until,
      reliedOn: const [],
    ),
    trajectory: trajectory,
    previous: previous,
  );
}

/// A read of [path] allowed to a file driver, on [trajectory].
Decided decidedRead(RelativePath path, {required TrajectoryId trajectory}) =>
    _answering(
      ReadAction(path),
      AllowedRead.of(
        path,
        by: null,
        driver: FileDriver(FileDriverUser.of(_suit)),
        validUntil: _until,
        reliedOn: const [],
      ),
      trajectory: trajectory,
    );
