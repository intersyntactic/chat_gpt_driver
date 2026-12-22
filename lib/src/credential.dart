import 'dart:convert';

import 'package:checked_json/checked_json.dart';

import 'openai_tokens.dart';

/// A secret that gives access to a ChatGPT plan. Each kind is a way to
/// hold that access, so a new kind is a new case here, never a change to the caller.
sealed class Credential {
  const Credential();

  /// [raw], a credential file, or a [FormatException] naming what
  /// is wrong with it but never its secret.
  static Credential parse(String raw) {
    final JsonObject? json;
    try {
      json = JsonObject.parse(
        decodeJsonRefusingDuplicateKeysAndUnsafeIntegers(raw),
      );
    } on FormatException catch (e) {
      // Only the position: a decoder's message may quote the file's text.
      throw FormatException(
        'credential is not JSON the driver reads'
        '${e.offset == null ? '' : ' (at character ${e.offset})'}',
      );
    }
    final kind = json?.raw('kind');
    if (json == null || kind is! String) {
      throw const FormatException('credential names no kind');
    }
    // A refusal names the field and what it should be, never its value.
    return switch (_CredentialKind.parse(kind)) {
      _CredentialKind.chatGptOAuth => ChatGptOAuthCredential._fromJson(json),
      null => throw const FormatException('not a kind of credential'),
    };
  }
}

/// The `kind` a credential file names.
enum _CredentialKind {
  chatGptOAuth('chatgpt-oauth');

  const _CredentialKind(this.wireName);
  final String wireName;

  static _CredentialKind? parse(String wireName) =>
      {for (final k in values) k.wireName: k}[wireName];
}

/// The tokens from one "Sign in with ChatGPT" (OAuth with PKCE), owned by
/// one host. Its refresh token rotates on every refresh and the old one dies, so this is
/// state: each refresh gives a new [ChatGptOAuthCredential] that replaces the last.
final class ChatGptOAuthCredential extends Credential {
  const ChatGptOAuthCredential._({
    required this.clientId,
    required this.hostId,
    required this.accessToken,
    required this.refreshToken,
    required this.idToken,
    required this.expiresAt,
    required this.earliestRefreshAt,
    required this.scopes,
  });

  /// The scope that lets the access token spend the plan. A credential
  /// without it is identity only.
  static const planScope = 'chatgpt.tokens.use.direct';

  /// The `oaiapp_…` id OpenAI issued at registration; never
  /// `dynamic_agent_client`.
  final String clientId;

  /// The `ext_agent_host_id` this credential was made for: the host that
  /// refreshes it.
  final String hostId;

  final String accessToken;
  final String refreshToken;

  /// Kept as the hint for the next login; never checked or used here.
  final String? idToken;

  final DateTime expiresAt;
  final DateTime earliestRefreshAt;
  final List<String> scopes;

  bool get canUsePlan => scopes.contains(planScope);

  /// Five minutes before expiry, never before [earliestRefreshAt].
  DateTime get refreshAt {
    final due = expiresAt.subtract(const Duration(minutes: 5));
    return earliestRefreshAt.isAfter(due) ? earliestRefreshAt : due;
  }

  /// A credential from OpenAI's [tokens] at [now]. The id token and scopes are
  /// the reply's, or [idTokenIfNone] and [scopesIfNone] when it gave none.
  /// An `expires_in` that is absent or past a year reads as an hour; one of
  /// zero or less as now. No refresh is due within a minute of the reply,
  /// so a token that comes back already due is not refreshed again at once.
  factory ChatGptOAuthCredential.fromTokens(
    Tokens tokens, {
    required String clientId,
    required String hostId,
    required String? idTokenIfNone,
    required List<String> scopesIfNone,
    required DateTime now,
  }) {
    final expiresIn = tokens.expiresIn;
    final seconds = expiresIn == null || expiresIn > _maxExpiresIn
        ? 3600
        : (expiresIn <= 0 ? 0 : expiresIn.toInt());
    final soonest = now.add(const Duration(minutes: 1));
    return ChatGptOAuthCredential._(
      clientId: clientId,
      hostId: hostId,
      accessToken: tokens.accessToken,
      refreshToken: tokens.refreshToken,
      idToken: tokens.idToken ?? idTokenIfNone,
      expiresAt: now.add(Duration(seconds: seconds)).toUtc(),
      earliestRefreshAt: switch (tokens.earliestRefreshAt) {
        final at? when at.isAfter(soonest) => at.toUtc(),
        _ => soonest.toUtc(),
      },
      scopes: List.unmodifiable(tokens.scopes ?? scopesIfNone),
    );
  }

  static const _maxExpiresIn = 366 * 24 * 60 * 60;

  static ChatGptOAuthCredential _fromJson(JsonObject json) {
    final clientId = json.string('client_id');
    if (clientId.isEmpty || _unissued(clientId)) {
      throw const FormatException('client_id is not an issued client id');
    }
    return ChatGptOAuthCredential._(
      clientId: clientId,
      hostId: _nonEmpty(json.string('host_id'), 'host_id'),
      accessToken: _nonEmpty(json.string('access_token'), 'access_token'),
      refreshToken: _nonEmpty(json.string('refresh_token'), 'refresh_token'),
      idToken: json.stringOrNull('id_token'),
      expiresAt: _time(json.string('expires_at'), 'expires_at'),
      earliestRefreshAt: _time(
        json.string('earliest_refresh_at'),
        'earliest_refresh_at',
      ),
      scopes: json.strings('scopes'),
    );
  }

  static String _nonEmpty(String value, String field) => switch (value) {
    '' => throw FormatException('$field is empty'),
    final s => s,
  };

  static bool _unissued(String clientId) =>
      const {'dynamic_agent_client'}.contains(clientId);

  static DateTime _time(String raw, String field) =>
      DateTime.tryParse(raw)?.toUtc() ??
      (throw FormatException('$field is not a time'));

  /// The credential file's text: what [Credential.parse] reads back.
  String encode() => const JsonEncoder.withIndent('  ').convert({
    'kind': _CredentialKind.chatGptOAuth.wireName,
    'client_id': clientId,
    'host_id': hostId,
    'access_token': accessToken,
    'refresh_token': refreshToken,
    'id_token': ?idToken,
    'expires_at': expiresAt.toIso8601String(),
    'earliest_refresh_at': earliestRefreshAt.toIso8601String(),
    'scopes': scopes,
  });

  @override
  String toString() => 'a chatgpt-oauth';
}
