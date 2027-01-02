/// Runs the ChatGPT driver, which carries out model calls one of two ways.
///
/// Today, as a service on a Unix socket for one user:
///
///     CHAT_GPT_DRIVER_SOCKET=/run/intersyntactic-chat-gpt-driver/chat-gpt-driver.sock \
///       CHAT_GPT_DRIVER_CALLER=airlock \
///       STATE_DIRECTORY=/var/lib/intersyntactic-chat-gpt-driver \
///       chat_gpt_driver
///
/// `CHAT_GPT_DRIVER_CALLER` is the one user, by name or id, whose calls it
/// carries out. `CHAT_GPT_DRIVER_REASONING_EFFORT` is how hard the model
/// reasons on a `{tools, items}` call: `low`, `medium` (when unset),
/// `high`, `xhigh`, `max`, `ultra`, or `off` to send none.
///
/// From the cutover, as a unit of the `chat-gpt-driver` driver, taking from
/// the logbook, when `DRIVER_NAME` is set. It must name `chat-gpt-driver`:
/// this program asks only ChatGPT plans, so it never serves another driver.
///
///     DRIVER_NAME=chat-gpt-driver \
///       LOGBOOK_READ_SOCKET=/run/intersyntactic-logbook-read/logbook.sock \
///       LOGBOOK_WRITE_SOCKET=/run/intersyntactic-logbook/logbook.sock \
///       STATE_DIRECTORY=/var/lib/intersyntactic-chat-gpt-driver \
///       chat_gpt_driver
///
/// Then it needs systemd's `INVOCATION_ID`, writes the driver's serving entry
/// once its start checks pass, and carries out each model call the flight
/// director allows the driver, at the effort the call's grant names. The socket's
/// variables, the effort variable and the rehearsal variable must be unset:
/// a unit names one way.
///
/// Either way, systemd sets `STATE_DIRECTORY` from `StateDirectory=`: it
/// holds one credential per file, which the driver rewrites on every refresh,
/// so it must be the driver's own and closed to everyone else. With no
/// credentials it will not start. On the socket only,
/// `CHAT_GPT_DRIVER_ALLOW_NO_CREDENTIALS=1` lets it start anyway and refuse
/// every call, so a rehearsal can prove the binary, sandbox and socket
/// without ever holding a live credential.
///
/// `--check`, with a unit's environment, makes every check the unit makes
/// before it reaches the logbook, prints one line starting [_checkPassed] and
/// exits 0, or exits 78 saying why the unit would not start. It connects to
/// nothing, writes nothing and refreshes no credential, so a deploy can run
/// it on the live state directory, mounted read-only, with no network.
///
/// Exits 78 when it cannot start as configured, or when the logbook refuses
/// its serving entry or its subscription, which a restart would not change.
/// Closes cleanly on SIGTERM or SIGINT.
library;

import 'dart:async';
import 'dart:io';

import 'package:is_account_vocabulary/is_account_vocabulary.dart';
import 'package:is_driver_unit_take_loop/is_driver_unit_take_loop.dart'
    show ServingRefused, UnitRun;
import 'package:is_chat_gpt_driver/is_chat_gpt_driver.dart';
import 'package:is_logbook_client/is_logbook_client.dart';
import 'package:is_logbook_vocabulary/is_logbook_vocabulary.dart'
    show DriverName, UserId;
import 'package:is_model_driver_loop/is_model_driver_loop.dart';
import 'package:is_model_vocabulary/is_model_vocabulary.dart';

/// What a passed check's line starts with. infra's deploy matches it.
const _checkPassed =
    'check passed: would take model calls allowed to chat-gpt-driver from '
    'the logbook';

