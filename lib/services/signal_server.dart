import 'dart:async';
import 'dart:io';

import 'package:cam_board_core/cam_board_core.dart';
import 'package:flutter/foundation.dart';

import 'guarded_socket.dart';
import 'lan_address_finder.dart';
import 'limited_door.dart';
import 'tls_identity.dart';

/// 某個鄉民端送來的一則訊息。
typedef ViewerMessage = ({String viewerId, SignalMessage message});

/// 看板端讓鄉民端連進來、互傳訊息的入口。
abstract interface class SignalServer {
  /// 鄉民端送來的訊息。
  Stream<ViewerMessage> get messages;

  /// 某個鄉民端的連線斷了（它自己關掉，或網路斷了）。
  Stream<String> get disconnections;

  /// 開始接受連線，回傳實際使用的埠。
  Future<int> start({required String boardName});

  /// 送一則訊息給某個鄉民端。它已經斷線時不做任何事。
  void send(String viewerId, SignalMessage message);

  /// 送一筆二進位資料給鄉民端（照片）。要緊接在說明它的那則訊息之後送。
  void sendBytes(String viewerId, Uint8List bytes);

  /// 告訴某個鄉民端結束了，並關掉它的連線。
  ///
  /// 對方不收資料時也會在 [closeGrace] 之內切斷。呼叫之後這個鄉民端就不算連著了，
  /// 不用等回傳的 Future；它只代表連線真的斷掉的那一刻。
  Future<void> dismiss(String viewerId, ByeReason reason);

  /// 這個鄉民端開始觀看了。在這之前它只能待一下子（[joinTimeout]），
  /// 名額也跟正在看的人分開算。看的人已經滿了時回傳 false。
  bool startWatching(String viewerId);

  /// 鄉民端原本那條連線卡住了，它開了一條新的（目前叫 [from]）要接回來：
  /// 之後 [viewerId] 的訊息都走這條新連線。舊的那條直接關掉，
  /// 而且不會從 [disconnections] 通報，因為這位鄉民端並沒有離開。
  void adopt({required String viewerId, required String from});

  /// 這個鄉民端的連線現在還在不在。訊息是排隊處理的，輪到它的時候對方可能
  /// 早就斷線了。
  bool isConnected(String viewerId);

  /// 這個鄉民端是從哪個位址連進來的；它已經斷線或不知道時是空字串。
  /// 換連線接回（[adopt]）之後，回傳的是新連線的位址。
  String addressOf(String viewerId);

  /// 停止接受連線，並告訴所有連著的鄉民端看板撤銷註冊了。
  /// 沒有啟動時呼叫也不會出錯。
  Future<void> stop();
}

/// 用 WebSocket 實作。
///
/// 伺服器開在區域網路上，誰都連得到，所以進門前先擋幾種不該出現的連線：
/// 不是從區域網路來的、從網頁發出的（瀏覽器會帶 `Origin`，鄉民端不會）。
/// 連線數、每一步最多多久、訊息的大小和速度也都有上限（數值與規則在 core 的
/// `connection_limits.dart`），任何一條連線不收資料、不說話，都不能讓其他的
/// 連線或看板端的按鈕等它。
class WebSocketSignalServer implements SignalServer {
  WebSocketSignalServer({
    this.preferredPort = defaultBoardPort,
    int maxViewers = 16,
    int maxWaiting = 16,
    int maxPerAddress = 4,
    this.handshakeWithin = handshakeTimeout,
    this.joinWithin = joinTimeout,
    this.sendStallAfter = sendStallTimeout,
    this.lanAddresses = listLanAddresses,
    this.newContext = newServerContext,
  }) : _slots = ConnectionSlots(
         maxWatching: maxViewers,
         maxWaiting: maxWaiting,
         maxPerAddress: maxPerAddress,
       );

  /// 產生這一次註冊要用的加密設定（臨時金鑰與自簽憑證）。
  final ServerContextFactory newContext;

