import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'direct_http_client.dart';
import 'few_words.dart';
import 'loose_fields.dart';
import 'responses_event.dart';

/// OpenAI's token server, where a code or a refresh token becomes tokens.
final openAiTokenEndpoint = Uri.parse(
  'https://auth.openai.com/api/accounts/oauth/token',
);

/// The API a credential's access token is for.
const openAiResource = 'https://api.openai.com/v1';

/// OpenAI's answer to a token request, read once.
sealed class TokenReply {
  const TokenReply();

  /// The reply to a token request: [status] and its [body]. Once both
  /// tokens are in it nothing else can fail it, since on a refresh the old
  /// refresh token is already dead: a field of the wrong kind reads as
  /// absent, and text JSON can't carry is kept as U+FFFD. A token holding
  /// U+FFFD is no token, since it could never be sent back.
  static TokenReply parse(int status, String body) {
    final json = decodeResponse(body);
    if (status != 200) {
      final (code, description) = switch ((
        json?.valueOrNull('error').looseString,
        json?.valueOrNull('error_description').looseString,
      )) {
        (final code?, final d?) => (code, d),
        (final code?, null) => (code, code),
        (null, _) => ('http_$status', 'HTTP $status'),
      };
      return TokenRefused(
        code,
        _words(description),
        newCredentialNeeded: _deadRefresh.contains(code),
      );
    }
    return switch ((
      json?.valueOrNull('access_token').looseString,
      json?.valueOrNull('refresh_token').looseString,
    )) {
      (final access?, final refresh?)
          when json != null && _usable(access) && _usable(refresh) =>
        Tokens._(
          accessToken: access,
          refreshToken: refresh,
          idToken: switch (json.valueOrNull('id_token').looseString) {
            final t? when t.isNotEmpty => t,
            _ => null,
          },
          expiresIn: json.valueOrNull('expires_in').looseNumber,
          scope: json.valueOrNull('scope').looseString,
          // Either of two kinds, so read as it came.
          earliestRefreshAt: _time(json.raw('earliest_refresh_at')),
        ),
      _ => const TokenRefused(
        'token_response',
        'the reply had no access or refresh token',
        newCredentialNeeded: false,
      ),
    };
  }

  static bool _usable(String token) => token.isNotEmpty && !token.contains('�');

  /// Refresh-token errors that mean only a new credential helps.
  static const _deadRefresh = {
    'invalid_grant',
    'invalid_refresh_token',
    'token_expired',
    'refresh_token_expired',
    'refresh_token_invalidated',
    'refresh_token_reused',
  };

  /// Unix seconds or an ISO string; the docs name the field, not its format.
  static DateTime? _time(Object? v) => switch (v) {
    // Both ends compared: `abs()` of the most negative int is negative.
    final num n when n >= -_maxEpochSeconds && n <= _maxEpochSeconds =>
      DateTime.fromMillisecondsSinceEpoch((n * 1000).toInt(), isUtc: true),
    final String s => DateTime.tryParse(s)?.toUtc(),
    _ => null,
  };

  static const _maxEpochSeconds = 8640000000000;

  static String _words(String text) => fewWords(text);
}

/// Both tokens, neither empty, and what came with them. Only
/// [TokenReply.parse] makes one.
final class Tokens extends TokenReply {
  const Tokens._({
    required this.accessToken,
    required this.refreshToken,
    required this.idToken,
    required this.expiresIn,
    required this.scope,
    required this.earliestRefreshAt,
  });

  final String accessToken;
  final String refreshToken;
  final String? idToken;
  final num? expiresIn;
  final String? scope;
  final DateTime? earliestRefreshAt;

  /// The granted scopes, or null when the reply did not say.
  List<String>? get scopes =>
      scope?.split(' ').where((s) => s.isNotEmpty).toList();

  @override
  String toString() => 'tokens';
}

/// No tokens, because of [code]. [newCredentialNeeded] is true when the credential is
/// dead and only a new one in the browser helps.
final class TokenRefused extends TokenReply {
  const TokenRefused(
    this.code,
    this.description, {
    required this.newCredentialNeeded,
  });

  final String code;
  final String description;
  final bool newCredentialNeeded;

  @override
  String toString() => '$description ($code)';
}

/// Posts [form], form-encoded, straight to [endpoint]. A network failure is
/// a [TokenRefused] that does not ask for a new credential.
Future<TokenReply> requestTokens(
  Map<String, String> form, {
  Uri? endpoint,
  Duration timeout = const Duration(seconds: 30),
}) async {
  final http = directHttpClient();
  try {
    final request = await http
        .postUrl(endpoint ?? openAiTokenEndpoint)
        .timeout(timeout);
    request.headers.contentType = ContentType(
      'application',
      'x-www-form-urlencoded',
      charset: 'utf-8',
    );
    request.add(utf8.encode(Uri(queryParameters: form).query));
    final response = await request.close().timeout(timeout);
    final body = await utf8.decoder.bind(response).join().timeout(timeout);
    return TokenReply.parse(response.statusCode, body);
  } on IOException catch (e) {
    return TokenRefused(
      'network',
      'could not reach OpenAI: ${e.runtimeType}',
      newCredentialNeeded: false,
    );
  } on TimeoutException {
    return const TokenRefused(
      'network',
      'OpenAI did not answer in time',
      newCredentialNeeded: false,
    );
  } on FormatException {
    return const TokenRefused(
      'unreadable',
      'OpenAI answered with bytes that are not UTF-8',
      newCredentialNeeded: false,
    );
  } finally {
    http.close(force: true);
  }
}
