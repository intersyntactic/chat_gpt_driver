import 'package:is_chat_gpt_driver/src/responses_event.dart';
import 'package:test/test.dart';

void main() {
  /// The text of each delta in [payloads], decoded by one call's decoder.
  List<String> textsOf(List<String> payloads) {
    final decoder = ResponseEventDecoder();
    return [
      for (final payload in payloads)
        if (ResponsesEvent.parse(decoder.decode(payload)) case TextArriving(
          :final text,
        ))
          text,
    ];
  }

  String delta(String escaped) =>
      '{"type":"response.output_text.delta","delta":"$escaped"}';

  test('a surrogate pair split between two deltas stays whole', () {
    expect(textsOf([delta(r'a\ud83d'), delta(r'\ude00b')]), [
      'a',
      '\u{1F600}b',
    ]);
  });

  test('an event between the halves changes nothing', () {
    expect(
      textsOf([
        delta(r'\ud83d'),
        '{"type":"response.output_item.added"}',
        delta(r'\ude00'),
      ]),
      ['', '\u{1F600}'],
    );
  });

  test('a half whose other half never comes is U+FFFD', () {
    expect(textsOf([delta(r'a\ud83d'), delta('b'), delta('c')]), [
      'a',
      '\u{FFFD}b',
      'c',
    ]);
    expect(textsOf([delta(r'\ude00a')]), ['\u{FFFD}a']);
  });
}
