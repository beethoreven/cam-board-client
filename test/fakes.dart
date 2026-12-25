import 'dart:async';
import 'dart:typed_data';

import 'package:cam_board_client/board_controller.dart';
import 'package:cam_board_client/services/background_keeper.dart';
import 'package:cam_board_client/services/board_advertiser.dart';
import 'package:cam_board_client/services/board_alerts.dart';
import 'package:cam_board_client/services/camera_source.dart';
import 'package:cam_board_client/services/name_store.dart';
import 'package:cam_board_client/services/screen_awake.dart';
import 'package:cam_board_client/services/signal_server.dart';
import 'package:cam_board_client/services/viewer_link.dart';
import 'package:cam_board_core/cam_board_core.dart';
import 'package:flutter/widgets.dart';

class FakeAdvertiser implements BoardAdvertiser {
  bool failOnStart = false;
  String? advertisedName;
  int? advertisedPort;

  bool get isAdvertising => advertisedName != null;

  void Function(String message)? _onProblem;

  @override
  set onProblem(void Function(String message)? handler) => _onProblem = handler;

  /// 模擬廣播途中出問題。
  void emitProblem(String message) => _onProblem?.call(message);

  @override
  Future<void> start({required String name, required int port}) async {
    if (failOnStart) throw Exception('廣播失敗');
    advertisedName = name;
    advertisedPort = port;
  }

  @override
  Future<void> stop() async {
    advertisedName = null;
    advertisedPort = null;
  }
}

class FakeServer implements SignalServer {
  final _messages = StreamController<ViewerMessage>.broadcast(sync: true);
  final _disconnections = StreamController<String>.broadcast(sync: true);
  bool failOnStart = false;
  bool running = false;

  /// 送給每個鄉民端的訊息，照順序記下來。
  final Map<String, List<SignalMessage>> sent = {};

  /// 被看板端主動結束的鄉民端，以及結束的原因。
  final Map<String, ByeReason> dismissed = {};

  @override
  Stream<ViewerMessage> get messages => _messages.stream;

  @override
  Stream<String> get disconnections => _disconnections.stream;

  /// 模擬某個鄉民端送來一則訊息。
  void receive(String viewerId, SignalMessage message) =>
      _messages.add((viewerId: viewerId, message: message));

  /// 每個鄉民端是從哪個位址連進來的；沒設定的當成不知道（空字串）。
  final Map<String, String> addresses = {};

  @override
  String addressOf(String viewerId) => addresses[viewerId] ?? '';

  /// 連線已經不在的鄉民端（斷線，或被看板端結束）。
  final Set<String> gone = {};

  @override
  bool isConnected(String viewerId) => !gone.contains(viewerId);

  /// 模擬某個鄉民端的連線斷了。
  void drop(String viewerId) {
    gone.add(viewerId);
    _disconnections.add(viewerId);
  }

  @override
  Future<int> start({required String boardName}) async {
    if (failOnStart) throw Exception('開不了伺服器');
    running = true;
    return 47800;
  }

  @override
  void send(String viewerId, SignalMessage message) =>
      sent.putIfAbsent(viewerId, () => []).add(message);

  /// 送給每個鄉民端的二進位資料（照片），照順序記下來。
  final Map<String, List<Uint8List>> sentBytes = {};

  @override
  void sendBytes(String viewerId, Uint8List bytes) =>
      sentBytes.putIfAbsent(viewerId, () => []).add(bytes);

  @override
  Future<void> dismiss(String viewerId, ByeReason reason) async {
    dismissed[viewerId] = reason;
    onDismiss?.call(viewerId);
    await dismissGate?.future;
  }

  /// 有鄉民端被結束的那一刻要做的事，用來看那時候別的東西是什麼狀態。
  void Function(String viewerId)? onDismiss;

  /// 結束鄉民端時卡在這裡，模擬對方連著卻不收資料。null 時馬上做完。
  Completer<void>? dismissGate;

  /// 開始觀看的鄉民端，照順序。
  final List<String> watching = [];

  /// 設成 true 時模擬看的人已經滿了。
  bool full = false;

  @override
  bool startWatching(String viewerId) {
    if (full) return false;
    watching.add(viewerId);
    return true;
  }

  /// 接回的紀錄：哪一條新連線接手了哪一位鄉民端。
  final List<({String viewerId, String from})> adopted = [];

  @override
  void adopt({required String viewerId, required String from}) =>
      adopted.add((viewerId: viewerId, from: from));

  @override
  Future<void> stop() async => running = false;
}

class FakeNameStore implements NameStore {
  FakeNameStore([this.saved]);

  String? saved;

  @override
  Future<String?> load() async => saved;

  @override
  Future<void> save(String name) async => saved = name;
}

class FakeCamera implements CameraSource {
  bool permissionDenied = false;
  bool failOnOpen = false;

  /// 模擬這支手機的鏡頭不支援縮放、對焦、切換。
  bool controlsUnsupported = false;
  int switchCount = 0;

  /// 模擬這支手機不能直接設定對焦距離。
  bool distanceUnsupported = false;