  /// 這支手機現在在區域網路（Wi-Fi、熱點）上的位址，用來判斷連進來的對方
  /// 是不是從同一類網路來的（規則在 core 的 [isLanPeer]）。
  final LanAddressLister lanAddresses;

  /// 一則文字訊息最多多長。最大的是連線資訊，通常幾千個字。
  static const maxMessageLength = 64 * 1024;

  /// 一則訊息在連線上最多幾個 bytes（不管拆成幾個資料框）。
  /// 一則訊息最長 [maxMessageLength] 個字，每個字最多佔 4 個 bytes。
  static const maxFrameBytes = maxMessageLength * 4;

  /// 多久確認一次對方還在。對方沒回應時連線會被關掉，看板端才知道它走了。
  static const _pingInterval = Duration(seconds: 10);

  /// 優先使用的埠。被佔用時改由系統挑一個空的。
  final int preferredPort;

  /// 從連進來到升級成 WebSocket 最多多久。
  final Duration handshakeWithin;

  /// 升級之後多久還沒開始觀看就關掉。
  final Duration joinWithin;

  /// 有東西要送、對方卻多久都不收就切斷。
  final Duration sendStallAfter;

  /// 誰佔著名額。從連進來的那一刻算到連線真的斷掉，交握中的也算。
  final ConnectionSlots<_Peer> _slots;

  LimitedDoor? _door;
  HttpServer? _server;

  /// 還在交握、還沒收到完整要求的連線，用對方的位址和埠認。
  final Map<String, _Peer> _arriving = {};

  /// 每個鄉民端目前用的那條連線。
  final Map<String, _Peer> _peers = {};
  final _messages = StreamController<ViewerMessage>.broadcast();
  final _disconnections = StreamController<String>.broadcast();
  int _nextId = 1;

  @override
  Stream<ViewerMessage> get messages => _messages.stream;

  @override
  Stream<String> get disconnections => _disconnections.stream;

  @override
  Future<int> start({required String boardName}) async {
    await stop();
    final door = await _bind();
    final server = HttpServer.listenOn(door);
    _door = door;
    _server = server;
    server.listen(
      (request) => _accept(server, request, boardName),
      onError: (Object e) => debugPrint('伺服器出錯：$e'),
    );
    return door.port;
  }

  static String _key(String address, int port) => '$address:$port';

  /// 有人連進來了，還沒交握。回傳收不收。
  bool _arrived(Arrival arrival) {
    // 不是區域網路來的連交握都不做。更細的檢查要等一下，放在 [_fromOurLan]。
    if (!isLanPeer(arrival.address)) return false;
    final peer = _Peer(arrival);
    final (:accepted, :evicted) = _slots.arrived(peer, arrival.address);
    if (!accepted) {
      debugPrint('${arrival.address} 的連線太多，不收');
      return false;
    }
    if (evicted != null) {
      debugPrint('連線滿了，請走最早來、還沒開始看的那一條（${evicted.address}）');
      _cut(evicted);
    }
    final key = _key(arrival.address, arrival.port);
    _arriving[key] = peer;
    peer.deadline = Timer(handshakeWithin, () => _cut(peer));
    arrival.closed.then((_) {
      if (identical(_arriving[key], peer)) _arriving.remove(key);
      _cut(peer);
    });
    return true;
  }

