import 'dart:io';

import 'package:cam_board_core/cam_board_core.dart';

/// 找出這支手機在區域網路上的位址，給鄉民端手動輸入用。找不到時回傳 null。
typedef LanAddressFinder = Future<String?> Function();

/// 列出這支手機在區域網路上的所有位址（同時連 Wi-Fi 又開熱點時不只一個），
/// 用來判斷是不是換了網路。
typedef LanAddressLister = Future<List<String>> Function();

/// 讀取手機實際的網路介面。挑哪一個的規則在 core 的 [pickLanAddress]。
Future<String?> findLanAddress() async => pickLanAddress(await _interfaces());

/// 讀取手機實際的網路介面。哪些算區域網路的規則在 core 的 [lanAddressesOf]。
Future<List<String>> listLanAddresses() async =>
    lanAddressesOf(await _interfaces());

Future<List<InterfaceAddress>> _interfaces() async {
  final interfaces = await NetworkInterface.list(
    type: InternetAddressType.IPv4,
  );
  return [
    for (final interface in interfaces)
      for (final address in interface.addresses)
        (interfaceName: interface.name, address: address.address),
  ];
}
