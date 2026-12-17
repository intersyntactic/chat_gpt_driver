import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:checked_json/checked_json.dart';
import 'package:is_model_vocabulary/is_model_vocabulary.dart';
import 'package:is_outcome_vocabulary/is_outcome_vocabulary.dart';

import 'direct_http_client.dart';
import 'few_words.dart';
import 'loose_fields.dart';
import 'plan_socket.dart';
import 'plan_usage_headers.dart';
import 'prompt_cache_key.dart';
import 'responses_event.dart';
import 'responses_request.dart';
import 'credential_file.dart';

/// Asks the model through ChatGPT plans, holding the credential of the account the call
/// names: over a WebSocket kept per conversation ([PlanSocket]), so a later
/// turn can reuse the cache, or one streamed POST when no socket is free or
/// none opens. Whoever handed it the call, the socket or the logbook, it
/// knows nothing of.
///
/// The body's `input` is built from the call's [ModelRequest], tools and
/// all ([responsesBody]); a continuation sends only the items added since.
/// The rest of the body is written here, so the model called is only ever
/// the one decided. A reply that calls tools is a [ProposedToolCalls]:
/// nothing here runs a tool.
final class ChatGptPlans {
  /// Asks with the credentials in [credentials] at [endpoint], the Responses API by
  /// default, always reached directly, never through a proxy. [limit] is
  /// how long one call may run. [log] gets a failed call's status,
  /// unreadable events, how each call went and each whole call's reasoning
  /// tokens: for whoever runs the driver, not the record. Never a token.
  /// Sockets go to [endpoint] as `wss` (`ws` for `http`), opened by
  /// [connectSocket], and close once idle for [socketIdle] or 55 minutes
  /// after opening; with [sockets] false every call is a POST.
  ChatGptPlans(
    Map<ModelSignInName, CredentialFile> credentials, {
    Uri? endpoint,
    this.limit = const Duration(minutes: 10),
    void Function(String line)? log,
    this._sockets = true,
    this._connectSocket = connectDirectly,
    this._socketIdle = const Duration(minutes: 10),
  }) : _credentials = Map.unmodifiable(credentials),
       _endpoint = endpoint ?? Uri.parse('https://api.openai.com/v1/responses'),
       _log = log ?? _silent;

  final Map<ModelSignInName, CredentialFile> _credentials;
  final Uri _endpoint;
  final bool _sockets;
  final ConnectsSocket _connectSocket;
  final Duration _socketIdle;

  /// How long after opening a socket is closed: OpenAI ends a connection at
  /// 60 minutes.
  static const _socketLife = Duration(minutes: 55);

  /// Each conversation's socket while no call holds it, by the account it
  /// was opened as. A call takes its socket out and puts it back once the
  /// reply is covered, so no socket in here is mid-call. Each waits with
  /// the timer that closes it when no call takes it in time.
  final _free =
      <
        (ModelSignInName, PromptCacheKey),
        ({PlanSocket socket, Timer closes})
      >{};

  /// The conversations whose socket a call holds or is opening: a second
  /// call for one of them goes over HTTP.
  final _claimed = <(ModelSignInName, PromptCacheKey)>{};

  /// The sockets calls hold, so [close] reaches them too.
  final _held = <PlanSocket>{};

  var _shut = false;

  /// Closes every socket, held or free; none is kept after.
  void close() {
    _shut = true;
    for (final (:socket, :closes) in _free.values) {
      closes.cancel();
      socket.close();
    }
    for (final socket in _held) {
      socket.close();
    }
    _free.clear();
    _held.clear();
  }

