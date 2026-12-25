import 'package:cam_board_core/cam_board_core.dart';
import 'package:flutter_test/flutter_test.dart' hide pumpEventQueue;

import 'fakes.dart';

/// 一位鄉民端最多能讓看板端做多少事，以及「請出去」之後配對碼換新。
void main() {
  late Harness h;

  setUp(() async {
    h = Harness();
    await h.controller.register('教室白板');
  });

  Future<void> settle() async {
    for (var i = 0; i < 50; i++) {
      await pumpEventQueue();
    }
  }

  test('一直要求重建視訊：一段時間內只做幾次，過了又可以', () async {
    var now = Duration.zero;
    h = Harness()..elapsed = () => now;
    await h.controller.register('教室白板');
    await h.join('mac-1', session: 's1');
    for (var i = 0; i < 20; i++) {
      h.server.receive('mac-1', const VideoRestartMessage());
    }
    await settle();
    expect(h.links, hasLength(1 + maxVideoRestarts));
    expect(h.controller.viewerCount, 1);

    now = videoRestartWindow;
    h.server.receive('mac-1', const VideoRestartMessage());
    await settle();
    expect(h.links, hasLength(2 + maxVideoRestarts));
  });

  test('排隊的訊息太多：結束那一位，其他人不受影響', () async {
    await h.join('mac-1', name: '阿明');
    await h.join('mac-2', name: '小華');
    for (var i = 0; i <= maxQueuedMessages; i++) {
      h.server.receive('mac-1', const RecordStartMessage());
    }
    await settle();

    expect(h.server.dismissed, {'mac-1': ByeReason.boardStopped});
    expect(h.links[0].closed, isTrue);
    expect(h.controller.viewers, [(id: 'mac-2', name: '小華')]);
  });

  test('排隊的訊息處理完就不再算，一直有在送的正常鄉民端不會被結束', () async {
    await h.join('mac-1');
    for (var round = 0; round < 5; round++) {
      for (var i = 0; i < maxQueuedMessages; i++) {
        h.server.receive('mac-1', const RecordStartMessage());
      }
      await settle();
    }
    expect(h.server.dismissed, isEmpty);
  });

  test('看的人已經滿了：不開鏡頭，告訴他結束了', () async {
    h.server.full = true;
    await h.join('mac-1');

    expect(h.server.dismissed['mac-1'], ByeReason.boardStopped);
    expect(h.camera.openCount, 0);
  });

  group('「請出去」之後的配對碼', () {
    Future<void> joinWith(String id, String address, String code) async {
      h.server.addresses[id] = address;
      h.server.receive(id, JoinMessage(name: id, code: code, session: id));
      await pumpEventQueue();
    }

    test('換一組新的：換個位址再用原本的碼進不來，用新的可以', () async {
      h.controller.setPairing(true);
      final old = h.controller.pairingCode!;
      await joinWith('mac-1', '192.168.43.20', old);

      await h.controller.removeViewer('mac-1');

      final fresh = h.controller.pairingCode!;
      expect(fresh, isNot(old));
      await joinWith('mac-again', '192.168.43.21', old);
      expect(h.server.dismissed['mac-again'], ByeReason.pairingWrong);
      await joinWith('mac-3', '192.168.43.22', fresh);
      expect(h.controller.viewerCount, 1);
    });

    test('正在看的其他人不受影響，換連線也接得回來', () async {
      h.controller.setPairing(true);
      final old = h.controller.pairingCode!;
      await joinWith('mac-1', '192.168.43.20', old);
      await joinWith('mac-2', '192.168.43.21', old);

      await h.controller.removeViewer('mac-1');
      h.server.receive('mac-2b', const ResumeMessage(session: 'mac-2'));
      await pumpEventQueue();

      expect(h.controller.viewerCount, 1);
      expect(h.server.adopted, [(viewerId: 'mac-2', from: 'mac-2b')]);
    });

    test('沒有要求配對碼時不會變成要求', () async {
      await h.join('mac-1');
      await h.controller.removeViewer('mac-1');
      expect(h.controller.pairingOn, isFalse);
    });
  });
}
