import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:checked_json/checked_json.dart';
import 'package:crypto/crypto.dart';

import 'direct_http_client.dart';
import 'responses_event.dart';

/// Opens a WebSocket to [url] with [headers]. The default,
/// [connectDirectly], never goes through a proxy.
typedef ConnectsSocket = Future<WebSocket> Function(
  Uri url,
  Map<String, Object> headers,
);

/// A WebSocket to [url], straight to its host, as [directHttpClient] is.
Future<WebSocket> connectDirectly(Uri url, Map<String, Object> headers) =>
    WebSocket.connect(
      '$url',
      headers: headers,
      customClient: directHttpClient(),
    );

/// The socket closed, or could not be reopened, before the reply was whole.
final class PlanSocketLost implements IOException {
  const PlanSocketLost(this.why);
  final String why;

  @override
  String toString() => 'PlanSocketLost: $why';
}

/// One conversation's WebSocket to the Responses API.
///
/// Over HTTP a growing conversation often misses the prompt cache, since
/// each request lands wherever it is routed. A socket keeps its previous
/// response in memory, so a later turn can be sent as a continuation:
/// `previous_response_id` and only the items added since. That is done only
/// when the new request's input starts with exactly what the socket holds,
/// checked by fingerprint; anything else is sent whole. A continuation the
/// server has lost (`previous_response_not_found`) is resent whole before
/// the caller sees anything, and so is a request whose socket closed before
/// its first event, once, on a new socket.
final class PlanSocket {
  PlanSocket._(this._url, this._headers, this._connect, this._socket)
    : _opened = DateTime.now(),
      _lastUsed = DateTime.now() {
    _listen(_socket);
  }

  /// A socket to [url], or null when one cannot be opened.
  static Future<PlanSocket?> open(
    Uri url,
    String bearer,
    ConnectsSocket connect, {
    Duration limit = const Duration(seconds: 15),
  }) async {
    final headers = <String, Object>{
      'authorization': 'Bearer $bearer',
      'OpenAI-Beta': 'responses_websockets=2026-02-06',
    };
    try {
      final socket = await connect(url, headers).timeout(limit);
      return PlanSocket._(url, headers, connect, socket);
    } on Exception {
      return null;
    }
  }

  final Uri _url;
  final Map<String, Object> _headers;
  final ConnectsSocket _connect;
  WebSocket _socket;
  final DateTime _opened;
  DateTime _lastUsed;

  /// The request in flight: its events, and the frame to resend it whole.
  StreamController<JsonObject?>? _current;
  String? _whole;
  var _continuing = false;
  var _sawEvent = false;
  var _reopened = false;
  var _closed = false;

  /// What the server holds for this socket once a reply is covered.
  ({String id, int items, Digest fingerprint})? _covered;

  bool get closed => _closed;

  /// Whether the socket is too old or idle to use: OpenAI ends a
  /// connection at 60 minutes.
  bool staleAt(DateTime now) =>
      now.difference(_opened) > const Duration(minutes: 55) ||
      now.difference(_lastUsed) > const Duration(minutes: 10);

  /// Sends [body], a whole Responses body, and streams its events: as a
  /// continuation when the socket holds the start of its input. The caller
  /// holds the socket alone until the stream ends, and passes [sent] to
  /// [covers] once the reply is whole.
  ({Stream<JsonObject?> events, SentRequest sent}) send(JsonObject body) {
    if (_closed) throw const PlanSocketLost('the socket had closed');
    assert(_current == null, 'a socket takes one request at a time');
    final input = [...body.objects('input')];
    final head =
        '${_fingerprint([body.raw('model'), body.raw('instructions')], const [])}';
    final whole = <String, Object?>{
      'type': 'response.create',
      for (final key in body.keys)
        // wire-ok: `stream` is an HTTP field; a socket request always streams.
        if (key != 'stream') key: body.raw(key),
    };
    final covered = _covered;
    final continues =
        covered != null &&
        input.length > covered.items &&
        _fingerprint([head], input.take(covered.items)) == covered.fingerprint;
    _whole = jsonEncode(whole);
    _continuing = continues;
    _sawEvent = false;
    _reopened = false;
    _covered = null;
    final controller = _current = StreamController<JsonObject?>();
    _socket.add(
      continues
          ? jsonEncode({
              ...whole,
              'previous_response_id': covered.id,
              'input': input.sublist(covered.items),
            })
          : _whole,
    );
    return (
      events: controller.stream,
      sent: SentRequest._(head, List.unmodifiable(input)),
    );
  }

