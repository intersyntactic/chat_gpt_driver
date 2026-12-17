import 'dart:convert';

import 'package:is_chat_gpt_driver/is_chat_gpt_driver.dart';
import 'package:test/test.dart';

import 'token_reply_for_tests.dart';

Map<String, Object?> valid() => {
  'kind': 'chatgpt-oauth',
  'client_id': 'oaiapp_abc',
  'host_id': 'urn:uuid:00000000-0000-4000-8000-000000000000',
  'access_token': 'a-secret-access-token',
  'refresh_token': 'a-secret-refresh-token',
  'expires_at': '2026-11-19T13:00:00.000Z',
  'earliest_refresh_at': '2026-11-19T12:01:00.000Z',
  'scopes': ['openid', ChatGptOAuthCredential.planScope],
};

void main() {
  test('reads back what it writes', () {
    final credential =
        Credential.parse(jsonEncode(valid())) as ChatGptOAuthCredential;
    final again =
        Credential.parse(credential.encode()) as ChatGptOAuthCredential;
    expect(again.encode(), credential.encode());
    expect(again.canUsePlan, isTrue);
    expect(again.refreshAt, DateTime.utc(2026, 11, 19, 12, 55));
  });

  test('never prints a token', () {
    final credential = Credential.parse(jsonEncode(valid()));
    expect('$credential', 'a chatgpt-oauth');
  });

  for (final (why, change) in <(String, void Function(Map<String, Object?>))>[
    ('an unissued client', (m) => m['client_id'] = 'dynamic_agent_client'),
    ('no refresh token', (m) => m.remove('refresh_token')),
    ('an empty access token', (m) => m['access_token'] = ''),
    ('a scope that is not text', (m) => m['scopes'] = [1]),
  ]) {
    test('refuses $why, naming no secret', () {
      final json = valid();
      change(json);
      expect(
        () => Credential.parse(jsonEncode(json)),
        throwsA(
          isA<FormatException>().having(
            (e) => e.message,
            'message',
            isNot(contains('secret')),
          ),
        ),
      );
    });
  }

  test('refuses a time that is not one', () {
    expect(
      () => Credential.parse(jsonEncode(valid()..['expires_at'] = 'soon')),
      throwsA(isA<FormatException>()),
    );
  });

  test('refuses another kind', () {
    expect(
      () => Credential.parse('{"kind":"claude-code-setup-token"}'),
      throwsA(isA<FormatException>()),
    );
  });

  group('a file it cannot read never has its text in the refusal', () {
    const secret = 'PLANTED-SECRET';
    for (final (why, text) in <(String, String)>[
      ('a secret as the kind', '{"kind":"$secret"}'),
      ('an unterminated string', '{"access_token":"$secret'),
      ('a missing comma', '{"access_token":"$secret" "x":1}'),
      ('a bare word', '{"access_token":$secret}'),
      ('a bad escape', '{"access_token":"$secret\\q"}'),
      ('trailing text', '{"access_token":"x"} $secret'),
      ('a secret as a duplicated key', '{"$secret":1,"$secret":2}'),
      ('an integer too large', '{"access_token":9${'9' * 20}}'),
    ]) {
      test(why, () {
        Object? caught;
        try {
          Credential.parse(text);
        } on FormatException catch (e) {
          caught = e;
        }
        expect(caught, isA<FormatException>());
        final e =
            caught! as FormatException; // cast-ok: checked on the line above.
        expect(e.message, isNot(contains(secret)));
        expect(e.source, isNull);
        expect('$e', isNot(contains(secret)));
      });
    }
  });

  group('a token reply', () {
    test('once both tokens are in, nothing else can fail it', () {
      final reply = TokenReply.parse(
        200,
        '{"access_token":"a","refresh_token":"r","expires_in":"soon",'
        '"scope":7,"earliest_refresh_at":"2026-11-19T12:30:00Z"}',
      );
      final t = reply as Tokens;
      expect(t.expiresIn, isNull);
      expect(t.scopes, isNull);
      expect(t.earliestRefreshAt, DateTime.utc(2026, 11, 19, 12, 30));
    });

    for (final (why, body) in [
      ('an empty access token', '{"access_token":"","refresh_token":"r"}'),
      ('an empty refresh token', '{"access_token":"a","refresh_token":""}'),
      ('a token that is not text', '{"access_token":1,"refresh_token":"r"}'),
      (
        'a token JSON cannot carry',
        r'{"access_token":"a","refresh_token":"r\uDEAD"}',
      ),
    ]) {
      test('$why is no tokens', () {
        expect(
          TokenReply.parse(200, body),
          isA<TokenRefused>().having((r) => r.code, 'code', 'token_response'),
        );
      });
    }

    test('a field JSON cannot carry does not lose the tokens', () {
      final t = TokenReply.parse(
        200,
        r'{"access_token":"a","refresh_token":"r","scope":"x \uDEAD"}',
      ) as Tokens;
      expect((t.accessToken, t.refreshToken), ('a', 'r'));
      expect(t.scopes, ['x', '�']);
    });

    test('a dead refresh token is read past a description JSON cannot '
        'carry', () {
      expect(
        TokenReply.parse(
          400,
          r'{"error":"refresh_token_expired","error_description":"￿"}',
        ),
        isA<TokenRefused>()
            .having((r) => r.code, 'code', 'refresh_token_expired')
            .having(
              (r) => r.newCredentialNeeded,
              'newCredentialNeeded',
              isTrue,
            ),
      );
    });

    test('a dead refresh token asks for a new credential', () {
      final reply = TokenReply.parse(
        400,
        '{"error":"refresh_token_reused","error_description":"reused"}',
      );
      expect((reply as TokenRefused).newCredentialNeeded, isTrue);
    });

    test('anything else does not', () {
      expect(
        (TokenReply.parse(503, 'down') as TokenRefused).newCredentialNeeded,
        isFalse,
      );
    });
  });

  test('no refresh is due within a minute of the reply', () {
    final now = DateTime.utc(2026, 11, 19, 12);
    final s = credentialFor(expiresIn: 0, now: now);
    expect(s.refreshAt, now.add(const Duration(minutes: 1)));
  });
}
