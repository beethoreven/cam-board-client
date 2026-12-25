import 'dart:async';
import 'dart:io';
import 'dart:typed_data';

import 'package:cam_board_client/board_controller.dart';
import 'package:cam_board_client/services/signal_server.dart';
import 'package:cam_board_core/cam_board_core.dart';
import 'package:flutter_test/flutter_test.dart' hide pumpEventQueue;

import 'fakes.dart';

/// 「不給看了」「請出去」「撤銷註冊」按了就要停，不管鄉民端配不配合、前面排著什麼。
void main() {
  group('鄉民端連著卻不收資料時（真的連線）', () {
    late WebSocketSignalServer server;
    late FakeCamera camera;
    late List<FakeLink> links;
    late BoardController controller;
    late List<String> ids;
    late int port;

    setUp(() async {
      server = WebSocketSignalServer(preferredPort: 0);
      camera = FakeCamera()
        ..frame = RawFrame(
          width: 1920,
          height: 1080,
          rotation: 90,
          i420: Uint8List(RawFrame.byteLength(1920, 1080)),
        );
      links = [];
      ids = [];
      controller = BoardController(
        advertiser: FakeAdvertiser(),
        server: server,
        nameStore: FakeNameStore(),
        findAddress: () async => '127.0.0.1',
        camera: camera,
        createLink: () async {
          final link = FakeLink();
          links.add(link);
          return link;
        },
        screenAwake: FakeScreenAwake(),
        background: FakeBackgroundKeeper(),
        newPairingCode: () => '12345678',
      );
      server.messages.listen((m) {
        if (!ids.contains(m.viewerId)) ids.add(m.viewerId);
      });
      await controller.register('教室白板');
      port = int.parse(controller.address!.split(':').last);
    });

    tearDown(() => controller.dispose());

    Future<void> wait(int ms) =>
        Future<void>.delayed(Duration(milliseconds: ms));

    Future<(WebSocket, StreamSubscription<dynamic>)> open() async {
      final socket = await WebSocket.connect(
        'wss://127.0.0.1:$port',
        customClient: HttpClient()..badCertificateCallback = (_, _, _) => true,
      );
      return (socket, socket.listen((_) {}));
    }

    /// 加入、開始抄錄、之後不再收任何東西，看板端拍了好幾張。
    Future<void> stalledRecorder() async {
      final (socket, reading) = await open();
      socket.add(JoinMessage(name: '阿明', session: 'a' * 32).encode());
      await wait(200);
      socket
        ..add(const AnswerMessage(sdp: 'v=0').encode())
        ..add(const RecordStartMessage().encode());
      await wait(100);
      reading.pause();
      for (var i = 0; i < 5; i++) {
        await controller.takeShot();
      }
      expect(controller.state, BoardState.showing);
      expect(camera.isOpen, isTrue);
    }

    Future<void> soon(Future<void> job) =>
        job.timeout(const Duration(seconds: 2));

    test('「不給看了」很快就做完，視訊和鏡頭都關了', () async {
      await stalledRecorder();

      await soon(controller.stopShowing());

      expect(links.single.closed, isTrue);
      expect(camera.isOpen, isFalse);
      expect(controller.state, BoardState.waiting);
    });

    test('「請出去」很快就做完，視訊和鏡頭都關了', () async {
      await stalledRecorder();

      await soon(controller.removeViewer(ids.single));

      expect(links.single.closed, isTrue);
      expect(camera.isOpen, isFalse);
      expect(controller.state, BoardState.waiting);
    });

    test('「撤銷註冊」很快就做完，視訊和鏡頭都關了，按鈕不會一直不能按', () async {
      await stalledRecorder();

      await soon(controller.unregister());

      expect(links.single.closed, isTrue);
      expect(camera.isOpen, isFalse);
      expect(controller.state, BoardState.unregistered);
      expect(controller.busy, isFalse);
    });

    test('不收資料的是一條沒帶配對碼的連線：正在看的那位照樣停得掉', () async {
      controller.setPairing(true);
      final (watching, _) = await open();
      watching.add(
        JoinMessage(name: '小華', session: 'b' * 32, code: '12345678').encode(),
      );
      await wait(200);
      final (stranger, reading) = await open();
      stranger.add(const RecordStopMessage().encode());
      await wait(200);
      reading.pause();
      server.sendBytes(ids.last, Uint8List(16 * 1024 * 1024));
      stranger.add(const JoinMessage().encode());
      await wait(200);

      await soon(controller.stopShowing());

      expect(links.single.closed, isTrue);
      expect(camera.isOpen, isFalse);
    });
  });

  group('先切斷再通知', () {
    late Harness h;

    setUp(() async {
      h = Harness();
      await h.controller.register('教室白板');
      await h.join('mac-1', name: '阿明', session: 's1');
      await h.join('mac-2', name: '小華', session: 's2');
    });

    test('「不給看了」：告訴鄉民端的時候，所有視訊連線和鏡頭都已經關了', () async {
      final seen = <(bool, bool)>[];
      h.server.onDismiss = (_) =>
          seen.add((h.links.every((link) => link.closed), h.camera.isOpen));

      await h.controller.stopShowing();

      expect(seen, [(true, false), (true, false)]);
    });

    test('「請出去」：告訴他的時候，他的視訊連線已經關了', () async {
      final seen = <bool>[];
      h.server.onDismiss = (_) => seen.add(h.links[0].closed);

      await h.controller.removeViewer('mac-1');

      expect(seen, [true]);
      expect(h.links[1].closed, isFalse);
    });

    test('結束鄉民端的那一步一直沒做完，也不擋後面的事', () async {
      h.server.dismissGate = Completer();

      await h.controller.removeViewer('mac-1');
      await h.controller.stopShowing();
      await h.controller.unregister();

      expect(h.links.every((link) => link.closed), isTrue);
      expect(h.camera.isOpen, isFalse);
      expect(h.controller.state, BoardState.unregistered);
    });

    test('其中一條視訊連線關不掉：其他的和鏡頭照樣關', () async {
      h.links[0].closeGate = Completer();

      await h.controller.stopShowing().timeout(const Duration(seconds: 2));

      expect(h.links[1].closed, isTrue);
      expect(h.camera.isOpen, isFalse);
    });
  });

  group('前面還有事在排隊時', () {
    late Harness h;
    late Completer<void> blocker;

    setUp(() async {
      h = Harness();
      await h.controller.register('教室白板');
      await h.join('mac-1', name: '阿明', session: 's1');
      await h.join('mac-2', name: '小華', session: 's2');
      // 讓隊伍卡住：重建視訊時，舊的那條一直關不掉。
      blocker = h.links[0].closeGate = Completer();
      h.server.receive('mac-1', const VideoRestartMessage());
      await pumpEventQueue();
    });

    test('按下「不給看了」的當下畫面就不再送出，還沒收尾之前不說是等候中', () async {
      final done = h.controller.stopShowing();

      expect(h.camera.sending, isFalse);
      expect(h.controller.state, BoardState.showing);

      blocker.complete();
      await done;
      expect(h.camera.isOpen, isFalse);
      expect(h.controller.state, BoardState.waiting);
    });

    test('按下「撤銷註冊」的當下也一樣', () async {
      final done = h.controller.unregister();

      expect(h.camera.sending, isFalse);

      blocker.complete();
      await done;
      expect(h.camera.isOpen, isFalse);
    });

    test('按下「請出去」的當下只停那一位的，其他人照常', () async {
      final done = h.controller.removeViewer('mac-2');

      expect(h.links[1].sending, isFalse);
      expect(h.camera.sending, isTrue);

      blocker.complete();
      await done;
      expect(h.controller.viewers, [(id: 'mac-1', name: '阿明')]);
    });

    test('排在「不給看了」前面的加入和重建都不做了，加入的人會被告知', () async {
      h.server.receive('mac-2', const VideoRestartMessage());
      h.server.receive('mac-3', const JoinMessage(name: '小美'));
      final before = h.links.length;
      final done = h.controller.stopShowing();
      blocker.complete();
      await done;

      expect(h.links, hasLength(before), reason: '沒有再建新的視訊連線');
      expect(h.server.dismissed['mac-3'], ByeReason.boardStopped);
      expect(h.camera.isOpen, isFalse);
    });

    test('停止之後再加入：鏡頭重開，畫面照常送出', () async {
      final done = h.controller.stopShowing();
      blocker.complete();
      await done;

      await h.join('mac-4', name: '阿明');

      expect(h.controller.viewerCount, 1);
      expect(h.camera.sending, isTrue);
    });
  });

  test('鏡頭關不掉：不說是等候中，再按一次「不給看了」還會再關', () async {
    final h = Harness();
    await h.controller.register('教室白板');
    await h.join('mac-1');
    h.camera.failOnClose = true;

    await h.controller.stopShowing();
    expect(h.controller.state, BoardState.showing);
    expect(h.server.dismissed['mac-1'], ByeReason.boardStopped);

    h.camera.failOnClose = false;
    await h.controller.stopShowing();
    expect(h.camera.isOpen, isFalse);
    expect(h.controller.state, BoardState.waiting);
  });
}
