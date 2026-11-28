import 'dart:io';

import 'package:cam_board_client/services/tls_identity.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  test('產生的憑證真的能開出加密的連線，鄉民端不檢查憑證也連得上', () async {
    final watch = Stopwatch()..start();
    final context = newServerContext();
    final made = watch.elapsedMilliseconds;
    final server = await HttpServer.bindSecure(
      InternetAddress.loopbackIPv4,
      0,
      context,
    );
    server.listen((request) async {
      final socket = await WebSocketTransformer.upgrade(request);
      socket.add('哈囉');
    });
    final client = HttpClient()..badCertificateCallback = (_, _, _) => true;
    final socket = await WebSocket.connect(
      'wss://127.0.0.1:${server.port}',
      customClient: client,
    );
    expect(await socket.first, '哈囉');
    // 產生金鑰和憑證不能慢到讓註冊卡住。
    expect(made, lessThan(3000));
    await socket.close();
    await server.close(force: true);
  });

  test('每次產生的都不一樣', () {
    expect(identical(newServerContext(), newServerContext()), isFalse);
  });
}
