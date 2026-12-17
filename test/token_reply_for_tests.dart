import 'dart:convert';

import 'package:is_chat_gpt_driver/is_chat_gpt_driver.dart';

/// [Tokens] as OpenAI's reply would carry them, made the only way one is:
/// by [TokenReply.parse].
Tokens tokensFor({
  String access = 'a',
  String refresh = 'r',
  num expiresIn = 3600,
  List<String>? scopes,
}) => switch (TokenReply.parse(
  200,
  jsonEncode({
    'access_token': access,
    'refresh_token': refresh,
    'expires_in': expiresIn,
    'scope': ?scopes?.join(' '),
  }),
)) {
  final Tokens t => t,
  final TokenRefused refused => throw StateError('$refused'),
};

/// A credential for the plan made from [tokensFor] at [now].
ChatGptOAuthCredential credentialFor({
  String access = 'a',
  String refresh = 'r',
  num expiresIn = 3600,
  List<String> scopes = const [ChatGptOAuthCredential.planScope],
  required DateTime now,
}) => ChatGptOAuthCredential.fromTokens(
  tokensFor(access: access, refresh: refresh, expiresIn: expiresIn),
  clientId: 'oaiapp_test',
  hostId: 'h',
  idTokenIfNone: null,
  scopesIfNone: scopes,
  now: now,
);