  /// 鏡頭對焦鎖住時回報的距離。
  double? reportedDistance = 2.5;

  /// 套用過的每一組設定，照順序。
  final List<({double zoom, FocusCommand focus})> applied = [];

  /// 預覽畫面的寬高比；null 模擬還沒有畫面。
  @override
  double? previewAspectRatio;

  /// 下一次對焦要等這個完成才回報，用來模擬對焦要花時間。用過一次就清掉。
  Completer<void>? nextFocusGate;

  /// 拍照時回傳的畫面（4×2，要轉 90 度才是正的）；設成 null 模擬拍照失敗。
  RawFrame? frame = RawFrame(
    width: 4,
    height: 2,
    rotation: 90,
    i420: Uint8List.fromList([1, 2, 3, 4, 5, 6, 7, 8, 9, 10, 11, 12]),
  );
  int captureCount = 0;

  List<double> get zooms => [for (final a in applied) a.zoom];
  List<FocusCommand> get focuses => [for (final a in applied) a.focus];

  /// 對焦的每一步，不含「對好焦之後自動補上的固定距離」（緊接在 [HoldFocus]
  /// 或 [PointFocus] 後面的 [DistanceFocus]）。
  List<FocusCommand> get focusSteps => [
    for (var i = 0; i < applied.length; i++)
      if (!(applied[i].focus is DistanceFocus &&
          i > 0 &&
          (applied[i - 1].focus is HoldFocus ||
              applied[i - 1].focus is PointFocus)))
        applied[i].focus,
  ];

  @override
  bool isOpen = false;

  @override
  Future<void> ensurePermission() async {
    await permissionGate?.future;
    if (permissionDenied) throw Exception('使用者拒絕相機權限');
  }

  /// 確認權限要等這個完成，用來模擬註冊停在半路。null 時馬上回來。
  Completer<void>? permissionGate;

  /// 開鏡頭要等這個完成，用來模擬開鏡頭要花時間。null 時馬上開好。
  Completer<void>? openGate;

  /// 鏡頭實際被開了幾次。
  int openCount = 0;

  @override
  Future<void> open() async {
    if (failOnOpen) throw Exception('鏡頭開不了');
    if (isOpen) return;
    openCount++;
    await openGate?.future;
    isOpen = true;
    sending = true;
  }

  /// 畫面有沒有在送出去。每次開鏡頭都會恢復。
  bool sending = false;

  /// 模擬相機服務出錯，鏡頭關不掉。
  bool failOnClose = false;

  @override
  void stopSending() => sending = false;

  @override
  Future<void> close() async {
    if (failOnClose) throw Exception('鏡頭關不掉');
    isOpen = false;
    sending = false;
  }

  @override
  Future<void> switchCamera() async {
    _failIfUnsupported();
    switchCount++;
  }

  @override
  Future<CameraOutcome> apply({
    required double zoom,
    required FocusCommand focus,
  }) async {
    _failIfUnsupported();
    applied.add((zoom: zoom, focus: focus));
    final locked = reportedDistance;
    final gate = nextFocusGate;
    nextFocusGate = null;
    if (gate != null) await gate.future;
    return switch (focus) {
      ContinuousFocus() => const CameraOutcome(),
      DistanceFocus() when distanceUnsupported => const CameraOutcome(
        distanceSupported: false,
      ),
      DistanceFocus(:final distance) => CameraOutcome(lockedDistance: distance),
      HoldFocus() || PointFocus() => CameraOutcome(lockedDistance: locked),
    };
  }

  @override
  Future<RawFrame> captureFrame() async {
    captureCount++;
    final data = frame;
    if (data == null) throw Exception('拍照失敗');
    return data;
  }

  void _failIfUnsupported() {
    if (controlsUnsupported) throw Exception('這支手機的鏡頭不支援');
  }

  @override
  Widget buildPreview() =>
      const ColoredBox(color: Color(0xFF222222), child: SizedBox.expand());
}

class FakeLink implements ViewerLink {
  void Function(CandidateMessage)? _onCandidate;
  void Function()? _onCandidatesDone;
  void Function()? _onLost;
  String? answer;
  final List<CandidateMessage> candidates = [];
  bool closed = false;

  @override
  set onCandidate(void Function(CandidateMessage) handler) =>
      _onCandidate = handler;

  @override
  set onLost(void Function() handler) => _onLost = handler;

  /// 模擬這條連線找到一條網路路徑。
  void emitCandidate(CandidateMessage candidate) =>
      _onCandidate?.call(candidate);

  @override
  set onCandidatesDone(void Function() handler) => _onCandidatesDone = handler;

  /// 模擬這條連線的網路路徑全部找完了。
  void emitCandidatesDone() => _onCandidatesDone?.call();

  /// 模擬這條連線中斷。
  void lose() => _onLost?.call();

  @override
  Future<String> createOffer() async => 'offer-sdp';

  @override
  Future<void> acceptAnswer(String sdp) async => answer = sdp;

  @override
  Future<void> addCandidate(CandidateMessage candidate) async =>
      candidates.add(candidate);

