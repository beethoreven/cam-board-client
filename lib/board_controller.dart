import 'dart:async';

import 'package:cam_board_core/cam_board_core.dart';
import 'package:flutter/foundation.dart';

import 'services/board_advertiser.dart';
import 'services/camera_source.dart';
import 'services/lan_address_finder.dart';
import 'services/name_store.dart';
import 'services/background_keeper.dart';
import 'services/board_alerts.dart';
import 'services/screen_awake.dart';
import 'services/signal_server.dart';
import 'services/viewer_link.dart';

/// 看板端的流程：把 core 的規則（[BoardSession]）接上廣播、連線、鏡頭和儲存。
class BoardController extends ChangeNotifier {
  BoardController({
    required this._advertiser,
    required this._server,
    required this._nameStore,
    required this._findAddress,
    required this._camera,
    required this._createLink,
    required this._screenAwake,
    required this._background,
    this._answerTimeout = answerTimeout,
    this._cameraOpenTimeout = const Duration(seconds: 10),
    this._resumeGrace = resumeGrace,
    this._shotGiveUpAfter = shotGiveUpAfter,
    this._videoRestartGrace = videoRestartGrace,
    this._newPairingCode = newPairingCode,
    this._addressRefreshEvery = const Duration(seconds: 10),
    LanAddressLister? listAddresses,
    this._alerts = const NoAlerts(),
    this._idleLimit = idleLimit,
    Duration Function()? elapsed,
  }) {
    _elapsed = elapsed ?? () => _clock.elapsed;
    _listAddresses = listAddresses ?? () async => [?await _findAddress()];
    _messages = _server.messages.listen(_received);
    _alerts.onStopShowing = stopShowing;
    _disconnections = _server.disconnections.listen(
      (viewerId) => _serial(() {
        debugPrint('鄉民端 $viewerId 的連線斷了');
        return _viewerDropped(viewerId);
      }),
    );
    _advertiser.onProblem = _advertisingProblem;
  }

  final BoardAdvertiser _advertiser;
  final SignalServer _server;
  final NameStore _nameStore;
  final LanAddressFinder _findAddress;
  final CameraSource _camera;
  final ViewerLinkFactory _createLink;
  final ScreenAwake _screenAwake;
  final BackgroundKeeper _background;
  final BoardAlerts _alerts;
  final BoardSession _session = BoardSession();
  final FocusControl _focus = FocusControl();
  final BoardRecorders _recorders = BoardRecorders();

  /// 「需要配對碼」的開關與檢查（規則在 core 的 `pairing.dart`）。
  final PairingGate _pairing = PairingGate();
  final String Function() _newPairingCode;

  /// 從一個固定起點算起的經過時間，給需要時間的規則用。
  late final Duration Function() _elapsed;
  final Stopwatch _clock = Stopwatch()..start();
  final _notices = StreamController<String>.broadcast();
  final Map<String, ViewerLink> _links = {};
  Timer? _tapHoldTimer;

  /// 鄉民端加入之後最多等多久它回覆連線資訊。
  final Duration _answerTimeout;
  final Map<String, Timer> _answerTimers = {};

  /// 開鏡頭最多等多久。相機服務沒回應時不能讓後面的事全部卡住。
  final Duration _cameraOpenTimeout;

  /// 每一次觀看的代號對應到哪一位鄉民端。鄉民端的連線卡住時會開一條新的，
  /// 帶同一個代號接回來（見 core 的 `recovery.dart`）。
  final Map<String, String> _sessions = {};

  /// 每個鄉民端加入時是從哪個位址連進來的。被「請出去」時要記下這個位址；
  /// 那時它的連線可能剛好斷著（還在等它接回），問不到，所以加入時就先記。
  final Map<String, String> _addresses = {};

  /// 鄉民端的連線斷掉之後，這麼久之內還讓它接回來。
  final Duration _resumeGrace;
  final Map<String, Timer> _graceTimers = {};

  /// 鄉民端的視訊連線斷掉之後，等它要求重建最多等多久。
  final Duration _videoRestartGrace;
  final Map<String, Timer> _videoTimers = {};

  /// 一張照片送出後這麼久還沒被確認就放棄。
  final Duration _shotGiveUpAfter;

  /// 每一張等確認的照片各一個「等太久就放棄」的計時，鍵是「鄉民端#照片編號」。
  final Map<String, Timer> _giveUpTimers = {};

  /// 上一張照片的大小，用來在拍之前估計暫存還放不放得下。
  int _lastFrameBytes = 0;

  /// 鄉民端的訊息、斷線、「不給看了」、撤銷註冊，一件做完才做下一件。
  ///
  /// 處理「加入」要開鏡頭、建連線，中間會等好幾次。不排隊的話，等待的空檔裡
  /// 另一個鄉民端加入會讓鏡頭開兩次；同一個鄉民端這時斷線，它的連線會一直留著、
  /// 鏡頭也關不掉。
  ///
  /// 排隊的事不能等對方：任何一位鄉民端都可能連著卻不回應，等它的話後面的
  /// 「不給看了」「撤銷註冊」就輪不到了。所以結束一位鄉民端一律用 [_sayBye]。
  Future<void> _queue = Future.value();

  Future<void> _serial(Future<void> Function() job) {
    final done = _queue.then((_) => job());
    // 一件事出錯不能讓後面的全部不做。
    _queue = done.catchError((Object e) => debugPrint('看板端處理失敗：$e'));
    return _queue;
  }

  /// 每位鄉民端有幾則訊息還在排隊。
  final Map<String, int> _waiting = {};

  /// 每位鄉民端最近要求過幾次重建視訊。
  final Map<String, RateLimit> _restarts = {};

  /// 按了「不給看了」或「撤銷註冊」、還沒輪到做的有幾次，以及要告訴鄉民端的原因。
  /// 這段期間不再替任何人開鏡頭、建連線，反正馬上就要結束了。
  int _stopping = 0;
  ByeReason _stopReason = ByeReason.boardStopped;

  /// 按了「請出去」、還沒輪到做的鄉民端。
  final Set<String> _leaving = {};

  /// 鏡頭剛才關不掉。這時候不能顯示「等候中」。
  bool _cameraStuck = false;

  /// 使用者同意的是哪個網路，以及手機還在不在那裡。
  final NetworkWatch _network = NetworkWatch();
  late final LanAddressLister _listAddresses;