  /// Takes [key]'s socket as [account] for one call, opening one if there is
  /// none; null when another call holds it or none opens, and the call goes
  /// as a POST. The claim is made before any await, so two calls cannot
  /// take one socket. Every socket taken goes to [_putBack].
  Future<PlanSocket?> _take(
    ModelSignInName account,
    PromptCacheKey key,
    AccessToken token,
    String call,
  ) async {
    if (!_sockets || _shut) return null;
    final slot = (account, key);
    if (!_claimed.add(slot)) {
      _log('$call: its socket is mid-call, so over HTTP');
      return null;
    }
    if (_free.remove(slot) case (:final socket, :final closes)) {
      closes.cancel();
      _held.add(socket);
      return socket;
    }
    final opened = await PlanSocket.open(
      _endpoint.replace(scheme: _endpoint.isScheme('http') ? 'ws' : 'wss'),
      token.value,
      _connectSocket,
    );
    if (opened == null || _shut) {
      opened?.close();
      _claimed.remove(slot);
      _log('$call: no socket opened, so over HTTP');
      return null;
    }
    _held.add(opened);
    return opened;
  }

  /// Ends [socket]'s call: back in the pool for [account] and [key] when
  /// [reusable] (its last event read), closed otherwise.
  void _putBack(
    ModelSignInName account,
    PromptCacheKey key,
    PlanSocket socket, {
    required bool reusable,
  }) {
    final slot = (account, key);
    _claimed.remove(slot);
    _held.remove(socket);
    final lifeLeft = _socketLife - DateTime.now().difference(socket.opened);
    if (!reusable || _shut || socket.closed || lifeLeft <= Duration.zero) {
      socket.close();
      return;
    }
    final closes = Timer(lifeLeft < _socketIdle ? lifeLeft : _socketIdle, () {
      if (identical(_free[slot]?.socket, socket)) _free.remove(slot);
      socket.close();
    });
    _free[slot] = (socket: socket, closes: closes);
  }

  /// How long one call may run before it is abandoned.
  final Duration limit;

  final void Function(String line) _log;

  static void _silent(String _) {}

  /// Asks [model] as [account], with [systemPrompt] and [request], at
  /// [effort] (none sent when null). [report]
  /// gets each piece of the reply as it streams.
  ///
  /// Everything before the send, over a socket or as a POST, is
  /// [NothingRan]: no request has left. From the send on, a failure is
  /// [StoppedPartway], whatever the status: the conversation may have
  /// reached OpenAI, and the plan's allowance may be spent.
  Future<Outcome<ModelOutput>> ask(
    ModelSignInName account,
    ModelName model,
    String systemPrompt,
    ModelRequest request, {
    required Effort? effort,
    void Function(ModelTextArriving piece) report = _dropPiece,
  }) async {
    final file = _credentials[account];
    if (file == null) return NothingRan('no credential for $account');
    final ({String body, PromptCacheKey key}) built;
    final AccessToken token;
    try {
      built = responsesBody(model, systemPrompt, request, effort: effort);
      switch (await file.accessToken()) {
        case Ran(:final output):
          token = output;
        case NothingRan(:final why) || StoppedPartway(:final why):
          return NothingRan('$account: $why');
      }
    } on FormatException catch (e) {
      return NothingRan(e.message);
    } on Exception catch (e) {
      _log('$account $model: before sending: ${e.runtimeType}');
      return NothingRan('$account: failed before sending: ${e.runtimeType}');
    }
    final call = '$account $model';
    final started = Stopwatch()..start();
    final taken = await _take(account, built.key, token, call);
    // Closed while no call held it, or while opening: nothing is sent on it.
    final socket = taken != null && !taken.closed ? taken : null;
    var reusable = false;
    final http = directHttpClient();
    // Looked up beside the call on a client of its own, so the call's close
    // cannot cut it off; it never throws an Exception. It is awaited only
    // once the reply is whole, outside [limit], so a slow lookup can't turn
    // a reply already in hand into a timeout; it bounds itself.
    final contextWindow = _contextWindow(account, model, token);
    try {
      final (:read, :sent) = switch (socket) {
        null => (read: _overHttp(http, token, built, report, call), sent: null),
        final socket => _overSocket(socket, built.body, report, call),
      };
      final (:finish, :id) = await read.timeout(limit - started.elapsed);
      final outcome = await finish(contextWindow);
      if ((socket, sent, id, outcome) case (
        final socket?,
        final sent?,
        final id?,
        Ran(:final output),
      )) {
        if (replyItems(output) case final items?) {
          socket.covers(sent, id, items);
        }
      }
      reusable = true;
      return outcome;
    } on TimeoutException {
      return StoppedPartway(
        why: 'timed out after ${limit.inSeconds}s',
        done: null,
      );
    } on IOException catch (e) {
      _log('$account $model: $e');
      return StoppedPartway(
        why: 'lost ChatGPT mid-call: ${e.runtimeType}',
        done: null,
      );
    } on FormatException {
      // Every JSON read in the call handles its own; this is a body that is
      // not UTF-8.
      _log('$account $model: a reply that is not UTF-8');
      return const StoppedPartway(
        why: 'chatgpt: a reply that is not UTF-8',
        done: null,
      );
    } on Exception catch (e) {
      _log('$account $model: ${e.runtimeType}');
      return StoppedPartway(
        why: 'chatgpt: the driver failed: ${e.runtimeType}',
        done: null,
      );
    } finally {
      http.close(force: true);
      // A socket whose call ended before its last event holds a reply no
      // one reads, so it is closed rather than put back.
      if (taken != null) {
        _putBack(account, built.key, taken, reusable: reusable);
      }
    }
  }

