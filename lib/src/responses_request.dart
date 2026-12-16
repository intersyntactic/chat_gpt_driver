import 'dart:convert';

import 'package:checked_json/checked_json.dart';
import 'package:is_model_vocabulary/is_model_vocabulary.dart';

import 'prompt_cache_key.dart';

/// The whole Responses API body for one call. The driver writes everything
/// but the turns itself, so the model called is only ever the one decided.
///
/// [request] takes one of two shapes:
/// - a `{tools, turns}` [ModelRequest], from which `input` is built, tools
///   and all, the same bytes for the same request every time, since a replay
///   is matched byte for byte;
/// - a JSON array, the Responses `input` itself, spliced into the body as
///   its own bytes; a POST sends those bytes, a socket re-encodes them.
///
/// A request that is neither is a [FormatException] saying why. [effort],
/// when given, goes in a `{tools, turns}` body only: an input array's body
/// holds nothing beyond what the airlock approved. [key] is the conversation's
/// [PromptCacheKey], in the body as `prompt_cache_key` and for the caller
/// to send as the `session-id` header.
({String body, PromptCacheKey key}) responsesBody(
  ModelName model,
  String systemPrompt,
  String request, {
  Effort? effort,
}) {
  final Object? json;
  try {
    json = decodeJsonRefusingDuplicateKeysAndUnsafeIntegers(request);
  } on FormatException catch (e) {
    throw FormatException('request is not JSON the driver reads: ${e.message}');
  }
  return switch (json) {
    List<Object?>(isEmpty: true) => throw const FormatException(
      'request is an empty input',
    ),
    final List<Object?> list => () {
      final items = _objects(list);
      if (items == null) {
        throw const FormatException(
          'request holds an input item that is not an object',
        );
      }
      final key = PromptCacheKey.ofConversation(model, systemPrompt, items);
      return (
        body:
            '{"model":${jsonEncode(model.value)},'
            '"instructions":${jsonEncode(systemPrompt)},'
            '"store":false,"stream":true,'
            '"prompt_cache_key":${jsonEncode(key.value)},'
            '"input":$request}',
        key: key,
      );
    }(),
    _ when JsonObject.parse(json) != null => _fromTurns(
      model,
      systemPrompt,
      ModelRequest.decode(request),
      effort,
    ),
    _ => throw const FormatException(
      'request is neither {tools, turns} nor an input array',
    ),
  };
}

/// [effort] is sent as `reasoning.effort`, spelt as given; a level the
/// model doesn't take fails the call at OpenAI. With none sent, the model
/// may not reason at all.
({String body, PromptCacheKey key}) _fromTurns(
  ModelName model,
  String systemPrompt,
  ModelRequest request,
  Effort? effort,
) {
  if (request.turns.isEmpty) {
    throw const FormatException('request has no turns');
  }
  final named = {for (final t in request.namedTools) t.name: t};
  final input = <JsonObject>[
    if (request.tools.isNotEmpty) _toolsFromHere(request.tools),
    if (request.namedTools.isNotEmpty)
      _message(_Role.developer, namedToolsNote(request.namedTools)),
    for (final turn in request.turns)
      ...switch (turn) {
        UserSaid(:final text) => [_message(_Role.user, text)],
        AgentSaid(:final text) => [_message(_Role.assistant, text)],
        AgentCalledTools(:final text, :final calls, :final continuation) =>
          _calledTools(text, calls, continuation),
        ToolAnswered(:final callId, :final result) => [
          JsonObject.of({
            'type': 'function_call_output',
            'call_id': callId.value,
            'output': switch (result) {
              ToolRan(:final images) when images.isNotEmpty => [
                {'type': 'input_text', 'text': toolOutput(result)},
                for (final image in images)
                  {'type': 'input_image', 'image_url': _dataUrl(image)},
              ],
              ToolRan() || ToolFailed() || ToolRefused() => toolOutput(result),
            },
          }),
        ],
        // ModelRequest admits only names still in namedTools here.
        NamedToolsDefined(:final names) => [
          _toolsFromHere([for (final n in names) named[n]!]),
        ],
      },
  ];
  final key = PromptCacheKey.ofConversation(model, systemPrompt, input);
  final body = jsonEncode({
    'model': model.value,
    'instructions': systemPrompt,
    'store': false,
    'stream': true,
    'prompt_cache_key': key.value,
    // Without this, store:false gives reasoning items with nothing in
    // them to send back, and the model loses its reasoning at every call.
    'include': ['reasoning.encrypted_content'],
    if (effort != null) 'reasoning': {'effort': effort.wire},
    'input': input,
  });
  return (body: body, key: key);
}