  /// 手機不在（或不只在）使用者同意過的網路上：先不收新的鄉民端。
  bool _networkHeld = false;

  /// 這麼久沒有人看就自動撤銷註冊。
  final Duration _idleLimit;
  Timer? _idleTimer;

  /// 正在進行中的對焦操作數量。這段時間雙指縮放先不動鏡頭（見 [pinchUpdated]）。
  int _focusing = 0;

  /// 第幾次要求對焦。對焦要一兩秒，連點時舊的那次比較晚回報，不能蓋掉新的。
  int _focusRequest = 0;
  int _lastShotId = 0;

  /// 送出去、還沒回報收到的照片，只用來留紀錄（查「拍照沒反應」時看 logcat）。
  /// 鍵是「鄉民端#照片編號」。
  final Map<String, ({Stopwatch clock, Timer warning})> _shotTraces = {};

  /// 照片送出後這麼久還沒回報收到，就留一筆紀錄。正常情況不到一秒。
  static const _shotSlowAfter = Duration(seconds: 5);
  late final StreamSubscription<ViewerMessage> _messages;
  late final StreamSubscription<String> _disconnections;

  /// 「等候中」代表真的沒有在給任何人看：視訊連線都斷了、鏡頭也關了才算。
  BoardState get state {
    final listed = _session.state;
    return listed == BoardState.waiting && _cameraStuck
        ? BoardState.showing
        : listed;
  }

  /// 註冊時取的名字；沒註冊時是 null。
  String? get boardName => _session.name;

  /// 正在看的鄉民端數量。
  int get viewerCount => _session.viewerCount;

  /// 正在看的鄉民端和它們的名稱，照加入的先後排。畫面用它列出每一位。
  List<({String id, String name})> get viewers => [
    for (final entry in _recorders.names.entries)
      if (_links.containsKey(entry.key)) (id: entry.key, name: entry.value),
  ];

  /// 這位鄉民端的位址的最後一段，例如 `.23`；不知道時是空字串。名單上放在名稱後面，
  /// 因為名稱是對方自己取的，看起來一樣的不一定是同一個人。
  String addressTailOf(String viewerId) =>
      addressTail(_addresses[viewerId] ?? '');

  /// 看板端自己看的鏡頭預覽。
  CameraSource get camera => _camera;

  /// 給鄉民端手動輸入的位址，例如 `192.168.43.1:47800`。
  /// 沒註冊，或手機沒連上任何區域網路時是 null。
  String? get address => _address;
  String? _address;
  int? _port;

  /// 註冊期間多久重找一次位址。手機一直開著這個畫面時換了 Wi-Fi 或開關熱點，
  /// 畫面上的位址要跟著變，鄉民端照著手動輸入才連得上。只是列出網路介面，很省。
  final Duration _addressRefreshEvery;
  Timer? _addressTimer;

  /// 手機連到使用者還沒同意過的網路了，要問他要不要在這裡繼續給人看
  /// （[continueHere]）。回答之前不收新的鄉民端。
  bool get askingNetwork => _networkHeld && _address != null;

  /// App 現在在不在畫面上。不在的時候，有人來看、自動撤銷註冊都要用通知說。
  set foreground(bool on) {
    if (on == _foreground) return;
    _foreground = on;
    if (on) _tell(_alerts.clearViewers());
  }

  bool _foreground = true;

  /// 上一次操作失敗、或自動撤銷註冊的原因，可以直接顯示。沒有時是 null。
  String? get error => _error;
  String? _error;

  /// 正在註冊或撤銷中。這段時間按鈕要停用，避免重複觸發。
  bool get busy => _busy;
  bool _busy = false;

  /// 目前的鏡頭縮放倍率。
  double get zoom => _zoom;
  double _zoom = minZoom;
  double _zoomAtPinchStart = minZoom;

  /// 「需要配對碼」開關。App 每次開啟都是關的；註冊、撤銷註冊不會動到它。
  bool get pairingOn => _pairing.on;

  /// 目前的配對碼，要顯示在畫面上給鄉民端輸入。開關關著時是 null。
  String? get pairingCode => _pairing.code;

  /// 切換「需要配對碼」。每次打開都換一組新的；已經在看的鄉民端不受影響。
  void setPairing(bool on) {
    if (on == _pairing.on) return;
    if (on) {
      _pairing.turnOn(_newPairingCode());
    } else {
      _pairing.turnOff();
    }
    debugPrint('需要配對碼：${on ? '開' : '關'}');
    notifyListeners();
  }

  /// 「自動對焦」開關。每次註冊後都是開的。
  bool get autoFocus => _focus.autoFocus;

  /// 正在拍照（擷取畫面並傳給鄉民端）。這段時間再按拍照不會有作用。
  bool get shooting => _shooting;
  bool _shooting = false;

  /// 要跳出來給使用者看的提示，例如「阿明抄錄了這個內容」。
  Stream<String> get notices => _notices.stream;

  /// 上次用的名字，用來預先填進輸入框。
  Future<String?> loadSavedName() => _nameStore.load();

  /// 註冊看板：檢查名字 → 確認相機權限 → 開始接受連線 → 開始廣播。
  /// 任何一步失敗都會退回未註冊，不會停在一半。
  Future<void> register(String name) async {
    if (_busy || state != BoardState.unregistered) return;
    _error = null;
    _focus.reset();
    try {
      _session.register(name);
    } on BoardNameException catch (e) {
      _error = e.message;
      notifyListeners();
      return;
    }

    _busy = true;
    notifyListeners();
    try {
      // 註冊就代表同意被看，鄉民端之後隨時可能連進來，那時不會有人在手機前
      // 按允許。所以相機權限要在註冊這一刻就確認好。
      try {
        await _camera.ensurePermission();
      } catch (_) {
        throw const _RegisterFailure('需要相機權限才能註冊');
      }
      // 註冊同意的是「現在這個網路」，要在開始接受連線之前記下來。
      _network.agree(await _listAddresses());
      final port = await _server.start(boardName: _session.name!);
      _port = port;
      await _advertiser.start(name: _session.name!, port: port);
      final host = await _findAddress();
      _address = host == null ? null : '$host:$port';
      await _nameStore.save(_session.name!);
      await _screenAwake.enable();
      // 退到背景、螢幕關掉之後還要能給鄉民端看。開不起來不算註冊失敗：
      // 留在前景時照樣能用。
      try {
        await _background.start();
      } catch (e) {
        debugPrint('背景執行開不起來，退到背景後畫面可能會停：$e');
      }
      _addressTimer?.cancel();
      if (_addressRefreshEvery > Duration.zero) {
        _addressTimer = Timer.periodic(
          _addressRefreshEvery,
          (_) => refreshAddress(),
        );
      }
      _startIdleTimer();
      debugPrint('註冊成功：${_session.name}，位址 $_address');
    } on _RegisterFailure catch (e) {
      await _tearDown(ByeReason.boardUnregistered);
      _error = e.message;
    } catch (e) {
      debugPrint('註冊失敗：$e');
      await _tearDown(ByeReason.boardUnregistered);
      _error = '註冊失敗，請確認手機已經連上 Wi-Fi 或開啟熱點';
    } finally {
      _busy = false;
      notifyListeners();
    }
  }