  /// Whether the request just sent went as a continuation.
  bool get continued => _continuing;

  /// Records that the response [id] answered [sent], and that the next
  /// request carries the reply as [replyItems].
  void covers(SentRequest sent, String id, List<JsonObject> replyItems) {
    final items = [...sent._input, ...replyItems];
    _covered = (
      id: id,
      items: items.length,
      fingerprint: _fingerprint([sent._head], items),
    );
  }

  void close() {
    _end(const PlanSocketLost('the socket was closed'));
    _closed = true;
    unawaited(_socket.close());
  }

  void _listen(WebSocket socket) {
    socket.listen(
      (data) {
        if (!identical(socket, _socket)) return;
        _lastUsed = DateTime.now();
        final current = _current;
        if (current == null) return;
        final event = data is String ? _decode(data) : null;
        if (!_sawEvent && _continuing && _isLostState(event)) {
          _continuing = false;
          socket.add(_whole);
          return;
        }
        _sawEvent = true;
        current.add(event);
        if (_isLast(event)) _end(null);
      },
      onError: (Object _) {
        if (!identical(socket, _socket)) return;
        _closed = true;
        _end(const PlanSocketLost('the socket failed'));
      },
      onDone: () {
        if (!identical(socket, _socket)) return;
        final whole = _whole;
        if (_current != null && !_sawEvent && !_reopened && whole != null) {
          _reopened = true;
          unawaited(_reopenAndResend(whole, socket.closeCode));
          return;
        }
        _closed = true;
        _end(PlanSocketLost('the socket closed (code ${socket.closeCode})'));
      },
      cancelOnError: false,
    );
  }

  /// Opens a new socket and sends [whole] on it: the new one holds no
  /// previous response.
  Future<void> _reopenAndResend(String whole, int? closeCode) async {
    try {
      final reopened = await _connect(_url, _headers);
      // Closed while reopening, as when the call timed out: send nothing.
      if (_closed) {
        unawaited(reopened.close());
        return;
      }
      _socket = reopened;
    } on Exception {
      _closed = true;
      _end(
        PlanSocketLost(
          'the socket closed before the reply (code $closeCode) and '
          'could not be reopened',
        ),
      );
      return;
    }
    _continuing = false;
    _listen(_socket);
    _socket.add(whole);
  }

  /// Ends the request in flight, with [error] when it failed.
  void _end(PlanSocketLost? error) {
    final current = _current;
    _current = null;
    _whole = null;
    if (current == null) return;
    if (error != null) current.addError(error);
    unawaited(current.close());
  }

  static JsonObject? _decode(String data) {
    try {
      return JsonObject.parse(jsonDecode(data));
    } on FormatException {
      return null;
    }
  }

  /// Whether [event] ends its request's stream.
  static bool _isLast(JsonObject? event) =>
      switch (ResponsesEvent.parse(event)) {
        Completed() || CutOff() || Stopped() || ContinuationLost() => true,
        TextArriving() || ItemDone() || Unreadable() || Other() => false,
      };

  static bool _isLostState(JsonObject? event) =>
      ResponsesEvent.parse(event) is ContinuationLost;

  /// SHA-256 over [parts] then each of [items], as JSON: equal exactly when
  /// all of them are.
  static Digest _fingerprint(List<Object?> parts, Iterable<JsonObject> items) {
    final out = _DigestSink();
    final hash = sha256.startChunkedConversion(out);
    final utf8Sink = utf8.encoder.startChunkedConversion(hash);
    utf8Sink.add(jsonEncode(parts));
    for (final item in items) {
      utf8Sink.add('\u0000${jsonEncode(item.toJson())}');
    }
    utf8Sink.close();
    return out.digest!;
  }
}

/// A request as [PlanSocket.send] sent it, for [PlanSocket.covers].
final class SentRequest {
  SentRequest._(this._head, this._input);
  final String _head;
  final List<JsonObject> _input;
}

final class _DigestSink implements Sink<Digest> {
  Digest? digest;

  @override
  void add(Digest data) => digest = data;

  @override
  void close() {}
}
