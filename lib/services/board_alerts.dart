import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';

/// App 不在畫面上時，用會響的通知告訴使用者重要的事。
///
/// 跟「註冊中」那則一直留著的通知（[BackgroundKeeper]）是分開的：那一則不出聲。
/// 使用者不同意通知時這些都看不到，但該做的事（例如自動撤銷註冊）照做。
abstract interface class BoardAlerts {
  /// 有人開始看了。通知上有「不給看了」，按了會呼叫 [onStopShowing]。
  Future<void> viewerJoined(String name);

  /// 沒有人在看了，或使用者已經回到 App：把上面那一則收掉。
  Future<void> clearViewers();

  /// 已經自動撤銷註冊，[why] 是原因。
  Future<void> autoUnregistered(String why);

  /// 使用者在通知上按了「不給看了」。
  set onStopShowing(void Function()? handler);
}

/// 沒有通知可用的地方（測試、其他平台）。
class NoAlerts implements BoardAlerts {
  const NoAlerts();

  @override
  Future<void> viewerJoined(String name) async {}

  @override
  Future<void> clearViewers() async {}

  @override
  Future<void> autoUnregistered(String why) async {}

  @override
  set onStopShowing(void Function()? handler) {}
}

/// Android 的通知（`BoardAlerts.kt`）。文字都從這裡給。
class AndroidBoardAlerts implements BoardAlerts {
  static const _channel = MethodChannel(
    'tw.com.tutorarthur.camboard.client/alerts',
  );

  @override
  Future<void> viewerJoined(String name) => _channel.invokeMethod<void>(
    'viewerJoined',
    {'text': '$name正在看畫面', 'action': '不給看了'},
  );

  @override
  Future<void> clearViewers() => _channel.invokeMethod<void>('clearViewers');

  @override
  Future<void> autoUnregistered(String why) =>
      _channel.invokeMethod<void>('autoUnregistered', {'text': why});

  @override
  set onStopShowing(void Function()? handler) {
    // 看板端的流程在畫面開始畫之前（`runApp` 之前）就建好了，那時還不能收 Android
    // 那邊送來的東西，要先準備好。已經準備好時不做任何事。
    WidgetsFlutterBinding.ensureInitialized();
    _channel.setMethodCallHandler((call) async {
      if (call.method == 'stopShowing') handler?.call();
    });
  }
}
