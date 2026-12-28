import 'dart:async';
import 'dart:convert';
import 'dart:typed_data';

import 'package:checked_json/checked_json.dart';
import 'package:is_chat_gpt_driver/src/model_text_stream.dart';
import 'package:is_content_id/is_content_id.dart';
import 'package:is_logbook_client/is_logbook_client.dart';
import 'package:is_logbook_vocabulary/is_logbook_vocabulary.dart'
    show AttachedBody, SenderWritableKind, TakeNonce;
import 'package:is_model_vocabulary/is_model_vocabulary.dart';
import 'package:is_node_vocabulary/is_node_vocabulary.dart' show EntryId;
import 'package:test/test.dart';

/// A clock moved by hand, whose timers fire as it passes them.
final class _Clock {
  var now = Duration.zero;
  final _timers = <_HandTimer>[];

  Timer start(Duration delay, void Function() then) {
    final timer = _HandTimer(now + delay, then);
    _timers.add(timer);
    return timer;
  }

  Future<void> pass(Duration time) async {
    final until = now + time;
    while (true) {
      final due = [
        for (final t in _timers)
          if (t.isActive && t.at <= until) t,
      ]..sort((a, b) => a.at.compareTo(b.at));
      if (due.isEmpty) break;
      now = due.first.at;
      due.first.fire();
      await pumpEventQueue();
    }
    now = until;
  }
}

final class _HandTimer implements Timer {
  _HandTimer(this.at, this._then);
  final Duration at;
  final void Function() _then;

  @override
  var isActive = true;

  @override
  int get tick => isActive ? 0 : 1;

  void fire() {
    isActive = false;
    _then();
  }

  @override
  void cancel() => isActive = false;
}