  Future<void> _accept(
    HttpServer server,
    HttpRequest request,
    String boardName,
  ) async {
    final from = request.connectionInfo;
    final peer = from == null
        ? null
        : _arriving.remove(_key(from.remoteAddress.address, from.remotePort));
    try {
      var refusal = peer == null ? HttpStatus.badRequest : _refusal(request);
      if (refusal == null && !await _fromOurLan(peer!.address)) {
        refusal = HttpStatus.forbidden;
      }
      if (refusal != null) {
        // 回覆完就斷線，不留著等下一個要求。
        request.response
          ..statusCode = refusal
          ..persistentConnection = false;
        await request.response.close();
        return;
      }
      final link = await upgradeGuarded(
        request,
        maxMessageBytes: maxFrameBytes,
        stallTimeout: sendStallAfter,
        onBroken: (why) {
          debugPrint('切斷 ${peer!.address} 的連線（${peer.id}）：$why');
          _cut(peer);
        },
      );
      peer!.link = link;
      // 交握的這段時間看板可能已經撤銷註冊了，或這一條被請走了。
      if (!identical(_server, server) || peer.arrival.isClosed) {
        _cut(peer);
        return;
      }
      peer
        ..id = 'viewer-${_nextId++}'
        ..deadline?.cancel()
        ..deadline = Timer(joinWithin, () {
          debugPrint('${peer.address} 的連線（${peer.id}）一直沒有開始看，關掉');
          _cut(peer);
        });
      _peers[peer.id] = peer;
      link.socket.pingInterval = _pingInterval;
      link.addText(HelloMessage(name: boardName).encode());
      link.socket.listen(
        (raw) => _receive(peer, raw),
        onDone: () => _ended(peer),
        onError: (_) => _ended(peer),
        cancelOnError: true,
      );
    } catch (_) {
      // 交握到一半對方就斷了之類的：這一條不算，不影響其他連線。
      if (peer != null) _cut(peer);
    }
  }

  /// 對方是不是從我們所在的區域網路來的。
  Future<bool> _fromOurLan(String remote) async {
    List<String> ours;
    try {
      ours = await lanAddresses();
    } catch (e) {
      debugPrint('讀不到自己的位址，不收區域網路的連線：$e');
      ours = const [];
    }
    return isLanPeer(remote, localAddresses: ours);
  }

  /// 這個連線要求該不該拒絕。要拒絕時回傳 HTTP 狀態碼，可以收時回傳 null。
  int? _refusal(HttpRequest request) {
    if (!WebSocketTransformer.isUpgradeRequest(request)) {
      return HttpStatus.badRequest;
    }
    // 瀏覽器裡的網頁發出的連線一定帶 Origin，鄉民端不會帶。
    // 不擋的話，使用者開著的任何網頁都能連到區域網路上的看板。
    if (request.headers.value('origin') != null) return HttpStatus.forbidden;
    return null;
  }

  void _receive(_Peer peer, Object? raw) {
    // 這條連線已經被新的那條取代了，之後才到的訊息不算。
    if (!identical(_peers[peer.id], peer)) return;
    // 鄉民端只會送文字訊息，而且都很短。其他的不是正常的鄉民端。
    if (raw is! String || raw.length > maxMessageLength) {
      _cut(peer);
      return;
    }
    final SignalMessage message;
    try {
      message = SignalMessage.decode(raw);
    } on FormatException {
      // 看不懂的訊息丟掉就好，不能讓一則壞訊息弄斷整條連線。
      return;
    }
    _messages.add((viewerId: peer.id, message: message));
  }

  /// 對方那一邊結束了：它自己關掉、網路斷了，或太久沒回應。
  void _ended(_Peer peer) {
    if (!peer.ended.isCompleted) peer.ended.complete();
    _dropped(peer);
    _close(peer);
  }

  /// 把這條連線從鄉民端名單上拿掉並通報。我們主動結束的、或已經被新連線取代的，
  /// 都已經不在 [_peers] 裡，不會再通報。
  void _dropped(_Peer peer) {
    if (!identical(_peers[peer.id], peer)) return;
    _peers.remove(peer.id);
    _disconnections.add(peer.id);
  }

  /// 照正常流程關掉一條連線：讓前面送出的東西（例如結束的原因）有機會送到。
  /// 對方不收、不回應的話只等 [closeGrace]，之後直接切斷。
  Future<void> _close(_Peer peer) => peer.closing ??= () async {
    peer.deadline?.cancel();
    final socket = peer.link?.socket;
    if (socket != null) {
      await Future.wait([
        socket.close().catchError((Object _) => null),
        peer.ended.future,
      ]).timeout(closeGrace, onTimeout: () => const []);
    }
    _cut(peer);
  }();

