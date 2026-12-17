import 'package:checked_json/checked_json.dart'
    show replaceNonInterchangeCharacters;

/// At most 200 UTF-16 code units of [text], ending in `…` when cut: a
/// refusal is kept for good, so a few words, not a body. The words go into
/// an outcome, so a cut that splits a surrogate pair, or a character JSON
/// can't carry, gets U+FFFD in its place.
String fewWords(String text) => replaceNonInterchangeCharacters(
  text.length <= 200 ? text : '${text.substring(0, 200)}…',
);
