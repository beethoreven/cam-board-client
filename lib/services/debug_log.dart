import 'dart:async';
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:flutter_webrtc/flutter_webrtc.dart';

/// 查問題用的紀錄。只留紀錄，不改變任何行為。

/// 超過這個大小就把舊的那份改名成 `.old`，重新開一份。
const _maxLogBytes = 20 * 1024 * 1024;

/// 從現在起，所有 `debugPrint` 的內容都另外寫一份到檔案（每一行帶時間），
/// 回傳檔案的路徑；開不了檔案時回傳 null，紀錄照常只印出來。
///
/// 寫成檔案是因為印出來的紀錄留不久：手機的 logcat 幾分鐘就被洗掉，
/// 電腦上的只在執行它的終端機裡。
String? startDebugLogFile(String fileName) {
  for (final folder in logFolders(Directory.systemTemp.path)) {
    final path = _startIn(folder, fileName);
    if (path != null) return path;
  }
  return null;
}

String? _startIn(String folder, String fileName) {
  try {
    if (!Directory(folder).existsSync()) return null;
    final file = File('$folder/$fileName');
    if (file.existsSync() && file.lengthSync() > _maxLogBytes) {
      file.renameSync('${file.path}.old');
    }
    final out = file.openSync(mode: FileMode.append);
    final print = debugPrint;
    debugPrint = (String? message, {int? wrapWidth}) {
      print(message, wrapWidth: wrapWidth);
      try {
        out.writeStringSync('${DateTime.now().toIso8601String()} $message\n');
      } catch (_) {
        // 紀錄寫不進去不能影響程式本身。
      }
    };
    debugPrint('==== 開始記錄：${file.path}');
    return file.path;
  } catch (_) {
    return null;
  }
}

/// 紀錄檔可以放的資料夾，照優先順序；第一個開得了檔案的就用它。
/// [temp] 是 App 的暫存資料夾（`/data/user/<使用者>/<套件名稱>/code_cache`）。
///
/// 1. 外部儲存空間裡 App 自己的資料夾（`/storage/emulated/<使用者>/Android/data/
///    <套件名稱>/files`）。接著 adb 就讀得到，正式版也一樣；其他 App 讀不到。
///    放 App 內部的話只有開發版能用 `run-as` 讀，正式版的紀錄就拿不出來。
///    這個資料夾要系統建立，由 `MainActivity` 在啟動時要一次。
/// 2. App 內部的 files 資料夾。重裝 App 不會清掉。
/// 3. 暫存資料夾。每次重裝都會被清掉，前兩個都不能用才退到這裡。
List<String> logFolders(String temp) {
  final app = Directory(temp).parent.path;
  final parts = app.split('/');
  return [
    // 路徑長得不像預期（例如在電腦上跑測試）就沒有第一個。
    if (parts.length >= 2 && app.startsWith('/data/user/'))
      '/storage/emulated/${parts[parts.length - 2]}'
          '/Android/data/${parts.last}/files',
    '$app/files',
    temp,
  ];
}

/// 每秒把一條視訊連線的統計記下來，連線狀態一變也記。
///
/// 統計是 WebRTC 自己的數字（送出、收到、遺失、重送、估計的頻寬、解出幾張…），
/// 都是從連線開始累計的；要看某一段時間的量，拿前後兩筆相減。
class ConnectionLog {
  ConnectionLog(this._connection, this._label, this._types);

  final RTCPeerConnection _connection;

  /// 這條連線在紀錄裡的名字。
  final String _label;

  /// 要記哪幾種統計（例如 `inbound-rtp`、`candidate-pair`）。
  final Set<String> _types;
  Timer? _timer;
  bool _sampling = false;

  void start() {
    debugPrint('連線 $_label：開始記錄');
    _timer ??= Timer.periodic(const Duration(seconds: 1), (_) => _sample());
  }

  void stop() {
    if (_timer == null) return;
    _timer?.cancel();
    _timer = null;
    debugPrint('連線 $_label：停止記錄');
  }

  /// 連線狀態變了（[kind] 是哪一種狀態，[state] 是變成什麼）。
  void stateChanged(String kind, Object state) {
    debugPrint('連線 $_label：$kind → ${_shortName(state)}');
  }

  Future<void> _sample() async {
    // 上一次還沒讀完就不再讀，免得卡住時越疊越多。
    if (_sampling) {
      debugPrint('統計 $_label：上一次還沒讀完，跳過這一次');
      return;
    }
    _sampling = true;
    try {
      final reports = await _connection.getStats().timeout(
        const Duration(seconds: 3),
      );
      _notePath(reports);
      for (final report in reports) {
        if (!_types.contains(report.type)) continue;
        // 沒被選用的網路路徑不記，數量多又都是零。
        if (report.type == 'candidate-pair' &&
            report.values['nominated'] != true) {
          continue;
        }
        debugPrint('統計 $_label ${report.type} ${_format(report.values)}');
      }
    } catch (e) {
      debugPrint('統計 $_label：讀不到（$e）');
    } finally {
      _sampling = false;
    }
  }

  /// 上一次記下的「現在走哪一條路徑」，變了才再記一次。
  String? _path;

  /// 記下視訊現在實際走哪一條路徑（UDP 還是 TCP、兩端各是哪個位址）。
  ///
  /// 每秒的 `candidate-pair` 統計裡只有代號，看不出是 UDP 還是 TCP；這裡把代號
  /// 對回兩端的路徑。路徑換了、或同時有不只一條被選用（WebRTC 正在兩條之間切）
  /// 都會留一筆。
  void _notePath(List<StatsReport> reports) {
    final byId = {for (final report in reports) report.id: report};
    String? selectedId;
    var nominated = 0;
    for (final report in reports) {
      if (report.type == 'transport') {
        final id = report.values['selectedCandidatePairId'];
        if (id is String && id.isNotEmpty) selectedId = id;
      }
      if (report.type == 'candidate-pair' &&
          report.values['nominated'] == true) {
        nominated++;
      }
    }
    final pair = byId[selectedId];
    final String path;
    if (pair == null) {
      path = '還沒有選定的路徑';
    } else {
      String side(String key) {
        final values = byId[pair.values[key]]?.values;
        if (values == null) return '？';
        return [
          values['protocol'],
          values['candidateType'],
          if ('${values['tcpType'] ?? ''}'.isNotEmpty) values['tcpType'],
          '${values['address'] ?? values['ip']}:${values['port']}',
        ].join(' ');
      }

      path =
          '自己 ${side('localCandidateId')} ↔ 對方 ${side('remoteCandidateId')}'
          '${nominated > 1 ? '（同時有 $nominated 條被選用）' : ''}';
    }
    if (path == _path) return;
    _path = path;
    debugPrint('路徑 $_label：現在走 $path');
  }

  static String _format(Map<dynamic, dynamic> values) {
    final keys = values.keys.map((key) => '$key').toList()..sort();
    return [
      for (final key in keys)
        // 太長的字串（識別碼之類）對查問題沒有幫助。
        if ('${values[key]}'.length <= 48) '$key=${values[key]}',
    ].join(' ');
  }

  static String _shortName(Object state) {
    final text = '$state';
    return text.contains('.') ? text.substring(text.indexOf('.') + 1) : text;
  }
}
