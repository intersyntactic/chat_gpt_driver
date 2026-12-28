import 'dart:convert';

import 'package:checked_json/checked_json.dart';

import 'few_words.dart';
import 'loose_fields.dart';

/// The `data:` payloads of a server-sent event stream, each a JSON object,
/// or null when it is not one. A chunk boundary can fall anywhere, mid-line
/// included; `event:` lines are skipped, since each payload names its own
/// type. Each is decoded by one [ResponseEventDecoder].
Stream<JsonObject?> sseData(Stream<String> chunks) async* {
  final decoder = ResponseEventDecoder();
  await for (final line in chunks.transform(const LineSplitter())) {
    if (!line.startsWith('data:')) continue;
    final payload = line.substring(5).trim();
    if (payload.isEmpty) continue;
    yield decoder.decode(payload);
  }
}

/// [text], a JSON object OpenAI sent, or null when it is not one. What it
/// sent already happened, so a lone surrogate or noncharacter in it, plain
/// or as an escape, is kept as U+FFFD rather than losing the whole event.
JsonObject? decodeResponse(String text) {
  try {
    return JsonObject.decodeReplacingNonInterchangeCharacters(text);
  } on FormatException {
    return null;
  }
}

/// Decodes one call's events, in order, each as [decodeResponse] does, except
/// that a surrogate pair split between two text deltas stays whole: the first
/// half is held back, and starts the delta that brings the second.
final class ResponseEventDecoder {
  /// The first half of a pair, or empty.
  var _held = '';

  static final _surrogateEscape = RegExp(r'\\u[dD][89a-fA-F]');

  JsonObject? decode(String payload) {
    final json = decodeResponse(payload);
    if (json == null ||
        (_held.isEmpty && !_surrogateEscape.hasMatch(payload)) ||
        _EventKind.parse(json.valueOrNull('type').looseString) !=
            _EventKind.textDelta) {
      return json;
    }
    // Decoded again as it came, since [json] has U+FFFD for each half.
    final Object? asSent = jsonDecode(payload);
    if (asSent case {'delta': final String delta}) {
      final text = _held + delta;
      final whole = text.isNotEmpty && _isFirstHalf(text.codeUnits.last)
          ? text.length - 1
          : text.length;
      _held = text.substring(whole);
      return json.withFields({
        'delta': replaceNonInterchangeCharacters(text.substring(0, whole)),
      });
    }
    return json;
  }

  static bool _isFirstHalf(int codeUnit) => codeUnit & 0xFC00 == 0xD800;
}

/// The error codes the driver acts on; any other is only reported.
enum _ErrorCode {
  previousResponseNotFound('previous_response_not_found');

  const _ErrorCode(this.wireName);
  final String wireName;

  static _ErrorCode? parse(String? wireName) =>
      {for (final c in values) c.wireName: c}[wireName];
}

/// The kinds of stream event the driver reads; every other kind is [Other].
enum _EventKind {
  textDelta('response.output_text.delta'),
  itemDone('response.output_item.done'),
  completed('response.completed'),
  incomplete('response.incomplete'),
  failed('response.failed'),
  error('error');

  const _EventKind(this.wireName);
  final String wireName;

  static final _byWireName = {for (final k in values) k.wireName: k};
  static _EventKind? parse(String? wireName) => _byWireName[wireName];
}

/// One event of the Responses API's stream, read once here so nothing else
/// reads its fields.
sealed class ResponsesEvent {
  const ResponsesEvent();