  /// 馬上切斷一條連線、還掉它的名額，還沒送出去的都不要了。重複呼叫不會出錯。
  void _cut(_Peer peer) {
    peer.deadline?.cancel();
    _dropped(peer);
    _slots.left(peer);
    peer.link?.destroy();
    peer.arrival.cut();
  }

  @override
  bool startWatching(String viewerId) {
    final peer = _peers[viewerId];
    if (peer == null || !_slots.joined(peer)) return false;
    peer.deadline?.cancel();
    return true;
  }

  @override
  void adopt({required String viewerId, required String from}) {
    final fresh = _peers.remove(from);
    if (fresh == null || from == viewerId) {
      if (fresh != null) _peers[from] = fresh;
      return;
    }
    final stale = _peers[viewerId];
    fresh.id = viewerId;
    _peers[viewerId] = fresh;
    if (stale != null) {
      // 名額現在就還，不等它真的關掉：不然連續換幾次連線就會把自己擋在外面。
      _slots.left(stale);
      _close(stale);
    }
    _slots.joined(fresh);
    fresh.deadline?.cancel();
  }

  Future<LimitedDoor> _bind() async {
    // 連線一律加密：訊息裡有鄉民名稱、配對碼、觀看代號，後面還跟著抄錄的照片。
    final context = newContext();
    Future<LimitedDoor> on(int port) => LimitedDoor.bind(
      InternetAddress.anyIPv4,
      port,
      context,
      onArrival: _arrived,
    );
    try {
      return await on(preferredPort);
    } on SocketException {
      // 埠被佔用。埠 0 代表請系統挑一個空的，實際的埠會跟著廣播出去。
      return on(0);
    }
  }

  @override
  void send(String viewerId, SignalMessage message) =>
      _peers[viewerId]?.link?.addText(message.encode());

  @override
  void sendBytes(String viewerId, Uint8List bytes) =>
      _peers[viewerId]?.link?.addBytes(bytes);

  @override
  bool isConnected(String viewerId) => _peers.containsKey(viewerId);

  @override
  String addressOf(String viewerId) => _peers[viewerId]?.address ?? '';

  @override
  Future<void> dismiss(String viewerId, ByeReason reason) async {
    final peer = _peers.remove(viewerId);
    if (peer == null) return;
    peer.link?.addText(ByeMessage(reason).encode());
    await _close(peer);
  }

  @override
  Future<void> stop() async {
    final server = _server;
    final door = _door;
    _server = null;
    _door = null;
    // 先不收新的，再一起結束所有連著的：一條一條等的話，每一條不回應的都要等一次。
    final closed = door?.close();
    for (final peer in _arriving.values.toList()) {
      _cut(peer);
    }
    await Future.wait([
      for (final viewerId in _peers.keys.toList())
        dismiss(viewerId, ByeReason.boardUnregistered),
    ]);
    await server?.close(force: true);
    await closed;
  }
}

/// 一條連進來的連線，以及它目前代表哪一位鄉民端。
class _Peer {
  _Peer(this.arrival);

  /// 最底層的那條連線。
  final Arrival arrival;

  /// 對方連進來的位址。
  String get address => arrival.address;

  /// 升級成 WebSocket 之後才有。
  GuardedConnection? link;

  /// 這條連線代表的鄉民端，升級之後才有。接回（[SignalServer.adopt]）時會改成
  /// 原本那位的。
  String id = '';

  /// 這一步（交握、開始觀看）最多等到什麼時候。
  Timer? deadline;

  /// 對方那一邊結束了。
  final ended = Completer<void>();

  /// 正在照正常流程關掉。
  Future<void>? closing;
}
