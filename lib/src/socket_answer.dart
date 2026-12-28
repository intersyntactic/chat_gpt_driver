import 'package:checked_json/checked_json.dart';
import 'package:is_model_vocabulary/is_model_vocabulary.dart';
import 'package:is_outcome_vocabulary/is_outcome_vocabulary.dart';

/// One JSON line the driver writes back on its socket: a piece of the reply
/// while it streams, then the whole outcome, last.
///
/// The deployed flight director reads these lines as is_outcome_vocabulary 0.1's
/// `ProgramMessage`, so their JSON is exactly that:
/// `{"kind":"reported","progress":…}` and `{"kind":"finished","outcome":…}`.
sealed class SocketAnswerLine {
  const SocketAnswerLine();

  JsonObject toJson();

  /// [json] read back strictly: a kind other than the two, or a key the
  /// kind doesn't have, throws a [FormatException].
  static SocketAnswerLine fromJson(Object? json) {
    final object =
        JsonObject.parse(json) ??
        (throw FormatException('not a JSON object: $json'));
    final kind =
        _LineKind.parse(object.string('kind')) ??
        (throw FormatException('kind: not reported or finished'));
    if (object.keys.toSet().difference({'kind', kind.field}).isNotEmpty) {
      throw FormatException('keys: not exactly kind and ${kind.field}');
    }
    return switch (kind) {
      _LineKind.reported => ReplyPieceLine(
        _pieceText(object.object('progress')),
      ),
      _LineKind.finished => OutcomeLine(
        Outcome.fromJson(
          object.value('outcome'),
          (output) => ModelOutput.fromJson(output.toJson()),
        ),
      ),
    };
  }
}

/// The `kind` of a piece of the reply, as written inside its line.
const _pieceKind = 'modelTextArriving';

/// The text of [piece], read strictly.
String _pieceText(JsonObject piece) {
  // wire-ok: this is the wire; ReplyPieceLine.toJson writes it.
  if (piece.string('kind') != _pieceKind || piece.keys.length != 2) {
    throw const FormatException('progress: not exactly kind and text');
  }
  return piece.string('text');
}

/// A piece of the reply's text, as it streams.
final class ReplyPieceLine extends SocketAnswerLine {
  const ReplyPieceLine(this.text);

  final String text;

  @override
  JsonObject toJson() => JsonObject.of({
    'kind': _LineKind.reported.wire,
    _LineKind.reported.field: {'kind': _pieceKind, 'text': text},
  });
}

/// The call's whole outcome: the last line before the driver hangs up.
final class OutcomeLine extends SocketAnswerLine {
  const OutcomeLine(this.outcome);

  final Outcome<ModelOutput> outcome;

  @override
  JsonObject toJson() => JsonObject.of({
    'kind': _LineKind.finished.wire,
    _LineKind.finished.field: outcome.toJson((reply) => reply.toJson()),
  });
}

enum _LineKind {
  reported('reported', 'progress'),
  finished('finished', 'outcome');

  const _LineKind(this.wire, this.field);

  /// The `kind` as written.
  final String wire;

  /// The key that holds what this kind carries.
  final String field;

  static _LineKind? parse(String wire) =>
      values.where((k) => k.wire == wire).firstOrNull;
}