  /// The event [json] is, or [Unreadable] when the payload was not a JSON
  /// object. A known kind missing what it needs is [Other].
  static ResponsesEvent parse(JsonObject? json) {
    if (json == null) return const Unreadable();
    final response = json.valueOrNull('response').looseObject;
    return switch (_EventKind.parse(json.valueOrNull('type').looseString)) {
      _EventKind.textDelta => switch (json.valueOrNull('delta').looseString) {
        final delta? => TextArriving(delta),
        null => const Other(),
      },
      _EventKind.itemDone => switch (json
          .valueOrNull('output_index')
          .looseInteger) {
        final index? when json.has('item') => ItemDone(
          index,
          OutputItem.parse(json.valueOrNull('item').looseObject),
        ),
        _ => const Other(),
      },
      _EventKind.completed when json.has('response') => Completed(
        _output(response),
        _spent(response),
        response?.valueOrNull('id').looseString,
      ),
      _EventKind.completed => const Other(),
      _EventKind.incomplete => CutOff(
        _output(response),
        _spent(response),
        response
                ?.valueOrNull('incomplete_details')
                .looseObject
                ?.valueOrNull('reason')
                .looseString ??
            'no reason given',
      ),
      _EventKind.failed => switch (response) {
        final r? when r.has('error') => Stopped(
          'failed: ${_error(r.valueOrNull('error').looseObject)}',
        ),
        _ => const Stopped('failed'),
      },
      _EventKind.error => switch (json.has('error')
          ? json.valueOrNull('error').looseObject
          : json) {
        final error?
            when _ErrorCode.parse(error.valueOrNull('code').looseString) ==
                _ErrorCode.previousResponseNotFound =>
          const ContinuationLost(),
        final error => Stopped(_error(error)),
      },
      null => const Other(),
    };
  }

  /// A response's output items, or null when it lists none.
  static List<OutputItem>? _output(JsonObject? response) =>
      switch (response?.valueOrNull('output').looseList) {
        final output? when output.isNotEmpty => [
          for (final item in output) OutputItem.parse(item.looseObject),
        ],
        _ => null,
      };

  /// A response's `usage`, or null when it has none. OpenAI counts cached
  /// and cache-written tokens inside `input_tokens`; [Spent.input] is what
  /// is left once they are taken out.
  static Spent? _spent(JsonObject? response) {
    final usage = response?.valueOrNull('usage').looseObject;
    if (usage == null) return null;
    final (input, output) = (
      usage.valueOrNull('input_tokens').looseInteger,
      usage.valueOrNull('output_tokens').looseInteger,
    );
    if (input == null || output == null) return null;
    final details = usage.valueOrNull('input_tokens_details').looseObject;
    final cached = details?.valueOrNull('cached_tokens').looseInteger ?? 0;
    final written = details?.valueOrNull('cache_write_tokens').looseInteger;
    return (
      input: input - cached - (written ?? 0),
      cached: cached,
      output: output,
      cacheWritten: written,
      reasoning: usage
          .valueOrNull('output_tokens_details')
          .looseObject
          ?.valueOrNull('reasoning_tokens')
          .looseInteger,
    );
  }

  static String _error(JsonObject? error) => _words(switch ((
    error?.valueOrNull('code').looseString,
    error?.valueOrNull('message').looseString,
  )) {
    (final code?, final message?) => '$code: $message',
    (null, final message?) => message,
    (final code?, null) => code,
    (null, null) => 'an error of no kind',
  });

  static String _words(String text) => fewWords(text);
}

/// A piece of the reply's text as it streams.
final class TextArriving extends ResponsesEvent {
  const TextArriving(this.text);
  final String text;
}

/// Output item [index] is whole. With `store: false` the completed response
/// can list no output, and these are the reply.
final class ItemDone extends ResponsesEvent {
  const ItemDone(this.index, this.item);
  final int index;
  final OutputItem item;
}

/// The kinds of output item the driver reads; every other kind is
/// [OtherItem].
enum _ItemKind {
  message('message'),
  functionCall('function_call'),
  reasoning('reasoning');

  const _ItemKind(this.wireName);
  final String wireName;

  static final _byWireName = {for (final k in values) k.wireName: k};
  static _ItemKind? parse(String? wireName) => _byWireName[wireName];
}

/// The kinds of a message's content part that carry its text.
enum _PartKind {
  outputText('output_text'),
  refusal('refusal');

  const _PartKind(this.wireName);
  final String wireName;

