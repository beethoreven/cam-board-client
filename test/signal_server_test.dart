import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:cam_board_client/services/signal_server.dart';
import 'package:cam_board_core/cam_board_core.dart';
import 'package:flutter_test/flutter_test.dart';

/// 這裡用真的 WebSocket 連線，確認伺服器實際上能連、訊息格式正確。
/// 看板端的憑證是自己簽的，鄉民端不檢查它。
HttpClient anyCertificate() =>
    HttpClient()..badCertificateCallback = (_, _, _) => true;

Future<WebSocket> openSocket(int port) =>
    WebSocket.connect('wss://127.0.0.1:$port', customClient: anyCertificate());

void main() {
  // 用埠 0 讓系統挑空的埠，避免跟這台機器上其他程式衝突。
  late WebSocketSignalServer server;

  setUp(() => server = WebSocketSignalServer(preferredPort: 0));
  tearDown(() => server.stop());

  /// 一個扮演鄉民端的連線，把收到的訊息依序記下來。
  Future<({WebSocket socket, List<SignalMessage> received, Future<void> done})>
  connect(int port) async {
    final socket = await openSocket(port);
    final received = <SignalMessage>[];
    final done = socket
        .map((raw) => SignalMessage.decode(raw as String))
        .forEach(received.add);
    return (socket: socket, received: received, done: done);
  }

  /// 等訊息在本機的連線上送到。
  Future<void> settle() =>
      Future<void>.delayed(const Duration(milliseconds: 100));

  test('連上之後第一則訊息是看板的名字', () async {
    final port = await server.start(boardName: '教室白板');
    final viewer = await connect(port);
    await settle();

    final hello = viewer.received.single as HelloMessage;
    expect(hello.name, '教室白板');
    expect(hello.isCompatible, isTrue);
  });

  test('鄉民端送來的訊息會帶著它的編號轉出來，不同鄉民端編號不同', () async {
    final port = await server.start(boardName: '教室白板');
    final incoming = <ViewerMessage>[];
    server.messages.listen(incoming.add);

    final first = await connect(port);
    final second = await connect(port);
    first.socket.add(const JoinMessage().encode());
    await settle();
    second.socket.add(const AnswerMessage(sdp: 'v=0').encode());
    await settle();

    expect(incoming, hasLength(2));
    expect(incoming[0].message, isA<JoinMessage>());
    expect(incoming[1].message, isA<AnswerMessage>());
    expect(incoming[0].viewerId, isNot(incoming[1].viewerId));
  });

  test('看不懂的訊息被丟掉，連線不受影響', () async {
    final port = await server.start(boardName: '教室白板');
    final incoming = <ViewerMessage>[];
    server.messages.listen(incoming.add);

    final viewer = await connect(port);
    viewer.socket.add('這不是合法的訊息');
    viewer.socket.add(const JoinMessage().encode());
    await settle();

    expect(incoming.single.message, isA<JoinMessage>());
  });

  test('可以送訊息給指定的鄉民端，其他人收不到', () async {
    final port = await server.start(boardName: '教室白板');
    final incoming = <ViewerMessage>[];
    server.messages.listen(incoming.add);
    final first = await connect(port);
    final second = await connect(port);
    first.socket.add(const JoinMessage().encode());
    await settle();

    server.send(incoming.single.viewerId, const OfferMessage(sdp: 'v=0'));
    await settle();

    expect(first.received.last, isA<OfferMessage>());
    expect(second.received.whereType<OfferMessage>(), isEmpty);
  });

  test('鄉民端自己斷線時會通報', () async {
    final port = await server.start(boardName: '教室白板');
    final dropped = <String>[];
    server.disconnections.listen(dropped.add);

    final viewer = await connect(port);
    await settle();
    await viewer.socket.close();
    await settle();

    expect(dropped, hasLength(1));
  });

  test('看板端主動結束某個鄉民端：對方收到原因，而且不會再通報斷線', () async {
    final port = await server.start(boardName: '教室白板');
    final incoming = <ViewerMessage>[];
    final dropped = <String>[];
    server.messages.listen(incoming.add);
    server.disconnections.listen(dropped.add);
    final viewer = await connect(port);
    viewer.socket.add(const JoinMessage().encode());
    await settle();

    await server.dismiss(incoming.single.viewerId, ByeReason.boardStopped);
    await viewer.done;
    await settle();

    expect((viewer.received.last as ByeMessage).reason, ByeReason.boardStopped);
    expect(dropped, isEmpty);
  });

  test('停止時通知所有連著的鄉民端看板撤銷註冊了', () async {
    final port = await server.start(boardName: '教室白板');
    final first = await connect(port);
    final second = await connect(port);
    await settle();

    await server.stop();
    await Future.wait([first.done, second.done]);

    for (final viewer in [first, second]) {
      expect(
        (viewer.received.last as ByeMessage).reason,
        ByeReason.boardUnregistered,
      );
    }
  });

  test('停止之後連不上', () async {
    final port = await server.start(boardName: '教室白板');
    await server.stop();
    expect(connect(port), throwsA(isA<SocketException>()));
  });

  test('想用的埠被佔用時改用別的埠', () async {
    final occupied = await ServerSocket.bind(InternetAddress.anyIPv4, 0);
    addTearDown(occupied.close);
    server = WebSocketSignalServer(preferredPort: occupied.port);

    final port = await server.start(boardName: '教室白板');
    expect(port, isNot(occupied.port));
    final viewer = await connect(port);
    await settle();
    expect(viewer.received.single, isA<HelloMessage>());
  });

  test('可以停止後再啟動', () async {
    await server.start(boardName: '第一次');
    await server.stop();
    final port = await server.start(boardName: '第二次');
    final viewer = await connect(port);
    await settle();
    expect((viewer.received.single as HelloMessage).name, '第二次');
  });

  group('連線有加密', () {
    test('線路上攔到的資料裡找不到看板名稱、鄉民名稱、配對碼', () async {
      final port = await server.start(boardName: '教室白板機密');
      // 在中間架一個只會轉送的中繼站，把兩個方向經過的位元組都記下來，
      // 就像有人在同一個網路上監聽。
      final seen = <int>[];
      final relay = await ServerSocket.bind(InternetAddress.loopbackIPv4, 0);
      final relayed = <Socket>[];
      relay.listen((client) async {
        final upstream = await Socket.connect('127.0.0.1', port);
        relayed.addAll([client, upstream]);
        // 測試收尾時兩頭會被硬關掉，那時的錯誤不是這個測試要看的。
        unawaited(client.done.catchError((Object _) {}));
        unawaited(upstream.done.catchError((Object _) {}));
        client.listen(
          (data) {
            seen.addAll(data);
            upstream.add(data);
          },
          onDone: upstream.destroy,
          onError: (_) => upstream.destroy(),
        );
        upstream.listen(
          (data) {
            seen.addAll(data);
            client.add(data);
          },
          onDone: client.destroy,
          onError: (_) => client.destroy(),
        );
      });
      final received = <ViewerMessage>[];
      server.messages.listen(received.add);

      final socket = await openSocket(relay.port);
      final hello = SignalMessage.decode(await socket.first as String);
      // 連線本身是通的：兩邊都收得到對方的訊息。
      expect((hello as HelloMessage).name, '教室白板機密');
      final again = await openSocket(relay.port);
      again.add(const JoinMessage(name: '阿明不公開', code: '864209').encode());
      // 經過中繼站多繞一段，等到看板端真的收到為止（最多兩秒）。
      for (var i = 0; i < 100 && received.isEmpty; i++) {
        await Future<void>.delayed(const Duration(milliseconds: 20));
      }
      expect((received.single.message as JoinMessage).name, '阿明不公開');

      final wire = latin1.decode(seen, allowInvalid: true);
      final utf8Wire = utf8.decode(seen, allowMalformed: true);
      expect(seen.length, greaterThan(200));
      for (final secret in ['教室白板機密', '阿明不公開', '864209', '"type"']) {
        expect(utf8Wire.contains(secret), isFalse, reason: secret);
        expect(wire.contains(secret), isFalse, reason: secret);
      }
      await again.close();
      await relay.close();
      for (final socket in relayed) {
        socket.destroy();
      }
    });

    test('宣稱很大的資料框：只看到開頭就斷線，不等內容收完', () async {
      final port = await server.start(boardName: '教室白板');
      final socket = await SecureSocket.connect(
        '127.0.0.1',
        port,
        onBadCertificate: (_) => true,
      );
      final closed = Completer<void>();
      final received = <int>[];
      socket.listen(
        received.addAll,
        onDone: closed.complete,
        onError: (_) {
          if (!closed.isCompleted) closed.complete();
        },
      );
      socket.write(
        'GET / HTTP/1.1\r\nHost: 127.0.0.1\r\nUpgrade: websocket\r\n'
        'Connection: Upgrade\r\nSec-WebSocket-Version: 13\r\n'
        'Sec-WebSocket-Key: dGhlIHNhbXBsZSBub25jZQ==\r\n\r\n',
      );
      await settle();
      expect(latin1.decode(received), contains('101'));

      // 只送資料框的開頭：一則文字訊息、長度 5,000,000 bytes、遮罩，後面的內容一個
      // byte 都不送。看板端如果是「整則收完才檢查」，會一直等下去不斷線。
      socket.add([0x81, 0xFF, 0, 0, 0, 0, 0, 0x4C, 0x4B, 0x40, 1, 2, 3, 4]);
      await closed.future.timeout(const Duration(seconds: 2));
      socket.destroy();
    });

    test('不加密的連線連不進來', () async {
      final port = await server.start(boardName: '教室白板');

      await expectLater(
        WebSocket.connect('ws://127.0.0.1:$port'),
        throwsA(anything),
      );
    });

    test('每次註冊都換一張憑證', () async {
      final seenCertificates = <String>[];
      Future<void> look(int port) async {
        final client = HttpClient()
          ..badCertificateCallback = (certificate, _, _) {
            seenCertificates.add(certificate.pem);
            return true;
          };
        final socket = await WebSocket.connect(
          'wss://127.0.0.1:$port',
          customClient: client,
        );
        await socket.close();
      }

      await look(await server.start(boardName: '第一次'));
      await look(await server.start(boardName: '第二次'));

      expect(seenCertificates, hasLength(2));
      expect(seenCertificates[0], isNot(seenCertificates[1]));
    });
  });

  group('不該進來的連線', () {
    test('從網頁發出的連線（帶 Origin）被拒絕', () async {
      final port = await server.start(boardName: '教室白板');

      await expectLater(
        WebSocket.connect(
          'wss://127.0.0.1:$port',
          customClient: anyCertificate(),
          headers: {'Origin': 'https://example.com'},
        ),
        throwsA(isA<WebSocketException>()),
      );
    });

    test('超過連線數上限的被拒絕，有人離開之後又連得進來', () async {
      server = WebSocketSignalServer(preferredPort: 0, maxViewers: 2);
      final port = await server.start(boardName: '教室白板');
      final first = await connect(port);
      await connect(port);
      await settle();

      await expectLater(connect(port), throwsA(isA<WebSocketException>()));

      await first.socket.close();
      await settle();
      final third = await connect(port);
      await settle();
      expect(third.received.single, isA<HelloMessage>());
    });

    test('同一個位址佔不滿全部的名額，有一條關掉之後又連得進來', () async {
      server = WebSocketSignalServer(
        preferredPort: 0,
        maxViewers: 16,
        maxPerAddress: 2,
      );
      final port = await server.start(boardName: '教室白板');
      final first = await connect(port);
      await connect(port);
      await settle();

      await expectLater(connect(port), throwsA(isA<WebSocketException>()));

      await first.socket.close();
      await settle();
      final third = await connect(port);
      await settle();
      expect(third.received.single, isA<HelloMessage>());
    });

    test('同時湧進來的連線不會一起通過名額檢查', () async {
      server = WebSocketSignalServer(preferredPort: 0, maxPerAddress: 2);
      final port = await server.start(boardName: '教室白板');

      final results = await Future.wait([
        for (var i = 0; i < 8; i++)
          openSocket(port).then<WebSocket?>((s) => s).catchError((_) => null),
      ]);

      expect(results.whereType<WebSocket>(), hasLength(2));
    });

    test('換連線接回來時，舊連線的名額馬上還回去', () async {
      server = WebSocketSignalServer(preferredPort: 0, maxPerAddress: 2);
      final port = await server.start(boardName: '教室白板');
      final incoming = <ViewerMessage>[];
      server.messages.listen(incoming.add);

      // 連續換三次連線，每次舊的都還沒真的關掉；名額沒有馬上還的話第三次就進不來。
      final first = await connect(port);
      first.socket.add(const JoinMessage().encode());
      await settle();
      final viewerId = incoming.single.viewerId;
      for (var i = 0; i < 3; i++) {
        final fresh = await connect(port);
        fresh.socket.add(const AnswerMessage(sdp: 'v=0').encode());
        await settle();
        server.adopt(viewerId: viewerId, from: incoming.last.viewerId);
      }
    });

    test('連上之後一直不說話的會被關掉，並通報它走了', () async {
      server = WebSocketSignalServer(
        preferredPort: 0,
        silenceTimeout: const Duration(milliseconds: 150),
      );
      final port = await server.start(boardName: '教室白板');
      final gone = <String>[];
      server.disconnections.listen(gone.add);
      final viewer = await connect(port);

      await viewer.done.timeout(const Duration(seconds: 2));
      expect(gone, hasLength(1));
    });

    test('說過話的不會因為安靜而被關掉', () async {
      server = WebSocketSignalServer(
        preferredPort: 0,
        silenceTimeout: const Duration(milliseconds: 150),
      );
      final port = await server.start(boardName: '教室白板');
      final gone = <String>[];
      server.disconnections.listen(gone.add);
      final viewer = await connect(port);
      viewer.socket.add(const JoinMessage().encode());

      await Future<void>.delayed(const Duration(milliseconds: 400));
      expect(gone, isEmpty);
    });

    /// 不經過 dart:io 的 WebSocket，自己升級、自己送資料框，
    /// 才做得出正常的用戶端不會送的東西。回傳連線和伺服器回覆的內容。
    Future<(SecureSocket, Future<void> closed)> rawUpgrade(int port) async {
      final socket = await SecureSocket.connect(
        '127.0.0.1',
        port,
        onBadCertificate: (_) => true,
      );
      // 被伺服器斷線之後還在寫的話會出錯，那正是其中一個測試要的結果。
      unawaited(socket.done.catchError((Object _) {}));
      final upgraded = Completer<void>();
      final closed = Completer<void>();
      final head = StringBuffer();
      socket.listen(
        (bytes) {
          if (upgraded.isCompleted) return;
          head.write(latin1.decode(bytes));
          if (head.toString().contains('\r\n\r\n')) upgraded.complete();
        },
        onDone: () {
          if (!closed.isCompleted) closed.complete();
        },
        onError: (_) {
          if (!closed.isCompleted) closed.complete();
        },
      );
      socket.write(
        'GET / HTTP/1.1\r\n'
        'Host: 127.0.0.1:$port\r\n'
        'Upgrade: websocket\r\n'
        'Connection: Upgrade\r\n'
        'Sec-WebSocket-Key: dGhlIHNhbXBsZSBub25jZQ==\r\n'
        'Sec-WebSocket-Version: 13\r\n\r\n',
      );
      await upgraded.future.timeout(const Duration(seconds: 2));
      expect(head.toString(), startsWith('HTTP/1.1 101'));
      expect(head.toString(), contains('s3pPLMBiTxaQ9kYGzzhZRbK+xOo='));
      return (socket, closed.future);
    }

    /// 一個文字資料框（[first] 是不是這則訊息的第一個、[last] 是不是最後一個）。
    List<int> rawFrame(String text, {bool first = true, bool last = true}) {
      final payload = utf8.encode(text);
      final length = payload.length;
      return [
        (last ? 0x80 : 0) | (first ? 1 : 0),
        if (length < 126) 0x80 | length,
        if (length >= 126 && length < 65536) ...[
          0x80 | 126,
          length >> 8,
          length & 0xFF,
        ],
        if (length >= 65536) ...[
          0x80 | 127,
          for (var shift = 56; shift >= 0; shift -= 8) length >> shift & 0xFF,
        ],
        // 遮罩全是 0，內容就不用另外處理。
        0, 0, 0, 0,
        ...payload,
      ];
    }

    test('把一則訊息拆成很多個小資料框、永遠不送完的會被斷線', () async {
      final port = await server.start(boardName: '教室白板');
      final gone = <String>[];
      server.disconnections.listen(gone.add);
      final (socket, closed) = await rawUpgrade(port);

      // 每個資料框都遠小於上限，加起來才超過。
      final piece = 'x' * (100 * 1024);
      socket.add(rawFrame(piece, last: false));
      var sent = 100 * 1024;
      while (sent <= WebSocketSignalServer.maxFrameBytes) {
        socket.add(rawFrame(piece, first: false, last: false));
        sent += 100 * 1024;
      }

      await closed.timeout(const Duration(seconds: 2));
      await settle();
      expect(gone, hasLength(1));
      socket.destroy();
    });

    test('拆成幾個資料框送、加起來沒超過的訊息照常收到', () async {
      final port = await server.start(boardName: '教室白板');
      final incoming = <ViewerMessage>[];
      server.messages.listen(incoming.add);
      final (socket, _) = await rawUpgrade(port);

      final text = const AnswerMessage(sdp: 'v=0').encode();
      final half = text.length ~/ 2;
      socket.add(rawFrame(text.substring(0, half), last: false));
      socket.add(rawFrame(text.substring(half), first: false));
      await settle();

      expect((incoming.single.message as AnswerMessage).sdp, 'v=0');
      socket.destroy();
    });

    test('送來超大訊息或二進位資料的會被關掉', () async {
      final port = await server.start(boardName: '教室白板');
      final gone = <String>[];
      server.disconnections.listen(gone.add);

      final big = await connect(port);
      big.socket.add('x' * (WebSocketSignalServer.maxMessageLength + 1));
      await big.done.timeout(const Duration(seconds: 2));

      final binary = await connect(port);
      binary.socket.add([1, 2, 3]);
      await binary.done.timeout(const Duration(seconds: 2));

      expect(gone, hasLength(2));
    });
  });

  group('換一條新的連線接回來', () {
    test('之後的訊息走新連線，舊連線關掉也不通報離開', () async {
      final port = await server.start(boardName: '教室白板');
      final incoming = <ViewerMessage>[];
      final gone = <String>[];
      server.messages.listen(incoming.add);
      server.disconnections.listen(gone.add);

      final old = await connect(port);
      old.socket.add(const JoinMessage(session: 's1').encode());
      await settle();
      final viewerId = incoming.single.viewerId;

      final fresh = await connect(port);
      fresh.socket.add(const ResumeMessage(session: 's1').encode());
      await settle();
      server.adopt(viewerId: viewerId, from: incoming.last.viewerId);
      await settle();

      // 看板端送給這位鄉民端的訊息，到的是新連線。
      server.send(viewerId, const OfferMessage(sdp: 'v=0'));
      // 新連線送來的訊息，掛的是原本那位鄉民端的編號。
      fresh.socket.add(const RecordStartMessage().encode());
      await settle();

      expect(incoming.last.viewerId, viewerId);
      expect(incoming.last.message, isA<RecordStartMessage>());
      expect(fresh.received.whereType<OfferMessage>(), hasLength(1));
      expect(old.received.whereType<OfferMessage>(), isEmpty);
      expect(gone, isEmpty, reason: '舊連線被取代不算離開');

      // 之後新連線真的斷了，才通報這位鄉民端離開。
      await fresh.socket.close();
      await settle();
      expect(gone, [viewerId]);
    });

    test('被取代之後，舊連線才送到的訊息不算數', () async {
      final port = await server.start(boardName: '教室白板');
      final incoming = <ViewerMessage>[];
      server.messages.listen(incoming.add);

      final old = await connect(port);
      old.socket.add(const JoinMessage(session: 's1').encode());
      await settle();
      final viewerId = incoming.single.viewerId;
      final fresh = await connect(port);
      fresh.socket.add(const ResumeMessage(session: 's1').encode());
      await settle();
      server.adopt(viewerId: viewerId, from: incoming.last.viewerId);
      incoming.clear();

      old.socket.add(const RecordStopMessage().encode());
      await settle();

      expect(incoming, isEmpty);
    });
  });
}