/// An `additional_tools` item: [tools] can be called from this point in the
/// input on, and nothing before it changes, so the cache holds. Offered
/// tools are one at the head; there is no `tools` field, as in Codex for
/// the plan's models.
JsonObject _toolsFromHere(List<OfferedTool> tools) => JsonObject.of({
  'type': 'additional_tools',
  'role': 'developer',
  'tools': [
    for (final tool in tools)
      {
        'type': 'function',
        'name': tool.name.value,
        'description': tool.description,
        'parameters': tool.inputSchema,
        'strict': false,
      },
  ],
});

/// The developer message that tells the model [namedTools] by name alone.
String namedToolsNote(List<OfferedTool> namedTools) =>
    'These tools exist but are not defined yet, so they cannot be called '
    'until they are defined later in this conversation: '
    '${[for (final t in namedTools) t.name.value].join(', ')}.';

/// [reply] as the input items the next request carries it as, once the
/// caller has turned it into a turn: a [FinishedReply] as [AgentSaid], a
/// [ProposedToolCalls] as [AgentCalledTools]. Null for a [CutOffReply],
/// which no request is known to carry back as it came.
List<JsonObject>? replyItems(ModelReply reply) => switch (reply) {
  FinishedReply(:final text) => [_message(_Role.assistant, text)],
  ProposedToolCalls(:final text, :final calls, :final continuation) =>
    _calledTools(text, calls, continuation),
  CutOffReply() => null,
};

List<JsonObject> _calledTools(
  String text,
  List<ToolCall> calls,
  ProviderContinuation? continuation,
) => [
  ...?_continued(continuation?.text),
  if (text.isNotEmpty) _message(_Role.assistant, text),
  for (final call in calls)
    JsonObject.of({
      'type': 'function_call',
      'call_id': call.id.value,
      'name': call.name.asSent,
      'arguments': call.input.text,
    }),
];

/// Who says a message in the input, its name the wire spelling.
enum _Role { user, assistant, developer }

JsonObject _message(_Role role, String text) =>
    JsonObject.of({'role': role.name, 'content': text});

/// The items a continuation holds, sent back unchanged ahead of the calls
/// they led to.
List<JsonObject>? _continued(String? text) => switch (text) {
  null => null,
  _ =>
    switch (decodeJsonRefusingDuplicateKeysAndUnsafeIntegers(text)) {
          final List<Object?> list => _objects(list),
          _ => null,
        } ??
        (throw const FormatException(
          'a continuation that is not a list of items',
        )),
};

/// Each of [list] as a [JsonObject], or null when one is not an object.
List<JsonObject>? _objects(List<Object?> list) {
  final objects = [for (final item in list) JsonObject.parse(item)];
  return objects.contains(null) ? null : objects.nonNulls.toList();
}

/// How a tool's result reads to the model. A `function_call_output` has no
/// error flag, so every output starts with one of these lines, written by
/// the driver alone. The first line is always the driver's, never the
/// tool's text, so a fetched page that says "refused" can't pass as the
/// airlock refusing.
const ranLine = '[tool ran]';
const failedLine = '[tool failed]';
const refusedLine = '[refused by the airlock: nothing ran]';

/// [result] as `function_call_output` text. A result with images sends this
/// as its first item, ahead of the images.
String toolOutput(ToolResult result) => switch (result) {
  ToolRan(:final text) => '$ranLine\n$text',
  ToolFailed(:final text) => '$failedLine\n$text',
  ToolRefused(:final why) => '$refusedLine\n$why',
};

/// [image] as an `input_image` URL, its media type read from its bytes.
String _dataUrl(ToolImage image) =>
    'data:${image.format.mediaType};base64,${image.base64Text}';
