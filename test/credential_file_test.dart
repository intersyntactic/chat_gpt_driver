import 'dart:async';
import 'dart:io';

import 'package:is_chat_gpt_driver/is_chat_gpt_driver.dart';
import 'package:is_outcome_vocabulary/is_outcome_vocabulary.dart';
import 'package:test/test.dart';

import 'token_reply_for_tests.dart';

final t0 = DateTime.utc(2026, 11, 19, 12);

ChatGptOAuthCredential aCredential({
  String access = 'access-1',
  String refresh = 'refresh-1',
  List<String> scopes = const [ChatGptOAuthCredential.planScope],
  DateTime? at,
}) => credentialFor(
  access: access,
  refresh: refresh,
  scopes: scopes,
  now: at ?? t0,
);

Tokens tokens(String n) =>
    tokensFor(access: 'access-$n', refresh: 'refresh-$n');

String tokenOf(Outcome<AccessToken> out) =>
    (out as Ran<AccessToken>).output.value;

void main() {
  late Directory dir;
  late File file;
  late DateTime now;

  setUp(() async {
    dir = await Directory.systemTemp.createTemp('credential-file');
    file = File('${dir.path}/cam-chatgpt');
    await file.writeAsString(aCredential().encode());
    now = t0;
  });
  tearDown(() => dir.delete(recursive: true));

  test('uses the token in hand until five minutes before expiry', () async {
    var refreshes = 0;
    final f = CredentialFile(
      file,
      aCredential(),
      refresh: (_) async {
        refreshes++;
        return tokens('2');
      },
      now: () => now,
    );
    now = t0.add(const Duration(minutes: 54));
    expect(tokenOf(await f.accessToken()), 'access-1');
    expect(refreshes, 0);
    now = t0.add(const Duration(minutes: 55));
    expect(tokenOf(await f.accessToken()), 'access-2');
    expect(refreshes, 1);
  });

  test('runs one refresh at a time: concurrent callers share it', () async {
    final gate = Completer<TokenReply>();
    final spent = <String>[];
    final f = CredentialFile(
      file,
      aCredential(),
      refresh: (s) {
        spent.add(s.refreshToken);
        return gate.future;
      },
      now: () => now,
    );
    now = t0.add(const Duration(hours: 1));
    final calls = [for (var i = 0; i < 5; i++) f.accessToken()];
    await pumpEventQueue();
    expect(spent, ['refresh-1'], reason: 'the refresh token is spent once');
    gate.complete(tokens('2'));
    expect([for (final c in calls) tokenOf(await c)], everyElement('access-2'));
  });

  test('the next refresh spends the rotated token, not the dead one', () async {
    final spent = <String>[];
    var n = 1;
    final f = CredentialFile(
      file,
      aCredential(),
      refresh: (s) async {
        spent.add(s.refreshToken);
        return tokens('${++n}');
      },
      now: () => now,
    );
    now = t0.add(const Duration(hours: 1));
    await f.accessToken();
    now = now.add(const Duration(hours: 1));
    expect(tokenOf(await f.accessToken()), 'access-3');
    expect(spent, ['refresh-1', 'refresh-2']);
  });

  test(
    'logs a refresh once it is written, with its expiry and no token',
    () async {
      final logged = <String>[];
      final f = CredentialFile(
        file,
        aCredential(),
        refresh: (_) async => tokens('2'),
        now: () => now,
        log: logged.add,
      );
      now = t0.add(const Duration(hours: 1));
      await f.accessToken();
      expect(logged, [
        '${file.path}: refreshed, good until '
            '${now.add(const Duration(hours: 1)).toIso8601String()}',
      ]);
      expect(
        logged.single,
        isNot(anyOf(contains('access-'), contains('refresh-'))),
      );
    },
  );

  test('a refresh it cannot write still serves, and says so instead', () async {
    final logged = <String>[];
    final f = CredentialFile(
      file,
      aCredential(),
      refresh: (_) async => tokens('2'),
      now: () => now,
      log: logged.add,
    );
    await Process.run('chmod', ['500', dir.path]);
    addTearDown(() => Process.run('chmod', ['700', dir.path]));
    now = t0.add(const Duration(hours: 1));
    expect(tokenOf(await f.accessToken()), 'access-2');
    expect(logged, [
      allOf(
        startsWith('${file.path}: refreshed but not written ('),
        endsWith('a restart now loses this credential'),
      ),
    ]);
  });

  test('writes the rotated credential before its token is used', () async {
    final f = CredentialFile(
      file,
      aCredential(),
      refresh: (_) async => tokens('2'),
      now: () => now,
    );
    now = t0.add(const Duration(hours: 1));
    final out = await f.accessToken();
    final onDisk =
        Credential.parse(await file.readAsString()) as ChatGptOAuthCredential;
    expect(onDisk.refreshToken, 'refresh-2');
    expect(onDisk.accessToken, tokenOf(out));
    expect(dir.listSync().map((e) => e.uri.pathSegments.last), [
      'cam-chatgpt',
    ], reason: 'no temporary file is left beside it');
  });

  // OpenAI rotated the token but its answer never arrived: the next refresh
  // spends a dead token, hears so, and the credential stops there, no loop.
  test('a lost refresh answer ends at one dead verdict, not a loop', () async {
    final spent = <String>[];
    final logged = <String>[];
    final f = CredentialFile(
      file,
      aCredential(),
      refresh: (s) async {
        spent.add(s.refreshToken);
        return spent.length == 1
            ? const TokenRefused(
                'network',
                'could not reach OpenAI',
                newCredentialNeeded: false,
              )
            : const TokenRefused(
                'refresh_token_reused',
                'reused',
                newCredentialNeeded: true,
              );
      },
      now: () => now,
      log: logged.add,
    );
    now = t0.add(const Duration(minutes: 56));
    expect(tokenOf(await f.accessToken()), 'access-1');
    expect(
      (await f.accessToken() as NothingRan).why,
      startsWith('the credential is dead'),
    );
    for (var i = 0; i < 3; i++) {
      expect(
        (await f.accessToken() as NothingRan).why,
        startsWith('the credential is dead'),
      );
    }
    expect(spent, ['refresh-1', 'refresh-1']);
    expect(logged, [
      contains(': refresh failed: '),
      allOf(
        contains(': refresh refused: '),
        endsWith('make a new credential with chat_gpt_driver_new_credential'),
      ),
    ]);
  });

  test('a dead credential refuses, and is never refreshed again', () async {
    var refreshes = 0;
    final f = CredentialFile(
      file,
      aCredential(),
      refresh: (_) async {
        refreshes++;
        return const TokenRefused(
          'refresh_token_reused',
          'reused',
          newCredentialNeeded: true,
        );
      },
      now: () => now,
    );
    now = t0.add(const Duration(hours: 1));
    expect(
      (await f.accessToken() as NothingRan).why,
      startsWith('the credential is dead'),
    );
    expect(
      (await f.accessToken() as NothingRan).why,
      startsWith('the credential is dead'),
    );
    expect(refreshes, 1);
  });

  test('a failed refresh keeps the token in hand until it expires', () async {
    final f = CredentialFile(
      file,
      aCredential(),
      refresh: (_) async =>
          const TokenRefused('network', 'down', newCredentialNeeded: false),
      now: () => now,
    );
    now = t0.add(const Duration(minutes: 58));
    expect(tokenOf(await f.accessToken()), 'access-1');
    now = t0.add(const Duration(hours: 1));
    expect(await f.accessToken(), isA<NothingRan>());
  });

  test('refuses a credential without the plan scope, never calling', () async {
    final f = CredentialFile(
      file,
      aCredential(scopes: const ['openid']),
      refresh: (_) => fail('refreshed'),
      now: () => now,
    );
    expect(
      (await f.accessToken() as NothingRan).why,
      contains(ChatGptOAuthCredential.planScope),
    );
  });

  test('loads each file, skipping an unfinished write', () async {
    await File('${dir.path}/.cam-chatgpt.tmp').writeAsString('{');
    final loaded = await CredentialFile.load(dir);
    expect(loaded.keys.map((k) => '$k'), ['cam-chatgpt']);
    expect(loaded.values.single.credential.refreshToken, 'refresh-1');
  });
}
