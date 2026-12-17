import 'dart:convert';

import 'package:is_chat_gpt_driver/is_chat_gpt_driver.dart';
import 'package:is_model_vocabulary/is_model_vocabulary.dart';
import 'package:is_outcome_vocabulary/is_outcome_vocabulary.dart';
import 'package:test/test.dart';

/// The bytes the flight director's socket reader reads. A StoppedPartway with no
/// `done` has no `done` key, which is_outcome_vocabulary 0.2's reader takes
/// as null.
void main() {
  String line(SocketAnswerLine l) => jsonEncode(l.toJson());

  test('a piece of the reply is written as a report', () {
    expect(
      line(const ReplyPieceLine(ModelTextArriving('Hi'))),
      '{"kind":"reported","progress":{"kind":"modelTextArriving","text":"Hi"}}',
    );
  });

  test('each outcome is written as a finished message', () {
    expect(
      line(const OutcomeLine(NothingRan('no credential for x'))),
      '{"kind":"finished","outcome":{"kind":"nothingRan",'
      '"why":"no credential for x"}}',
    );
    expect(
      line(const OutcomeLine(StoppedPartway(why: 'timed out', done: null))),
      '{"kind":"finished","outcome":{"kind":"stoppedPartway",'
      '"why":"timed out"}}',
    );
    const reply = FinishedModelOutput(text: 'Hi', usage: null);
    expect(
      line(const OutcomeLine(Ran(reply))),
      '{"kind":"finished","outcome":{"kind":"ran",'
      '"output":${jsonEncode(reply.toJson())}}}',
    );
  });

  test('each line reads back as it was written', () {
    for (final l in [
      const ReplyPieceLine(ModelTextArriving('Hi')),
      const OutcomeLine(NothingRan('why')),
      const OutcomeLine(Ran(FinishedModelOutput(text: 'Hi', usage: null))),
    ]) {
      final json = jsonDecode(line(l));
      expect(line(SocketAnswerLine.fromJson(json)), line(l));
    }
  });

  test('a line of another kind, or with an extra key, is refused', () {
    expect(
      () => SocketAnswerLine.fromJson({
        'kind': 'progress',
        'progress': <String, Object?>{},
      }),
      throwsFormatException,
    );
    expect(
      () => SocketAnswerLine.fromJson({
        'kind': 'finished',
        'outcome': {'kind': 'nothingRan', 'why': 'x'},
        'extra': 1,
      }),
      throwsFormatException,
    );
  });
}