  /// 撤銷註冊：從看板清單上消失，正在看的鄉民端也一併結束。
  Future<void> unregister() async {
    if (_busy || state == BoardState.unregistered) return;
    _busy = true;
    notifyListeners();
    await _tearDown(ByeReason.boardUnregistered);
    _busy = false;
    notifyListeners();
  }

  /// 沒有人按，自己撤銷註冊。原因會顯示在畫面上；App 不在畫面上時另外用通知說。
  Future<void> _autoUnregister(String why) async {
    if (_busy || state == BoardState.unregistered) return;
    debugPrint('自動撤銷註冊：$why');
    await unregister();
    _error = why;
    notifyListeners();
    if (!_foreground) _tell(_alerts.autoUnregistered(why));
  }

  /// 開始（重新）算多久沒有人看。
  void _startIdleTimer() {
    _idleTimer?.cancel();
    if (_idleLimit <= Duration.zero) return;
    _idleTimer = Timer(
      _idleLimit,
      () => _autoUnregister('超過 ${_idleLimit.inHours} 小時沒有人看，已經自動撤銷註冊'),
    );
  }

  /// 通知是附帶的，發不出去不能影響正事。
  void _tell(Future<void> alert) =>
      unawaited(alert.catchError((Object e) => debugPrint('通知發不出去：$e')));

  /// 「不給看了」：所有鄉民端結束觀看，看板仍留在清單上等候。
  Future<void> stopShowing() => _cutThen(ByeReason.boardStopped, () async {
    if (state != BoardState.showing) return;
    await _endAllViewers(ByeReason.boardStopped);
    if (state == BoardState.waiting) _startIdleTimer();
  });

  /// 按下的當下，不排隊就先讓鏡頭的畫面停止送出，再排隊做 [job] 收尾。
  /// 前面排著的事（開鏡頭、建連線）可能要等好幾秒，畫面不能跟著多送那幾秒。
  Future<void> _cutThen(ByeReason reason, Future<void> Function() job) {
    _stopping++;
    _stopReason = reason;
    _camera.stopSending();
    return _serial(() async {
      try {
        await job();
      } finally {
        _stopping--;
        notifyListeners();
      }
    });
  }

  /// 「請出去」：只結束這一個鄉民端，其他人照常看。這次註冊期間從同一個位址
  /// 再來加入都不收（規則在 core 的 [BoardSession.removeViewer]）。
  ///
  /// 有要求配對碼時同時換一組新的，原本那一組不再有效。
  /// 正在看的人不受影響，換連線接回靠的是觀看代號。
  Future<void> removeViewer(String viewerId) {
    // 跟 [_cutThen] 一樣，按下的當下就先不送給他。其他人共用同一個鏡頭畫面，
    // 所以只停他的那一條連線。
    _links[viewerId]?.stopSending();
    _leaving.add(viewerId);
    return _serial(() async {
      try {
        await _removeNow(viewerId);
      } finally {
        _leaving.remove(viewerId);
      }
    });
  }

  Future<void> _removeNow(String viewerId) async {
    if (!_links.containsKey(viewerId)) return;
    // 連線還在就用現在的位址（換連線接回過的話位址可能變了），斷著就用加入時記的。
    final now = _server.addressOf(viewerId);
    final address = now.isNotEmpty ? now : (_addresses[viewerId] ?? '');
    debugPrint(
      '把鄉民端 $viewerId 請出去${address.isEmpty ? '（不知道它的位址，沒辦法擋它再來）' : ''}',
    );
    if (_pairing.on) _pairing.turnOn(_newPairingCode());
    await _viewerGone(viewerId, tell: ByeReason.removed, removedFrom: address);
  }

  /// 重新找一次手機在區域網路上的位址。註冊之後換了 Wi-Fi 或開關熱點，
  /// 位址會變，畫面上顯示的要跟著變，鄉民端才有辦法手動輸入。
  Future<void> refreshAddress() async {
    final port = _port;
    if (port == null || state == BoardState.unregistered) return;
    final host = await _findAddress();
    final addresses = await _listAddresses();
    if (_port != port) return;
    final next = host == null ? null : '$host:$port';
    final held = _checkNetwork(addresses);
    if (next == _address && held == _networkHeld) return;
    if (held != _networkHeld) {
      debugPrint(held ? '手機不在註冊時的網路上了，先不收新的鄉民端' : '手機在同意過的網路上');
    }
    _address = next;
    _networkHeld = held;
    notifyListeners();
  }

  /// 手機現在在 [addresses]。回傳要不要先不收新的鄉民端。
  ///
  /// 註冊同意的是「那個網路上的人」可以看。手機之後連到別的地方時，忘了撤銷註冊的話，
  /// 那裡的人不該就這樣看得到：App 在畫面上就問使用者（[askingNetwork]），
  /// 不在畫面上、離開了一段時間就自動撤銷註冊。
  bool _checkNetwork(List<String> addresses) {
    // 註冊時還沒連任何網路，畫面上請使用者去連：這就是他要用的那一個。
    if (_network.agreedToNone && addresses.isNotEmpty && _foreground) {
      _network.agree(addresses);
    }
    final place = _network.look(addresses, _elapsed());
    if (!_foreground && _network.awayTooLong) {
      unawaited(_autoUnregister('手機離開了註冊時的網路，已經自動撤銷註冊'));
    }
    return place != NetworkPlace.agreed;
  }

