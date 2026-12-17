import 'package:checked_json/checked_json.dart';

/// Readers for what OpenAI sends, where a field of the wrong kind is
/// skipped rather than refused: read the field with `valueOrNull`, then
/// each gives the value when it is of its kind, and null when it is
/// absent, null, or of any other kind.
extension LooseValue on JsonValue? {
  String? get looseString => _loosely(() => this?.asString());
  int? get looseInteger => _loosely(() => this?.asInteger());
  num? get looseNumber => _loosely(() => this?.asNumber());
  JsonObject? get looseObject => _loosely(() => this?.asObject());
  Iterable<JsonValue>? get looseList => _loosely(() => this?.asList());

  static T? _loosely<T>(T? Function() read) {
    try {
      return read();
    } on JsonFieldException {
      return null;
    }
  }
}
