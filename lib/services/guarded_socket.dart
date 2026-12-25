import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:cam_board_core/cam_board_core.dart';
import 'package:crypto/crypto.dart';

/// 把一個「要求升級成 WebSocket」的連線升級，並限制對方每一則訊息的大小、送來的
/// 速度，以及我們這邊堆著送不出去的資料。
///
/// dart:io 自己的 `WebSocketTransformer.upgrade` 只能限制單一資料框的大小：
/// 對方把一則訊息拆成很多個小資料框時，它會全部接起來才交給我們，接多少都不擋。
/// 要送出去的也一樣，對方不收的話會無限制地堆在記憶體裡。
/// 所以這裡自己回覆升級的要求，把底層的連線包一層（[_GuardedSocket]）：
/// 讀進來的在交給 dart:io 解讀之前先看每個資料框的開頭（規則在 core 的
/// [MessageSizeGuard]、[RateLimit]），要送出去的數著還有多少沒送（[SendBacklog]）。
/// 不對勁時呼叫 [onBroken]，呼叫端要把這條連線切斷。
///
/// 不使用壓縮：壓縮過的資料框大小不等於內容的大小，會讓上面的限制失去意義；
/// 鄉民端送來的訊息都很短，壓不壓沒有差別。
Future<GuardedConnection> upgradeGuarded(
  HttpRequest request, {
  required int maxMessageBytes,
  required void Function(String why) onBroken,
  Duration stallTimeout = sendStallTimeout,
}) async {
  final key = request.headers.value('sec-websocket-key');
  if (key == null) throw const WebSocketException('沒有 Sec-WebSocket-Key');
  final response = request.response
    ..statusCode = HttpStatus.switchingProtocols
    ..headers.set(HttpHeaders.connectionHeader, 'Upgrade')
    ..headers.set(HttpHeaders.upgradeHeader, 'websocket')
    ..headers.set('Sec-WebSocket-Accept', webSocketAccept(key))
    ..headers.contentLength = 0;
  final wire = _GuardedSocket(
    await response.detachSocket(),
    MessageSizeGuard(maxMessageBytes),
    onBroken,
    stallTimeout,
  );
  final socket = WebSocket.fromUpgradedSocket(
    wire,
    serverSide: true,
    compression: CompressionOptions.compressionOff,
    maxPayloadLength: maxMessageBytes,
  );
  return GuardedConnection._(socket, wire);
}

/// 升級好的連線。收訊息、關閉用 [socket]；送訊息用 [addText]、[addBytes]，
/// 才數得出還有多少沒送出去。
class GuardedConnection {
  GuardedConnection._(this.socket, this._wire);

  final WebSocket socket;
  final _GuardedSocket _wire;

  void addText(String text) {
    final bytes = utf8.encode(text);
    if (_wire.accepts(bytes.length)) socket.addUtf8Text(bytes);
  }

  void addBytes(Uint8List bytes) {
    if (_wire.accepts(bytes.length)) socket.add(bytes);
  }

  /// 不再收送，還沒送出去的都不要了。
  void destroy() => _wire.destroy();
}

/// 升級時要回給對方的確認值（RFC 6455 第 4.2.2 節）。
String webSocketAccept(String key) => base64.encode(
  sha1.convert('${key}258EAFA5-E914-47DA-95CA-C5AB0DC85B11'.codeUnits).bytes,
);

/// 一條連線，讀進來的資料先檢查過，寫出去的數著還有多少沒送。
class _GuardedSocket extends Stream<Uint8List> implements Socket {
  _GuardedSocket(this._socket, this._size, this._onBroken, this._stallTimeout);

  final Socket _socket;
  final MessageSizeGuard _size;
  final void Function(String why) _onBroken;
  final Duration _stallTimeout;
  final _rate = RateLimit(max: maxFramesPerWindow, within: messageWindow);
  final _backlog = SendBacklog();
  final _clock = Stopwatch()..start();

  /// 有資料等著送、底層卻收不下時在跑。每送出去一點就重新算。
  Timer? _stall;
  bool _broken = false;

  void _break(String why) {
    if (_broken) return;
    _broken = true;
    _stall?.cancel();
    _onBroken(why);
  }

  /// 要再送 [bytes] 這麼多。堆著的超過上限時回傳 false，不要再交給它。
  bool accepts(int bytes) {
    if (_broken) return false;
    if (_backlog.add(bytes)) return true;
    _break('還有 ${_backlog.pending} bytes 送不出去');
    return false;
  }

