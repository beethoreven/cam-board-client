import 'dart:async';
import 'dart:typed_data';

import 'package:cam_board_core/cam_board_core.dart';
import 'package:fake_async/fake_async.dart';
import 'package:flutter_test/flutter_test.dart' hide pumpEventQueue;

import 'fakes.dart';

void main() {
  late Harness h;

  setUp(() => h = Harness());

  group('註冊與撤銷', () {
    test('註冊成功：開始廣播、顯示位址、記住名字、螢幕恆亮', () async {
      await h.controller.register(' 教室白板 ');

      expect(h.controller.state, BoardState.waiting);
      expect(h.controller.boardName, '教室白板');
      expect(h.controller.address, '192.168.43.1:47800');
      expect(h.controller.error, isNull);
      expect(h.advertiser.advertisedName, '教室白板');
      expect(h.advertiser.advertisedPort, 47800);
      expect(h.server.running, isTrue);
      expect(h.store.saved, '教室白板');
      expect(h.awake.enabled, isTrue);
      expect(h.camera.isOpen, isFalse, reason: '沒人在看時不該開著鏡頭');
    });

    test('名字不合規定：不註冊，也不碰網路', () async {
      await h.controller.register('   ');

      expect(h.controller.state, BoardState.unregistered);
      expect(h.controller.error, isNotNull);
      expect(h.advertiser.isAdvertising, isFalse);
      expect(h.server.running, isFalse);
      expect(h.store.saved, isNull);
    });

    test('相機權限被拒絕：不註冊，並說明原因', () async {
      h.camera.permissionDenied = true;
      await h.controller.register('教室白板');

      expect(h.controller.state, BoardState.unregistered);
      expect(h.controller.error, contains('相機權限'));
      expect(h.advertiser.isAdvertising, isFalse);
      expect(h.server.running, isFalse);
    });

    test('廣播失敗：退回未註冊，伺服器也要關掉', () async {
      h.advertiser.failOnStart = true;
      await h.controller.register('教室白板');

      expect(h.controller.state, BoardState.unregistered);
      expect(h.controller.error, isNotNull);
      expect(h.server.running, isFalse);
      expect(h.awake.enabled, isFalse);
      expect(h.controller.busy, isFalse);
    });

    test('伺服器開不起來：退回未註冊，不會開始廣播', () async {
      h.server.failOnStart = true;
      await h.controller.register('教室白板');

      expect(h.controller.state, BoardState.unregistered);
      expect(h.controller.error, isNotNull);
      expect(h.advertiser.isAdvertising, isFalse);
    });

    test('失敗之後可以再註冊一次', () async {
      h.advertiser.failOnStart = true;
      await h.controller.register('教室白板');

      h.advertiser.failOnStart = false;
      await h.controller.register('教室白板');
      expect(h.controller.state, BoardState.waiting);
      expect(h.controller.error, isNull);
    });

    test('找不到區域網路位址：仍然註冊，位址是空的', () async {
      h.lanAddress = null;
      await h.controller.register('教室白板');

      expect(h.controller.state, BoardState.waiting);
      expect(h.controller.address, isNull);
    });

    test('註冊期間開著背景執行，撤銷註冊就關掉', () async {
      await h.controller.register('教室白板');
      expect(h.background.running, isTrue);

      await h.controller.unregister();
      expect(h.background.running, isFalse);
    });

    test('背景執行開不起來不算註冊失敗', () async {
      h.background.failOnStart = true;
      await h.controller.register('教室白板');

      expect(h.controller.state, BoardState.waiting);
      expect(h.controller.error, isNull);
    });

    test('註冊失敗時背景執行不會留著', () async {
      h.advertiser.failOnStart = true;
      await h.controller.register('教室白板');

      expect(h.background.running, isFalse);
    });

    test('撤銷註冊：停止廣播、關掉伺服器、關掉螢幕恆亮', () async {
      await h.controller.register('教室白板');
      await h.controller.unregister();

      expect(h.controller.state, BoardState.unregistered);
      expect(h.controller.boardName, isNull);
      expect(h.controller.address, isNull);
      expect(h.advertiser.isAdvertising, isFalse);
      expect(h.server.running, isFalse);
      expect(h.awake.enabled, isFalse);
    });

    test('已經註冊時再按註冊不會有作用', () async {
      await h.controller.register('第一個');
      await h.controller.register('第二個');
      expect(h.controller.boardName, '第一個');
    });

    test('讀得到上次存的名字', () async {
      h.store = FakeNameStore('上次的名字');
      expect(await h.controller.loadSavedName(), '上次的名字');
    });
  });

  group('鄉民端加入與離開', () {
    setUp(() => h.controller.register('教室白板'));

    test('第一個鄉民端加入：開鏡頭、送出連線資訊、變成顯示中', () async {
      await h.join('mac-1');

      expect(h.controller.state, BoardState.showing);
      expect(h.controller.viewerCount, 1);
      expect(h.camera.isOpen, isTrue);
      final offer = h.server.sent['mac-1']!.single as OfferMessage;
      expect(offer.sdp, 'offer-sdp');
    });

    test('沒註冊時有人要加入：不理會', () async {
      await h.controller.unregister();
      await h.join('mac-1');

      expect(h.controller.viewerCount, 0);
      expect(h.camera.isOpen, isFalse);
    });

    test('版本不同的鄉民端被拒絕，並告知原因', () async {
      await h.join('mac-old', protocol: 999);

      expect(h.server.dismissed['mac-old'], ByeReason.versionMismatch);
      expect(h.controller.state, BoardState.waiting);
    });

    test('鄉民端的回覆和網路路徑會交給它自己的連線', () async {
      await h.join('mac-1');
      await h.join('mac-2');
      const candidate = CandidateMessage(candidate: 'c1', sdpMid: '0');

      h.server.receive('mac-2', const AnswerMessage(sdp: 'answer-2'));
      h.server.receive('mac-2', candidate);
      await pumpEventQueue();

      expect(h.links[0].answer, isNull);
      expect(h.links[1].answer, 'answer-2');
      expect(h.links[1].candidates, [candidate]);
    });

    test('看板端找到的網路路徑會送給對應的鄉民端', () async {
      await h.join('mac-1');
      const candidate = CandidateMessage(candidate: 'mine');

      h.links.single.emitCandidate(candidate);

      expect(h.server.sent['mac-1']!.last, candidate);
    });

    test('網路路徑全部找完時，告訴對應的鄉民端送完了', () async {
      await h.join('mac-1');
      await h.join('mac-2');

      h.links[1].emitCandidatesDone();

      expect(h.server.sent['mac-2']!.last, isA<CandidatesDoneMessage>());
      expect(
        h.server.sent['mac-1'],
        isNot(contains(isA<CandidatesDoneMessage>())),
      );
    });

    test('多個鄉民端可以同時看，共用同一個鏡頭', () async {
      await h.join('mac-1');
      await h.join('mac-2');

      expect(h.controller.viewerCount, 2);
      expect(h.links, hasLength(2));
    });

    test('同一個鄉民端重複送加入：只算一次', () async {
      await h.join('mac-1');
      await h.join('mac-1');

      expect(h.controller.viewerCount, 1);
      expect(h.links, hasLength(1));
    });

    test('一個人按「不看了」：其他人繼續看，鏡頭不關', () async {
      await h.join('mac-1');
      await h.join('mac-2');

      h.server.receive('mac-1', const ByeMessage(ByeReason.viewerLeft));
      await pumpEventQueue();

      expect(h.controller.viewerCount, 1);
      expect(h.links[0].closed, isTrue);
      expect(h.links[1].closed, isFalse);
      expect(h.camera.isOpen, isTrue);
    });

    test('最後一個人離開：關鏡頭，回到等候中', () async {
      await h.join('mac-1');
      h.server.receive('mac-1', const ByeMessage(ByeReason.viewerLeft));
      await pumpEventQueue();

      expect(h.controller.state, BoardState.waiting);
      expect(h.camera.isOpen, isFalse);
      expect(h.advertiser.isAdvertising, isTrue, reason: '看板仍然在清單上');
    });

    test('鄉民端的連線斷了：當成離開', () async {
      await h.join('mac-1');
      h.server.drop('mac-1');
      await pumpEventQueue();

      expect(h.controller.state, BoardState.waiting);
      expect(h.links.single.closed, isTrue);
    });

    test('視訊連線中斷：當成離開', () async {
      await h.join('mac-1');
      h.links.single.lose();
      await pumpEventQueue();

      expect(h.controller.state, BoardState.waiting);
      expect(h.camera.isOpen, isFalse);
    });

    test('鏡頭被系統收走又開不回來：只結束這個鄉民端，看板仍在等候', () async {
      h.camera.isOpen = false;
      h.camera.failOnOpen = true;
      await h.join('mac-1');

      // 照實說是鏡頭開不了，不是「不給看了」。
      expect(h.server.dismissed['mac-1'], ByeReason.cameraUnavailable);
      expect(h.controller.state, BoardState.waiting);
    });

    test('視訊連線建不起來：只結束這個鄉民端', () async {
      h.failOnCreateLink = true;
      await h.join('mac-1');

      expect(h.server.dismissed['mac-1'], ByeReason.boardStopped);
      expect(h.controller.state, BoardState.waiting);
    });
  });

  group('「不給看了」與撤銷', () {
    setUp(() async {
      await h.controller.register('教室白板');
      await h.join('mac-1');
      await h.join('mac-2');
    });

    test('「不給看了」：通知所有鄉民端、關鏡頭，看板仍在清單上', () async {
      await h.controller.stopShowing();

      expect(h.server.dismissed, {
        'mac-1': ByeReason.boardStopped,
        'mac-2': ByeReason.boardStopped,
      });
      expect(h.links.every((link) => link.closed), isTrue);
      expect(h.camera.isOpen, isFalse);
      expect(h.controller.state, BoardState.waiting);
      expect(h.advertiser.isAdvertising, isTrue);
      expect(h.server.running, isTrue);
    });

    test('「不給看了」之後，鄉民端可以再連進來', () async {
      await h.controller.stopShowing();
      await h.join('mac-3');

      expect(h.controller.state, BoardState.showing);
      expect(h.camera.isOpen, isTrue);
    });

    test('有人在看時撤銷註冊：通知所有鄉民端並從清單消失', () async {
      await h.controller.unregister();

      expect(h.server.dismissed, {
        'mac-1': ByeReason.boardUnregistered,
        'mac-2': ByeReason.boardUnregistered,
      });
      expect(h.camera.isOpen, isFalse);
      expect(h.controller.state, BoardState.unregistered);
      expect(h.advertiser.isAdvertising, isFalse);
    });
  });

  group('鏡頭控制', () {
    setUp(() async {
      await h.controller.register('教室白板');
      await h.join('mac-1');
      // 鏡頭剛開時會套用一次設定，清掉它，下面每個測試只看自己造成的。
      h.camera.applied.clear();
    });

    test('雙指縮放會設定鏡頭倍率', () async {
      h.controller.pinchStarted();
      await h.controller.pinchUpdated(2);

      expect(h.controller.zoom, 2);
      expect(h.camera.zooms, [2]);
    });

    test('第二次手勢從上一次的倍率接續', () async {
      h.controller.pinchStarted();
      await h.controller.pinchUpdated(2);
      h.controller.pinchStarted();
      await h.controller.pinchUpdated(1.5);

      expect(h.controller.zoom, 3);
    });

    test('倍率不會超出範圍', () async {
      h.controller.pinchStarted();
      await h.controller.pinchUpdated(100);
      expect(h.controller.zoom, maxZoom);

      h.controller.pinchStarted();
      await h.controller.pinchUpdated(0.001);
      expect(h.controller.zoom, minZoom);
    });

    test('倍率沒變時不重複設定鏡頭', () async {
      h.controller.pinchStarted();
      await h.controller.pinchUpdated(1);
      expect(h.camera.zooms, isEmpty);
    });

    test('只改倍率時對焦維持自動，不會觸發新的對焦', () async {
      h.controller.pinchStarted();
      await h.controller.pinchUpdated(2);

      expect(h.camera.applied.single.zoom, 2);
      expect(h.camera.applied.single.focus, isA<ContinuousFocus>());
    });

    test('點擊對焦會把位置交給鏡頭，超出畫面的位置拉回邊緣', () async {
      await h.controller.focusAt(0.25, 0.75);
      await h.controller.focusAt(1.4, -0.2);

      expect(h.camera.focusSteps, [
        const PointFocus(0.25, 0.75),
        const PointFocus(1.0, 0.0),
      ]);
    });

    test('放大中點擊對焦，倍率跟著對焦一起送給鏡頭，縮放不會掉回去', () async {
      h.controller.pinchStarted();
      await h.controller.pinchUpdated(3);
      await h.controller.focusAt(0.5, 0.5);

      // 對焦和接著補上的固定距離，都帶著同一個倍率。
      final steps = h.camera.applied;
      expect(steps[steps.length - 2], (
        zoom: 3.0,
        focus: const PointFocus(0.5, 0.5),
      ));
      expect(steps.last, (zoom: 3.0, focus: const DistanceFocus(2.5)));
      expect(h.controller.zoom, 3);
    });

    test('點擊對焦後再改倍率，對焦留在剛才鎖住的距離', () async {
      h.camera.reportedDistance = 4.2;
      await h.controller.focusAt(0.5, 0.5);
      h.controller.pinchStarted();
      await h.controller.pinchUpdated(2);

      expect(h.camera.applied.last, (
        zoom: 2.0,
        focus: const DistanceFocus(4.2),
      ));
    });

    test('切換鏡頭後倍率回到 1 倍', () async {
      h.controller.pinchStarted();
      await h.controller.pinchUpdated(3);
      await h.controller.switchCamera();

      expect(h.camera.switchCount, 1);
      expect(h.controller.zoom, minZoom);
    });

    test('鏡頭不支援這些控制時不會出錯，觀看照常進行', () async {
      h.camera.controlsUnsupported = true;

      h.controller.pinchStarted();
      await h.controller.pinchUpdated(2);
      await h.controller.focusAt(0.5, 0.5);
      await h.controller.switchCamera();

      expect(h.controller.state, BoardState.showing);
      expect(h.controller.viewerCount, 1);
      expect(h.camera.isOpen, isTrue);
    });

    test('切換鏡頭後，自動對焦開著就繼續自動對焦', () async {
      await h.controller.switchCamera();

      expect(h.camera.applied.last, (
        zoom: minZoom,
        focus: const ContinuousFocus(),
      ));
    });

    test('所有人離開後倍率回到 1 倍', () async {
      h.controller.pinchStarted();
      await h.controller.pinchUpdated(3);
      await h.controller.stopShowing();

      expect(h.controller.zoom, minZoom);
    });
  });

  group('自動對焦開關', () {
    setUp(() async {
      await h.controller.register('教室白板');
      await h.join('mac-1');
      h.camera.applied.clear();
    });

    test('註冊後開關是開的，鏡頭一開就是自動對焦', () async {
      final fresh = Harness();
      await fresh.controller.register('教室白板');
      await fresh.join('mac-1');

      expect(fresh.controller.autoFocus, isTrue);
      expect(fresh.camera.applied.single, (
        zoom: minZoom,
        focus: const ContinuousFocus(),
      ));
    });

    test('開著時點擊對焦：5 秒內不自動對焦，時間到才恢復', () {
      fakeAsync((async) {
        h.controller.focusAt(0.3, 0.3);
        async.flushMicrotasks();
        expect(h.camera.focusSteps, [const PointFocus(0.3, 0.3)]);

        async.elapse(tapFocusHold - const Duration(milliseconds: 1));
        expect(h.camera.focusSteps, hasLength(1));

        async.elapse(const Duration(milliseconds: 1));
        expect(h.camera.focusSteps.last, isA<ContinuousFocus>());
      });
    });

    test('5 秒內再點一次，重新計時', () {
      fakeAsync((async) {
        h.controller.focusAt(0.3, 0.3);
        async.elapse(const Duration(seconds: 4));
        h.controller.focusAt(0.6, 0.6);
        async.elapse(const Duration(seconds: 4));

        expect(h.camera.focusSteps, [
          const PointFocus(0.3, 0.3),
          const PointFocus(0.6, 0.6),
        ]);

        async.elapse(const Duration(seconds: 1));
        expect(h.camera.focusSteps.last, isA<ContinuousFocus>());
      });
    });

    test('連點兩次時，比較晚回報的第一次不會蓋掉第二次鎖住的距離', () async {
      await h.controller.setAutoFocus(false);
      final slow = Completer<void>();
      h.camera
        ..reportedDistance = 1.0
        ..nextFocusGate = slow;
      final first = h.controller.focusAt(0.2, 0.2);
      h.camera.reportedDistance = 7.0;
      await h.controller.focusAt(0.8, 0.8);
      slow.complete();
      await first;

      h.controller.pinchStarted();
      await h.controller.pinchUpdated(2);

      expect(h.camera.focusSteps.last, const DistanceFocus(7.0));
    });

    test('關掉開關：停在目前的位置', () async {
      await h.controller.setAutoFocus(false);

      expect(h.controller.autoFocus, isFalse);
      expect(h.camera.focusSteps.single, isA<HoldFocus>());
    });

    test('關掉開關：鏡頭回報距離後，直接固定在那個距離', () async {
      h.camera.reportedDistance = 4.2;
      await h.controller.setAutoFocus(false);

      expect(h.camera.focuses, [isA<HoldFocus>(), const DistanceFocus(4.2)]);
    });

    test('關著時點擊對焦：對好之後固定在新的距離', () async {
      await h.controller.setAutoFocus(false);
      h.camera.reportedDistance = 9.0;
      await h.controller.focusAt(0.3, 0.3);

      expect(h.camera.focuses.last, const DistanceFocus(9.0));
    });

    test('鏡頭沒回報距離時，不另外固定', () async {
      h.camera.reportedDistance = null;
      await h.controller.setAutoFocus(false);

      expect(h.camera.focuses, [isA<HoldFocus>()]);
    });

    test('這支手機不能直接設定距離時，固定失敗也不會一直重試', () async {
      h.camera.distanceUnsupported = true;
      await h.controller.setAutoFocus(false);

      expect(h.camera.focuses, [isA<HoldFocus>(), const DistanceFocus(2.5)]);
    });

    test('關著時點擊對焦：過多久都不會恢復自動對焦', () {
      fakeAsync((async) {
        h.controller.setAutoFocus(false);
        h.controller.focusAt(0.3, 0.3);
        async.elapse(tapFocusHold * 3);

        expect(h.camera.focusSteps, [
          isA<HoldFocus>(),
          const PointFocus(0.3, 0.3),
        ]);
      });
    });

    test('點擊對焦的 5 秒內關掉開關，時間到也不會恢復自動對焦', () {
      fakeAsync((async) {
        h.controller.focusAt(0.3, 0.3);
        async.elapse(const Duration(seconds: 1));
        h.controller.setAutoFocus(false);
        async.elapse(tapFocusHold * 2);

        expect(h.camera.focusSteps.last, isA<HoldFocus>());
      });
    });

    test('再打開開關：恢復自動對焦', () async {
      await h.controller.setAutoFocus(false);
      await h.controller.setAutoFocus(true);

      expect(h.camera.focusSteps.last, isA<ContinuousFocus>());
    });

    test('鄉民端離開再回來，鏡頭重開時套回鎖住的對焦距離', () async {
      h.camera.reportedDistance = 4.2;
      await h.controller.setAutoFocus(false);
      await h.controller.focusAt(0.5, 0.5);
      h.server.drop('mac-1');
      await pumpEventQueue();
      expect(h.camera.isOpen, isFalse);
      h.camera.applied.clear();

      await h.join('mac-2');

      expect(h.controller.autoFocus, isFalse);
      expect(h.camera.applied.single, (
        zoom: minZoom,
        focus: const DistanceFocus(4.2),
      ));
    });

    test('鏡頭被系統收走，回到前景重開時套回鎖住的對焦距離', () async {
      h.camera.reportedDistance = 4.2;
      await h.controller.setAutoFocus(false);
      await h.controller.focusAt(0.5, 0.5);
      h.camera.isOpen = false;
      h.camera.applied.clear();

      await h.controller.ensureCameraAlive();

      expect(h.camera.isOpen, isTrue);

      expect(h.controller.autoFocus, isFalse);
      expect(h.camera.applied.single, (
        zoom: minZoom,
        focus: const DistanceFocus(4.2),
      ));
    });

    test('手機不能直接設定對焦距離時，鏡頭重開後改對畫面中央對焦一次', () async {
      h.camera.reportedDistance = 4.2;
      h.camera.distanceUnsupported = true;
      await h.controller.setAutoFocus(false);
      h.camera.isOpen = false;
      h.camera.applied.clear();

      await h.controller.ensureCameraAlive();

      expect(h.camera.focusSteps, [
        const DistanceFocus(4.2),
        const PointFocus(0.5, 0.5),
      ]);
    });

    test('切換鏡頭後，開關關著就對畫面中央重新對焦，不沿用另一顆的距離', () async {
      await h.controller.setAutoFocus(false);
      await h.controller.switchCamera();

      expect(h.camera.focusSteps.last, const PointFocus(0.5, 0.5));
    });

    test('撤銷註冊後重新註冊，開關回到開著', () async {
      await h.controller.setAutoFocus(false);
      await h.controller.unregister();
      await h.controller.register('教室白板');

      expect(h.controller.autoFocus, isTrue);
    });
  });

  group('拍照', () {
    late List<String> notices;

    setUp(() async {
      await h.controller.register('教室白板');
      notices = [];
      h.controller.notices.listen(notices.add);
    });

    test('沒有人在抄錄時不做任何事', () async {
      await h.join('mac-1', name: '阿明');
      await h.controller.takeShot();

      expect(h.camera.captureCount, 0);
      expect(h.server.sentBytes, isEmpty);
    });

    test('只把照片傳給抄錄中的鄉民端，先送說明再送照片', () async {
      await h.join('mac-1', name: '阿明');
      await h.joinRecording('mac-2', name: '小華');
      await h.controller.takeShot();

      expect(h.camera.captureCount, 1);
      final shot = h.server.sent['mac-2']!.last as ShotMessage;
      // 說明裡帶著畫面的寬、高和要轉幾度，後面的資料是還沒壓縮的畫面。
      expect((shot.width, shot.height, shot.rotation), (4, 2, 90));
      expect(h.server.sentBytes['mac-2']!.single, h.camera.frame!.i420);
      expect(h.server.sentBytes['mac-2']!.single, hasLength(shot.bytes));
      expect(h.server.sentBytes['mac-1'], isNull);
      expect(h.server.sent['mac-1'], isNot(contains(isA<ShotMessage>())));
    });

    test('多個鄉民端在抄錄時拍一次，每個都收到同一張', () async {
      await h.joinRecording('mac-1', name: '阿明');
      await h.joinRecording('mac-2', name: '小華');
      await h.controller.takeShot();

      expect(h.camera.captureCount, 1);
      final first = h.server.sent['mac-1']!.last as ShotMessage;
      final second = h.server.sent['mac-2']!.last as ShotMessage;
      expect(first.id, second.id);
    });

    test('每張照片的編號不同', () async {
      await h.joinRecording('mac-1', name: '阿明');
      await h.controller.takeShot();
      await h.controller.takeShot();

      final ids = h.server.sent['mac-1']!.whereType<ShotMessage>().map(
        (shot) => shot.id,
      );
      expect(ids.toSet(), hasLength(2));
    });

    test('鄉民端抄錄完了之後就不再傳給它', () async {
      await h.joinRecording('mac-1', name: '阿明');
      h.server.receive('mac-1', const RecordStopMessage());
      await pumpEventQueue();
      await h.controller.takeShot();

      expect(h.camera.captureCount, 0);
    });

    test('鄉民端說收到了，才跳出誰抄錄了的提示', () async {
      await h.joinRecording('mac-1', name: '阿明');
      await h.controller.takeShot();
      await pumpEventQueue();
      expect(notices, isEmpty);

      h.server.receive('mac-1', const ShotReceivedMessage(id: 1));
      await pumpEventQueue();

      expect(notices, ['阿明抄錄了這個內容']);
    });

    test('拍照失敗時提示，而且之後還能再拍', () async {
      await h.joinRecording('mac-1', name: '阿明');
      h.camera.frame = null;
      await h.controller.takeShot();
      await pumpEventQueue();

      expect(notices, ['拍照失敗']);
      expect(h.controller.shooting, isFalse);
      expect(h.server.sentBytes, isEmpty);
    });

    test('不給看了之後，沒有人算在抄錄', () async {
      await h.joinRecording('mac-1', name: '阿明');
      await h.controller.stopShowing();
      await h.join('mac-1', name: '阿明');
      await h.controller.takeShot();

      expect(h.camera.captureCount, 0);
    });
  });

  group('加入到一半發生別的事', () {
    test('鏡頭補開到一半鄉民端就斷線：不會留下一個沒人的觀看', () async {
      await h.controller.register('教室白板');
      // 鏡頭被系統收走了，下一個鄉民端加入時要補開，而且要花時間。
      h.camera.isOpen = false;
      h.camera.openGate = Completer<void>();
      h.server.receive('mac-1', const JoinMessage());
      await pumpEventQueue();
      h.server.drop('mac-1');
      await pumpEventQueue();
      h.camera.openGate!.complete();
      await pumpEventQueue();

      expect(h.controller.viewerCount, 0);
      expect(h.controller.state, BoardState.waiting);
      expect(h.links.single.closed, isTrue);
    });

    test('鏡頭還在開的時候第二個人加入：鏡頭只開一次，兩個人都看得到', () async {
      await h.controller.register('教室白板');
      h.camera.openGate = Completer<void>();
      h.server.receive('mac-1', const JoinMessage());
      h.server.receive('mac-2', const JoinMessage());
      await pumpEventQueue();
      h.camera.openGate!.complete();
      await pumpEventQueue();

      expect(h.camera.openCount, 1);
      expect(h.controller.viewerCount, 2);
      expect(h.links, hasLength(2));
    });

    test('同一個鄉民端連送兩次「我要看」：只建一條連線', () async {
      await h.controller.register('教室白板');
      h.camera.openGate = Completer<void>();
      h.server.receive('mac-1', const JoinMessage());
      h.server.receive('mac-1', const JoinMessage());
      await pumpEventQueue();
      h.camera.openGate!.complete();
      await pumpEventQueue();

      expect(h.links, hasLength(1));
      expect(h.controller.viewerCount, 1);
    });

    test('鏡頭還在開的時候按「撤銷註冊」：加入的人被結束，鏡頭不會留著', () async {
      await h.controller.register('教室白板');
      h.camera.openGate = Completer<void>();
      h.server.receive('mac-1', const JoinMessage());
      await pumpEventQueue();
      final unregistering = h.controller.unregister();
      h.camera.openGate!.complete();
      await unregistering;

      expect(h.controller.state, BoardState.unregistered);
      expect(h.camera.isOpen, isFalse);
      expect(h.server.dismissed['mac-1'], ByeReason.boardUnregistered);
    });

    test('鏡頭剛開要對焦，但不等對焦做完就先送出連線資訊', () async {
      await h.controller.register('教室白板');
      h.camera.nextFocusGate = Completer<void>();
      await h.join('mac-1');

      expect(h.server.sent['mac-1']!.whereType<OfferMessage>(), hasLength(1));
    });
  });

  group('鄉民端沒有照規矩來', () {
    test('加入之後一直不回覆連線資訊：時間到就結束它，鏡頭關掉', () {
      fakeAsync((async) {
        h.controller.register('教室白板');
        async.flushMicrotasks();
        h.server.receive('mac-1', const JoinMessage());
        async.flushMicrotasks();
        expect(h.camera.isOpen, isTrue);

        async.elapse(const Duration(seconds: 11));

        expect(h.server.dismissed['mac-1'], ByeReason.boardStopped);
        expect(h.controller.viewerCount, 0);
        expect(h.camera.isOpen, isFalse);
      });
    });

    test('有回覆的不受影響', () {
      fakeAsync((async) {
        h.controller.register('教室白板');
        async.flushMicrotasks();
        h.server.receive('mac-1', const JoinMessage());
        async.flushMicrotasks();
        h.server.receive('mac-1', const AnswerMessage(sdp: 'answer-sdp'));
        async.elapse(const Duration(seconds: 30));

        expect(h.server.dismissed, isEmpty);
        expect(h.controller.viewerCount, 1);
      });
    });

    test('畫面的連線斷了：告訴鄉民端結束了，不只是自己收掉', () async {
      await h.controller.register('教室白板');
      await h.join('mac-1');
      h.links.single.lose();
      await pumpEventQueue();

      expect(h.server.dismissed['mac-1'], ByeReason.boardStopped);
      expect(h.controller.viewerCount, 0);
    });

    test('沒傳過照片給它，它卻回報收到：不跳提示', () async {
      final notices = <String>[];
      h.controller.notices.listen(notices.add);
      await h.controller.register('教室白板');
      await h.join('mac-1', name: '阿明');
      h.server.receive('mac-1', const ShotReceivedMessage(id: 1));
      await pumpEventQueue();

      expect(notices, isEmpty);
    });

    test('同一張照片回報兩次：只跳一次提示', () async {
      final notices = <String>[];
      h.controller.notices.listen(notices.add);
      await h.controller.register('教室白板');
      await h.joinRecording('mac-1', name: '阿明');
      await h.controller.takeShot();
      h.server.receive('mac-1', const ShotReceivedMessage(id: 1));
      h.server.receive('mac-1', const ShotReceivedMessage(id: 1));
      await pumpEventQueue();

      expect(notices, ['阿明抄錄了這個內容']);
    });
  });

  group('其他', () {
    test('對焦還沒做完時縮放：不打斷對焦，對焦完再把倍率補上', () async {
      await h.controller.register('教室白板');
      await h.join('mac-1');
      h.camera.applied.clear();
      final gate = h.camera.nextFocusGate = Completer<void>();
      final focusing = h.controller.focusAt(0.5, 0.5);
      await pumpEventQueue();
      h.controller.pinchStarted();
      await h.controller.pinchUpdated(2);

      expect(h.camera.applied, hasLength(1), reason: '對焦期間不該再送設定');

      gate.complete();
      await focusing;
      expect(h.camera.applied.last.zoom, h.controller.zoom);
      expect(h.controller.zoom, greaterThan(1));
    });

    test('換了網路之後重新找位址', () async {
      await h.controller.register('教室白板');
      h.lanAddress = '10.0.0.7';
      await h.controller.refreshAddress();

      expect(h.controller.address, '10.0.0.7:47800');
    });

    test('廣播途中出問題會提示', () async {
      final notices = <String>[];
      h.controller.notices.listen(notices.add);
      await h.controller.register('教室白板');
      h.advertiser.emitProblem('廣播停止了');
      await pumpEventQueue();

      expect(notices, ['廣播停止了']);
    });
  });

  group('畫面上的位址', () {
    test('註冊期間換了網路：不用離開畫面，位址自己更新', () {
      fakeAsync((async) {
        h.addressRefreshEvery = const Duration(seconds: 10);
        h.controller.register('教室白板');
        async.flushMicrotasks();
        expect(h.controller.address, '192.168.43.1:47800');

        h.lanAddress = '192.168.50.7';
        async.elapse(const Duration(seconds: 11));

        expect(h.controller.address, '192.168.50.7:47800');
      });
    });

    test('撤銷註冊之後不再重找', () {
      fakeAsync((async) {
        h.addressRefreshEvery = const Duration(seconds: 10);
        h.controller.register('教室白板');
        async.flushMicrotasks();
        h.controller.unregister();
        async.flushMicrotasks();
        h.lanAddress = '192.168.50.7';
        async.elapse(const Duration(seconds: 60));

        expect(h.controller.address, isNull);
        expect(async.periodicTimerCount, 0);
      });
    });
  });

  group('需要配對碼', () {
    setUp(() async {
      await h.controller.register('教室白板');
    });

    Future<void> joinWith(String viewerId, String code) async {
      h.server.receive(viewerId, JoinMessage(name: '阿明', code: code));
      await pumpEventQueue();
    }

    test('預設是關的：不用配對碼就能看', () async {
      expect(h.controller.pairingOn, isFalse);
      expect(h.controller.pairingCode, isNull);
      await joinWith('mac-1', '');

      expect(h.controller.viewerCount, 1);
    });

    test('打開：畫面上有配對碼；沒帶的鄉民端被請去輸入，鏡頭不開', () async {
      h.controller.setPairing(true);
      expect(h.controller.pairingCode, '12345678');

      await joinWith('mac-1', '');

      expect(h.server.dismissed['mac-1'], ByeReason.pairingRequired);
      expect(h.controller.viewerCount, 0);
      expect(h.camera.isOpen, isFalse);
      expect(h.links, isEmpty);
    });

    test('帶錯的不給看，帶對的照常加入', () async {
      h.controller.setPairing(true);
      await joinWith('mac-1', '00000000');
      await joinWith('mac-2', '12345678');

      expect(h.server.dismissed['mac-1'], ByeReason.pairingWrong);
      expect(h.server.dismissed.containsKey('mac-2'), isFalse);
      expect(h.controller.viewerCount, 1);
    });

    test('連續錯 10 次之後，帶對了也先不收', () async {
      h.controller.setPairing(true);
      for (var i = 0; i < 10; i++) {
        await joinWith('guess-$i', '00000000');
      }
      await joinWith('mac-1', '12345678');

      expect(h.server.dismissed['mac-1'], ByeReason.pairingLocked);
      expect(h.controller.viewerCount, 0);
    });

    test('只鎖一直錯的那個位址：別的位址帶對了照常加入，被鎖的過 30 秒又可以', () async {
      var now = Duration.zero;
      h = Harness()..elapsed = () => now;
      await h.controller.register('教室白板');
      h.controller.setPairing(true);
      Future<void> joinFrom(String id, String address, String code) async {
        h.server.addresses[id] = address;
        await joinWith(id, code);
      }

      for (var i = 0; i < 10; i++) {
        await joinFrom('guess-$i', '192.168.43.20', '00000000');
      }
      await joinFrom('mac-1', '192.168.43.20', '12345678');
      expect(h.server.dismissed['mac-1'], ByeReason.pairingLocked);

      await joinFrom('mac-2', '192.168.43.21', '12345678');
      expect(h.server.dismissed.containsKey('mac-2'), isFalse);
      expect(h.controller.viewerCount, 1);

      now = pairingLockout;
      await joinFrom('mac-3', '192.168.43.20', '12345678');
      expect(h.controller.viewerCount, 2);
    });

    test('打開時已經在看的鄉民端不受影響，換連線也接得回來', () async {
      await h.join('mac-1', session: 's1');
      h.controller.setPairing(true);
      h.server.receive('new-socket', const ResumeMessage(session: 's1'));
      await pumpEventQueue();

      expect(h.controller.viewerCount, 1);
      expect(h.server.dismissed, isEmpty);
    });

    test('關掉再打開會換一組；關著的時候不用配對碼', () async {
      h.controller.setPairing(true);
      h.controller.setPairing(false);
      expect(h.controller.pairingCode, isNull);
      await joinWith('mac-1', '');
      expect(h.controller.viewerCount, 1);

      h.controller.setPairing(true);
      expect(h.controller.pairingCode, '22222222');
      await joinWith('mac-2', '12345678');
      expect(h.server.dismissed['mac-2'], ByeReason.pairingWrong);
    });

    test('撤銷註冊再註冊：開關和配對碼都不變', () async {
      h.controller.setPairing(true);
      await h.controller.unregister();
      await h.controller.register('教室白板');

      expect(h.controller.pairingCode, '12345678');
    });
  });

  group('鏡頭跟著鄉民端開關', () {
    setUp(() => h.controller.register('教室白板'));

    test('註冊後沒有人在看：鏡頭不開', () async {
      expect(h.camera.isOpen, isFalse);
      expect(h.camera.openCount, 0);
    });

    test('第一個鄉民端來才開，還有人在看就不關', () async {
      await h.join('mac-1');
      await h.join('mac-2');
      h.server.receive('mac-1', const ByeMessage(ByeReason.viewerLeft));
      await pumpEventQueue();

      expect(h.camera.isOpen, isTrue);
      expect(h.camera.openCount, 1);
    });

    test('重建視訊連線不會把鏡頭關掉再開', () async {
      await h.join('mac-1', session: 's1');
      h.server.receive('mac-1', const VideoRestartMessage());
      await pumpEventQueue();

      expect(h.camera.isOpen, isTrue);
      expect(h.camera.openCount, 1);
    });

    test('換一條新的連線接回來也不會動到鏡頭', () async {
      await h.join('mac-1', session: 's1');
      h.server.receive('new-socket', const ResumeMessage(session: 's1'));
      await pumpEventQueue();

      expect(h.camera.isOpen, isTrue);
      expect(h.camera.openCount, 1);
    });

    test('回到前景時沒有人在看：不開鏡頭', () async {
      await h.controller.ensureCameraAlive();

      expect(h.camera.isOpen, isFalse);
    });

    test('回到前景時有人在看、鏡頭還有畫面：什麼都不做', () async {
      await h.join('mac-1');
      await h.controller.ensureCameraAlive();

      expect(h.camera.openCount, 1);
    });

    test('回到前景時有人在看、鏡頭拿不到畫面：關掉重開', () async {
      await h.join('mac-1');
      h.camera.frame = null;
      await h.controller.ensureCameraAlive();

      expect(h.camera.openCount, 2);
      expect(h.camera.isOpen, isTrue);
      expect(h.controller.viewerCount, 1, reason: '鄉民端沒有被結束');
    });
  });

  group('卡住時救回來', () {
    setUp(() => h.controller.register('教室白板'));

    test('「你還在嗎」馬上回覆同一個編號', () async {
      await h.join('mac-1', session: 's1');
      h.server.receive('mac-1', const PingMessage(42));

      expect(h.server.sent['mac-1']!.last, isA<PongMessage>());
      expect((h.server.sent['mac-1']!.last as PongMessage).n, 42);
    });

    test('換一條新的連線接回來：還是同一位鄉民端，鏡頭和視訊連線都不動', () async {
      await h.joinRecording('mac-1', name: '阿明', session: 's1');
      h.server.receive('new-socket', const ResumeMessage(session: 's1'));
      await pumpEventQueue();

      expect(h.server.adopted.single, (viewerId: 'mac-1', from: 'new-socket'));
      expect(h.controller.viewerCount, 1);
      expect(h.links.single.closed, isFalse);
      expect(h.camera.isOpen, isTrue);
      expect(h.server.dismissed, isEmpty);
    });

    test('接回來時，還沒確認的照片照順序再給一次', () async {
      await h.joinRecording('mac-1', name: '阿明', session: 's1');
      await h.controller.takeShot();
      await h.controller.takeShot();
      h.server.receive('mac-1', const ShotReceivedMessage(id: 1));
      await pumpEventQueue();
      h.server.sent['mac-1']!.clear();
      h.server.sentBytes['mac-1']!.clear();

      h.server.receive('new-socket', const ResumeMessage(session: 's1'));
      await pumpEventQueue();

      final shots = h.server.sent['mac-1']!.whereType<ShotMessage>();
      expect(shots.map((shot) => shot.id), [2]);
      expect(h.server.sentBytes['mac-1'], hasLength(1));
    });

    test('補送的照片被確認後，照樣顯示誰抄錄了', () async {
      await h.joinRecording('mac-1', name: '阿明', session: 's1');
      final notices = <String>[];
      h.controller.notices.listen(notices.add);
      await h.controller.takeShot();
      h.server.receive('new-socket', const ResumeMessage(session: 's1'));
      await pumpEventQueue();
      h.server.receive('mac-1', const ShotReceivedMessage(id: 1));
      await pumpEventQueue();

      expect(notices, ['阿明抄錄了這個內容']);
    });

    test('接回時說「我在抄錄」：開始抄錄的訊息沒送到也照樣把照片給它', () async {
      await h.join('mac-1', name: '阿明', session: 's1');

      h.server.receive(
        'new-socket',
        const ResumeMessage(session: 's1', recording: true),
      );
      await pumpEventQueue();
      await h.controller.takeShot();

      expect(h.server.sent['mac-1']!.whereType<ShotMessage>(), hasLength(1));
    });

    test('接回時說「我沒在抄錄」：抄錄完了的訊息沒送到也不再給它照片、不再補送', () async {
      await h.joinRecording('mac-1', name: '阿明', session: 's1');
      await h.controller.takeShot();
      h.server.sent['mac-1']!.clear();

      h.server.receive(
        'new-socket',
        const ResumeMessage(session: 's1', recording: false),
      );
      await pumpEventQueue();
      await h.controller.takeShot();

      expect(h.server.sent['mac-1']!.whereType<ShotMessage>(), isEmpty);
    });

    test('接回時沒說有沒有在抄錄：維持原狀', () async {
      await h.joinRecording('mac-1', name: '阿明', session: 's1');

      h.server.receive('new-socket', const ResumeMessage(session: 's1'));
      await pumpEventQueue();
      await h.controller.takeShot();

      expect(h.server.sent['mac-1']!.whereType<ShotMessage>(), hasLength(1));
    });

    test('抄錄完了之後接回：上一次沒確認的照片不會被補送', () async {
      await h.joinRecording('mac-1', name: '阿明', session: 's1');
      await h.controller.takeShot();
      h.server.receive('mac-1', const RecordStopMessage());
      h.server.receive('mac-1', const RecordStartMessage());
      await pumpEventQueue();
      h.server.sent['mac-1']!.clear();

      h.server.receive('new-socket', const ResumeMessage(session: 's1'));
      await pumpEventQueue();

      expect(h.server.sent['mac-1']!.whereType<ShotMessage>(), isEmpty);
    });

    test('已經在看的連線要接回別人的觀看：結束它，不留下沒人的鄉民端', () async {
      await h.join('mac-1', session: 's1');
      await h.join('mac-2', session: 's2');

      h.server.receive('mac-2', const ResumeMessage(session: 's1'));
      await pumpEventQueue();

      expect(h.server.adopted, isEmpty);
      expect(h.server.dismissed['mac-2'], ByeReason.boardStopped);
      expect(h.controller.viewerCount, 1);
      expect(h.links[1].closed, isTrue);
      // 剩下的那位走了，鏡頭要關得掉。
      h.server.receive('mac-1', const ByeMessage(ByeReason.viewerLeft));
      await pumpEventQueue();
      expect(h.camera.isOpen, isFalse);
    });

    test('不認得的代號：請它從頭來，不影響其他人', () async {
      await h.join('mac-1', session: 's1');
      h.server.receive('new-socket', const ResumeMessage(session: '別人的'));
      await pumpEventQueue();

      expect(h.server.dismissed, {'new-socket': ByeReason.boardStopped});
      expect(h.server.adopted, isEmpty);
      expect(h.controller.viewerCount, 1);
    });

    test('版本不同的接回被拒絕', () async {
      await h.join('mac-1', session: 's1');
      h.server.receive(
        'new-socket',
        const ResumeMessage(session: 's1', protocol: 999),
      );
      await pumpEventQueue();

      expect(h.server.dismissed, {'new-socket': ByeReason.versionMismatch});
    });

    test('已經離開的鄉民端不能再接回', () async {
      await h.join('mac-1', session: 's1');
      h.server.receive('mac-1', const ByeMessage(ByeReason.viewerLeft));
      await pumpEventQueue();
      h.server.receive('new-socket', const ResumeMessage(session: 's1'));
      await pumpEventQueue();

      expect(h.server.dismissed, {'new-socket': ByeReason.boardStopped});
    });

    test('重建視訊時鏡頭已經沒有畫面：先把鏡頭重開，再換連線', () async {
      await h.joinRecording('mac-1', name: '阿明', session: 's1');
      h.server.sent['mac-1']!.clear();
      final good = h.camera.frame;
      h.camera.frame = null;

      h.server.receive('mac-1', const VideoRestartMessage());
      await pumpEventQueue();

      expect(h.camera.openCount, 2);
      expect(h.camera.isOpen, isTrue);
      expect(h.links, hasLength(2));
      expect(h.server.sent['mac-1']!.whereType<OfferMessage>(), hasLength(1));
      expect(h.controller.viewerCount, 1);
      h.camera.frame = good;
    });

    test('重建視訊時鏡頭重開不起來：結束那位鄉民端', () async {
      await h.joinRecording('mac-1', name: '阿明', session: 's1');
      h.camera.frame = null;
      h.camera.failOnOpen = true;

      h.server.receive('mac-1', const VideoRestartMessage());
      await pumpEventQueue();

      expect(h.server.dismissed.containsKey('mac-1'), isTrue);
      expect(h.controller.viewerCount, 0);
    });

    test('重建視訊：換一條新的視訊連線，鏡頭和抄錄都不動', () async {
      await h.joinRecording('mac-1', name: '阿明', session: 's1');
      h.server.sent['mac-1']!.clear();

      h.server.receive('mac-1', const VideoRestartMessage());
      await pumpEventQueue();

      expect(h.links, hasLength(2));
      expect(h.links.first.closed, isTrue);
      expect(h.links.last.closed, isFalse);
      expect(h.server.sent['mac-1']!.whereType<OfferMessage>(), hasLength(1));
      expect(h.controller.viewerCount, 1);
      expect(h.camera.openCount, 1);
      // 抄錄還在：拍照仍然會傳給它。
      await h.controller.takeShot();
      expect(h.server.sent['mac-1']!.whereType<ShotMessage>(), hasLength(1));
    });

    test('重建之後，舊的那條視訊連線回報斷線不算數', () async {
      await h.join('mac-1', session: 's1');
      h.server.receive('mac-1', const VideoRestartMessage());
      await pumpEventQueue();
      h.links.first.lose();
      h.links.first.emitCandidate(const CandidateMessage(candidate: '舊的'));
      await pumpEventQueue();

      expect(h.controller.viewerCount, 1);
      expect(h.server.dismissed, isEmpty);
      expect(
        h.server.sent['mac-1']!.whereType<CandidateMessage>(),
        isEmpty,
        reason: '舊連線的網路路徑不能送給鄉民端',
      );
    });

    test('重建後的回覆交給新的那條視訊連線', () async {
      await h.join('mac-1', session: 's1');
      h.server.receive('mac-1', const VideoRestartMessage());
      await pumpEventQueue();
      h.server.receive('mac-1', const AnswerMessage(sdp: '新的回覆'));
      await pumpEventQueue();

      expect(h.links.last.answer, '新的回覆');
      expect(h.links.first.answer, isNull);
    });

    test('會自己救的鄉民端，視訊連線斷了不結束它，等它要求重建', () async {
      await h.join('mac-1', session: 's1');
      h.links.single.lose();
      await pumpEventQueue();

      expect(h.controller.viewerCount, 1);
      expect(h.server.dismissed, isEmpty);
    });

    test('沒加入過的連線要求重建視訊：不理它', () async {
      h.server.receive('stranger', const VideoRestartMessage());
      await pumpEventQueue();

      expect(h.links, isEmpty);
    });
  });

  group('卡住時救回來：跟時間有關的', () {
    test('連線斷掉後 10 秒內接回來：照常繼續', () {
      fakeAsync((async) {
        h.controller.register('教室白板');
        async.flushMicrotasks();
        h.server.receive('mac-1', const JoinMessage(session: 's1'));
        async.flushMicrotasks();
        h.server.receive('mac-1', const AnswerMessage(sdp: 'v=0'));
        async.flushMicrotasks();
        h.server.drop('mac-1');
        async.elapse(const Duration(seconds: 9));
        expect(h.controller.viewerCount, 1, reason: '還在等它接回來');

        h.server.receive('new-socket', const ResumeMessage(session: 's1'));
        async.elapse(const Duration(seconds: 30));

        expect(h.controller.viewerCount, 1);
        expect(h.links.single.closed, isFalse);
      });
    });

    test('視訊連線斷了、15 秒都沒要求重建：當成離開，鏡頭關掉', () {
      fakeAsync((async) {
        h.controller.register('教室白板');
        async.flushMicrotasks();
        h.server.receive('mac-1', const JoinMessage(session: 's1'));
        async.flushMicrotasks();
        h.server.receive('mac-1', const AnswerMessage(sdp: 'v=0'));
        async.flushMicrotasks();
        h.links.single.lose();
        async.elapse(const Duration(seconds: 14));
        expect(h.controller.viewerCount, 1, reason: '還在等它要求重建');

        async.elapse(const Duration(seconds: 2));

        expect(h.controller.viewerCount, 0);
        expect(h.server.dismissed['mac-1'], ByeReason.boardStopped);
        expect(h.camera.isOpen, isFalse);
      });
    });

    test('視訊連線斷了、期限內要求重建：照常繼續，之後不會被結束', () {
      fakeAsync((async) {
        h.controller.register('教室白板');
        async.flushMicrotasks();
        h.server.receive('mac-1', const JoinMessage(session: 's1'));
        async.flushMicrotasks();
        h.server.receive('mac-1', const AnswerMessage(sdp: 'v=0'));
        async.flushMicrotasks();
        h.links.single.lose();
        async.elapse(const Duration(seconds: 6));
        h.server.receive('mac-1', const VideoRestartMessage());
        async.flushMicrotasks();
        h.server.receive('mac-1', const AnswerMessage(sdp: 'v=0'));
        async.elapse(const Duration(seconds: 60));

        expect(h.controller.viewerCount, 1);
        expect(h.server.dismissed, isEmpty);
      });
    });

    test('放棄之後它才回報收到：補上「抄錄了」的提示', () {
      fakeAsync((async) {
        final notices = <String>[];
        h.controller.notices.listen(notices.add);
        h.controller.register('教室白板');
        async.flushMicrotasks();
        h.server.receive('mac-1', const JoinMessage(name: '阿明', session: 's1'));
        async.flushMicrotasks();
        h.server.receive('mac-1', const AnswerMessage(sdp: 'v=0'));
        h.server.receive('mac-1', const RecordStartMessage());
        async.flushMicrotasks();
        h.controller.takeShot();
        async.elapse(const Duration(seconds: 11));
        expect(notices, ['阿明沒收到這張，請再拍一次']);

        h.server.receive('mac-1', const ShotReceivedMessage(id: 1));
        async.flushMicrotasks();

        expect(notices, ['阿明沒收到這張，請再拍一次', '阿明抄錄了這個內容']);
      });
    });

    test('連線斷掉後 10 秒都沒接回來：當成離開', () {
      fakeAsync((async) {
        h.controller.register('教室白板');
        async.flushMicrotasks();
        h.server.receive('mac-1', const JoinMessage(session: 's1'));
        async.flushMicrotasks();
        h.server.drop('mac-1');
        async.elapse(const Duration(seconds: 11));

        expect(h.controller.viewerCount, 0);
        expect(h.links.single.closed, isTrue);
        expect(h.controller.state, BoardState.waiting);
      });
    });

    test('不會自己救的（沒帶代號）連線一斷就當成離開', () {
      fakeAsync((async) {
        h.controller.register('教室白板');
        async.flushMicrotasks();
        h.server.receive('mac-1', const JoinMessage());
        async.flushMicrotasks();
        h.server.drop('mac-1');
        async.flushMicrotasks();

        expect(h.controller.viewerCount, 0);
      });
    });

    test('照片 10 秒都沒被確認：放棄，告訴使用者誰沒收到', () {
      fakeAsync((async) {
        final notices = <String>[];
        h.controller.notices.listen(notices.add);
        h.controller.register('教室白板');
        async.flushMicrotasks();
        h.server.receive('mac-1', const JoinMessage(name: '阿明', session: 's1'));
        async.flushMicrotasks();
        h.server.receive('mac-1', const AnswerMessage(sdp: 'v=0'));
        h.server.receive('mac-1', const RecordStartMessage());
        async.flushMicrotasks();
        h.controller.takeShot();
        async.flushMicrotasks();

        async.elapse(const Duration(seconds: 9));
        expect(notices, isEmpty);
        async.elapse(const Duration(seconds: 2));

        expect(notices, ['阿明沒收到這張，請再拍一次']);
      });
    });

    test('有確認的照片不會被放棄', () {
      fakeAsync((async) {
        final notices = <String>[];
        h.controller.notices.listen(notices.add);
        h.controller.register('教室白板');
        async.flushMicrotasks();
        h.server.receive('mac-1', const JoinMessage(name: '阿明', session: 's1'));
        async.flushMicrotasks();
        h.server.receive('mac-1', const AnswerMessage(sdp: 'v=0'));
        h.server.receive('mac-1', const RecordStartMessage());
        async.flushMicrotasks();
        h.controller.takeShot();
        async.flushMicrotasks();
        h.server.receive('mac-1', const ShotReceivedMessage(id: 1));
        async.elapse(const Duration(seconds: 30));

        expect(notices, ['阿明抄錄了這個內容']);
      });
    });

    test('同一張最多補送 3 次', () {
      fakeAsync((async) {
        h.controller.register('教室白板');
        async.flushMicrotasks();
        h.server.receive('mac-1', const JoinMessage(name: '阿明', session: 's1'));
        async.flushMicrotasks();
        h.server.receive('mac-1', const AnswerMessage(sdp: 'v=0'));
        h.server.receive('mac-1', const RecordStartMessage());
        async.flushMicrotasks();
        h.controller.takeShot();
        async.flushMicrotasks();
        for (var i = 0; i < 5; i++) {
          h.server.receive('socket-$i', const ResumeMessage(session: 's1'));
          async.flushMicrotasks();
        }

        // 第一次送出 1 次，加上補送 3 次。
        expect(
          h.server.sent['mac-1']!.whereType<ShotMessage>(),
          hasLength(1 + maxShotResends),
        );
      });
    });

    test('暫存滿了：丟掉最舊的，新的照樣拍，並告訴使用者哪一張沒送到', () {
      fakeAsync((async) {
        final notices = <String>[];
        h.controller.notices.listen(notices.add);
        h.camera.frame = RawFrame(
          width: 1920,
          height: 1080,
          rotation: 90,
          i420: Uint8List(RawFrame.byteLength(1920, 1080)),
        );
        h.controller.register('教室白板');
        async.flushMicrotasks();
        h.server.receive('mac-1', const JoinMessage(name: '阿明', session: 's1'));
        async.flushMicrotasks();
        h.server.receive('mac-1', const AnswerMessage(sdp: 'v=0'));
        h.server.receive('mac-1', const RecordStartMessage());
        async.flushMicrotasks();
        // 鄉民端一直不回報：照片越積越多。
        final fits = maxPendingShotBytes ~/ RawFrame.byteLength(1920, 1080);
        for (var i = 0; i < fits + 2; i++) {
          h.controller.takeShot();
          async.flushMicrotasks();
        }

        // 每一次都拍得成，不會被擋住。
        expect(h.camera.captureCount, fits + 2);
        expect(
          h.server.sent['mac-1']!.whereType<ShotMessage>(),
          hasLength(fits + 2),
        );
        // 最舊的兩張被丟掉，各提示一次。
        expect(notices, ['阿明沒收到這張，請再拍一次', '阿明沒收到這張，請再拍一次']);

        // 被丟掉的不再補送：接回來時只補還留著的那幾張。
        h.server.sent['mac-1']!.clear();
        h.server.receive('new-socket', const ResumeMessage(session: 's1'));
        async.flushMicrotasks();
        expect(
          h.server.sent['mac-1']!.whereType<ShotMessage>().map((s) => s.id),
          [for (var id = 3; id <= fits + 2; id++) id],
        );

        // 留著的那些時間到了照樣放棄，之後不會再為被丟掉的兩張多跳提示。
        async.elapse(const Duration(seconds: 11));
        expect(notices, hasLength(2 + fits));
      });
    });
  });

  group('加入輪到處理時連線已經不在', () {
    setUp(() => h.controller.register('教室白板'));

    test('不開鏡頭', () async {
      h.server.gone.add('mac-1');
      await h.join('mac-1', session: 's1');

      expect(h.camera.isOpen, isFalse);
      expect(h.camera.openCount, 0);
    });

    test('不建視訊連線、不送連線資訊，看板仍在等候', () async {
      h.server.gone.add('mac-1');
      await h.join('mac-1', session: 's1');

      expect(h.links, isEmpty);
      expect(h.server.sent['mac-1'], isNull);
      expect(h.controller.viewerCount, 0);
      expect(h.controller.state, BoardState.waiting);
    });

    test('不去結束那條已經不在的連線', () async {
      h.server.gone.add('mac-1');
      await h.join('mac-1', session: 's1');

      expect(h.server.dismissed, isEmpty);
    });

    test('它帶的代號沒有被記下來：之後拿來接回，照舊說不給看了', () async {
      h.server.gone.add('mac-1');
      await h.join('mac-1', session: 's1');

      h.server.receive('new-socket', const ResumeMessage(session: 's1'));
      await pumpEventQueue();

      expect(h.server.adopted, isEmpty);
      expect(h.server.dismissed, {'new-socket': ByeReason.boardStopped});
      expect(h.camera.isOpen, isFalse);
    });

    test('先斷線、加入才輪到：一樣不處理', () async {
      h.server.drop('mac-1');
      await pumpEventQueue();
      await h.join('mac-1');

      expect(h.camera.openCount, 0);
      expect(h.controller.viewerCount, 0);
    });

    test('有別人在看時：別人不受影響，鏡頭不關', () async {
      await h.join('mac-1');
      h.server.gone.add('mac-2');
      await h.join('mac-2');

      expect(h.controller.viewers.map((viewer) => viewer.id), ['mac-1']);
      expect(h.links.single.closed, isFalse);
      expect(h.camera.isOpen, isTrue);
      expect(h.camera.openCount, 1);
    });

    test('別人的連線不在，不影響連線還在的人加入', () async {
      h.server.gone.add('mac-other');
      await h.join('mac-1');

      expect(h.controller.viewerCount, 1);
      expect(h.camera.isOpen, isTrue);
      expect(h.server.sent['mac-1']!.single, isA<OfferMessage>());
    });

    test('版本不同而且連線已經不在：不出錯，不開鏡頭、不算一位', () async {
      h.server.gone.add('mac-old');
      await h.join('mac-old', protocol: 999);

      expect(h.camera.openCount, 0);
      expect(h.controller.viewerCount, 0);
      expect(h.links, isEmpty);
      expect(h.controller.state, BoardState.waiting);
    });

    test('版本不同而且連線已經不在：之後連線還在的人照常加入', () async {
      h.server.gone.add('mac-old');
      await h.join('mac-old', protocol: 999);

      await h.join('mac-1');

      expect(h.controller.viewerCount, 1);
    });

    test('開著配對碼時帶錯的配對碼：不算一次錯誤，別人帶對了照常加入', () async {
      h.controller.setPairing(true);
      for (var i = 0; i < 15; i++) {
        h.server.gone.add('ghost-$i');
        h.server.receive('ghost-$i', const JoinMessage(code: '00000000'));
        await pumpEventQueue();
      }

      h.server.receive('mac-1', const JoinMessage(code: '12345678'));
      await pumpEventQueue();

      expect(h.server.dismissed, isEmpty);
      expect(h.controller.viewerCount, 1);
    });
  });

  group('列出正在看的鄉民端', () {
    setUp(() => h.controller.register('教室白板'));

    test('沒有人在看時是空的', () async {
      expect(h.controller.viewers, isEmpty);
    });

    test('照加入的先後列出編號和名稱', () async {
      await h.join('mac-2', name: '小華');
      await h.join('mac-1', name: '阿明');

      expect(h.controller.viewers, [
        (id: 'mac-2', name: '小華'),
        (id: 'mac-1', name: '阿明'),
      ]);
    });

    test('名稱跟別人一樣的，後面帶著編號', () async {
      await h.join('mac-1', name: '阿明');
      await h.join('mac-2', name: '阿明');

      expect(h.controller.viewers.map((viewer) => viewer.name), [
        '阿明',
        '阿明（2）',
      ]);
    });

    test('自己離開的人不在清單裡', () async {
      await h.join('mac-1', name: '阿明');
      await h.join('mac-2', name: '小華');
      h.server.receive('mac-1', const ByeMessage(ByeReason.viewerLeft));
      await pumpEventQueue();

      expect(h.controller.viewers, [(id: 'mac-2', name: '小華')]);
    });

    test('被拒絕的加入（版本不同）不在清單裡', () async {
      await h.join('mac-old', name: '舊版', protocol: 999);

      expect(h.controller.viewers, isEmpty);
    });

    test('「不給看了」之後清單是空的', () async {
      await h.join('mac-1', name: '阿明');
      await h.controller.stopShowing();

      expect(h.controller.viewers, isEmpty);
    });
  });

  group('請出去', () {
    const addressA = '192.168.43.20';
    const addressB = '192.168.43.21';

    /// 模擬一個鄉民端從 [address] 連進來並加入。
    Future<void> joinFrom(
      String viewerId,
      String address, {
      String name = '',
      String session = '',
    }) async {
      h.server.addresses[viewerId] = address;
      await h.join(viewerId, name: name, session: session);
    }

    setUp(() => h.controller.register('教室白板'));

    /// 跟時間有關的測試要在假的時間裡從頭註冊：在外面註冊好的，排隊中的工作
    /// 不歸假的時間管，怎麼等都不會做。
    void registerFresh(FakeAsync async) {
      h = Harness();
      h.controller.register('教室白板');
      async.flushMicrotasks();
    }

    test('只通知被請出去的那一位，原因是被請出去', () async {
      await joinFrom('mac-1', addressA, name: '阿明');
      await joinFrom('mac-2', addressB, name: '小華');

      await h.controller.removeViewer('mac-1');

      expect(h.server.dismissed, {'mac-1': ByeReason.removed});
    });

    test('被請出去的那位：視訊連線關掉、不再算在人數和清單裡', () async {
      await joinFrom('mac-1', addressA, name: '阿明');
      await joinFrom('mac-2', addressB, name: '小華');

      await h.controller.removeViewer('mac-1');

      expect(h.links[0].closed, isTrue);
      expect(h.controller.viewerCount, 1);
      expect(h.controller.viewers, [(id: 'mac-2', name: '小華')]);
    });

    test('其他人的視訊連線沒有被關', () async {
      await joinFrom('mac-1', addressA);
      await joinFrom('mac-2', addressB);
      await joinFrom('mac-3', '192.168.43.22');

      await h.controller.removeViewer('mac-2');

      expect(h.links[0].closed, isFalse);
      expect(h.links[2].closed, isFalse);
    });

    test('還有人在看：鏡頭不關，仍然是顯示中', () async {
      await joinFrom('mac-1', addressA);
      await joinFrom('mac-2', addressB);

      await h.controller.removeViewer('mac-1');

      expect(h.camera.isOpen, isTrue);
      expect(h.camera.openCount, 1, reason: '鏡頭不該被關掉再開');
      expect(h.controller.state, BoardState.showing);
    });

    test('請出去的是最後一位：鏡頭關掉、回到等候中，看板仍在清單上', () async {
      await joinFrom('mac-1', addressA);

      await h.controller.removeViewer('mac-1');

      expect(h.camera.isOpen, isFalse);
      expect(h.controller.state, BoardState.waiting);
      expect(h.advertiser.isAdvertising, isTrue);
      expect(h.server.running, isTrue);
    });

    test('畫面會收到通知', () async {
      await joinFrom('mac-1', addressA);
      await joinFrom('mac-2', addressB);
      var notified = 0;
      h.controller.addListener(() => notified++);

      await h.controller.removeViewer('mac-1');

      expect(notified, greaterThan(0));
    });

    test('留下來的人之後收到的回覆和網路路徑照常交給它的連線', () async {
      await joinFrom('mac-1', addressA);
      await joinFrom('mac-2', addressB);
      await h.controller.removeViewer('mac-1');

      const candidate = CandidateMessage(candidate: 'c1');
      h.server.receive('mac-2', const AnswerMessage(sdp: 'answer-2'));
      h.server.receive('mac-2', candidate);
      await pumpEventQueue();

      expect(h.links[1].answer, 'answer-2');
      expect(h.links[1].candidates, [candidate]);
    });

    group('抄錄', () {
      late List<String> notices;

      setUp(() {
        notices = [];
        h.controller.notices.listen(notices.add);
      });

      Future<void> recordingFrom(
        String viewerId,
        String address, {
        required String name,
        String session = '',
      }) async {
        h.server.addresses[viewerId] = address;
        await h.joinRecording(viewerId, name: name, session: session);
      }

      test('被請出去的那位正在抄錄：之後拍照不會再送給它', () async {
        await recordingFrom('mac-1', addressA, name: '阿明');
        await recordingFrom('mac-2', addressB, name: '小華');
        await h.controller.removeViewer('mac-1');

        await h.controller.takeShot();

        expect(h.server.sent['mac-1']!.whereType<ShotMessage>(), isEmpty);
        expect(h.server.sentBytes['mac-1'], isNull);
      });

      test('其他人的抄錄狀態還在：拍照照樣送給他們', () async {
        await recordingFrom('mac-1', addressA, name: '阿明');
        await recordingFrom('mac-2', addressB, name: '小華');
        await h.controller.removeViewer('mac-1');

        await h.controller.takeShot();

        expect(h.server.sent['mac-2']!.whereType<ShotMessage>(), hasLength(1));
        expect(h.server.sentBytes['mac-2'], hasLength(1));
      });

      test('唯一在抄錄的人被請出去：拍照什麼都不做', () async {
        await recordingFrom('mac-1', addressA, name: '阿明');
        await joinFrom('mac-2', addressB, name: '小華');
        await h.controller.removeViewer('mac-1');

        await h.controller.takeShot();

        expect(h.camera.captureCount, 0);
        expect(h.server.sentBytes, isEmpty);
      });

      test('沒在抄錄的其他人不會因此變成在抄錄', () async {
        await recordingFrom('mac-1', addressA, name: '阿明');
        await joinFrom('mac-2', addressB, name: '小華');
        await h.controller.removeViewer('mac-1');

        await h.controller.takeShot();

        expect(h.server.sent['mac-2'], isNot(contains(isA<ShotMessage>())));
      });

      test('其他人還沒回報的照片沒被動到：之後回報收到，照樣跳出提示', () async {
        await recordingFrom('mac-1', addressA, name: '阿明');
        await recordingFrom('mac-2', addressB, name: '小華');
        await h.controller.takeShot();
        await h.controller.removeViewer('mac-1');

        h.server.receive('mac-2', const ShotReceivedMessage(id: 1));
        await pumpEventQueue();

        expect(notices, ['小華抄錄了這個內容']);
      });

      test('其他人還沒回報的照片沒被動到：換連線接回時照樣補送', () async {
        await recordingFrom('mac-1', addressA, name: '阿明', session: 's1');
        await recordingFrom('mac-2', addressB, name: '小華', session: 's2');
        await h.controller.takeShot();
        await h.controller.removeViewer('mac-1');
        h.server.sent['mac-2']!.clear();
        h.server.sentBytes['mac-2']!.clear();

        h.server.addresses['new-socket'] = addressB;
        h.server.receive('new-socket', const ResumeMessage(session: 's2'));
        await pumpEventQueue();

        expect(
          h.server.sent['mac-2']!.whereType<ShotMessage>().map((s) => s.id),
          [1],
        );
        expect(h.server.sentBytes['mac-2'], hasLength(1));
      });

      test('被請出去的那位之後才回報收到：不跳提示', () async {
        await recordingFrom('mac-1', addressA, name: '阿明');
        await recordingFrom('mac-2', addressB, name: '小華');
        await h.controller.takeShot();
        await h.controller.removeViewer('mac-1');

        h.server.receive('mac-1', const ShotReceivedMessage(id: 1));
        await pumpEventQueue();

        expect(notices, isEmpty);
      });

      test('被請出去之後它才送來「我要抄錄」：不算，拍照不送給它', () async {
        await joinFrom('mac-1', addressA, name: '阿明');
        await joinFrom('mac-2', addressB, name: '小華');
        await h.controller.removeViewer('mac-1');

        h.server.receive('mac-1', const RecordStartMessage());
        await pumpEventQueue();
        await h.controller.takeShot();

        expect(h.camera.captureCount, 0);
        expect(h.server.sentBytes, isEmpty);
      });

      test('被請出去的那位還沒回報的照片：時間到了也不會提示「沒收到」', () {
        fakeAsync((async) {
          registerFresh(async);
          h.controller.notices.listen(notices.add);
          h.server.addresses['mac-1'] = addressA;
          h.server.receive(
            'mac-1',
            const JoinMessage(name: '阿明', session: 's1'),
          );
          async.flushMicrotasks();
          h.server.receive('mac-1', const AnswerMessage(sdp: 'v=0'));
          h.server.receive('mac-1', const RecordStartMessage());
          async.flushMicrotasks();
          h.controller.takeShot();
          async.flushMicrotasks();

          h.controller.removeViewer('mac-1');
          async.elapse(const Duration(seconds: 30));

          expect(notices, isEmpty);
        });
      });

      test('其他人還沒回報的照片：時間到了照樣提示是他沒收到', () {
        fakeAsync((async) {
          registerFresh(async);
          h.controller.notices.listen(notices.add);
          for (final (id, name, session) in [
            ('mac-1', '阿明', 's1'),
            ('mac-2', '小華', 's2'),
          ]) {
            h.server.receive(id, JoinMessage(name: name, session: session));
            async.flushMicrotasks();
            h.server.receive(id, const AnswerMessage(sdp: 'v=0'));
            h.server.receive(id, const RecordStartMessage());
            async.flushMicrotasks();
          }
          h.controller.takeShot();
          async.flushMicrotasks();

          h.controller.removeViewer('mac-1');
          async.elapse(const Duration(seconds: 11));

          expect(notices, ['小華沒收到這張，請再拍一次']);
        });
      });
    });

    group('同一個位址再來加入', () {
      test('被拒絕，原因是被請出去', () async {
        await joinFrom('mac-1', addressA);
        await h.controller.removeViewer('mac-1');

        await joinFrom('mac-again', addressA);

        expect(h.server.dismissed['mac-again'], ByeReason.removed);
        expect(h.controller.viewerCount, 0);
        expect(h.controller.viewers, isEmpty);
      });

      test('被擋的加入沒有開鏡頭', () async {
        await joinFrom('mac-1', addressA);
        await h.controller.removeViewer('mac-1');
        expect(h.camera.isOpen, isFalse);

        await joinFrom('mac-again', addressA);

        expect(h.camera.isOpen, isFalse);
        expect(h.camera.openCount, 1, reason: '只有原本那一次加入開過鏡頭');
      });

      test('被擋的加入沒有建視訊連線，也沒收到連線資訊', () async {
        await joinFrom('mac-1', addressA);
        await h.controller.removeViewer('mac-1');

        await joinFrom('mac-again', addressA);

        expect(h.links, hasLength(1));
        expect(h.server.sent['mac-again'], isNull);
      });

      test('看板仍然在等候，沒有變成顯示中', () async {
        await joinFrom('mac-1', addressA);
        await h.controller.removeViewer('mac-1');

        await joinFrom('mac-again', addressA);

        expect(h.controller.state, BoardState.waiting);
      });

      test('試再多次都一樣被拒絕', () async {
        await joinFrom('mac-1', addressA);
        await h.controller.removeViewer('mac-1');

        for (var i = 0; i < 3; i++) {
          await joinFrom('again-$i', addressA);
          expect(h.server.dismissed['again-$i'], ByeReason.removed);
        }
        expect(h.controller.viewerCount, 0);
      });

      test('別的位址照常加入', () async {
        await joinFrom('mac-1', addressA);
        await h.controller.removeViewer('mac-1');

        await joinFrom('mac-2', addressB);

        expect(h.server.dismissed.containsKey('mac-2'), isFalse);
        expect(h.controller.viewerCount, 1);
        expect(h.camera.isOpen, isTrue);
      });

      test('有別人在看時被擋的加入：不影響正在看的人', () async {
        await joinFrom('mac-1', addressA);
        await joinFrom('mac-2', addressB);
        await h.controller.removeViewer('mac-1');

        await joinFrom('mac-again', addressA);

        expect(h.controller.viewers.map((viewer) => viewer.id), ['mac-2']);
        expect(h.links[1].closed, isFalse);
        expect(h.server.dismissed.containsKey('mac-2'), isFalse);
        expect(h.camera.isOpen, isTrue);
      });

      test('同一個位址有兩位在看、請出去一位：另一位繼續看', () async {
        await joinFrom('mac-1', addressA, name: '阿明');
        await joinFrom('mac-2', addressA, name: '小華');

        await h.controller.removeViewer('mac-1');

        expect(h.server.dismissed, {'mac-1': ByeReason.removed});
        expect(h.controller.viewers, [(id: 'mac-2', name: '小華')]);
        expect(h.links[1].closed, isFalse);
        expect(h.camera.isOpen, isTrue);
      });

      test('同一個位址有兩位在看、請出去一位：那個位址之後新來的加入被拒絕', () async {
        await joinFrom('mac-1', addressA);
        await joinFrom('mac-2', addressA);
        await h.controller.removeViewer('mac-1');

        await joinFrom('mac-3', addressA);

        expect(h.server.dismissed['mac-3'], ByeReason.removed);
        expect(h.controller.viewerCount, 1);
      });

      test('同一個位址留下來的那一位，換連線照樣接得回來', () async {
        await joinFrom('mac-1', addressA, session: 's1');
        await joinFrom('mac-2', addressA, session: 's2');
        await h.controller.removeViewer('mac-1');

        h.server.addresses['new-socket'] = addressA;
        h.server.receive('new-socket', const ResumeMessage(session: 's2'));
        await pumpEventQueue();

        expect(h.server.adopted.single, (
          viewerId: 'mac-2',
          from: 'new-socket',
        ));
        expect(h.server.dismissed, {'mac-1': ByeReason.removed});
      });

      test('版本不同的照舊先回版本不同', () async {
        await joinFrom('mac-1', addressA);
        await h.controller.removeViewer('mac-1');

        h.server.addresses['mac-old'] = addressA;
        await h.join('mac-old', protocol: 999);

        expect(h.server.dismissed['mac-old'], ByeReason.versionMismatch);
      });

      test('按「不給看了」之後，被請出去的位址仍然被擋', () async {
        await joinFrom('mac-1', addressA);
        await joinFrom('mac-2', addressB);
        await h.controller.removeViewer('mac-1');
        await h.controller.stopShowing();

        await joinFrom('mac-again', addressA);

        expect(h.server.dismissed['mac-again'], ByeReason.removed);
        expect(h.controller.viewerCount, 0);
        expect(h.camera.isOpen, isFalse);
      });

      test('按「不給看了」之後，沒被請出去的位址可以再加入', () async {
        await joinFrom('mac-1', addressA);
        await joinFrom('mac-2', addressB);
        await h.controller.removeViewer('mac-1');
        await h.controller.stopShowing();

        await joinFrom('mac-2-again', addressB);

        expect(h.controller.viewerCount, 1);
      });

      test('撤銷註冊再註冊之後不擋了', () async {
        await joinFrom('mac-1', addressA);
        await h.controller.removeViewer('mac-1');
        await h.controller.unregister();
        await h.controller.register('教室白板');
        h.server.dismissed.clear();

        await joinFrom('mac-again', addressA);

        expect(h.server.dismissed, isEmpty);
        expect(h.controller.viewerCount, 1);
        expect(h.camera.isOpen, isTrue);
      });
    });

    group('送出加入就斷線，想躲過位址檢查', () {
      /// 請出去一位之後，從同一個位址來一條連線：它送出加入，但輪到處理時
      /// 連線已經不在（問不到位址）。
      Future<void> removedThenGhostJoin({bool othersWatching = false}) async {
        await joinFrom('mac-1', addressA, session: 's1');
        if (othersWatching) await joinFrom('mac-2', addressB, session: 's2');
        await h.controller.removeViewer('mac-1');
        h.server.gone.add('ghost');
        h.server.receive('ghost', const JoinMessage(session: '偷來的'));
        await pumpEventQueue();
      }

      test('沒有開鏡頭', () async {
        await removedThenGhostJoin();

        expect(h.camera.isOpen, isFalse);
        expect(h.camera.openCount, 1, reason: '只有原本那一次加入開過鏡頭');
      });

      test('沒有建視訊連線，也沒送連線資訊給它', () async {
        await removedThenGhostJoin();

        expect(h.links, hasLength(1));
        expect(h.server.sent['ghost'], isNull);
      });

      test('不算一位鄉民端：人數不變、不在清單裡，看板仍在等候', () async {
        await removedThenGhostJoin();

        expect(h.controller.viewerCount, 0);
        expect(h.controller.viewers, isEmpty);
        expect(h.controller.state, BoardState.waiting);
      });

      test('不去結束一條已經不在的連線', () async {
        await removedThenGhostJoin();

        expect(h.server.dismissed.containsKey('ghost'), isFalse);
      });

      test('之後從被擋的位址開新連線、拿那個代號來接回：不接，告訴它是被請出去的', () async {
        await removedThenGhostJoin();

        h.server.addresses['new-socket'] = addressA;
        h.server.receive('new-socket', const ResumeMessage(session: '偷來的'));
        await pumpEventQueue();

        expect(h.server.adopted, isEmpty);
        expect(h.server.dismissed['new-socket'], ByeReason.removed);
      });

      test('接回被拒之後還是看不到畫面：鏡頭沒開、沒有連線資訊、人數是 0', () async {
        await removedThenGhostJoin();

        h.server.addresses['new-socket'] = addressA;
        h.server.receive('new-socket', const ResumeMessage(session: '偷來的'));
        await pumpEventQueue();

        expect(h.camera.isOpen, isFalse);
        expect(h.links, hasLength(1));
        expect(h.server.sent['new-socket'], isNull);
        expect(h.server.sent['ghost'], isNull);
        expect(h.controller.viewerCount, 0);
      });

      test('有別人在看時這樣做：別人不受影響，它也接不回來', () async {
        await removedThenGhostJoin(othersWatching: true);

        h.server.addresses['new-socket'] = addressA;
        h.server.receive('new-socket', const ResumeMessage(session: '偷來的'));
        await pumpEventQueue();

        expect(h.server.adopted, isEmpty);
        expect(h.controller.viewers.map((viewer) => viewer.id), ['mac-2']);
        expect(h.links, hasLength(2));
        expect(h.links[1].closed, isFalse);
        expect(h.server.dismissed.containsKey('mac-2'), isFalse);
      });

      test('前面有別人的加入還在處理、排隊時它就斷線了：輪到它時不處理，之後也接不回來', () async {
        await joinFrom('mac-1', addressA);
        await h.controller.removeViewer('mac-1');
        // 別人的加入正在開鏡頭，後面的訊息都排著。
        h.camera.openGate = Completer<void>();
        h.server.addresses['mac-2'] = addressB;
        h.server.receive('mac-2', const JoinMessage());
        await pumpEventQueue();
        h.server.addresses['ghost'] = addressA;
        h.server.receive('ghost', const JoinMessage(session: '偷來的'));
        // 真的伺服器在連線斷掉之後就問不到位址了。
        h.server.addresses.remove('ghost');
        h.server.drop('ghost');
        h.camera.openGate!.complete();
        await pumpEventQueue();

        h.server.addresses['new-socket'] = addressA;
        h.server.receive('new-socket', const ResumeMessage(session: '偷來的'));
        await pumpEventQueue();

        expect(h.server.adopted, isEmpty);
        expect(h.server.dismissed['new-socket'], ByeReason.removed);
        expect(h.controller.viewers.map((viewer) => viewer.id), ['mac-2']);
        expect(h.links, hasLength(2), reason: '只有 mac-1 和 mac-2 各一條');
        expect(h.server.sent['ghost'], isNull);
      });

      test('過了等它接回的期限也不會出事：沒有多結束誰，鏡頭還是關著', () {
        fakeAsync((async) {
          registerFresh(async);
          h.server.addresses['mac-1'] = addressA;
          h.server.receive('mac-1', const JoinMessage());
          async.flushMicrotasks();
          h.controller.removeViewer('mac-1');
          async.flushMicrotasks();

          h.server.receive('ghost', const JoinMessage(session: '偷來的'));
          h.server.drop('ghost');
          async.elapse(const Duration(seconds: 60));

          expect(h.server.dismissed, {'mac-1': ByeReason.removed});
          expect(h.camera.isOpen, isFalse);
          expect(h.controller.viewerCount, 0);
        });
      });
    });

    group('開著「需要配對碼」', () {
      Future<void> joinWith(
        String viewerId,
        String address,
        String code,
      ) async {
        h.server.addresses[viewerId] = address;
        h.server.receive(viewerId, JoinMessage(name: '阿明', code: code));
        await pumpEventQueue();
      }

      setUp(() async {
        h.controller.setPairing(true);
        await joinWith('mac-1', addressA, '12345678');
        await h.controller.removeViewer('mac-1');
      });

      test('被擋的位址帶對的配對碼也不收', () async {
        await joinWith('mac-again', addressA, '12345678');

        expect(h.server.dismissed['mac-again'], ByeReason.removed);
        expect(h.controller.viewerCount, 0);
      });

      test('被擋的位址帶錯的配對碼：回的是被請出去，不是配對碼不對', () async {
        await joinWith('mac-again', addressA, '00000000');

        expect(h.server.dismissed['mac-again'], ByeReason.removed);
      });

      test('被擋的位址沒帶配對碼：回的是被請出去，不是請它輸入配對碼', () async {
        await joinWith('mac-again', addressA, '');

        expect(h.server.dismissed['mac-again'], ByeReason.removed);
      });

      test('被擋的位址帶錯的配對碼不累計錯誤次數：別人帶對了照常加入', () async {
        for (var i = 0; i < 15; i++) {
          await joinWith('guess-$i', addressA, '00000000');
        }

        await joinWith('mac-2', addressB, h.controller.pairingCode!);

        expect(h.server.dismissed.containsKey('mac-2'), isFalse);
        expect(h.controller.viewerCount, 1);
      });

      test('沒被擋的位址帶錯的配對碼照舊回配對碼不對', () async {
        await joinWith('mac-2', addressB, '00000000');

        expect(h.server.dismissed['mac-2'], ByeReason.pairingWrong);
      });
    });

    group('不知道位址', () {
      test('照樣請得出去', () async {
        await h.join('mac-1', name: '阿明');
        await h.join('mac-2', name: '小華');

        await h.controller.removeViewer('mac-1');

        expect(h.server.dismissed, {'mac-1': ByeReason.removed});
        expect(h.links[0].closed, isTrue);
        expect(h.controller.viewers, [(id: 'mac-2', name: '小華')]);
      });

      test('之後其他不知道位址的人照常加入，不會全部被擋', () async {
        await h.join('mac-1');
        await h.controller.removeViewer('mac-1');

        await h.join('mac-2');

        expect(h.server.dismissed.containsKey('mac-2'), isFalse);
        expect(h.controller.viewerCount, 1);
      });

      test('之後不知道位址的連線拿不認得的代號來接回：照舊說不給看了', () async {
        await h.join('mac-1', session: 's1');
        await h.controller.removeViewer('mac-1');

        h.server.receive('new-socket', const ResumeMessage(session: 's1'));
        await pumpEventQueue();

        expect(h.server.dismissed['new-socket'], ByeReason.boardStopped);
      });

      test('有位址的人照常加入', () async {
        await h.join('mac-1');
        await h.controller.removeViewer('mac-1');

        await joinFrom('mac-2', addressA);

        expect(h.controller.viewerCount, 1);
      });
    });

    group('按的時機不對', () {
      test('對同一位連按兩次：第二次什麼都不做，不出錯', () async {
        await joinFrom('mac-1', addressA);
        await joinFrom('mac-2', addressB);
        await h.controller.removeViewer('mac-1');
        h.server.dismissed.clear();

        await h.controller.removeViewer('mac-1');

        expect(h.server.dismissed, isEmpty);
        expect(h.controller.viewerCount, 1);
        expect(h.links[1].closed, isFalse);
        expect(h.camera.isOpen, isTrue);
      });

      test('還沒等第一次做完就再按一次：只請出去一次，不出錯', () async {
        await joinFrom('mac-1', addressA);
        await joinFrom('mac-2', addressB);

        await Future.wait([
          h.controller.removeViewer('mac-1'),
          h.controller.removeViewer('mac-1'),
        ]);

        expect(h.server.dismissed, {'mac-1': ByeReason.removed});
        expect(h.controller.viewerCount, 1);
        expect(h.links[1].closed, isFalse);
      });

      test('不在看的編號：什麼都不做', () async {
        await joinFrom('mac-1', addressA);

        await h.controller.removeViewer('stranger');

        expect(h.server.dismissed, isEmpty);
        expect(h.controller.viewerCount, 1);
        expect(h.links.single.closed, isFalse);
        expect(h.camera.isOpen, isTrue);
      });

      test('不在看的編號：它的位址不會被記成被擋', () async {
        await joinFrom('mac-1', addressA);
        h.server.addresses['stranger'] = addressB;

        await h.controller.removeViewer('stranger');
        await joinFrom('mac-2', addressB);

        expect(h.server.dismissed, isEmpty);
        expect(h.controller.viewerCount, 2);
      });

      test('已經自己離開的人：什麼都不做，它的位址之後還能加入', () async {
        await joinFrom('mac-1', addressA);
        h.server.receive('mac-1', const ByeMessage(ByeReason.viewerLeft));
        await pumpEventQueue();

        await h.controller.removeViewer('mac-1');
        await joinFrom('mac-again', addressA);

        expect(h.server.dismissed, isEmpty);
        expect(h.controller.viewerCount, 1);
      });

      test('沒註冊時按：什麼都不做，不出錯', () async {
        await h.controller.unregister();

        await h.controller.removeViewer('mac-1');

        expect(h.server.dismissed, isEmpty);
        expect(h.controller.state, BoardState.unregistered);
      });

      test('它的加入還沒做完就按：排在加入後面，做完加入再請出去', () async {
        await h.controller.unregister();
        await h.controller.register('教室白板');
        h.camera.openGate = Completer<void>();
        h.server.addresses['mac-1'] = addressA;
        h.server.receive('mac-1', const JoinMessage());
        await pumpEventQueue();

        final removing = h.controller.removeViewer('mac-1');
        h.camera.openGate!.complete();
        await removing;

        expect(h.server.dismissed, {'mac-1': ByeReason.removed});
        expect(h.controller.viewerCount, 0);
        expect(h.links.single.closed, isTrue);
        expect(h.camera.isOpen, isFalse);
      });

      test('請出去之後馬上按「不給看了」：被請出去的那位收到的原因不會被改掉', () async {
        await joinFrom('mac-1', addressA);
        await joinFrom('mac-2', addressB);

        await Future.wait([
          h.controller.removeViewer('mac-1'),
          h.controller.stopShowing(),
        ]);

        expect(h.server.dismissed, {
          'mac-1': ByeReason.removed,
          'mac-2': ByeReason.boardStopped,
        });
        expect(h.camera.isOpen, isFalse);
      });
    });

    group('跟換連線接回有關的', () {
      test('被請出去的人拿原本的代號來接回：告訴它是被請出去的，不接', () async {
        await joinFrom('mac-1', addressA, session: 's1');
        await joinFrom('mac-2', addressB, session: 's2');
        await h.controller.removeViewer('mac-1');

        h.server.addresses['new-socket'] = addressA;
        h.server.receive('new-socket', const ResumeMessage(session: 's1'));
        await pumpEventQueue();

        expect(h.server.dismissed['new-socket'], ByeReason.removed);
        expect(h.server.adopted, isEmpty);
        expect(h.controller.viewers.map((viewer) => viewer.id), ['mac-2']);
      });

      test('被擋的位址拿根本不存在的代號來接回：也是被請出去', () async {
        await joinFrom('mac-1', addressA, session: 's1');
        await h.controller.removeViewer('mac-1');

        h.server.addresses['new-socket'] = addressA;
        h.server.receive('new-socket', const ResumeMessage(session: '亂編的'));
        await pumpEventQueue();

        expect(h.server.dismissed['new-socket'], ByeReason.removed);
      });

      test('別的位址拿被請出去那位的代號來接回：不接，照舊說不給看了', () async {
        await joinFrom('mac-1', addressA, session: 's1');
        await joinFrom('mac-2', addressB, session: 's2');
        await h.controller.removeViewer('mac-1');

        h.server.addresses['new-socket'] = '192.168.43.99';
        h.server.receive('new-socket', const ResumeMessage(session: 's1'));
        await pumpEventQueue();

        expect(h.server.dismissed['new-socket'], ByeReason.boardStopped);
        expect(h.server.adopted, isEmpty);
        expect(h.controller.viewerCount, 1);
      });

      test('版本不同的接回照舊先回版本不同', () async {
        await joinFrom('mac-1', addressA, session: 's1');
        await h.controller.removeViewer('mac-1');

        h.server.addresses['new-socket'] = addressA;
        h.server.receive(
          'new-socket',
          const ResumeMessage(session: 's1', protocol: 999),
        );
        await pumpEventQueue();

        expect(h.server.dismissed['new-socket'], ByeReason.versionMismatch);
      });

      test('撤銷註冊再註冊之後，原本被擋的位址來接回：照舊說不給看了', () async {
        await joinFrom('mac-1', addressA, session: 's1');
        await h.controller.removeViewer('mac-1');
        await h.controller.unregister();
        await h.controller.register('教室白板');

        h.server.addresses['new-socket'] = addressA;
        h.server.receive('new-socket', const ResumeMessage(session: 's1'));
        await pumpEventQueue();

        expect(h.server.dismissed['new-socket'], ByeReason.boardStopped);
      });

      test('換連線接回之後位址變了：請出去時擋的是現在的位址', () async {
        await joinFrom('mac-1', addressA, session: 's1');
        h.server.receive('new-socket', const ResumeMessage(session: 's1'));
        await pumpEventQueue();
        // 真的伺服器在接回之後，這位鄉民端的位址就是新連線的位址。
        h.server.addresses['mac-1'] = addressB;

        await h.controller.removeViewer('mac-1');
        await joinFrom('mac-again', addressB);

        expect(h.server.dismissed['mac-again'], ByeReason.removed);
      });

      test('換連線接回之後位址變了：原本的位址沒有被擋', () async {
        await joinFrom('mac-1', addressA, session: 's1');
        h.server.receive('new-socket', const ResumeMessage(session: 's1'));
        await pumpEventQueue();
        h.server.addresses['mac-1'] = addressB;

        await h.controller.removeViewer('mac-1');
        await joinFrom('mac-other', addressA);

        expect(h.server.dismissed.containsKey('mac-other'), isFalse);
        expect(h.controller.viewerCount, 1);
      });

      test('連線斷著、還在等它接回時請出去：用加入時的位址擋', () {
        fakeAsync((async) {
          registerFresh(async);
          h.server.addresses['mac-1'] = addressA;
          h.server.receive('mac-1', const JoinMessage(session: 's1'));
          async.flushMicrotasks();
          h.server.receive('mac-1', const AnswerMessage(sdp: 'v=0'));
          async.flushMicrotasks();
          h.server.drop('mac-1');
          // 連線斷了，伺服器已經問不到它的位址。
          h.server.addresses.remove('mac-1');
          async.elapse(const Duration(seconds: 2));
          expect(h.controller.viewerCount, 1, reason: '還在等它接回來');

          h.controller.removeViewer('mac-1');
          async.flushMicrotasks();
          h.server.addresses['mac-again'] = addressA;
          h.server.receive('mac-again', const JoinMessage(session: 's9'));
          async.flushMicrotasks();

          expect(h.controller.viewerCount, 0);
          expect(h.server.dismissed['mac-again'], ByeReason.removed);
          expect(h.camera.isOpen, isFalse);
        });
      });

      test('換連線接回後位址變了、之後連線又斷著時請出去：擋的是接回時的位址', () {
        fakeAsync((async) {
          registerFresh(async);
          h.server.addresses['mac-1'] = addressA;
          h.server.receive('mac-1', const JoinMessage(session: 's1'));
          async.flushMicrotasks();
          h.server.receive('mac-1', const AnswerMessage(sdp: 'v=0'));
          async.flushMicrotasks();
          // 接回之後，伺服器回報的是新連線的位址。
          h.server.addresses['mac-1'] = addressB;
          h.server.receive('new-socket', const ResumeMessage(session: 's1'));
          async.flushMicrotasks();
          h.server.drop('mac-1');
          h.server.addresses.remove('mac-1');
          async.elapse(const Duration(seconds: 2));

          h.controller.removeViewer('mac-1');
          async.flushMicrotasks();
          h.server.addresses['mac-again'] = addressB;
          h.server.receive('mac-again', const JoinMessage());
          async.flushMicrotasks();

          expect(h.server.dismissed['mac-again'], ByeReason.removed);
        });
      });

      test('連線斷著時被請出去，之後它來接回：告訴它是被請出去的', () {
        fakeAsync((async) {
          registerFresh(async);
          h.server.addresses['mac-1'] = addressA;
          h.server.receive('mac-1', const JoinMessage(session: 's1'));
          async.flushMicrotasks();
          h.server.receive('mac-1', const AnswerMessage(sdp: 'v=0'));
          async.flushMicrotasks();
          h.server.drop('mac-1');
          h.server.addresses.remove('mac-1');
          async.flushMicrotasks();
          h.controller.removeViewer('mac-1');
          async.flushMicrotasks();

          h.server.addresses['new-socket'] = addressA;
          h.server.receive('new-socket', const ResumeMessage(session: 's1'));
          async.elapse(const Duration(seconds: 30));

          expect(h.server.dismissed['new-socket'], ByeReason.removed);
          expect(h.server.adopted, isEmpty);
          expect(h.controller.viewerCount, 0);
        });
      });
    });

    group('跟時間有關的', () {
      test('被請出去的人本來還沒回覆連線資訊：之後不會再被結束一次、原因不會被改掉', () {
        fakeAsync((async) {
          registerFresh(async);
          for (final (id, address) in [
            ('mac-1', addressA),
            ('mac-2', addressB),
          ]) {
            h.server.addresses[id] = address;
            h.server.receive(id, const JoinMessage());
            async.flushMicrotasks();
          }
          h.server.receive('mac-2', const AnswerMessage(sdp: 'v=0'));
          async.flushMicrotasks();

          h.controller.removeViewer('mac-1');
          async.elapse(const Duration(seconds: 60));

          expect(h.server.dismissed, {'mac-1': ByeReason.removed});
          expect(h.controller.viewerCount, 1);
          expect(h.camera.isOpen, isTrue);
        });
      });

      test('被請出去的人的視訊連線之後才回報斷線：不影響其他人', () {
        fakeAsync((async) {
          registerFresh(async);
          for (final (id, address, session) in [
            ('mac-1', addressA, 's1'),
            ('mac-2', addressB, 's2'),
          ]) {
            h.server.addresses[id] = address;
            h.server.receive(id, JoinMessage(session: session));
            async.flushMicrotasks();
            h.server.receive(id, const AnswerMessage(sdp: 'v=0'));
            async.flushMicrotasks();
          }

          h.controller.removeViewer('mac-1');
          async.flushMicrotasks();
          h.links[0].lose();
          async.elapse(const Duration(seconds: 60));

          expect(h.server.dismissed, {'mac-1': ByeReason.removed});
          expect(h.controller.viewerCount, 1);
          expect(h.links[1].closed, isFalse);
        });
      });

      test('被請出去的人的連線之後才通報斷線：不影響其他人', () {
        fakeAsync((async) {
          registerFresh(async);
          for (final (id, address, session) in [
            ('mac-1', addressA, 's1'),
            ('mac-2', addressB, 's2'),
          ]) {
            h.server.addresses[id] = address;
            h.server.receive(id, JoinMessage(session: session));
            async.flushMicrotasks();
            h.server.receive(id, const AnswerMessage(sdp: 'v=0'));
            async.flushMicrotasks();
          }

          h.controller.removeViewer('mac-1');
          async.flushMicrotasks();
          h.server.drop('mac-1');
          async.elapse(const Duration(seconds: 60));

          expect(h.server.dismissed, {'mac-1': ByeReason.removed});
          expect(h.controller.viewerCount, 1);
          expect(h.camera.isOpen, isTrue);
        });
      });

      test('過了很久，被請出去的位址還是被擋（不會自己解除）', () {
        fakeAsync((async) {
          registerFresh(async);
          h.server.addresses['mac-1'] = addressA;
          h.server.receive('mac-1', const JoinMessage());
          async.flushMicrotasks();
          h.controller.removeViewer('mac-1');
          async.elapse(const Duration(hours: 1));

          h.server.addresses['mac-again'] = addressA;
          h.server.receive('mac-again', const JoinMessage());
          async.flushMicrotasks();

          expect(h.server.dismissed['mac-again'], ByeReason.removed);
        });
      });
    });
  });
}