  static void _dropPiece(ModelTextArriving _) {}

  static ModelUsage? _usage(Spent? spent, int? contextWindow) =>
      switch (spent) {
        null => null,
        (
          :final input,
          :final cached,
          :final output,
          :final cacheWritten,
          reasoning: _,
        ) =>
          ModelUsage(
            input: input,
            cacheRead: cached,
            output: output,
            cacheCreation: cacheWritten,
            contextWindow: contextWindow,
          ),
      };

  /// The plan's `context_window` for [model], from `GET /models` beside the
  /// endpoint: read once per account and kept, and read again for a model
  /// not yet seen. Null when the plan does not list it or cannot be
  /// reached, never a guess. Its client is its own and closed only once it
  /// is done, since the call beside it can end first.
  Future<int?> _contextWindow(
    ModelSignInName account,
    ModelName model,
    AccessToken token,
  ) async {
    if (_windows[account]?[model.value] case final known?) return known;
    final http = directHttpClient();
    try {
      final request = await http
          .getUrl(_endpoint.resolve('models'))
          .timeout(_modelsLimit);
      request.headers.set(
        HttpHeaders.authorizationHeader,
        'Bearer ${token.value}',
      );
      final response = await request.close().timeout(_modelsLimit);
      final text = await utf8.decoder
          .bind(response)
          .join()
          .timeout(_modelsLimit);
      if (response.statusCode != 200) {
        _log('$account: models: HTTP ${response.statusCode}');
        return null;
      }
      final models = decodeResponse(text)?.valueOrNull('models').looseList;
      if (models == null) {
        _log('$account: models: no list of models in the reply');
        return null;
      }
      final windows = <String, int>{
        for (final m in models)
          if (m.looseObject case final m?)
            if ((
                  m.valueOrNull('slug').looseString,
                  m.valueOrNull('context_window').looseInteger,
                )
                case (final slug?, final window?))
              slug: window,
      };
      _windows[account] = windows;
      return windows[model.value];
    } on IOException catch (e) {
      _log('$account: models: ${e.runtimeType}');
    } on TimeoutException {
      _log('$account: models: no answer in ${_modelsLimit.inSeconds}s');
    } on FormatException catch (e) {
      _log('$account: models: not JSON the driver reads: ${e.message}');
    } on Exception catch (e) {
      _log('$account: models: ${e.runtimeType}');
    } finally {
      http.close(force: true);
    }
    return null;
  }

  /// Each account's models' context windows, by slug.
  final _windows = <ModelSignInName, Map<String, int>>{};

  static const _modelsLimit = Duration(seconds: 15);

