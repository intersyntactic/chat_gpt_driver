import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:is_account_vocabulary/is_account_vocabulary.dart';
import 'package:checked_json/checked_json.dart';
import 'package:is_driver_unit_take_loop/is_driver_unit_take_loop.dart'
    show unencodableAfterRunning, unencodableNothingRan;
import 'package:is_logbook_vocabulary/is_logbook_vocabulary.dart' show UserId;
import 'package:is_model_vocabulary/is_model_vocabulary.dart';
import 'package:is_outcome_vocabulary/is_outcome_vocabulary.dart';
import 'package:is_unix_socket_user_check/is_unix_socket_user_check.dart';

import 'chat_gpt_plans.dart';
import 'credential_file.dart';
import 'socket_answer.dart';

/// The ChatGPT driver as a service on a Unix socket, for the flight director.s user
/// alone: each call it is handed goes to the model through [ChatGptPlans].
///
/// A caller connects, writes one call as JSON and closes its side:
///
///     {"account":"…","model":"…","systemPrompt":"…","request":"…"}
///
/// The driver answers one JSON line per message and closes: any number of
/// `{"kind":"reported","progress":…}` while the reply streams, then one
/// `{"kind":"finished","outcome":…}`, the `Outcome<ModelOutput>`
/// ([SocketAnswerLine]). Who is calling is read from the socket as the
/// kernel reports it, never from the call. It runs as its own user, so a
/// credential's tokens are readable and writable by this process and no other.
final class ChatGptDriver {
  ChatGptDriver._(
    this._plans,
    this._reasoningEffort,
    this._log,
    this._socketUserCheck,
    this._socket,
    this._server,
  );

  /// Listens on [socket] for the user [caller] alone, asking the model as
  /// the credentials in [credentials] at [endpoint], as [ChatGptPlans] does.
  /// [limit] is how long one call may run; [reasoningEffort], when given,
  /// is asked of every `{tools, items}` call; [socketUserReader] reads each
  /// caller's user from the kernel, the running kernel's by default. A
  /// socket file nothing listens on is replaced.
  static Future<ChatGptDriver> start(
    Map<Account, CredentialFile> credentials, {
    required UserId caller,
    required File socket,
    Uri? endpoint,
    Duration limit = const Duration(minutes: 10),
    Effort? reasoningEffort,
    void Function(String line)? log,
    SocketUserReader? socketUserReader,
  }) async {
    final driver = ChatGptDriver._(
      ChatGptPlans(credentials, endpoint: endpoint, limit: limit, log: log),
      reasoningEffort,
      log ?? _silent,
      SocketUserCheck.only(caller, reader: socketUserReader),
      socket,
      await _bind(socket),
    );
    driver._server.listen(driver._serve);
    return driver;
  }

  final ChatGptPlans _plans;

  /// How hard the model reasons on a `{tools, items}` call; null sends none.
  final Effort? _reasoningEffort;

  final void Function(String line) _log;

  final SocketUserCheck _socketUserCheck;
  final File _socket;
  final ServerSocket _server;

  static void _silent(String _) {}

  /// A whole call, its system prompt and a trajectory's items, fits well
  /// inside this.
  static const maxCall = 16 << 20;

  static Future<ServerSocket> _bind(File socket) async {
    final address = InternetAddress(
      socket.path,
      type: InternetAddressType.unix,
    );
    if (socket.existsSync()) {
      try {
        (await Socket.connect(address, 0)).destroy();
        throw StateError('a service is already listening on ${socket.path}');
      } on SocketException {
        socket.deleteSync();
      }
    }
    return ServerSocket.bind(address, 0);
  }

  Future<void> close() async {
    _plans.close();
    await _server.close();
    if (_socket.existsSync()) _socket.deleteSync();
  }

  Future<void> _serve(Socket socket) async {
    try {
      final verdict = _socketUserCheck.decide(socket);
      if (verdict is! Allowed) {
        _log('refused a caller: $verdict');
        socket.destroy();
        return;
      }
      final bytes = BytesBuilder(copy: false);
      var tooLarge = false;
      await for (final chunk in socket) {
        if (bytes.length + chunk.length > maxCall) {
          tooLarge = true;
          break;
        }
        bytes.add(chunk);
      }
      if (tooLarge) {
        _write(socket, const OutcomeLine(NothingRan('call too large')));
        await socket.close();
        return;
      }
      final ModelCall call;
      final ModelRequest request;
      try {
        call = ModelCall.fromJson(
          decodeJsonRefusingDuplicateKeysAndUnsafeIntegers(
            utf8.decode(bytes.takeBytes(), allowMalformed: true),
          ),
        );
      } on FormatException catch (e) {
        _write(socket, OutcomeLine(NothingRan('not a call: ${e.message}')));
        await socket.close();
        return;
      }
      try {
        request = ModelRequest.decode(call.request);
      } on FormatException catch (e) {
        _write(
          socket,
          OutcomeLine(
            NothingRan('request: not a {tools, items} request: ${e.message}'),
          ),
        );
        await socket.close();
        return;
      }
      final outcome = await _plans.ask(
        call.account,
        call.model,
        call.systemPrompt,
        request,
        effort: _reasoningEffort,
        report: (piece) => _write(socket, ReplyPieceLine(piece)),
      );
      _write(socket, OutcomeLine(outcome));
      await socket.close();
    } on SocketException {
      socket.destroy();
    } on Exception catch (e) {
      // Any other failure ends this call alone: the server keeps serving.
      _log('a call failed: ${e.runtimeType}');
      socket.destroy();
    }
  }

  /// Writes [line]. One JSON can't carry is written in a form it can, so
  /// a caller always hears how its call ended: a piece with U+FFFD in
  /// place of each character JSON can't carry, and an outcome as the take
  /// loop's fixed outcome of the same truth.
  void _write(Socket socket, SocketAnswerLine line) {
    String encoded;
    try {
      encoded = jsonEncode(line.toJson());
    } on Exception catch (e) {
      _log('a line JSON can\'t carry: ${e.runtimeType}');
      encoded = jsonEncode(
        switch (line) {
          ReplyPieceLine(:final piece) => ReplyPieceLine(
            ModelTextArriving(replaceNonInterchangeCharacters(piece.text)),
          ),
          OutcomeLine(outcome: NothingRan()) => const OutcomeLine(
            unencodableNothingRan,
          ),
          OutcomeLine() => const OutcomeLine(unencodableAfterRunning),
        }.toJson(),
      );
    }
    socket.add(utf8.encode('$encoded\n'));
  }
}
