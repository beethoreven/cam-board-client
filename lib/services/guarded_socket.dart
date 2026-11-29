import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:cam_board_core/cam_board_core.dart';
import 'package:crypto/crypto.dart';

/// 把一個「要求升級成 WebSocket」的連線升級，並限制對方每一則訊息的大小。
///
/// dart:io 自己的 `WebSocketTransformer.upgrade` 只能限制單一資料框的大小：
/// 對方把一則訊息拆成很多個小資料框時，它會全部接起來才交給我們，接多少都不擋。
/// 所以這裡自己回覆升級的要求，把底層的連線包一層（[_GuardedSocket]），
/// 在資料交給 dart:io 解讀之前先看每個資料框的開頭（規則在 core 的
/// [MessageSizeGuard]），一發現某一則訊息會超過 [maxMessageBytes] 就直接斷線。
///
/// 不使用壓縮：壓縮過的資料框大小不等於內容的大小，會讓上面的限制失去意義；
/// 鄉民端送來的訊息都很短，壓不壓沒有差別。
Future<WebSocket> upgradeGuarded(
  HttpRequest request, {
  required int maxMessageBytes,
}) async {
  final key = request.headers.value('sec-websocket-key');
  if (key == null) throw const WebSocketException('沒有 Sec-WebSocket-Key');
  final response = request.response
    ..statusCode = HttpStatus.switchingProtocols
    ..headers.set(HttpHeaders.connectionHeader, 'Upgrade')
    ..headers.set(HttpHeaders.upgradeHeader, 'websocket')
    ..headers.set('Sec-WebSocket-Accept', webSocketAccept(key))
    ..headers.contentLength = 0;
  final socket = await response.detachSocket();
  return WebSocket.fromUpgradedSocket(
    _GuardedSocket(socket, MessageSizeGuard(maxMessageBytes)),
    serverSide: true,
    compression: CompressionOptions.compressionOff,
    maxPayloadLength: maxMessageBytes,
  );
}

/// 升級時要回給對方的確認值（RFC 6455 第 4.2.2 節）。
String webSocketAccept(String key) => base64.encode(
  sha1.convert('${key}258EAFA5-E914-47DA-95CA-C5AB0DC85B11'.codeUnits).bytes,
);

/// 一條連線，讀進來的資料先經過 [MessageSizeGuard]。寫出去的原封不動。
class _GuardedSocket extends Stream<Uint8List> implements Socket {
  _GuardedSocket(this._socket, this._guard);

  final Socket _socket;
  final MessageSizeGuard _guard;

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
          if (_guard.exceeded) return;
          if (_guard.add(chunk)) {
            sink.add(chunk);
          } else {
            // 不照正常流程關：對方就是不照規矩來的，直接斷。
            _socket.destroy();
            sink.close();
          }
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
  Future<void> addStream(Stream<List<int>> stream) => _socket.addStream(stream);

  @override
  Future<void> flush() => _socket.flush();

  @override
  Future<void> close() => _socket.close();

  @override
  Future<void> get done => _socket.done;

  @override
  void destroy() => _socket.destroy();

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