  /// 使用者同意在手機現在連的網路上繼續給人看。
  Future<void> continueHere() async {
    _network.agree(await _listAddresses());
    await refreshAddress();
  }

  /// 回到前景時，有人在看的話確認鏡頭還活著。App 在背景時系統可能把鏡頭收走，
  /// 不檢查的話鄉民端那邊會一直沒有畫面。沒有人在看時鏡頭本來就是關的，不用管。
  ///
  /// 重開之後原本的視訊連線拿的還是舊的鏡頭畫面，不在這裡處理：鄉民端發現
  /// 畫面停住會自己要求重建（[VideoRestartMessage]），那時就會用到新的。
  Future<void> ensureCameraAlive() => _serial(() async {
    if (state == BoardState.unregistered || _links.isEmpty) return;
    try {
      await _reviveCamera('回到前景');
    } catch (e) {
      debugPrint('鏡頭重開失敗：$e');
      _notices.add('鏡頭開不了，請撤銷註冊後再註冊一次');
    }
    notifyListeners();
  });

  /// 確認鏡頭還拿得到畫面，拿不到就關掉重開並把對焦套回去。開不起來會丟出例外。
  Future<void> _reviveCamera(String when) async {
    if (_camera.isOpen) {
      try {
        await _camera.captureFrame();
        debugPrint('$when：鏡頭還有畫面');
        return;
      } catch (e) {
        debugPrint('$when：鏡頭沒有畫面了，重開：$e');
      }
    } else {
      debugPrint('$when：鏡頭沒有開著，重開');
    }
    await _camera.close();
    await _openCamera();
    await _applyFocus(_focus.afterCameraOpened());
  }

  void _advertisingProblem(String message) {
    debugPrint('廣播出問題：$message');
    if (state != BoardState.unregistered) _notices.add(message);
  }

  Future<void> switchCamera() async {
    if (!await _tryCameraControl(_camera.switchCamera)) return;
    // 換了一顆鏡頭，倍率從頭開始，鎖住的對焦距離也不能沿用。
    _zoom = minZoom;
    _tapHoldTimer?.cancel();
    notifyListeners();
    await _applyFocus(_focus.afterCameraSwitched());
  }

  /// 雙指縮放手勢開始。
  void pinchStarted() => _zoomAtPinchStart = _zoom;

  /// 雙指縮放手勢進行中。[scale] 是手勢回報的兩指距離比例。
  Future<void> pinchUpdated(double scale) async {
    final next = zoomForPinch(startZoom: _zoomAtPinchStart, scale: scale);
    if (next == _zoom) return;
    _zoom = next;
    notifyListeners();
    // 對焦還在進行中：這時送出設定會把對焦打斷（鏡頭的設定是整組換掉的），
    // 對到的距離就讀不到、也鎖不住。先記下倍率，對焦做完會一起套用。
    if (_focusing > 0) return;
    // 只改倍率，對焦維持原樣。
    await _tryCameraControl(
      () => _camera.apply(zoom: next, focus: _focus.current),
    );
  }

  /// 點一下畫面對焦。[x]、[y] 是 0 到 1 的比例。
  ///
  /// 「自動對焦」開著時，對到的位置維持 [tapFocusHold]，之後恢復自動對焦；
  /// 關著時就一直停在那裡。
  Future<void> focusAt(double x, double y) async {
    _tapHoldTimer?.cancel();
    final command = _focus.tapped(x.clamp(0.0, 1.0), y.clamp(0.0, 1.0));
    if (_focus.holdingTap) {
      _tapHoldTimer = Timer(tapFocusHold, _onTapHoldExpired);
    }
    await _applyFocus(command);
  }

  void _onTapHoldExpired() {
    final command = _focus.tapHoldExpired();
    if (command != null) _applyFocus(command);
  }

  /// 切換「自動對焦」開關。關掉時對焦停在目前的位置。
  Future<void> setAutoFocus(bool on) async {
    _tapHoldTimer?.cancel();
    final command = _focus.setAutoFocus(on);
    notifyListeners();
    await _applyFocus(command);
  }

  /// 讓鏡頭照 [command] 對焦（倍率不變），並記下它鎖住的距離。
  Future<void> _applyFocus(FocusCommand command) async {
    if (!_camera.isOpen) return;
    final request = ++_focusRequest;
    _focusing++;
    try {
      await _focusOnce(request, command);
    } finally {
      _focusing--;
    }
  }

  Future<void> _focusOnce(int request, FocusCommand command) async {
    await _tryCameraControl(() async {
      final zoomAtStart = _zoom;
      var outcome = await _camera.apply(zoom: _zoom, focus: command);
      if (command is DistanceFocus && !outcome.distanceSupported) {
        // 這支手機不能直接設定對焦距離：改成對畫面中央對焦一次再鎖住。
        outcome = await _camera.apply(
          zoom: _zoom,
          focus: const PointFocus(0.5, 0.5),
        );
      }
      // 這次對焦還沒做完，使用者又做了別的對焦操作：這次的結果已經過時了。
      if (request != _focusRequest) return;
      final pin = command is ContinuousFocus
          ? null
          : _focus.locked(outcome.lockedDistance);
      // 對好焦之後把鏡頭固定在那個距離，相機才不會在畫面變動時自己重新對焦。
      // 這支手機不能直接設定距離時就維持原狀。
      if (pin != null && command is! DistanceFocus) {
        await _camera.apply(zoom: _zoom, focus: pin);
      } else if (_zoom != zoomAtStart) {
        // 對焦期間使用者縮放過：現在補上。
        await _camera.apply(zoom: _zoom, focus: _focus.current);
      }
    });
  }

