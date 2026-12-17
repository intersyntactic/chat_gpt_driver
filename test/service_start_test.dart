import 'dart:io';

import 'package:test/test.dart';

import 'token_reply_for_tests.dart';

/// The service's start checks, run as the real binary: each configuration it
/// can't start under exits 78 and says why, before it serves anything.
void main() {
  late Directory signedIn;
  late Directory empty;

  setUpAll(() async {
    signedIn = await Directory.systemTemp.createTemp('service-start');
    await File('${signedIn.path}/cam-chatgpt')
        .writeAsString(credentialFor(now: DateTime.now()).encode());
    empty = await Directory.systemTemp.createTemp('service-empty');
    for (final dir in [signedIn, empty]) {
      await Process.run('chmod', ['-R', 'go-rwx', dir.path]);
    }
  });

  tearDownAll(() async {
    await signedIn.delete(recursive: true);
    await empty.delete(recursive: true);
  });

  /// Runs the service with only [env] (and what it needs to find `id`).
  Future<ProcessResult> start(Map<String, String> env, {Directory? state}) =>
      Process.run(
        Platform.resolvedExecutable,
        ['bin/service.dart'],
        environment: {
          'PATH': Platform.environment['PATH'] ?? '/usr/bin:/bin',
          'HOME': Platform.environment['HOME'] ?? '/',
          'STATE_DIRECTORY': (state ?? signedIn).path,
          ...env,
        },
        includeParentEnvironment: false,
      ).timeout(const Duration(seconds: 60));

  const run = '0123456789abcdef0123456789abcdef';
  const sockets = {
    'LOGBOOK_READ_SOCKET': '/nonexistent/r.sock',
    'LOGBOOK_WRITE_SOCKET': '/nonexistent/w.sock',
  };

  void refuses(
    String what,
    Map<String, String> env,
    String why, {
    Directory? Function()? state,
  }) => test(what, () async {
    final result = await start(env, state: state?.call());
    expect(result.exitCode, 78, reason: '${result.stderr}');
    expect('${result.stderr}', contains(why));
  });

  group('with DRIVER_NAME set, it will not start', () {
    for (final name in [
      'CHAT_GPT_DRIVER_SOCKET',
      'CHAT_GPT_DRIVER_CALLER',
      'CHAT_GPT_DRIVER_REASONING_EFFORT',
    ]) {
      refuses('when $name is set too', {
        'DRIVER_NAME': 'chat-gpt-driver',
        'INVOCATION_ID': run,
        ...sockets,
        name: 'x',
      }, '$name is set with DRIVER_NAME');
    }

    refuses(
      'as a rehearsal with no credentials, which would end live allows',
      {
        'DRIVER_NAME': 'chat-gpt-driver',
        'INVOCATION_ID': run,
        ...sockets,
        'CHAT_GPT_DRIVER_ALLOW_NO_CREDENTIALS': '1',
      },
      'CHAT_GPT_DRIVER_ALLOW_NO_CREDENTIALS is set with DRIVER_NAME',
      state: () => empty,
    );

    refuses('without INVOCATION_ID', {
      'DRIVER_NAME': 'chat-gpt-driver',
      ...sockets,
    }, 'INVOCATION_ID is not a run id');

    refuses('with an INVOCATION_ID that is not a run', {
      'DRIVER_NAME': 'chat-gpt-driver',
      'INVOCATION_ID': 'not-a-run',
      ...sockets,
    }, 'INVOCATION_ID is not a run id');

    for (final other in ['two words', 'web-driver', 'claude-code-driver']) {
      refuses('naming $other, which is not the driver it serves', {
        'DRIVER_NAME': other,
        'INVOCATION_ID': run,
        ...sockets,
      }, 'DRIVER_NAME is $other; this program serves only chat-gpt-driver');
    }

    refuses('without the logbook\'s read socket', {
      'DRIVER_NAME': 'chat-gpt-driver',
      'INVOCATION_ID': run,
      'LOGBOOK_WRITE_SOCKET': '/nonexistent/w.sock',
    }, 'LOGBOOK_READ_SOCKET is not set');
  });

  refuses(
    'it will not start on a state directory that does not exist',
    {'DRIVER_NAME': 'chat-gpt-driver', 'INVOCATION_ID': run, ...sockets},
    'is not a directory',
    state: () => Directory('/nonexistent/state'),
  );
}