Future<void> main(List<String> args) async {
  final check = switch (args) {
    [] => false,
    // wire-ok: the program's one flag, read once here.
    ['--check'] => true,
    _ => _fail('usage: chat_gpt_driver [--check]'),
  };
  // Watched before anything else, so a stop during start-up is caught
  // rather than killing the process before it can close.
  final stop = _stopSignal();
  final env = Platform.environment;
  final state = env['STATE_DIRECTORY'] ?? _fail('STATE_DIRECTORY is not set');
  final directory = Directory(state);
  final stat = directory.statSync();
  if (stat.type != FileSystemEntityType.directory) {
    _fail('$state is not a directory');
  }
  // Group or other may not read, write or enter it: it holds live tokens.
  if (stat.mode & 0x3f != 0) {
    _fail('$state is open to others (mode ${stat.modeString()}); make it 0700');
  }
  final Map<Account, CredentialFile> credentials;
  try {
    credentials = await CredentialFile.load(directory, log: stdout.writeln);
  } on Exception catch (e) {
    _fail('$e');
  }
  const allowNoCredentialsVariable = 'CHAT_GPT_DRIVER_ALLOW_NO_CREDENTIALS';
  // wire-ok: an environment variable, read once here.
  final allowNoCredentials = switch (env[allowNoCredentialsVariable]) {
    null => false,
    '1' => true,
    final other => _fail('$allowNoCredentialsVariable is $other, not 1'),
  };
  if (credentials.isEmpty && !allowNoCredentials) {
    _fail('no credentials in $state');
  }
  for (final MapEntry(key: name, value: file) in credentials.entries) {
    if (!file.credential.canUsePlan) {
      _fail('$name\'s credential lacks ${ChatGptOAuthCredential.planScope}');
    }
  }
  switch (env['DRIVER_NAME']) {
    case null when check:
      _fail('DRIVER_NAME is not set; --check checks a unit');
    case null:
      await _serveTheSocket(env, credentials, stop);
    case final name when DriverName.parse(name) == chatGptDriver.name:
      final unit = _unitSettings(env);
      if (check) {
        stdout.writeln(
          '$_checkPassed as uid ${unit.user.number}, '
          'accounts: ${credentials.keys.join(' ')}',
        );
        await stdout.flush();
        exit(0);
      }
      await _takeFromTheLogbook(unit, credentials, stop);
    case _:
      _fail(
        'DRIVER_NAME names another driver; this program serves only '
        '${chatGptDriver.name}',
      );
  }
}

Future<void> _serveTheSocket(
  Map<String, String> env,
  Map<Account, CredentialFile> credentials,
  Future<void> stop,
) async {
  final [socket, caller] = [
    for (final name in ['CHAT_GPT_DRIVER_SOCKET', 'CHAT_GPT_DRIVER_CALLER'])
      env[name] ?? _fail('$name is not set'),
  ];
  final number = _uidOf(caller) ?? _fail('no user $caller');
  final uid =
      UserId.parse(number) ??
      _fail('$caller is uid $number, which names no one user');
  // wire-ok: an environment variable, read once here.
  final reasoningEffort = switch (env['CHAT_GPT_DRIVER_REASONING_EFFORT']) {
    null => Effort.medium,
    'off' => null,
    final name =>
      Effort.known.where((e) => e.wire == name).firstOrNull ??
          _fail(
            'CHAT_GPT_DRIVER_REASONING_EFFORT is $name, not '
            '${Effort.known.join(', ')} or off',
          ),
  };
  final ChatGptDriver driver;
  try {
    driver = await ChatGptDriver.start(
      credentials,
      caller: uid,
      socket: File(socket),
      reasoningEffort: reasoningEffort,
      log: stdout.writeln,
    );
  } on Object catch (e) {
    _fail('$e');
  }
  stdout.writeln(
    'listening on $socket for $caller, '
    'accounts: ${credentials.keys.join(' ')}, '
    'reasoning effort: ${reasoningEffort ?? 'off'}',
  );
  await stop;
  await driver.close();
  exit(0);
}

/// What a unit's environment says, and the user it runs as.
typedef _UnitSettings = ({
  UnitRun run,
  UserId user,
  String readSocket,
  String writeSocket,
});

