import 'dart:convert';
import 'dart:io';

import 'package:is_chat_gpt_driver/is_chat_gpt_driver.dart';
import 'package:is_model_vocabulary/is_model_vocabulary.dart';
import 'package:is_unix_socket_user_check/is_unix_socket_user_check.dart';

/// Run by direct_connection_test.dart with the proxy variables set: makes
/// one token request and one model call to the fake OpenAI at the origin in
/// `args[0]`, and one https token request, each with the driver's defaults,
/// then exits.
Future<void> main(List<String> args) async {
  final openAi = Uri.parse(args.single);
  await requestTokens({
    'grant_type': 'refresh_token',
  }, endpoint: openAi.resolve('/token'));
  // An https request reads https_proxy, which the production endpoints
  // would. Nothing listens on port 1, so going direct fails at once.
  await requestTokens({
    'grant_type': 'refresh_token',
  }, endpoint: Uri.parse('https://127.0.0.1:1/token'));

  final dir = await Directory('/tmp').createTemp('cgd');
  final cam = ModelSignInName.parse('cam')!;
  final driver = await ChatGptDriver.start(
    {
      cam: SignInFile(
        File('${dir.path}/cam-chatgpt'),
        ChatGptSignIn.fromTokens(
          clientId: 'oaiapp_test',
          hostId: 'h',
          accessToken: 'the-access-token',
          refreshToken: 'r',
          idToken: null,
          expiresIn: 3600,
          earliestRefreshAt: null,
          scopes: const [ChatGptSignIn.planScope],
          now: DateTime.now(),
        ),
      ),
    },
    caller: UserId.parse(
      int.parse((Process.runSync('id', ['-u']).stdout as String).trim()),
    )!,
    socket: File('${dir.path}/s'),
    endpoint: openAi.resolve('/v1/responses'),
  );
  final s = await Socket.connect(
    InternetAddress('${dir.path}/s', type: InternetAddressType.unix),
    0,
  );
  s.add(
    utf8.encode(
      jsonEncode(
        ModelCall(
          signIn: cam,
          model: ModelName.parse('gpt-6.1-sol')!,
          systemPrompt: 'You are Cam.',
          request: '[{"role":"user","content":"hi"}]',
        ).toJson(),
      ),
    ),
  );
  await s.close();
  stdout.write(await utf8.decoder.bind(s).join());
  await driver.close();
  await dir.delete(recursive: true);
}
