import 'dart:async';
import 'dart:convert';

import 'package:checked_json/checked_json.dart';
import 'package:is_conversation_vocabulary/is_conversation_vocabulary.dart'
    show PostText;
import 'package:is_driver_unit_take_loop/is_driver_unit_take_loop.dart'
    show WritesEntry;
import 'package:is_logbook_client/is_logbook_client.dart';
import 'package:is_logbook_vocabulary/is_logbook_vocabulary.dart'
    show AttachedBody, SenderWritableKind, TakeNonce;
import 'package:is_model_vocabulary/is_model_vocabulary.dart';
import 'package:is_node_vocabulary/is_node_vocabulary.dart' show EntryId;
import 'package:is_content_id/is_content_id.dart';

/// Writes one model call's text to the logbook as it arrives, for the flight
/// director to send on as a preview of the reply.
///
/// It opens with a retraction, which withdraws whatever an earlier driver
/// process wrote for the same call, then writes the text in pieces, one
/// write at a time: up to the last sentence end once [shortestGap] has
/// passed since the piece before, or all there is once some of it has
/// waited [longestWait]. No piece is longer than [longestPiece], or one that
/// couldn't be a post ([PostText]): blank text waits to lead the next piece.
/// Each entry is a root attached to the call's decision.
///
/// The call's outcome carries the whole reply, so nothing here may hold it
/// up or fail it: [close] waits for nothing and drops the text not yet
/// written, and a write that isn't recorded ends the stream alone.
final class ModelTextStream {
  /// Starts the stream of the call [proposed], allowed by [decision], as the
  /// driver process [nonce] names. [log] gets why it stopped early, if it
  /// did.
  ModelTextStream.start({
    required this._proposed,
    required this._decision,
    required this._nonce,
    required this._write,
    required this._log,
    Duration Function()? elapsed,
    this._startTimer = Timer.new,
  }) : _elapsed = elapsed ?? _sinceNow() {
    final retraction = ModelTextRetracted.of(
      proposed: _proposed,
      decision: _decision,
      nonce: _nonce,
      seq: 0,
    )!; // 0 is a seq
    unawaited(_record(ModelTextRetracted.kind, retraction));
  }

  /// The least time between the end of one piece's write and the next piece.
  static const shortestGap = Duration(seconds: 1);

  /// The longest text waits for its sentence to end.
  static const longestWait = Duration(seconds: 2);

  /// The most UTF-16 code units one piece holds, well under what a post's
  /// shape is likely to admit; the rest goes in the pieces after it.
  static const longestPiece = 1000;

  final EntryId _proposed;
  final EntryId _decision;
  final TakeNonce _nonce;
  final WritesEntry _write;
  final void Function(String line) _log;

  /// The time since some fixed moment.
  final Duration Function() _elapsed;
  final Timer Function(Duration delay, void Function() then) _startTimer;

  /// The text not yet written, in order, each part with when it arrived.
  /// Blank text waiting alone counts from the text that follows it.
  var _waiting = <({String text, Duration arrived})>[];

  /// When the last piece's write ended; null before the first.
  Duration? _lastPiece;
  var _nextSeq = 1;
  var _writing = false;
  var _ended = false;
  Timer? _timer;

  static Duration Function() _sinceNow() {
    final watch = Stopwatch()..start();
    return () => watch.elapsed;
  }

  /// Adds [text], which has just arrived.
  void add(String text) {
    if (_ended || text.isEmpty) return;
    text = replaceNonInterchangeCharacters(text);
    final before = _waitingText;
    final arrived = _elapsed();
    if (_isBlank(before)) {
      _waiting = [(text: before + text, arrived: arrived)];
    } else {
      _waiting.add((text: text, arrived: arrived));
    }
    _writeWhenDue();
  }

  /// Ends the stream: nothing more is written.
  void close() {
    _ended = true;
    _timer?.cancel();
    _waiting = [];
  }

  String get _waitingText => [for (final part in _waiting) part.text].join();

  static bool _isBlank(String text) => PostText.parse(text) == null;

  void _writeWhenDue() {
    _timer?.cancel();
    final waiting = _waitingText;
    if (_ended || _writing || _isBlank(waiting)) return;
    final now = _elapsed();
    if (_lastPiece case final last? when now - last < shortestGap) {
      _timer = _startTimer(shortestGap - (now - last), _writeWhenDue);
      return;
    }
    final most = waiting.substring(0, _wholeCharacters(waiting, longestPiece));
    final sentences = most.substring(0, _sentencesEnd(most));
    final waited = now - _waiting.first.arrived;
    final String text;
    if (waited >= longestWait) {
      text = most;
    } else if (!_isBlank(sentences)) {
      text = sentences;
    } else {
      _timer = _startTimer(longestWait - waited, _writeWhenDue);
      return;
    }
    if (_isBlank(text)) return;
    final piece = ModelTextPiece.of(
      proposed: _proposed,
      decision: _decision,
      nonce: _nonce,
      seq: _nextSeq++,
      text: text,
    )!; // not blank, so interchange text and not empty, and a seq from 1
    _drop(text.length);
    unawaited(_record(ModelTextPiece.kind, piece));
  }

  /// Takes the first [length] code units off what is waiting.
  void _drop(int length) {
    var left = length;
    while (left > 0) {
      final (:text, :arrived) = _waiting.removeAt(0);
      if (text.length > left) {
        _waiting.insert(0, (text: text.substring(left), arrived: arrived));
      }
      left -= text.length;
    }
  }

  /// The longest prefix of [text] of at most [most] code units that doesn't
  /// end inside a surrogate pair.
  static int _wholeCharacters(String text, int most) {
    if (text.length <= most) return text.length;
    return text.codeUnitAt(most) & 0xFC00 == 0xDC00 ? most - 1 : most;
  }

  static final _sentenceEnd = RegExp(r'''[.!?…]["'”’)\]*_]*\s+|[。！？]|\n+''');

  /// Where the last whole sentence in [text] ends; 0 when none has.
  static int _sentencesEnd(String text) =>
      _sentenceEnd.allMatches(text).lastOrNull?.end ?? 0;

  /// Writes [entry], then the next piece when it is due. Never throws an
  /// Exception, since nothing awaits it.
  Future<void> _record(
    SenderWritableKind kind,
    ModelTextStreamEntry entry,
  ) async {
    _writing = true;
    String? stopped;
    try {
      final body = AttachedBody(
        ObjectId.parse(_decision.hex)!, // the same digest
        utf8.encode(jsonEncode(entry.toJson())),
      ).encode();
      stopped = switch (await _write(kind, body)) {
        Written() || AlreadyRecorded() => null,
        NotTip(:final tip) => 'not the tip, ${tip.hex} is',
        WriteRefused(:final why) => 'refused: $why',
        WriteFailed(:final why) => 'failed: $why',
        Unanswered(:final why) => 'unanswered: $why',
      };
    } on Exception catch (e) {
      stopped = '${e.runtimeType}';
    }
    _writing = false;
    if (_ended) return;
    if (stopped != null) {
      _log(
        'call ${_proposed.hex}: stopped streaming its text at seq '
        '${entry.seq}: $stopped',
      );
      return close();
    }
    if (entry is ModelTextPiece) _lastPiece = _elapsed();
    _writeWhenDue();
  }
}
