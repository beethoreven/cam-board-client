import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/foundation.dart';

/// 一條剛連進來的 TCP 連線。從連進來到真的斷掉都是同一個。
class Arrival {
  Arrival._(this._wire)
    : address = _wire.remoteAddress.address,
      port = _wire.remotePort;

  /// 對方的位址和埠。同一時間不會有兩條連線的這兩項都一樣。
  final String address;
  final int port;

  /// 最底層的連線。
  final RawSocket _wire;
  final _closed = Completer<void>();

  /// 這條連線已經斷了。
  bool get isClosed => _closed.isCompleted;
  Future<void> get closed => _closed.future;

  /// 馬上切斷，不管對方收了多少、交握做到哪裡。
  ///
  /// 要直接關最底層的連線：加密的那一層在還有資料沒送完時，`destroy()` 只會
  /// 停止收送，不會真的斷線，要等對方把資料收走。
  void cut() {
    if (_closed.isCompleted) return;
    _closed.complete();
    unawaited(_wire.close().catchError((Object _) => _wire));
  }
}

/// 自己接受連線、自己做加密交握的伺服器端，交給 `HttpServer.listenOn` 使用。
///
/// 不用 `HttpServer.bindSecure`：它在交握做完、收到完整的要求之前，外面完全看不到
/// 那條連線，沒辦法限制數量，也沒辦法在對方一直不做完時切斷。這裡在每一條連進來的
/// 當下就先問 [_onArrival] 收不收，並交出可以隨時切斷的 [Arrival]。
class LimitedDoor extends Stream<Socket> implements ServerSocket {
  LimitedDoor._(this._server, this._context, this._onArrival) {
    _server.listen(
      _arrived,
      onError: (Object e) => debugPrint('接受連線時出錯：$e'),
      onDone: _sockets.close,
    );
  }

  static Future<LimitedDoor> bind(
    InternetAddress address,
    int port,
    SecurityContext context, {
    required bool Function(Arrival arrival) onArrival,
  }) async => LimitedDoor._(
    await RawServerSocket.bind(address, port),
    context,
    onArrival,
  );

  final RawServerSocket _server;
  final SecurityContext _context;
  final bool Function(Arrival) _onArrival;
  final _sockets = StreamController<Socket>();

  Future<void> _arrived(RawSocket wire) async {
    final Arrival arrival;
    try {
      arrival = Arrival._(wire);
    } on SocketException {
      // 一連上就斷了，連對方是誰都問不到。
      unawaited(wire.close());
      return;
    }
    if (!_onArrival(arrival)) {
      arrival.cut();
      return;
    }
    try {
      final secure = await RawSecureSocket.secureServer(wire, _context);
      if (arrival.isClosed || _sockets.isClosed) {
        arrival.cut();
        return;
      }
      _sockets.add(_DoorSocket(secure, arrival));
    } catch (_) {
      // 交握沒做成（對方斷了、不是加密的連線、時間到被切斷）。
      arrival.cut();
    }
  }

  @override
  StreamSubscription<Socket> listen(
    void Function(Socket event)? onData, {
    Function? onError,
    void Function()? onDone,
    bool? cancelOnError,
  }) => _sockets.stream.listen(
    onData,
    onError: onError,
    onDone: onDone,
    cancelOnError: cancelOnError,
  );

  @override
  int get port => _server.port;

  @override
  InternetAddress get address => _server.address;

  @override
  Future<ServerSocket> close() async {
    await _server.close();
    return this;
  }
}

/// 把交握好的 [RawSecureSocket] 包成 `HttpServer` 收得下的 [Socket]。
///
/// dart:io 有同樣的東西，但沒有公開，只能從它自己接受的連線拿到。
class _DoorSocket extends Stream<Uint8List> implements Socket {
  _DoorSocket(this._raw, this._arrival)
    : address = _raw.address,
      port = _raw.port,
      remoteAddress = _raw.remoteAddress,
      remotePort = _raw.remotePort {
    _raw
      ..readEventsEnabled = false
      ..writeEventsEnabled = false
      ..listen(
        _onEvent,
        onError: _onError,
        onDone: _onDone,
        cancelOnError: true,
      );
    unawaited(_arrival.closed.then((_) => destroy()));
  }

  final RawSecureSocket _raw;
  final Arrival _arrival;
  bool _destroyed = false;

  late final StreamController<Uint8List> _incoming = StreamController(
    sync: true,
    onListen: () => _raw.readEventsEnabled = true,
    onPause: () => _raw.readEventsEnabled = false,
    onResume: () => _raw.readEventsEnabled = true,
    onCancel: () {
      if (!_destroyed) _raw.shutdown(SocketDirection.receive);
    },
  );
  late final _DoorWriter _writer = _DoorWriter(this);
  late final IOSink _sink = IOSink(_writer);

