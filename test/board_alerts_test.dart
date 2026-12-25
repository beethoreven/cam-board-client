import 'package:cam_board_client/services/board_alerts.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  // 不能用 testWidgets：那樣 Flutter 已經先準備好了，跟 App 剛啟動時不一樣。
  test('App 還沒開始畫畫面之前就可以設定', () {
    AndroidBoardAlerts().onStopShowing = () {};
  });
}
