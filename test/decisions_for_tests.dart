import 'dart:convert';
import 'dart:typed_data';

import 'package:is_airlock_api/is_airlock_api.dart';
import 'package:is_content_id/is_content_id.dart';
import 'package:is_logbook_format/is_logbook_format.dart' show DriverName;
import 'package:is_shapes/is_shapes.dart';
import 'package:is_chat_gpt_driver/is_chat_gpt_driver.dart' show chatGptDriver;
import 'package:is_pool_user_vocabulary/is_pool_user_vocabulary.dart' show Suit;
import 'package:test/test.dart';

/// A model driver other than the one this program serves.
final claudeCodeDriver = ModelDriver.named(
  DriverName.parse('claude-code-driver')!,
)!;

final _suit = Suit.parse('suit-1')!;

/// The airlock's decision on a proposal to run [program] on [input] on
/// [trajectory], made as the airlock makes it: the proposal read from the
/// bytes the logbook stores, after [previous], then decided. A model call goes out as
/// [granted] to [modelDriver], or is refused with [refused] when given;
/// anything else is allowed. `proposed` is the proposal's entry id.
({Uint8List body, EntryId proposed}) decided<I, O extends Object>(
  Program<I, O> program,
  I input, {
  required TrajectoryId trajectory,
  CallSettingsGranted? granted,
  ModelDriver? modelDriver,
  DenialReason? refused,
  DateTime? validUntil,
  ObjectId? previous,
}) {
  final stored = utf8.encode(
    '${ActionProposedByAgentLoop.kind}\n${previous?.hex ?? '-'}\n'
    '${proposalBody(program, input)}',
  );
  final proposal = switch (ProposalToDecide.read(stored, (
    id: trajectory,
    suit: _suit,
    reply: null,
  ))) {
    final ProposalToDecide p => p,
    NotAProposalToDecide(:final why) => fail('not a proposal: $why'),
  };
  final decision = proposal.decided(
    validUntil: validUntil ?? DateTime.utc(2099),
    blocked: {},
    modelDriverOf: (_) => modelDriver ?? chatGptDriver,
    onRead: (_) => const GrantRead(by: null),
    onWrite: (_) => const Refuse(RefusedByRules('not in these tests')),
    onStart: (_) => const Refuse(RefusedByRules('not in these tests')),
    onWebRequests: (_) => const Refuse(RefusedByRules('not in these tests')),
    onFetch: (_) => const Refuse(RefusedByRules('not in these tests')),
    onModelCall: (_) => switch (refused) {
      final reason? => Refuse(reason),
      null => GrantModelCall(
        granted ?? (throw ArgumentError('a granted call needs its settings')),
      ),
    },
    onReply: (_) => const Refuse(RefusedByRules('not in these tests')),
  );
  return (body: decision.toEntryBody(), proposed: proposal.id);
}

/// A model call of [request] decided as [decided] decides it.
({Uint8List body, EntryId proposed}) decidedModelCall(
  EntryId request, {
  required TrajectoryId trajectory,
  CallSettingsGranted? granted,
  ModelDriver? modelDriver,
  DenialReason? refused,
  ObjectId? previous,
}) => decided(
  Program.askTheModel,
  ModelRequestEntryId(request: request),
  trajectory: trajectory,
  granted: granted,
  modelDriver: modelDriver,
  refused: refused,
  previous: previous,
);

/// [program] on [input] as the body of the proposal entry a loop writes.
String proposalBody<I, O extends Object>(Program<I, O> program, I input) =>
    program.proposal(input, at: ProposedForTheModelCall.at(0));
