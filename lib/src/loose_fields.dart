import 'package:checked_json/checked_json.dart';

/// Readers for what OpenAI sends, where a field of the wrong kind is
/// skipped rather than refused: each gives the field when it is of its
/// kind, and null when it is absent, null, or of any other kind.
extension LooseFields on JsonObject {
  String? stringLoosely(String k) => _loosely(() => stringOrNull(k));
  int? integerLoosely(String k) => _loosely(() => integerOrNull(k));
  num? numberLoosely(String k) => _loosely(() => numberOrNull(k));
  JsonObject? objectLoosely(String k) => _loosely(() => objectOrNull(k));
  List<Object?>? listLoosely(String k) => _loosely(() => listOrNull(k));

  static T? _loosely<T>(T? Function() read) {
    try {
      return read();
    } on JsonFieldException {
      return null;
    }
  }
}
