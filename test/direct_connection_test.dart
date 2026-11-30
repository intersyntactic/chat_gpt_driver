import 'dart:convert';
import 'dart:io';

import 'package:test/test.dart';

void main() {
  test(
    'ignores http_proxy and https_proxy: every request goes direct',
    () async {
      final proxy = await ServerSocket.bind(InternetAddress.loopbackIPv4, 0);
      addTearDown(proxy.close);
      final proxied = <String>[];
      // Notes each request's first line and hangs up, so a proxied
      // request fails at once rather than waiting out its timeout.
      proxy.listen((s) async {
        proxied.add(latin1.decode(await s.first).split('\r\n').first);
        s.destroy();
      });

      final openAi = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      addTearDown(() => openAi.close(force: true));
      final reached = <String>[];
      openAi.listen((request) async {
        reached.add('${request.method} ${request.uri.path}');
        await request.drain<void>();
        // A whole reply, so the driver waits for its models lookup too.
        request.response.write(
          'data: {"type":"response.completed","response":{"output":[]}}\n\n',
        );
        await request.response.close();
      });

      final viaProxy = 'http://127.0.0.1:${proxy.port}';
      final child = await Process.run(
        Platform.resolvedExecutable,
        [
          'run',
          'test/direct_connection_child.dart',
          'http://127.0.0.1:${openAi.port}',
        ],
        // dart:io reads no_proxy before NO_PROXY and both before the proxy
        // variables. An inherited NO_PROXY naming 127.0.0.1 would send the
        // old code direct too, so the empty no_proxy keeps this test able
        // to fail.
        environment: {
          'no_proxy': '',
          'http_proxy': viaProxy,
          'HTTP_PROXY': viaProxy,
          'https_proxy': viaProxy,
          'HTTPS_PROXY': viaProxy,
        },
      );

      expect(child.exitCode, 0, reason: '${child.stdout}${child.stderr}');
      expect(proxied, isEmpty, reason: '${child.stdout}');
      expect(
        reached,
        containsAll(['POST /token', 'POST /v1/responses', 'GET /v1/models']),
        reason: '${child.stdout}',
      );
    },
    timeout: const Timeout(Duration(minutes: 2)),
  );
}