  /// Sends the call and reads the stream to its end: what finishes the
  /// outcome. Only a whole reply's usage carries the plan's context window,
  /// so only that finisher waits for it; a failure finishes at once.
  Future<_Read> _overHttp(
    HttpClient http,
    AccessToken token,
    ({String body, PromptCacheKey key}) built,
    void Function(ModelTextArriving piece) report,
    String call,
  ) async {
    final request = await http.postUrl(_endpoint);
    request.headers
      ..contentType = ContentType.json
      ..set(HttpHeaders.authorizationHeader, 'Bearer ${token.value}')
      ..set(HttpHeaders.acceptHeader, 'text/event-stream')
      ..set('session-id', built.key.value);
    request.add(utf8.encode(built.body));
    final response = await request.close();
    if (response.statusCode != 200) {
      final text = await utf8.decoder.bind(response).join();
      _log('$call: HTTP ${response.statusCode}: ${_clip(text)}');
      final why = 'chatgpt: HTTP ${response.statusCode}${_errorOf(text)}';
      return (finish: _failed(StoppedPartway(why: why, done: null)), id: null);
    }
    return _read(
      sseData(utf8.decoder.bind(response)),
      planUsageOf(_singleHeaders(response.headers)),
      report,
      call,
    );
  }

  /// Sends [body] on [socket]: as a continuation when the socket holds the
  /// start of its input.
  ({Future<_Read> read, SentRequest sent}) _overSocket(
    PlanSocket socket,
    String body,
    void Function(ModelTextArriving piece) report,
    String call,
  ) {
    final (:events, :sent) = socket.send(JsonObject.decode(body));
    _log(
      socket.continued
          ? '$call: over its socket, continuing'
          : '$call: over a socket, whole',
    );
    return (read: _read(events, null, report, call), sent: sent);
  }

  /// Reads a call's [events] to its end: what finishes the outcome, and the
  /// response's id when it was whole. [plan] is the plan usage reported
  /// beside the events, if any.
  Future<_Read> _read(
    Stream<JsonObject?> events,
    PlanUsage? plan,
    void Function(ModelTextArriving piece) report,
    String call,
  ) async {
    final done = <int, OutputItem>{};
    final arrived = StringBuffer();
    // With `store: false` a response can list no output: then the done
    // items are the reply, and failing those, what streamed.
    List<OutputItem> itemsOf(List<OutputItem>? output) {
      if (output != null) return output;
      if (done.isEmpty) return [SaidItem('$arrived')];
      final keys = done.keys.toList()..sort();
      return [for (final k in keys) done[k]!];
    }

    await for (final data in events) {
      switch (ResponsesEvent.parse(data)) {
        case TextArriving(:final text):
          arrived.write(text);
          report(ModelTextArriving(text));
        case ItemDone(:final index, :final item):
          done[index] = item;
        case Completed(:final output, :final spent, :final id):
          _logReasoning(call, spent);
          final items = itemsOf(output);
          return (
            finish: (Future<int?> window) async =>
                _reply(items, _usage(spent, await window), plan, call),
            id: id,
          );
        case CutOff(:final output, :final spent, :final reason):
          _log('$call: cut off: $reason');
          _logReasoning(call, spent);
          // Calls in a cut-off reply may be partial, so only its text counts.
          final text = _textOf(itemsOf(output));
          return (
            finish: (Future<int?> window) async => Ran(
              CutOffModelOutput(
                text: text,
                usage: _usage(spent, await window),
                planUsage: plan,
              ),
            ),
            id: null,
          );
        case Stopped(:final why):
          return (
            finish: _failed(StoppedPartway(why: 'chatgpt: $why', done: null)),
            id: null,
          );
        case ContinuationLost():
          // A socket resends these whole before they reach here.
          return (
            finish: _failed(
              const StoppedPartway(
                why: 'chatgpt: the previous response was not found',
                done: null,
              ),
            ),
            id: null,
          );
        case Unreadable():
          _log('$call: unreadable event: ${_clip('$data')}');
        case Other():
          break;
      }
    }
    return (
      finish: _failed(
        const StoppedPartway(
          why: 'chatgpt: the stream ended before the reply was whole',
          done: null,
        ),
      ),
      id: null,
    );
  }

  /// A finisher for an outcome that needs no context window.
  static _FinishesOutcome _failed(Outcome<ModelOutput> outcome) =>
      (_) async => outcome;