  /// 「拍照」：擷取現在的畫面，傳給所有抄錄中的鄉民端。
  /// 沒有人在抄錄時不做任何事。
  Future<void> takeShot() async {
    if (_shooting || state != BoardState.showing) return;
    if (_recorders.recording.isEmpty) return;
    // 暫存滿了（鄉民端那邊一直沒回報）：丟掉最舊的騰出位置，新的照樣拍。
    // 正常情況下每一張十秒內不是被確認就是被放棄，滿不了；這裡是保險，
    // 不能因為暫存滿了就擋著不給拍。
    while (!_recorders.hasRoomFor(_lastFrameBytes)) {
      final dropped = _recorders.dropOldest();
      if (dropped.isEmpty) break;
      for (final lost in dropped) {
        debugPrint('暫存滿了，放棄照片 ${lost.id}（${lost.viewerId} 還沒收到）');
        final key = '${lost.viewerId}#${lost.id}';
        _giveUpTimers.remove(key)?.cancel();
        _shotTraces.remove(key)?.warning.cancel();
        _notices.add(shotLostNotice(lost.name));
      }
    }
    _shooting = true;
    notifyListeners();
    try {
      final frame = await _camera.captureFrame();
      final id = ++_lastShotId;
      _lastFrameBytes = frame.i420.length;
      // 擷取要一點時間，這段期間可能有人抄錄完了或離開了，所以傳之前再看一次。
      for (final viewerId in _recorders.recording) {
        // 畫面留著，鄉民端沒拿到時才有辦法再給一次。
        _recorders.shotSent(viewerId, id, frame);
        _sendShot(viewerId, id, frame);
        _traceShotSent(viewerId, id, frame.i420.length);
        _giveUpTimers['$viewerId#$id'] = Timer(
          _shotGiveUpAfter,
          () => _giveUpShot(viewerId, id),
        );
      }
    } catch (e) {
      debugPrint('拍照失敗：$e');
      _notices.add('拍照失敗');
    } finally {
      _shooting = false;
      notifyListeners();
    }
  }

  void _sendShot(String viewerId, int id, RawFrame frame) {
    _server.send(
      viewerId,
      ShotMessage(
        id: id,
        width: frame.width,
        height: frame.height,
        rotation: frame.rotation,
      ),
    );
    _server.sendBytes(viewerId, frame.i420);
  }

  /// 這張照片等太久了：不再等這位鄉民端，並告訴使用者它沒收到。
  void _giveUpShot(String viewerId, int id) {
    _giveUpTimers.remove('$viewerId#$id');
    final name = _recorders.giveUp(viewerId, id);
    if (name == null) return;
    debugPrint('照片 $id：$viewerId 一直沒回報收到，放棄');
    _shotTraces.remove('$viewerId#$id')?.warning.cancel();
    _notices.add(shotLostNotice(name));
  }

  void _cancelGiveUps([String? viewerId]) {
    final keys = _giveUpTimers.keys
        .where((key) => viewerId == null || key.startsWith('$viewerId#'))
        .toList();
    for (final key in keys) {
      _giveUpTimers.remove(key)?.cancel();
    }
  }

  void _traceShotSent(String viewerId, int id, int bytes) {
    debugPrint('照片 $id 送給 $viewerId（$bytes bytes）');
    final clock = Stopwatch()..start();
    _shotTraces['$viewerId#$id'] = (
      clock: clock,
      warning: Timer(_shotSlowAfter, () {
        debugPrint(
          '照片 $id 送給 $viewerId 已經 ${clock.elapsed.inSeconds} 秒，'
          '還沒回報收到；還在等回報的有 ${_shotTraces.keys.join('、')}',
        );
      }),
    );
  }

  void _traceShotConfirmed(String viewerId, int id) {
    final trace = _shotTraces.remove('$viewerId#$id');
    trace?.warning.cancel();
    debugPrint(
      '照片 $id：$viewerId 回報收到'
      '${trace == null ? '（沒有送過這一張）' : '，花了 ${trace.clock.elapsedMilliseconds} 毫秒'}',
    );
  }

  /// 這個鄉民端走了（[viewerId] 是 null 時是全部都走了）：它還沒回報的照片不用再等。
  void _dropShotTraces([String? viewerId]) {
    final keys = _shotTraces.keys
        .where((key) => viewerId == null || key.startsWith('$viewerId#'))
        .toList();
    for (final key in keys) {
      final trace = _shotTraces.remove(key)!;
      trace.warning.cancel();
      debugPrint(
        '照片 $key 沒等到回報，鄉民端就離開了（等了 ${trace.clock.elapsed.inSeconds} 秒）',
      );
    }
  }

  /// 執行一個鏡頭控制，回傳有沒有成功。
  ///
  /// 縮放、對焦、切換鏡頭能不能用，取決於這支手機的鏡頭。做不到時畫面照常
  /// 傳送，不能因為一個做不到的控制就讓整個觀看出錯。
  Future<bool> _tryCameraControl(Future<void> Function() control) async {
    try {
      await control();
      return true;
    } catch (e) {
      // 留一筆紀錄：套件升版後鏡頭控制失效時，原因只會出現在這裡。
      debugPrint('鏡頭控制失敗：$e');
      return false;
    }
  }

  /// 收到鄉民端的一則訊息：除了要馬上回的，都排隊處理。
  void _received(ViewerMessage incoming) {
    final (:viewerId, :message) = incoming;
    // 「你還在嗎」要馬上回，不排隊：排在一個正在開鏡頭的加入後面，
    // 鄉民端等不到回應會以為連線卡住了。
    if (message is PingMessage) {
      _server.send(viewerId, PongMessage(message.n));
      return;
    }
    // 重建視訊要確認鏡頭、建一條新的連線，不能要幾次就做幾次。
    if (message is VideoRestartMessage && _links.containsKey(viewerId)) {
      final limit = _restarts[viewerId] ??= RateLimit(
        max: maxVideoRestarts,
        within: videoRestartWindow,
      );
      if (!limit.allow(_elapsed())) {
        debugPrint('鄉民端 $viewerId 太常要求重建視訊，這次不理它');
        return;
      }
    }
    final waiting = (_waiting[viewerId] ?? 0) + 1;
    if (waiting > maxQueuedMessages) {
      debugPrint('鄉民端 $viewerId 排隊的訊息太多，結束它');
      _links[viewerId]?.stopSending();
      _leaving.add(viewerId);
      _sayBye(viewerId, ByeReason.boardStopped);
      _serial(() async {
        await _viewerGone(viewerId);
        _leaving.remove(viewerId);
      });
      return;
    }
    _waiting[viewerId] = waiting;
    _serial(() async {
      try {
        await _onMessage(incoming);
      } finally {
        final left = _waiting[viewerId]! - 1;
        if (left > 0) {
          _waiting[viewerId] = left;
        } else {
          _waiting.remove(viewerId);
        }
      }
    });
  }

