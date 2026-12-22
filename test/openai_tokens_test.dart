import 'dart:io';

import 'package:is_chat_gpt_driver/is_chat_gpt_driver.dart';
import 'package:test/test.dart';

void main() {
  test('a token reply that is not UTF-8 is refused, not thrown', () async {
    final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    addTearDown(() => server.close(force: true));
    server.listen((request) async {
      await request.drain<void>();
      request.response.add([0xff, 0xfe]);
      await request.response.close();
    });

    final reply = await requestTokens({
      'grant_type': 'refresh_token',
    }, endpoint: Uri.parse('http://127.0.0.1:${server.port}/token'));

    expect(
      reply,
      isA<TokenRefused>()
          .having((r) => r.code, 'code', 'unreadable')
          .having((r) => r.newCredentialNeeded, 'newCredentialNeeded', false),
    );
  });
}
