import 'package:flutter/services.dart';

/// 讓看板端退到背景、螢幕關掉之後還能繼續給鄉民端看。
///
/// Android 上是一個前景服務（`BoardService.kt`）：註冊期間通知列上一直有一則
/// 通知，系統才不會把程式停掉、把鏡頭收走。撤銷註冊就結束。
abstract interface class BackgroundKeeper {
  Future<void> start();
  Future<void> stop();
}

class AndroidBackgroundKeeper implements BackgroundKeeper {
  static const _channel = MethodChannel(
    'tw.com.tutorarthur.camboard.client/background',
  );

  @override
  Future<void> start() => _channel.invokeMethod<void>('start');

  @override
  Future<void> stop() => _channel.invokeMethod<void>('stop');
}