  /// 告訴鄉民端結束了、為什麼，並關掉它的連線。不等它：對方不收資料、不回應時，
  /// 訊息伺服器自己會在期限內切斷（見 [SignalServer.dismiss]）。
  ///
  /// 正在看的要先關掉它的視訊連線（[_viewerGone]）再告訴它。
  void _sayBye(String viewerId, ByeReason reason) => unawaited(
    _server
        .dismiss(viewerId, reason)
        .catchError((Object e) => debugPrint('結束鄉民端 $viewerId 時出錯：$e')),
  );

  Future<void> _onMessage(ViewerMessage incoming) async {
    final (:viewerId, :message) = incoming;
    switch (message) {
      case JoinMessage():
        await _viewerJoined(viewerId, message);
      case AnswerMessage(:final sdp):
        _answerTimers.remove(viewerId)?.cancel();
        await _links[viewerId]?.acceptAnswer(sdp);
      case CandidateMessage():
        await _links[viewerId]?.addCandidate(message);
      case RecordStartMessage():
        _recorders.started(viewerId);
      case RecordStopMessage():
        _recordingStopped(viewerId);
      case ShotReceivedMessage(:final id):
        _traceShotConfirmed(viewerId, id);
        _giveUpTimers.remove('$viewerId#$id')?.cancel();
        // 真的傳過這一張給它才算數，不然任何連著的鄉民端都能讓看板端跳出提示。
        final name = _recorders.shotConfirmed(viewerId, id);
        if (name != null) _notices.add(shotSavedNotice(name));
      case ByeMessage():
        await _viewerGone(viewerId);
      case ResumeMessage():
        await _viewerResumed(viewerId, message);
      case VideoRestartMessage():
        await _restartVideo(viewerId);
      case PingMessage():
        // 已經在收到的當下回覆了（見建構式）。
        break;
      case HelloMessage() ||
          OfferMessage() ||
          CandidatesDoneMessage() ||
          PongMessage() ||
          ShotMessage():
        // 這幾種只會由看板端送出，鄉民端送來就忽略。
        break;
    }
  }

  /// 鄉民端抄錄完了：它還沒回報的照片不再等，也不再補送。
  void _recordingStopped(String viewerId) {
    _recorders.stopped(viewerId);
    _cancelGiveUps(viewerId);
    _dropShotTraces(viewerId);
  }

  Future<void> _viewerJoined(String viewerId, JoinMessage join) async {
    if (state == BoardState.unregistered || _links.containsKey(viewerId)) {
      return;
    }
    if (!join.isCompatible) {
      _sayBye(viewerId, ByeReason.versionMismatch);
      return;
    }
    if (_stopping > 0) {
      _sayBye(viewerId, _stopReason);
      return;
    }
    // 手機可能剛換了網路，還沒到定時檢查的時候。
    await refreshAddress();
    // 訊息是排隊處理的，輪到這則加入時對方可能已經斷線（等太久自己放棄了）。
    // 這時不替它開鏡頭、建連線。也因為連線不在就問不到位址：不擋在這裡的話，
    // 被請出去的位址可以「送出加入就斷線」躲過下面的檢查，拿到一個觀看代號，
    // 再換一條連線接回來。
    if (!_server.isConnected(viewerId)) {
      debugPrint('鄉民端 $viewerId 的加入輪到時連線已經不在，不處理');
      return;
    }
    if (_networkHeld) {
      debugPrint('手機不在註冊時的網路上，不收鄉民端 $viewerId');
      _sayBye(viewerId, ByeReason.boardStopped);
      return;
    }
    // 這次註冊期間被請出去過的位址不收。放在配對碼之前：不讓它拿來試配對碼。
    final address = _server.addressOf(viewerId);
    if (_session.isRemoved(address)) {
      debugPrint('鄉民端 $viewerId 的位址被請出去過，不收');
      _sayBye(viewerId, ByeReason.removed);
      return;
    }
    // 有要求配對碼時，帶對了才往下做（才開鏡頭、才建連線）。
    final pairing = _pairing.check(join.code, _elapsed(), address: address);
    if (pairing != PairingResult.ok) {
      debugPrint('鄉民端 $viewerId 的配對碼沒過：${pairing.name}');
      _sayBye(viewerId, switch (pairing) {
        PairingResult.missing => ByeReason.pairingRequired,
        PairingResult.locked => ByeReason.pairingLocked,
        _ => ByeReason.pairingWrong,
      });
      return;
    }
    if (!_server.startWatching(viewerId)) {
      debugPrint('看的人已經滿了，不收鄉民端 $viewerId');
      _sayBye(viewerId, ByeReason.boardStopped);
      return;
    }
    try {
      // 第一個鄉民端來才開鏡頭，最後一個走就關：沒人在看時不耗電、不發熱。
      // （2026-11-27 試過註冊就開，量不到好處，放著七小時電量從 81% 掉到 47%，改回來。）
      final wasOpen = _camera.isOpen;
      try {
        await _openCamera();
      } catch (e) {
        debugPrint('鄉民端 $viewerId 加入時鏡頭開不了：$e');
        // 多半是註冊之後相機權限被收回。照實告訴它，不要說成「不給看了」。
        await _viewerGone(viewerId, tell: ByeReason.cameraUnavailable);
        return;
      }
      // 鏡頭剛開：把對焦套回這次註冊期間的狀態（開關、鎖住的距離）。
      // 不等它做完：對焦最多要三秒，鄉民端等不到連線資訊會以為看板端沒回應。
      if (!wasOpen) unawaited(_applyFocus(_focus.afterCameraOpened()));
      final link = await _createLink();
      _links[viewerId] = link;
      _recorders.joined(viewerId, join.name);
      _addresses[viewerId] = address;
      if (join.session.isNotEmpty) _sessions[join.session] = viewerId;
      _session.viewerJoined(viewerId);
      _idleTimer?.cancel();
      notifyListeners();
      if (!_foreground) {
        _tell(_alerts.viewerJoined(_recorders.nameOf(viewerId) ?? join.name));
      }
      await _offer(viewerId, link);
    } catch (e) {
      debugPrint('鄉民端 $viewerId 加入失敗：$e');
      // 鏡頭開不了或連線建不起來：只結束這一個鄉民端，其他人不受影響。
      await _viewerGone(viewerId, tell: ByeReason.boardStopped);
    }
  }