void main() {
  final decision = ObjectId.of(utf8.encode('decision'));
  final decisionId = EntryId.parse(decision.hex)!;
  final proposed = EntryId.parse(ObjectId.of(utf8.encode('proposal')).hex)!;
  final nonce = TakeNonce.generate();
  final written = Written(ObjectId.of(utf8.encode('written')));

  late _Clock clock;
  late List<ModelTextStreamEntry> entries;
  late List<Duration> at;
  late List<String> logged;
  late Future<WriteResult> Function() answer;

  setUp(() {
    clock = _Clock();
    entries = [];
    at = [];
    logged = [];
    answer = () async => written;
  });

  Future<WriteResult> write(
    SenderWritableKind kind,
    List<int> body, {
    ObjectId? previous,
  }) {
    expect(previous, isNull, reason: 'each entry is a root');
    final attached = AttachedBody.parse(Uint8List.fromList(body))!;
    expect(attached.parent, decision);
    final json = JsonObject.decode(utf8.decode(attached.rest));
    entries.add(
      kind == ModelTextPiece.kind
          ? ModelTextPiece.fromJson(json)
          : ModelTextRetracted.fromJson(json),
    );
    at.add(clock.now);
    return answer();
  }

  ModelTextStream start() => ModelTextStream.start(
    proposed: proposed,
    decision: decisionId,
    nonce: nonce,
    write: write,
    log: logged.add,
    elapsed: () => clock.now,
    startTimer: clock.start,
  );

  List<String> texts() => [
    for (final e in entries)
      if (e case ModelTextPiece(:final text)) text,
  ];

  test('opens with a retraction at seq 0, before any text', () async {
    start();
    expect(entries, [
      ModelTextRetracted.of(
        proposed: proposed,
        decision: decisionId,
        nonce: nonce,
        seq: 0,
      ),
    ]);
  });

  test('a piece goes up to a sentence end, and names its call', () async {
    final stream = start();
    await pumpEventQueue();
    stream.add('It is 3.5 now');
    expect(texts(), isEmpty);
    stream.add('. And th');
    expect(
      entries.last,
      ModelTextPiece.of(
        proposed: proposed,
        decision: decisionId,
        nonce: nonce,
        seq: 1,
        text: 'It is 3.5 now. ',
      ),
    );
  });

  test('text with no sentence end goes once it has waited', () async {
    final stream = start();
    await pumpEventQueue();
    stream.add('one two');
    await clock.pass(const Duration(milliseconds: 1900));
    expect(texts(), isEmpty);
    await clock.pass(const Duration(milliseconds: 100));
    expect(texts(), ['one two']);
  });

  test('never two pieces within the gap, whole sentences or not', () async {
    final stream = start();
    await pumpEventQueue();
    for (var i = 0; i < 40; i++) {
      stream.add('S$i. ');
      await clock.pass(const Duration(milliseconds: 100));
    }
    final pieces = at.sublist(1);
    expect(pieces.length, inInclusiveRange(4, 5));
    for (var i = 1; i < pieces.length; i++) {
      expect(
        pieces[i] - pieces[i - 1],
        greaterThanOrEqualTo(ModelTextStream.shortestGap),
      );
    }
    expect([
      for (final e in entries) e.seq,
    ], List.generate(at.length, (i) => i));
  });

  test(
    'line breaks alone never go as a piece, but lead the next one',
    () async {
      final stream = start();
      await pumpEventQueue();
      stream.add('Here is the plan:\n');
      await clock.pass(const Duration(seconds: 2));
      stream.add('\n');
      await clock.pass(const Duration(seconds: 5));
      expect(texts(), ['Here is the plan:\n']);
      stream.add('- pack');
      expect(texts(), hasLength(1), reason: 'waits from when "- pack" arrived');
      await clock.pass(const Duration(seconds: 2));
      expect(texts(), ['Here is the plan:\n', '\n- pack']);
    },
  );

  test(
    'a line break waiting in front of unfinished text is no sentence',
    () async {
      final stream = start();
      await pumpEventQueue();
      stream.add('\n\nThen the next');
      expect(texts(), isEmpty);
      await clock.pass(const Duration(seconds: 2));
      expect(texts(), ['\n\nThen the next']);
    },
  );

  test('a long wait goes in pieces of at most the longest, whole characters '
      'each', () async {
    final stream = start();
    await pumpEventQueue();
    final long = 'a${'\u{1F600}' * 1200}';
    stream.add(long);
    await clock.pass(const Duration(seconds: 10));
    expect(texts().join(), long);
    expect(texts().length, 3);
    for (final text in texts()) {
      expect(text.length, lessThanOrEqualTo(ModelTextStream.longestPiece));
      expect(isInterchangeText(text), isTrue);
    }
  });

  test('text left after a sentence waits from when it arrived', () async {
    final stream = start();
    await pumpEventQueue();
    stream.add('First. ');
    await pumpEventQueue();
    await clock.pass(const Duration(milliseconds: 100));
    stream.add('Done. And then');
    await clock.pass(const Duration(milliseconds: 900));
    expect(texts(), ['First. ', 'Done. ']);
    await clock.pass(const Duration(milliseconds: 1000));
    expect(texts(), hasLength(2));
    await clock.pass(const Duration(milliseconds: 100));
    expect(texts(), ['First. ', 'Done. ', 'And then']);
    expect(
      at.last - const Duration(milliseconds: 100),
      ModelTextStream.longestWait,
    );
  });

  test('one write at a time: text waits for the write before it', () async {
    final held = Completer<WriteResult>();
    answer = () => held.future;
    final stream = start();
    stream.add('First. ');
    await clock.pass(const Duration(seconds: 5));
    expect(texts(), isEmpty);
    held.complete(written);
    await pumpEventQueue();
    expect(texts(), ['First. ']);
  });

  test('the gap counts from the end of the last piece\'s write', () async {
    final stream = start();
    await pumpEventQueue();
    final held = Completer<WriteResult>();
    answer = () => held.future;
    stream.add('First. ');
    stream.add('Second. ');
    await clock.pass(const Duration(seconds: 3));
    held.complete(written);
    await pumpEventQueue();
    await clock.pass(const Duration(milliseconds: 900));
    expect(texts(), ['First. ']);
    await clock.pass(const Duration(milliseconds: 100));
    expect(texts(), ['First. ', 'Second. ']);
  });

  for (final (name, bad) in <(String, Future<WriteResult> Function())>[
    ('refuses', () async => WriteResult.read('refused not-owner\n', decision)),
    ('doesn\'t answer', () async => const Unanswered('closed')),
    ('can\'t be reached', () async => throw const FormatException('x')),
  ]) {
    test('stops for good when the logbook $name, saying so once', () async {
      final stream = start();
      await pumpEventQueue();
      answer = bad;
      stream.add('First. ');
      await pumpEventQueue();
      answer = () async => written;
      stream.add('Second. ');
      await clock.pass(const Duration(seconds: 10));
      expect(texts(), ['First. ']);
      expect(logged, [contains('stopped streaming its text at seq 1')]);
    });
  }

  test('close drops what is waiting, and nothing is written after', () async {
    final stream = start();
    await pumpEventQueue();
    stream.add('half a sen');
    stream.close();
    stream.add('tence. ');
    await clock.pass(const Duration(seconds: 10));
    expect(texts(), isEmpty);
    expect(logged, isEmpty);
  });
}
