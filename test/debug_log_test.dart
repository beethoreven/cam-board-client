import 'package:cam_board_client/services/debug_log.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  group('紀錄檔放哪裡', () {
    test('手機上：先試 adb 讀得到的外部資料夾，再來是內部的 files，最後才是暫存', () {
      expect(
        logFolders(
          '/data/user/0/tw.com.tutorarthur.camboard.client/code_cache',
        ),
        [
          '/storage/emulated/0/Android/data/tw.com.tutorarthur.camboard.client/files',
          '/data/user/0/tw.com.tutorarthur.camboard.client/files',
          '/data/user/0/tw.com.tutorarthur.camboard.client/code_cache',
        ],
      );
    });

    test('不是第一個使用者時，外部資料夾跟著換', () {
      expect(
        logFolders('/data/user/10/some.app/code_cache').first,
        '/storage/emulated/10/Android/data/some.app/files',
      );
    });

    test('路徑不像手機上的（在電腦上跑）：不猜外部資料夾', () {
      expect(logFolders('/tmp/x/cache'), ['/tmp/x/files', '/tmp/x/cache']);
    });
  });
}