  /// 把一條剛建好的視訊連線接上訊息的收送，並把連線資訊送給鄉民端。
  Future<void> _offer(String viewerId, ViewerLink link) async {
    link.onCandidate = (candidate) {
      if (identical(_links[viewerId], link)) _server.send(viewerId, candidate);
    };
    link.onCandidatesDone = () {
      if (identical(_links[viewerId], link)) {
        _server.send(viewerId, const CandidatesDoneMessage());
      }
    };
    link.onLost = () => _serial(() => _linkLost(viewerId, link));
    _server.send(viewerId, OfferMessage(sdp: await link.createOffer()));
    _answerTimers.remove(viewerId)?.cancel();
    _answerTimers[viewerId] = Timer(
      _answerTimeout,
      () => _serial(() => _viewerLost(viewerId, link)),
    );
  }

  /// 鄉民端說畫面停住了：把它的視訊連線整條換掉。鏡頭、抄錄的狀態、
  /// 等確認的照片都不動，它仍然是同一位鄉民端。
  Future<void> _restartVideo(String viewerId) async {
    final old = _links[viewerId];
    if (old == null) return;
    // 馬上就要結束了，不要再替它建一條新的。
    if (_stopping > 0 || _leaving.contains(viewerId)) return;
    debugPrint('鄉民端 $viewerId 要求重建視訊連線');
    try {
      // 畫面停住也可能是鏡頭自己壞了（相機服務出錯、被系統收走）。那樣的話
      // 只換連線沒有用，新的連線拿到的還是沒有畫面的鏡頭，所以先確認。
      await _reviveCamera('重建視訊');
      final link = await _createLink();
      _videoTimers.remove(viewerId)?.cancel();
      // 先換上新的再關舊的：舊的關掉時會回報「斷了」，那時它已經不是現役的那一條。
      _links[viewerId] = link;
      await _closeLink(old);
      await _offer(viewerId, link);
    } catch (e) {
      debugPrint('鄉民端 $viewerId 的視訊連線重建失敗：$e');
      await _viewerGone(viewerId, tell: ByeReason.boardStopped);
    }
  }

  /// 鄉民端在一條新的連線（目前叫 [socketId]）上說：我是那一次觀看，接回來。
  Future<void> _viewerResumed(String socketId, ResumeMessage resume) async {
    if (!resume.isCompatible) {
      _sayBye(socketId, ByeReason.versionMismatch);
      return;
    }
    if (_stopping > 0) {
      _sayBye(socketId, _stopReason);
      return;
    }
    final viewerId = _sessions[resume.session];
    if (viewerId == null || !_links.containsKey(viewerId)) {
      // 不認得：它已經被當成離開了，或看板端重新註冊過。請它從頭來。
      debugPrint('連線 $socketId 要接回一次不認得的觀看');
      // 被請出去時那則通知可能沒送到（它的連線正卡著），這時它會來接回：
      // 照實告訴它是被請出去的，不要說成「不給看了」。
      final removed = _session.isRemoved(_server.addressOf(socketId));
      _sayBye(socketId, removed ? ByeReason.removed : ByeReason.boardStopped);
      return;
    }
    if (socketId == viewerId) return;
    if (_links.containsKey(socketId)) {
      // 這條連線自己已經是一位鄉民端了，不能再變成另一位：變過去之後，它原本
      // 那一筆就沒有人會清，鏡頭關不掉、人數也永遠多一個。正常的鄉民端不會這樣做。
      debugPrint('連線 $socketId 已經在看了，卻要接回 $viewerId 的觀看');
      await _viewerGone(socketId, tell: ByeReason.boardStopped);
      return;
    }
    debugPrint('鄉民端 $viewerId 換了一條新的連線接回來');
    _graceTimers.remove(viewerId)?.cancel();
    _server.adopt(viewerId: viewerId, from: socketId);
    final adopted = _server.addressOf(viewerId);
    if (adopted.isNotEmpty) _addresses[viewerId] = adopted;
    // 換連線的那一下，「我要抄錄」「抄錄完了」可能沒送到：以它現在說的為準。
    final recording = resume.recording;
    if (recording != null && recording != _recorders.isRecording(viewerId)) {
      debugPrint('鄉民端 $viewerId 接回時說它${recording ? '正在' : '沒有在'}抄錄，照它說的更新');
      if (recording) {
        _recorders.started(viewerId);
      } else {
        _recordingStopped(viewerId);
      }
    }
    // 「你給我拿啊」：還沒確認的照片再給一次。
    for (final shot in _recorders.resend(viewerId)) {
      debugPrint('照片 ${shot.id} 補送給 $viewerId（第 ${shot.resends} 次）');
      _sendShot(viewerId, shot.id, shot.frame!);
    }
  }

  Future<void> _openCamera() async {
    final opening = _camera.open();
    try {
      await opening.timeout(_cameraOpenTimeout);
    } on TimeoutException {
      // 不等了，但鏡頭之後可能還是開起來：到時沒有人在看就關掉，不能讓它一直開著。
      unawaited(
        opening.then(
          (_) => _serial(() async {
            if (_links.isEmpty) await _closeCamera();
          }),
          onError: (_) {},
        ),
      );
      rethrow;
    }
  }

  /// 一條視訊連線自己斷了。
  ///
  /// 會自己救的鄉民端（加入時帶了代號）不在這裡結束它：它那邊發現畫面停住
  /// 會要求重建；真的走了的話，它的訊息連線斷掉、過了接回的期限就會被當成離開。
  /// 不會自己救的（舊版）才照原本的做法直接結束。
  Future<void> _linkLost(String viewerId, ViewerLink link) async {
    if (!identical(_links[viewerId], link)) return;
    if (_sessions.containsValue(viewerId)) {
      debugPrint('鄉民端 $viewerId 的視訊連線斷了，等它要求重建');
      // 等太久它都沒有要求（它那邊卡住了，或其實已經沒在看）就結束它，
      // 不能讓鏡頭為了一條沒有畫面的連線一直開著。
      _videoTimers.remove(viewerId)?.cancel();
      _videoTimers[viewerId] = Timer(
        _videoRestartGrace,
        () => _serial(() async {
          _videoTimers.remove(viewerId);
          if (!identical(_links[viewerId], link)) return;
          debugPrint('鄉民端 $viewerId 一直沒有要求重建視訊，當成離開');
          await _viewerLost(viewerId, link);
        }),
      );
      return;
    }
    await _viewerLost(viewerId, link);
  }