  void _onEvent(RawSocketEvent event) {
    switch (event) {
      case RawSocketEvent.read:
        if (_destroyed) return;
        final data = _raw.read();
        if (data != null && !_incoming.isClosed) _incoming.add(data);
      case RawSocketEvent.write:
        _writer.write();
      case RawSocketEvent.readClosed:
        _incoming.close();
      default:
        break;
    }
  }

  void _onError(Object error, StackTrace stackTrace) {
    if (!_incoming.isClosed) {
      _incoming
        ..addError(error, stackTrace)
        ..close();
    }
    _writer.finished(error, stackTrace);
    _arrival.cut();
  }

  void _onDone() {
    _incoming.close();
    _writer.finished();
    _arrival.cut();
  }

  /// 不再收送。還有加密過的資料沒送完時，底層的連線會留到送完為止，
  /// 要馬上切斷得用 [Arrival.cut]。
  @override
  void destroy() {
    if (_destroyed) return;
    _destroyed = true;
    _writer.stop();
    unawaited(_raw.close().catchError((Object _) => _raw));
    _incoming.close();
    _writer.finished();
  }

  @override
  StreamSubscription<Uint8List> listen(
    void Function(Uint8List event)? onData, {
    Function? onError,
    void Function()? onDone,
    bool? cancelOnError,
  }) => _incoming.stream.listen(
    onData,
    onError: onError,
    onDone: onDone,
    cancelOnError: cancelOnError,
  );

  @override
  final InternetAddress address;
  @override
  final int port;
  @override
  final InternetAddress remoteAddress;
  @override
  final int remotePort;

  @override
  Encoding get encoding => _sink.encoding;

  @override
  set encoding(Encoding value) => _sink.encoding = value;

  @override
  void add(List<int> data) => _sink.add(data);

  @override
  void addError(Object error, [StackTrace? stackTrace]) =>
      throw UnsupportedError('連線上不能送錯誤');

  @override
  Future<void> addStream(Stream<List<int>> stream) => _sink.addStream(stream);

  @override
  Future<void> flush() => _sink.flush();

  @override
  Future<void> close() => _sink.close();

  @override
  Future<void> get done => _sink.done;

  @override
  void write(Object? object) => _sink.write(object);

  @override
  void writeAll(Iterable<Object?> objects, [String separator = '']) =>
      _sink.writeAll(objects, separator);

  @override
  void writeCharCode(int charCode) => _sink.writeCharCode(charCode);

  @override
  void writeln([Object? object = '']) => _sink.writeln(object);

  @override
  bool setOption(SocketOption option, bool enabled) {
    try {
      return !_destroyed && _raw.setOption(option, enabled);
    } on SocketException {
      // 對方剛好在這時斷線。
      return false;
    }
  }

  @override
  Uint8List getRawOption(RawSocketOption option) => _raw.getRawOption(option);

  @override
  void setRawOption(RawSocketOption option) => _raw.setRawOption(option);
}

/// 把資料寫進連線。底層一次收不下時先叫上游暫停，收得下了再繼續。
class _DoorWriter implements StreamConsumer<List<int>> {
  _DoorWriter(this._socket);

  final _DoorSocket _socket;
  StreamSubscription<List<int>>? _source;
  Completer<void>? _streaming;
  List<int>? _buffer;
  int _offset = 0;
  bool _paused = false;

  @override
  Future<void> addStream(Stream<List<int>> stream) {
    if (_socket._destroyed) return Future.value();
    final streaming = _streaming = Completer<void>();
    _source = stream.listen(
      (data) {
        _buffer = data;
        _offset = 0;
        write();
      },
      onError: (Object error, StackTrace stackTrace) {
        _socket.destroy();
        finished(error, stackTrace);
      },
      onDone: finished,
      cancelOnError: true,
    );
    return streaming.future;
  }

  void write() {
    final buffer = _buffer;
    final source = _source;
    if (buffer == null || source == null || _socket._destroyed) return;
    _offset += _socket._raw.write(buffer, _offset, buffer.length - _offset);
    if (_offset < buffer.length) {
      if (!_paused) {
        _paused = true;
        source.pause();
      }
      _socket._raw.writeEventsEnabled = true;
      return;
    }
    _buffer = null;
    if (_paused) {
      _paused = false;
      source.resume();
    }
  }

  /// 目前這一段寫完了，或連線沒了、不會再寫。
  void finished([Object? error, StackTrace? stackTrace]) {
    final streaming = _streaming;
    _streaming = null;
    if (streaming == null) return;
    if (error == null) {
      streaming.complete();
    } else {
      streaming.completeError(error, stackTrace);
    }
  }

  void stop() {
    _source?.cancel();
    _source = null;
    _buffer = null;
    _paused = false;
  }

  @override
  Future<void> close() async {
    if (!_socket._destroyed) {
      _socket._raw.shutdown(SocketDirection.send);
    }
  }
}