/// [env] read as a unit's, or the end of the program saying what is wrong
/// with it: the settings a check and a start both read.
_UnitSettings _unitSettings(Map<String, String> env) {
  for (final name in [
    'CHAT_GPT_DRIVER_SOCKET',
    'CHAT_GPT_DRIVER_CALLER',
    'CHAT_GPT_DRIVER_REASONING_EFFORT',
    // A driver unit with no credential would take live allows and end each one
    // with NothingRan, which the logbook keeps: a rehearsal that spends real
    // decisions. The rehearsal stays on the socket, where a refusal is a
    // reply.
    'CHAT_GPT_DRIVER_ALLOW_NO_CREDENTIALS',
  ]) {
    if (env.containsKey(name)) {
      _fail('$name is set with DRIVER_NAME; a unit names one way');
    }
  }
  final run =
      UnitRun.fromEnvironment(env) ?? _fail('INVOCATION_ID is not a run id');
  final [readSocket, writeSocket] = [
    for (final name in ['LOGBOOK_READ_SOCKET', 'LOGBOOK_WRITE_SOCKET'])
      switch (env[name]) {
        null => _fail('$name is not set'),
        final path when !File(path).isAbsolute => _fail(
          '$name is not an absolute path',
        ),
        final path => path,
      },
  ];
  final number = _ownUid();
  final user =
      UserId.parse(number) ?? _fail('runs as uid $number, which names no one');
  return (
    run: run,
    user: user,
    readSocket: readSocket,
    writeSocket: writeSocket,
  );
}

Future<void> _takeFromTheLogbook(
  _UnitSettings unit,
  Map<Account, CredentialFile> credentials,
  Future<void> stop,
) async {
  final (:run, :user, :readSocket, :writeSocket) = unit;
  final reader = LogbookReader(readSocket);
  final takeLoop = takeLoopOfAllowedModelCalls(
    entries: ModelCallTakeEntries(chatGptDriver, run, user, stdout.writeln),
    subscribe: reader.subscribe,
    write: LogbookWriter(writeSocket).write,
    passLiveText: LogbookWriter(
      writeSocket,
      timeout: LiveTextSender.answerLimit,
    ).passLiveText,
    get: reader.get,
    ask: asksThrough(ChatGptPlans(credentials, log: stdout.writeln)),
    log: stdout.writeln,
  );
  stdout.writeln(
    'taking model calls allowed to ${chatGptDriver.name} from the logbook as uid ${user.number}, '
    'run ${run.id}, accounts: ${credentials.keys.join(' ')}',
  );
  // close() waits for the calls already being made and their outcomes, so a
  // stop during a call lets it finish rather than spending it twice. run()
  // can return before that, so the exit waits on close(), not on run().
  final stopped = stop.then((_) => takeLoop.close());
  try {
    await takeLoop.run();
  } on ServingRefused catch (e) {
    _fail('$e');
  } on ReadRefused catch (e) {
    _fail('the logbook refused its subscription: ${e.why}');
  }
  await stopped;
  exit(0);
}

/// Completes on the first SIGTERM or SIGINT.
Future<void> _stopSignal() {
  final stop = Completer<void>();
  for (final signal in [ProcessSignal.sigterm, ProcessSignal.sigint]) {
    signal.watch().listen((_) {
      if (!stop.isCompleted) stop.complete();
    });
  }
  return stop.future;
}

int _ownUid() =>
    int.tryParse(Process.runSync('id', ['-u']).stdout.toString().trim()) ??
    _fail('id -u gave no uid');

int? _uidOf(String user) {
  if (int.tryParse(user) case final uid?) return uid;
  final r = Process.runSync('id', ['-u', user]);
  return r.exitCode == 0 ? int.tryParse(r.stdout.toString().trim()) : null;
}

Never _fail(String why) {
  stderr.writeln('is_chat_gpt_driver service: $why');
  exit(78);
}