  static final _byWireName = {for (final k in values) k.wireName: k};
  static _PartKind? parse(String? wireName) => _byWireName[wireName];
}

/// One item of a response's output, read once here.
sealed class OutputItem {
  const OutputItem();

  /// The item [item] is; [OtherItem] when it is not an object or not a kind
  /// the reply needs.
  static OutputItem parse(JsonObject? item) => switch (item) {
    null => const OtherItem(),
    final item => _parse(item),
  };

  static OutputItem _parse(JsonObject item) =>
      switch (_ItemKind.parse(item.valueOrNull('type').looseString)) {
        _ItemKind.message => switch (item.valueOrNull('content').looseList) {
          final content? => SaidItem(
            [
              for (final part in content)
                switch (part.looseObject) {
                  final part? => switch (_PartKind.parse(
                    part.valueOrNull('type').looseString,
                  )) {
                    _PartKind.outputText =>
                      part.valueOrNull('text').looseString ?? '',
                    _PartKind.refusal =>
                      part.valueOrNull('refusal').looseString ?? '',
                    null => '',
                  },
                  null => '',
                },
            ].join(),
          ),
          null => const OtherItem(),
        },
        _ItemKind.functionCall => switch ((
          item.valueOrNull('call_id').looseString,
          item.valueOrNull('name').looseString,
          item.valueOrNull('arguments').looseString,
        )) {
          (final callId?, final name?, final arguments?) => CallItem(
            callId,
            name,
            arguments,
          ),
          _ => const OtherItem(),
        },
        _ItemKind.reasoning => ReasoningItem(item),
        null => const OtherItem(),
      };
}

/// A message: its text and refusal parts, in order.
final class SaidItem extends OutputItem {
  const SaidItem(this.text);
  final String text;
}

/// A proposed call: [callId] (never the item's own `fc_` id), the tool
/// name as the model wrote it, and its [arguments] as the text that came.
final class CallItem extends OutputItem {
  const CallItem(this.callId, this.name, this.arguments);
  final String callId;
  final String name;
  final String arguments;
}

/// The model's reasoning, which under `store: false` must be sent back,
/// as it came, ahead of the calls it led to.
final class ReasoningItem extends OutputItem {
  const ReasoningItem(this.json);
  final JsonObject json;
}

/// Anything else, which carries nothing the reply needs.
final class OtherItem extends OutputItem {
  const OtherItem();
}

/// What one call spent, each count separate: [input] holds neither
/// [cached] nor [cacheWritten]. [reasoning] is the part of [output] the
/// model spent reasoning. [cacheWritten] and [reasoning] are null when
/// OpenAI did not say.
typedef Spent = ({
  int input,
  int cached,
  int output,
  int? cacheWritten,
  int? reasoning,
});

/// The reply is whole. [output] is its items, or null when the response
/// listed none.
final class Completed extends ResponsesEvent {
  const Completed(this.output, this.spent, this.id);
  final List<OutputItem>? output;
  final Spent? spent;

  /// The response's id, which a later request on the same socket can
  /// continue from; null when it came without one.
  final String? id;
}

/// The reply stopped before the model was done, because [reason] (such as
/// `max_output_tokens`), but tokens were spent and [output] came back.
final class CutOff extends ResponsesEvent {
  const CutOff(this.output, this.spent, this.reason);
  final List<OutputItem>? output;
  final Spent? spent;
  final String reason;
}

/// The call failed, and no reply came back, because [why].
final class Stopped extends ResponsesEvent {
  const Stopped(this.why);
  final String why;
}

/// A continuation's `previous_response_id` is no longer held by the
/// server, so nothing ran; the request can be sent again whole.
final class ContinuationLost extends ResponsesEvent {
  const ContinuationLost();
}

/// A payload that is not a JSON object.
final class Unreadable extends ResponsesEvent {
  const Unreadable();
}

/// Any other event, such as `response.created`.
final class Other extends ResponsesEvent {
  const Other();
}