  /// 還有沒有在把畫面送給這個鄉民端。
  bool sending = true;

  @override
  void stopSending() => sending = false;

  /// 關連線要等這個完成，用來模擬關不掉。null 時馬上關好。
  Completer<void>? closeGate;

  @override
  Future<void> close() async {
    sending = false;
    await closeGate?.future;
    closed = true;
  }
}

class FakeScreenAwake implements ScreenAwake {
  bool enabled = false;

  @override
  Future<void> enable() async => enabled = true;

  @override
  Future<void> disable() async => enabled = false;
}

class FakeBackgroundKeeper implements BackgroundKeeper {
  bool running = false;
  bool failOnStart = false;

  @override
  Future<void> start() async {
    if (failOnStart) throw StateError('前景服務開不起來');
    running = true;
  }

  @override
  Future<void> stop() async => running = false;
}

/// 記下發過哪些通知。
class FakeAlerts implements BoardAlerts {
  /// 發過的，照順序：'joined 阿明'、'clear'、'unregistered 原因'。
  final List<String> log = [];

  /// 「有人正在看」的那一則現在還在不在通知列上。
  bool get viewerShown {
    final relevant = log.where(
      (l) => l.startsWith('joined') || l.startsWith('clear'),
    );
    return relevant.isNotEmpty && relevant.last.startsWith('joined');
  }

  void Function()? _onStopShowing;

  /// 模擬使用者在通知上按了「不給看了」。
  void pressStopShowing() => _onStopShowing?.call();

  @override
  Future<void> viewerJoined(String name) async => log.add('joined $name');

  @override
  Future<void> clearViewers() async => log.add('clear');

  @override
  Future<void> autoUnregistered(String why) async =>
      log.add('unregistered $why');

  @override
  set onStopShowing(void Function()? handler) => _onStopShowing = handler;
}

/// 一組假服務，加上用它們建好的 [BoardController]。
class Harness {
  final advertiser = FakeAdvertiser();
  final server = FakeServer();
  final camera = FakeCamera();
  final awake = FakeScreenAwake();
  final background = FakeBackgroundKeeper();
  final alerts = FakeAlerts();
  FakeNameStore store = FakeNameStore();
  String? lanAddress = '192.168.43.1';

  /// 同時還連著的其他區域網路的位址。
  List<String> otherAddresses = [];

  /// 經過的時間。null 時用真的時間；用假時鐘的測試要自己給。
  Duration Function()? elapsed;
  bool failOnCreateLink = false;

  /// 建立過的視訊連線，照建立順序。
  final List<FakeLink> links = [];

  /// 鄉民端加入後最多等多久它回覆連線資訊。
  Duration answerTimeout = const Duration(seconds: 10);

  /// 鄉民端的連線斷掉後多久之內還讓它接回來。
  Duration resumeGrace = const Duration(seconds: 10);

  /// 之後每次打開「需要配對碼」會拿到的配對碼，照順序。
  final List<String> pairingCodes = ['12345678', '22222222', '33333333'];

  /// 註冊期間多久重找一次位址。預設不找（零），要測這件事的測試自己設。
  Duration addressRefreshEvery = Duration.zero;

  /// 多久沒有人看就自動撤銷註冊。預設不算（零），要測這件事的測試自己設。
  Duration idleLimit = Duration.zero;

  /// 一張照片多久沒被確認就放棄。
  Duration shotGiveUpAfter = const Duration(seconds: 10);

  late final BoardController controller = BoardController(
    answerTimeout: answerTimeout,
    resumeGrace: resumeGrace,
    shotGiveUpAfter: shotGiveUpAfter,
    newPairingCode: () => pairingCodes.removeAt(0),
    addressRefreshEvery: addressRefreshEvery,
    advertiser: advertiser,
    server: server,
    nameStore: store,
    findAddress: () async => lanAddress,
    camera: camera,
    createLink: () async {
      if (failOnCreateLink) throw Exception('連線建不起來');
      final link = FakeLink();
      links.add(link);
      return link;
    },
    screenAwake: awake,
    background: background,
    alerts: alerts,
    listAddresses: () async => [?lanAddress, ...otherAddresses],
    elapsed: elapsed,
    idleLimit: idleLimit,
  );

  /// 模擬一個鄉民端加入，並等看板端處理完。
  Future<void> join(
    String viewerId, {
    int protocol = protocolVersion,
    String name = '',
    String session = '',
  }) async {
    server.receive(
      viewerId,
      JoinMessage(protocol: protocol, name: name, session: session),
    );
    await pumpEventQueue();
  }

  /// 模擬一個鄉民端加入並開始抄錄。
  Future<void> joinRecording(
    String viewerId, {
    String name = '',
    String session = '',
  }) async {
    await join(viewerId, name: name, session: session);
    server.receive(viewerId, const RecordStartMessage());
    await pumpEventQueue();
  }
}

/// 等所有排隊中的非同步工作做完。
Future<void> pumpEventQueue() => Future<void>.delayed(Duration.zero);
