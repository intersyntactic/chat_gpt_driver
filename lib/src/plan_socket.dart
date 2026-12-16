import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:checked_json/checked_json.dart';
import 'package:crypto/crypto.dart';

import 'direct_http_client.dart';
import 'responses_event.dart';

/// Opens a WebSocket to [url] with [headers], its handshake made on
/// [client]. The default, [connectDirectly], is a plain connect.
typedef ConnectsSocket = Future<WebSocket> Function(
  Uri url,
  Map<String, Object> headers,
  HttpClient client,
);

/// A WebSocket to [url], its handshake made on [client].
Future<WebSocket> connectDirectly(
  Uri url,
  Map<String, Object> headers,
  HttpClient client,
) => WebSocket.connect('$url', headers: headers, customClient: client);

/// The socket closed before the reply was whole.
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
/// the caller sees anything: the server said it ran nothing.
///
/// A request whose socket closes before its first event is not resent: the
/// server may have begun it, so a resend could spend the call twice.
/// Instead the socket pings every [pingEvery] while it is open, so a
/// connection that died while idle is closed, and seen as closed, before
/// anyone sends on it.
final class PlanSocket {
  PlanSocket._(this._socket) : opened = DateTime.now() {
    _listen(_socket);
  }

  /// A socket to [url], or null when one cannot be opened within [limit].
  /// The handshake goes straight to the host ([directHttpClient]), on a
  /// client of its own that is closed once the handshake ends: an upgraded
  /// socket no longer needs it, and closing it cuts a handshake that ran
  /// out of time.
  static Future<PlanSocket?> open(
    Uri url,
    String bearer,
    ConnectsSocket connect, {
    Duration limit = const Duration(seconds: 15),
    Duration pingEvery = const Duration(seconds: 30),
  }) async {
    final headers = <String, Object>{
      'authorization': 'Bearer $bearer',
      'OpenAI-Beta': 'responses_websockets=2026-02-06',
    };
    final client = directHttpClient();
    final connecting = connect(url, headers, client);
    try {
      final socket = await connecting.timeout(limit);
      // A pong not back within the interval closes the socket.
      socket.pingInterval = pingEvery;
      return PlanSocket._(socket);
    } on Exception {
      // A handshake that ends after all the time it had is closed unused.
      unawaited(
        connecting.then((late) => late.close(), onError: (Object _) {}),
      );
      return null;
    } finally {
      client.close(force: true);
    }
  }

  final WebSocket _socket;

  /// When the socket opened: OpenAI ends a connection at 60 minutes.
  final DateTime opened;

  /// The request in flight: its events, and the frame to resend it whole.
  StreamController<JsonObject?>? _current;
  String? _whole;
  var _continuing = false;
  var _sawEvent = false;
  var _closed = false;

  /// What the server holds for this socket once a reply is covered.
  ({String id, int items, Digest fingerprint})? _covered;

  bool get closed => _closed;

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
        _closed = true;
        _end(const PlanSocketLost('the socket failed'));
      },
      onDone: () {
        _closed = true;
        _end(PlanSocketLost('the socket closed (code ${socket.closeCode})'));
      },
      cancelOnError: false,
    );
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