  /// How much of a whole call's output was reasoning, which [ModelUsage]
  /// has no place for, so whether the model reasoned can be read later.
  void _logReasoning(String call, Spent? spent) => _log(switch (spent) {
    null => '$call: no usage reported',
    (:final output, reasoning: null, input: _, cached: _, cacheWritten: _) =>
      '$call: $output output tokens, reasoning not reported',
    (:final output, :final reasoning?, input: _, cached: _, cacheWritten: _) =>
      '$call: reasoned $reasoning of $output output tokens',
  });

  static String _textOf(List<OutputItem> items) => [
    for (final item in items)
      if (item case SaidItem(:final text)) text,
  ].join();

  /// A whole reply: [ProposedToolCalls] when the model called any tool,
  /// carrying its reasoning items as they came, else [FinishedModelOutput].
  Outcome<ModelOutput> _reply(
    List<OutputItem> items,
    ModelUsage? usage,
    PlanUsage? plan,
    String call,
  ) {
    final text = _textOf(items);
    final calls = <ToolCall>[];
    for (final item in items) {
      if (item case CallItem(:final callId, :final name, :final arguments)) {
        final id = ToolCallId.parse(callId);
        final input =
            ToolInput.parse(arguments) ?? ToolInput.parse(_replaced(arguments));
        if (id == null || input == null) {
          _log('$call: unusable function_call: ${_clip('$callId $arguments')}');
          return StoppedPartway(
            why: id == null
                ? 'chatgpt: a call id that is empty, too long or has '
                      'control characters'
                : 'chatgpt: call $callId sent arguments that are not a '
                      'JSON object',
            done: null,
          );
        }
        calls.add(
          ToolCall(id: id, name: CalledToolName.fromSent(name), input: input),
        );
      }
    }
    if (calls.isEmpty) {
      return Ran(
        FinishedModelOutput(text: text, usage: usage, planUsage: plan),
      );
    }
    final reasoning = [
      for (final item in items)
        if (item case ReasoningItem(:final json)) json,
    ];
    return Ran(
      ProposedToolCalls(
        text: text,
        calls: calls,
        continuation: reasoning.isEmpty
            ? null
            : ProviderContinuation.parse(jsonEncode(reasoning)),
        usage: usage,
        planUsage: plan,
      ),
    );
  }

  /// [arguments], JSON the model wrote, written again with U+FFFD in place
  /// of each lone surrogate and noncharacter, which an escape inside it can
  /// hold; the model already sent them, so they are kept, not refused.
  /// Unchanged when it is not a JSON object.
  static String _replaced(String arguments) =>
      switch (decodeResponse(arguments)) {
        final json? => jsonEncode(json),
        null => arguments,
      };

  /// Each header that came once, by its lower-case name.
  static Map<String, String> _singleHeaders(HttpHeaders headers) {
    final single = <String, String>{};
    headers.forEach((name, values) {
      if (values.length == 1) single[name.toLowerCase()] = values.single;
    });
    return single;
  }

  /// `: <code>: <message>` from an error body, such as
  /// `subscription_sharing_usage_limit_exceeded`, or nothing.
  static String _errorOf(String text) {
    final json = decodeResponse(text);
    if (json == null) return '';
    final error = json.valueOrNull('error').looseObject;
    final said = switch ((
      error?.valueOrNull('code').looseString,
      error?.valueOrNull('message').looseString,
    )) {
      (final code?, final m?) => '$code: $m',
      (null, final m?) => m,
      (_, null) => json.valueOrNull('detail').looseString,
    };
    if (said == null) return '';
    return ': ${fewWords(said)}';
  }

  static String _clip(String s) =>
      s.length <= 2000 ? s : '${s.substring(0, 2000)}…';
}

/// Finishes a call's outcome, given the plan's context window as it is
/// still being looked up; only a whole reply waits for it.
typedef _FinishesOutcome = Future<Outcome<ModelOutput>> Function(
  Future<int?> contextWindow,
);

/// What finishes a call's outcome, and its response's id when it was whole.
typedef _Read = ({_FinishesOutcome finish, String? id});
