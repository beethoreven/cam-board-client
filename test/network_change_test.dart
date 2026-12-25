import 'package:cam_board_core/cam_board_core.dart';
import 'package:fake_async/fake_async.dart';
import 'package:flutter_test/flutter_test.dart' hide pumpEventQueue;

import 'fakes.dart';

/// 註冊同意的是「那個網路上的人」可以看，以及 App 不在畫面上時怎麼讓使用者知道。
void main() {
  late Harness h;
  late Duration now;

  setUp(() async {
    now = Duration.zero;
    h = Harness()..elapsed = () => now;
    await h.controller.register('教室白板');
  });

  Future<void> after(int seconds, {String? lanAddress}) async {
    now += Duration(seconds: seconds);
    h.lanAddress = lanAddress;
    await h.controller.refreshAddress();
    await pumpEventQueue();
  }

  group('手機換到別的網路', () {
    test('App 在畫面上：問使用者，回答之前不收新的人，也不開鏡頭', () async {
      await after(5, lanAddress: '172.20.5.9');
      expect(h.controller.askingNetwork, isTrue);
      expect(h.controller.state, BoardState.waiting);

      await h.join('stranger', name: '路人');
      expect(h.server.dismissed['stranger'], ByeReason.boardStopped);
      expect(h.camera.openCount, 0);
    });

    test('使用者說繼續：之後照常收人', () async {
      await after(5, lanAddress: '172.20.5.9');
      await h.controller.continueHere();
      expect(h.controller.askingNetwork, isFalse);

      await h.join('mac-1', name: '阿明');
      expect(h.controller.viewerCount, 1);
    });

    test('還沒到定時檢查的時候就有人加入：一樣先看是不是換了網路', () async {
      h.lanAddress = '172.20.5.9';
      await h.join('stranger', name: '路人');

      expect(h.server.dismissed['stranger'], ByeReason.boardStopped);
      expect(h.controller.askingNetwork, isTrue);
    });

    test('App 不在畫面上：馬上就不收新的人，過一段時間自動撤銷註冊並用通知說', () async {
      h.controller.foreground = false;
      await after(5, lanAddress: '172.20.5.9');
      await h.join('stranger', name: '路人');
      expect(h.camera.openCount, 0);
      expect(h.controller.state, BoardState.waiting);

      await after(networkAwayLimit.inSeconds, lanAddress: '172.20.5.9');
      expect(h.controller.state, BoardState.unregistered);
      expect(h.server.running, isFalse);
      expect(h.controller.error, '手機離開了註冊時的網路，已經自動撤銷註冊');
      expect(h.alerts.log.last, 'unregistered ${h.controller.error}');
    });

    test('期限內回到 App：不撤銷，改成在畫面上問', () async {
      h.controller.foreground = false;
      await after(5, lanAddress: '172.20.5.9');
      h.controller.foreground = true;
      await after(networkAwayLimit.inSeconds, lanAddress: '172.20.5.9');

      expect(h.controller.state, BoardState.waiting);
      expect(h.controller.askingNetwork, isTrue);
    });
  });

  group('完全沒有區域網路', () {
    test('App 不在畫面上：斷一下又接回來沒關係，太久就自動撤銷註冊', () async {
      h.controller.foreground = false;
      await after(5);
      await after(30, lanAddress: '192.168.43.1');
      expect(h.controller.state, BoardState.waiting);
      await h.join('mac-1', name: '阿明');
      expect(h.controller.viewerCount, 1);

      await after(5);
      await after(networkAwayLimit.inSeconds);
      expect(h.controller.state, BoardState.unregistered);
      expect(h.links.single.closed, isTrue);
    });

    test('App 在畫面上：不撤銷；太久之後就算連上看起來一樣的網路也要問', () async {
      await after(5);
      expect(h.controller.askingNetwork, isFalse, reason: '沒有網路可以問');
      await after(networkAwayLimit.inSeconds);
      expect(h.controller.state, BoardState.waiting);

      await after(5, lanAddress: '192.168.43.1');
      expect(h.controller.askingNetwork, isTrue);
    });

    test('註冊時還沒連網路：在畫面上連上的第一個就是使用者要用的，不用問', () async {
      h = Harness()
        ..elapsed = (() => now)
        ..lanAddress = null;
      await h.controller.register('教室白板');
      await after(5, lanAddress: '192.168.43.1');

      expect(h.controller.askingNetwork, isFalse);
      await h.join('mac-1');
      expect(h.controller.viewerCount, 1);
    });
  });

  test('原本的網路還在、只是多連了一個：先不收新的，正在看的不受影響，也不會自動撤銷', () async {
    await h.join('mac-1', name: '阿明', session: 's1');
    h.controller.foreground = false;
    h.otherAddresses = ['172.20.5.9'];
    await after(5, lanAddress: '192.168.43.1');
    await after(networkAwayLimit.inSeconds, lanAddress: '192.168.43.1');
    await h.join('stranger', name: '路人');

    expect(h.controller.viewers, [(id: 'mac-1', name: '阿明')]);
    expect(h.links.single.closed, isFalse);
    // 原本在看的人換連線照樣接得回來。
    h.server.receive('mac-1b', const ResumeMessage(session: 's1'));
    await pumpEventQueue();
    expect(h.server.adopted, hasLength(1));
  });

  group('App 不在畫面上時有人來看', () {
    test('用通知說是誰，畫面上時不用', () async {
      await h.join('mac-1', name: '阿明');
      expect(h.alerts.viewerShown, isFalse);

      h.controller.foreground = false;
      await h.join('mac-2', name: '小華');
      expect(h.alerts.log.last, 'joined 小華');
    });

    test('在通知上按「不給看了」：跟在畫面上按一樣', () async {
      h.controller.foreground = false;
      await h.join('mac-1', name: '阿明');

      h.alerts.pressStopShowing();
      await pumpEventQueue();

      expect(h.server.dismissed['mac-1'], ByeReason.boardStopped);
      expect(h.camera.isOpen, isFalse);
      expect(h.alerts.viewerShown, isFalse);
    });

    test('最後一位離開、或使用者回到 App，通知就收掉', () async {
      h.controller.foreground = false;
      await h.join('mac-1', name: '阿明');
      h.server.receive('mac-1', const ByeMessage(ByeReason.viewerLeft));
      await pumpEventQueue();
      expect(h.alerts.viewerShown, isFalse);

      await h.join('mac-2', name: '小華');
      expect(h.alerts.viewerShown, isTrue);
      h.controller.foreground = true;
      expect(h.alerts.viewerShown, isFalse);
    });
  });

  group('很久沒有人看', () {
    void inFakeTime(void Function(FakeAsync async) body) => fakeAsync((async) {
      h = Harness()
        ..elapsed = (() => async.elapsed)
        ..idleLimit = idleLimit;
      h.controller.register('教室白板');
      async.flushMicrotasks();
      body(async);
    });

    test('註冊之後 2 小時沒有人看：自動撤銷註冊並說明原因', () {
      inFakeTime((async) {
        async.elapse(idleLimit - const Duration(minutes: 1));
        expect(h.controller.state, BoardState.waiting);
        async.elapse(const Duration(minutes: 1));
        expect(h.controller.state, BoardState.unregistered);
        expect(h.controller.error, '超過 2 小時沒有人看，已經自動撤銷註冊');
        expect(h.alerts.log, isNot(contains(startsWith('unregistered'))));
      });
    });

    test('有人在看時不算；他離開之後重新算 2 小時', () {
      inFakeTime((async) {
        async.elapse(const Duration(hours: 1));
        h.server.receive('mac-1', const JoinMessage());
        async.flushMicrotasks();
        h.server.receive('mac-1', const AnswerMessage(sdp: 'v=0'));
        async.elapse(const Duration(hours: 5));
        expect(h.controller.viewerCount, 1);

        h.controller.foreground = false;
        h.server.receive('mac-1', const ByeMessage(ByeReason.viewerLeft));
        async.elapse(idleLimit - const Duration(minutes: 1));
        expect(h.controller.state, BoardState.waiting);
        async.elapse(const Duration(minutes: 1));
        expect(h.controller.state, BoardState.unregistered);
        expect(h.alerts.log.last, startsWith('unregistered'));
      });
    });
  });
}