  /// 鄉民端的訊息連線斷了。會自己救的鄉民端先留著一段時間等它接回來，
  /// 期限內沒回來才當成離開。
  Future<void> _viewerDropped(String viewerId) async {
    if (!_links.containsKey(viewerId) ||
        !_sessions.containsValue(viewerId) ||
        _resumeGrace == Duration.zero) {
      await _viewerGone(viewerId);
      return;
    }
    _graceTimers.remove(viewerId)?.cancel();
    _graceTimers[viewerId] = Timer(
      _resumeGrace,
      () => _serial(() async {
        debugPrint('鄉民端 $viewerId 沒有接回來，當成離開');
        await _viewerGone(viewerId);
      }),
    );
  }

  /// 一個鄉民端的畫面連線斷了，或它加入之後一直沒有回覆：告訴它結束了
  /// （它那邊可能還以為在看），再照一般的離開處理。
  Future<void> _viewerLost(String viewerId, ViewerLink link) async {
    // 排隊等到現在，這個鄉民端可能已經離開，甚至換了一條新的連線。
    if (!identical(_links[viewerId], link)) return;
    await _viewerGone(viewerId, tell: ByeReason.boardStopped);
  }

  /// 一個鄉民端離開了。最後一個離開時關閉鏡頭、回到等候中。
  ///
  /// 有給 [tell] 的話是我們要結束它：先把它的視訊連線關掉，之後才告訴它原因。
  /// 什麼時候停只看這一邊，不看它收不收得到。
  ///
  /// 是被「請出去」的話，[removedFrom] 是他的位址（不知道時是空字串），之後不再收。
  ///
  /// 重建視訊連線不會走到這裡（那位鄉民端一直都在，只是換一條連線），
  /// 所以不會因為重建而把鏡頭關掉。
  Future<void> _viewerGone(
    String viewerId, {
    ByeReason? tell,
    String? removedFrom,
  }) async {
    _answerTimers.remove(viewerId)?.cancel();
    _graceTimers.remove(viewerId)?.cancel();
    _videoTimers.remove(viewerId)?.cancel();
    _cancelGiveUps(viewerId);
    _sessions.removeWhere((_, id) => id == viewerId);
    _addresses.remove(viewerId);
    _restarts.remove(viewerId);
    _dropShotTraces(viewerId);
    _recorders.left(viewerId);
    final link = _links.remove(viewerId);
    try {
      if (link != null) await _closeLink(link);
      if (_links.isEmpty) await _closeCamera();
    } finally {
      final wasWatching = _session.viewerCount > 0;
      if (removedFrom == null) {
        _session.viewerLeft(viewerId);
      } else {
        _session.removeViewer(viewerId, address: removedFrom);
      }
      if (tell != null) _sayBye(viewerId, tell);
      if (wasWatching && _links.isEmpty) _everyoneGone();
      notifyListeners();
    }
  }

  /// 結束所有鄉民端：先關掉視訊連線和鏡頭（這些都不需要對方配合），再告訴它們原因。
  Future<void> _endAllViewers(ByeReason reason) async {
    final links = _links.values.toList();
    _links.clear();
    _recorders.clear();
    _sessions.clear();
    _addresses.clear();
    _restarts.clear();
    _cancelGiveUps();
    _dropShotTraces();
    for (final timer in [
      ..._answerTimers.values,
      ..._graceTimers.values,
      ..._videoTimers.values,
    ]) {
      timer.cancel();
    }
    _answerTimers.clear();
    _graceTimers.clear();
    _videoTimers.clear();
    try {
      await Future.wait(links.map(_closeLink));
      await _closeCamera();
    } finally {
      for (final viewerId in _session.stopShowing()) {
        _sayBye(viewerId, reason);
      }
      _tell(_alerts.clearViewers());
    }
  }

  /// 最後一位鄉民端也走了，看板還註冊著。
  void _everyoneGone() {
    _tell(_alerts.clearViewers());
    if (_session.state == BoardState.waiting) _startIdleTimer();
  }

  /// 關掉一條視訊連線。出錯或關不掉都不能擋著後面的（關鏡頭、結束其他人）。
  Future<void> _closeLink(ViewerLink link) async {
    try {
      await link.close().timeout(_linkCloseTimeout);
    } catch (e) {
      debugPrint('視訊連線關不掉：$e');
    }
  }

  static const _linkCloseTimeout = Duration(seconds: 1);

  Future<void> _closeCamera() async {
    _tapHoldTimer?.cancel();
    try {
      await _camera.close();
      _cameraStuck = false;
    } catch (e) {
      _cameraStuck = true;
      rethrow;
    }
    _zoom = minZoom;
  }

  Future<void> _tearDown(ByeReason reason) => _cutThen(reason, () async {
    // 每一項都要停，其中一項出錯不能讓其他的留著。
    for (final step in <Future<void> Function()>[
      () => _endAllViewers(reason),
      _advertiser.stop,
      _server.stop,
      _screenAwake.disable,
      _background.stop,
    ]) {
      try {
        await step();
      } catch (_) {}
    }
    _addressTimer?.cancel();
    _addressTimer = null;
    _idleTimer?.cancel();
    _session.unregister();
    _address = null;
    _port = null;
    _networkHeld = false;
    debugPrint('已撤銷註冊（或註冊沒成功）');
  });

  @override
  void dispose() {
    _tapHoldTimer?.cancel();
    _addressTimer?.cancel();
    _idleTimer?.cancel();
    for (final timer in [
      ..._answerTimers.values,
      ..._graceTimers.values,
      ..._videoTimers.values,
      ..._giveUpTimers.values,
    ]) {
      timer.cancel();
    }
    for (final trace in _shotTraces.values) {
      trace.warning.cancel();
    }
    _advertiser.onProblem = null;
    _alerts.onStopShowing = null;
    _notices.close();
    _messages.cancel();
    _disconnections.cancel();
    _advertiser.stop();
    _server.stop();
    _camera.close();
    _screenAwake.disable();
    _background.stop().catchError((Object _) {});
    super.dispose();
  }
}

/// 註冊過程中，原因已經明確、可以直接顯示給使用者的失敗。
class _RegisterFailure implements Exception {
  const _RegisterFailure(this.message);

  final String message;
}
