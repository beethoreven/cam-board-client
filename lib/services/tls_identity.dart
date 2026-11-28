import 'dart:io';

import 'package:basic_utils/basic_utils.dart';

/// 產生看板端這一次註冊要用的加密設定：一把臨時的金鑰和一張自己簽的憑證。
///
/// 目的是讓同一個網路上監聽的人看不到訊息和照片的內容。憑證是自己簽的、每次
/// 註冊都換，鄉民端不檢查它是誰的：這擋不住有人假裝成看板端（那是另一件事，
/// 使用者決定不做），擋的是「只是在旁邊聽」的人。
typedef ServerContextFactory = SecurityContext Function();

SecurityContext newServerContext() {
  final pair = CryptoUtils.generateEcKeyPair();
  final privateKey = pair.privateKey as ECPrivateKey;
  final publicKey = pair.publicKey as ECPublicKey;
  final csr = X509Utils.generateEccCsrPem(
    const {'CN': 'cam-board'},
    privateKey,
    publicKey,
  );
  final certificate = X509Utils.generateSelfSignedCertificate(
    privateKey,
    csr,
    3650,
  );
  return SecurityContext()
    ..useCertificateChainBytes(certificate.codeUnits)
    ..usePrivateKeyBytes(
      CryptoUtils.encodeEcPrivateKeyToPem(privateKey).codeUnits,
    );
}
