import 'dart:async';
import 'dart:io';

import 'package:is_model_vocabulary/is_model_vocabulary.dart';
import 'package:is_outcome_vocabulary/is_outcome_vocabulary.dart';

import 'credential.dart';
import 'openai_accounts.dart';

/// Swaps a credential's refresh token for new tokens at OpenAI.
typedef RefreshesTokens = Future<TokenReply> Function(
  ChatGptOAuthCredential credential,
);

/// Refreshes [credential] at OpenAI: `grant_type=refresh_token` with the issued
/// client id and the API as `resource`, and no `scope`.
Future<TokenReply> refreshAtOpenAi(ChatGptOAuthCredential credential) =>
    requestTokens({
      'grant_type': 'refresh_token',
      'client_id': credential.clientId,
      'refresh_token': credential.refreshToken,
      'resource': openAiResource,
    });

/// An access token, ready for one request. Never printed.
final class AccessToken {
  const AccessToken._(this.value);

  final String value;

  @override
  String toString() => 'an access token';
}

/// One ChatGPT credential, kept in its own writable [file], and the only
/// thing that refreshes it.
///
/// Each refresh rotates the refresh token and kills the old one, so the new
/// credential is written to [file] (a temporary file beside it, then a rename)
/// before its access token is used, and only one refresh runs at a time:
/// two at once would each spend the same refresh token, and the second
/// would kill the credential.
final class CredentialFile {
  CredentialFile(
    this.file,
    this._credential, {
    this._refresh = refreshAtOpenAi,
    this._now = DateTime.now,
    void Function(String line)? log,
  }) : _log = log ?? _silent;

  final File file;
  ChatGptOAuthCredential _credential;
  final RefreshesTokens _refresh;
  final DateTime Function() _now;

  /// For whoever runs the driver. Never a token.
  final void Function(String line) _log;

  static void _silent(String _) {}

  /// The refresh underway, which every caller waits on, or null.
  Future<Outcome<AccessToken>>? _refreshing;

  /// Set once OpenAI says the credential is dead: only a new one helps.
  String? _dead;

  ChatGptOAuthCredential get credential => _credential;

  /// Each file in [directory] not starting with `.`, named for its model
  /// credential, as a [CredentialFile]. A dot file is a write that never finished.
  static Future<Map<ModelSignInName, CredentialFile>> load(
    Directory directory, {
    RefreshesTokens refresh = refreshAtOpenAi,
    DateTime Function() now = DateTime.now,
    void Function(String line)? log,
  }) async {
    final loaded = <ModelSignInName, CredentialFile>{};
    await for (final file in directory.list()) {
      if (file is! File) continue;
      final name = file.uri.pathSegments.last;
      if (name.startsWith('.')) continue;
      final account =
          ModelSignInName.parse(name) ??
          (throw FormatException('not an account name', name));
      final Credential credential;
      try {
        credential = Credential.parse(await file.readAsString());
      } on FormatException catch (e) {
        throw FormatException('$account: ${e.message}');
      }
      loaded[account] = switch (credential) {
        ChatGptOAuthCredential() => CredentialFile(
          file,
          credential,
          refresh: refresh,
          now: now,
          log: log,
        ),
      };
    }
    return loaded;
  }

  /// An access token that is good now, refreshing first when one is due.
  Future<Outcome<AccessToken>> accessToken() async {
    if (_dead case final why?) {
      return NothingRan('the credential is dead: $why');
    }
    if (!_credential.canUsePlan) {
      return NothingRan(
        'the credential lacks ${ChatGptOAuthCredential.planScope}',
      );
    }
    if (_now().isBefore(_credential.refreshAt)) {
      return Ran(AccessToken._(_credential.accessToken));
    }
    return _refreshing ??= _rotate().whenComplete(() => _refreshing = null);
  }

  Future<Outcome<AccessToken>> _rotate() async {
    final before = _credential;
    final reply = await _refresh(before);
    switch (reply) {
      case Tokens():
        final after = ChatGptOAuthCredential.fromTokens(
          reply,
          clientId: before.clientId,
          hostId: before.hostId,
          idTokenIfNone: before.idToken,
          scopesIfNone: before.scopes,
          now: _now(),
        );
        // The old refresh token is dead now, so the new one is kept in
        // memory even when the write fails: it is the only live one.
        _credential = after;
        try {
          await _write(after);
          _log(
            '${file.path}: refreshed, good until '
            '${after.expiresAt.toIso8601String()}',
          );
        } on FileSystemException catch (e) {
          _log(
            '${file.path}: refreshed but not written (${e.osError ?? e.message}); '
            'a restart now loses this credential',
          );
        }
        if (!after.canUsePlan) {
          return NothingRan(
            'refreshed without ${ChatGptOAuthCredential.planScope}',
          );
        }
        return Ran(AccessToken._(after.accessToken));
      case TokenRefused(newCredentialNeeded: true):
        _dead = '$reply';
        _log(
          '${file.path}: refresh refused: $reply; make a new credential with chat_gpt_driver_new_credential',
        );
        return NothingRan('the credential is dead: $reply');
      case TokenRefused():
        _log('${file.path}: refresh failed: $reply');
        // Not yet expired: the token in hand still works.
        if (_now().isBefore(before.expiresAt)) {
          return Ran(AccessToken._(before.accessToken));
        }
        return NothingRan('could not refresh: $reply');
    }
  }

  Future<void> _write(ChatGptOAuthCredential credential) async {
    final name = file.uri.pathSegments.last;
    final temporary = File('${file.parent.path}/.$name.tmp');
    await temporary.writeAsString(credential.encode(), flush: true);
    await temporary.rename(file.path);
  }
}