  @override
  StreamSubscription<Uint8List> listen(
    void Function(Uint8List event)? onData, {
    Function? onError,
    void Function()? onDone,
    bool? cancelOnError,
  }) {
    final checked = _socket.transform(
      StreamTransformer<Uint8List, Uint8List>.fromHandlers(
        handleData: (chunk, sink) {
          if (_broken) return;
          final before = _size.frames;
          if (!_size.add(chunk)) {
            _break('送來的訊息太大');
          } else if (!_rate.allow(_clock.elapsed, _size.frames - before)) {
            _break('送來的訊息太多');
          } else {
            sink.add(chunk);
          }
          // 被切斷之後這一條串流會自己結束，不用再關一次。
        },
      ),
    );
    return checked.listen(
      onData,
      onError: onError,
      onDone: onDone,
      cancelOnError: cancelOnError,
    );
  }

  /// dart:io 的 WebSocket 把所有要送的資料接成一條，只在這裡交過來一次。
  /// 底層收不下時會叫這一條暫停，所以從這裡看得出送出去多少、是不是卡住了。
  @override
  Future<void> addStream(Stream<List<int>> stream) {
    late final StreamSubscription<List<int>> source;
    late final StreamController<List<int>> pieces;
    pieces = StreamController<List<int>>(
      sync: true,
      onListen: () => source = stream.listen(
        (data) => _split(data).forEach(pieces.add),
        onError: pieces.addError,
        onDone: pieces.close,
      ),
      onPause: () {
        source.pause();
        _stall ??= Timer(_stallTimeout, _stalled);
      },
      onResume: () {
        _stall?.cancel();
        _stall = null;
        source.resume();
      },
      onCancel: () {
        _stall?.cancel();
        _stall = null;
        return source.cancel();
      },
    );
    return _socket.addStream(
      pieces.stream.map((piece) {
        _backlog.sent(piece.length);
        if (_stall != null) {
          _stall!.cancel();
          _stall = Timer(_stallTimeout, _stalled);
        }
        return piece;
      }),
    );
  }

  void _stalled() => _break(
    '對方 ${_stallTimeout.inSeconds} 秒都沒有收資料，還有 ${_backlog.pending} bytes',
  );

  /// 一張照片有好幾 MB，切成小塊才看得出來是送得慢，還是完全沒在送。
  static Iterable<List<int>> _split(List<int> data) sync* {
    const size = 64 * 1024;
    if (data.length <= size) {
      yield data;
      return;
    }
    for (var at = 0; at < data.length; at += size) {
      final end = at + size < data.length ? at + size : data.length;
      yield data is Uint8List
          ? Uint8List.sublistView(data, at, end)
          : data.sublist(at, end);
    }
  }

  @override
  Encoding get encoding => _socket.encoding;

  @override
  set encoding(Encoding value) => _socket.encoding = value;

  @override
  void add(List<int> data) => _socket.add(data);

  @override
  void addError(Object error, [StackTrace? stackTrace]) =>
      _socket.addError(error, stackTrace);

  @override
  Future<void> flush() => _socket.flush();

  @override
  Future<void> close() => _socket.close();

  @override
  Future<void> get done => _socket.done;

  @override
  void destroy() {
    _broken = true;
    _stall?.cancel();
    _stall = null;
    _socket.destroy();
  }

  @override
  void write(Object? object) => _socket.write(object);

  @override
  void writeAll(Iterable<Object?> objects, [String separator = '']) =>
      _socket.writeAll(objects, separator);

  @override
  void writeCharCode(int charCode) => _socket.writeCharCode(charCode);

  @override
  void writeln([Object? object = '']) => _socket.writeln(object);

  @override
  InternetAddress get address => _socket.address;

  @override
  InternetAddress get remoteAddress => _socket.remoteAddress;

  @override
  int get port => _socket.port;

  @override
  int get remotePort => _socket.remotePort;

  @override
  bool setOption(SocketOption option, bool enabled) =>
      _socket.setOption(option, enabled);

  @override
  Uint8List getRawOption(RawSocketOption option) =>
      _socket.getRawOption(option);

  @override
  void setRawOption(RawSocketOption option) => _socket.setRawOption(option);
}
