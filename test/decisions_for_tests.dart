import 'dart:typed_data';
import 'dart:convert';

import 'package:is_action_vocabulary/is_action_vocabulary.dart';
import 'package:is_agent_loop_entries/is_agent_loop_entries.dart';
import 'package:is_chat_gpt_driver/is_chat_gpt_driver.dart' show chatGptDriver;
import 'package:is_content_id/is_content_id.dart';
import 'package:is_flight_director_entries/is_flight_director_entries.dart';
import 'package:is_node_vocabulary/is_node_vocabulary.dart'
    show EntryId, TrajectoryId;
import 'package:test/test.dart';

final PlaceInTrajectory _place = ProposedForTheModelCall.at(0);

/// The body of the proposal entry a loop writes for [call].
String proposalOf(ModelRequestEntryId call) =>
    AskTheModelAction(call).proposal(at: _place);

/// The flight director's allow of [call] to [chatGptDriver] as [granted], and
/// the id of the proposal it answers, which is stored after [previous]. The
/// logbook stores the call's entries as [stored]. The call's text may go out
/// live when [streams] says so.
({Uint8List body, EntryId proposed}) allowedModelCall(
  ModelRequestEntryId call,
  Iterable<Uint8List> stored, {
  required TrajectoryId trajectory,
  required CallSettingsGranted granted,
  required ObjectId previous,
  required bool streams,
}) {
  final decided = FlightDirectorDecisionOnAction.answering(
    utf8.encode(
      '${ActionProposedByAgentLoop.kind}\n${previous.hex}\n'
      '${proposalOf(call)}',
    ),
    trajectory: trajectory,
    place: _place,
    decision: AllowedModelCall.of(
      switch (ModelRequestAsRead.of(call, stored)) {
        final ModelRequestAsRead read => read,
        ModelRequestReadNotAsNamed(:final why) => fail('not as named: $why'),
      },
      granted,
      driver: chatGptDriver,
      streams: streams,
      validUntil: DateTime.utc(2099),
      reliedOn: const [],
    ),
  );
  return (body: decided.toEntryBody(), proposed: decided.proposed);
}
