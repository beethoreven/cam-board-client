# 中文

## cam-board-client — 看板端（Android app「鄉民看板」）

架在桌上拍手寫紙的那支手機上跑的 app。這份文件分成兩個獨立的部分，請依需求閱讀:

- **[專案報告](#專案報告)**：這個 app 做什麼、幾個關鍵設計為什麼長這樣。
- **[架設 SOP](#架設-sop)**：怎麼從零建置並裝到手機上。

這兩部分刻意分開，不要交叉閱讀；報告是背景知識，SOP 是操作手冊。

---

## 專案報告

### 這是什麼

按下「註冊」之後，手機會在區域網路上廣播自己，並開一個入口讓電腦連進來。有電腦來看時才打開鏡頭，把畫面直接傳給它；按「拍照」會把當下還沒壓縮的畫面傳給正在抄錄的電腦。沒有伺服器，也沒有登入。

### 系統架構

```
cam-board/                 ← meta-repo，本身不部署
├── cam-board-core/        ← 兩端共用的規則
├── cam-board-client/      ← 本 repo：看板端（Android）
├── cam-board-host/        ← 鄉民端（macOS）
└── cam-board-web/         ← 網站
```

`lib/board_controller.dart` 把 core 的規則接上 `lib/services/` 裡的服務（廣播、連線入口、鏡頭、視訊連線）。每個服務都先定義介面，測試時換成假的。

### 為什麼有人來看才開鏡頭

鏡頭開著很耗電也會發熱，而等候的時候畫面上並沒有顯示鏡頭。所以第一個鄉民端加入才開、最後一個離開就關。這是刻意的，不要改成註冊就開。

### 為什麼鄉民端的要求要排隊處理

處理「加入」要開鏡頭、建連線，中間會等好幾次。不排隊的話，空檔裡另一個鄉民端加入會讓鏡頭開兩次，同一個鄉民端這時斷線則會留下一條沒人的連線、鏡頭關不掉。所以加入、離開、不給看了、撤銷註冊都是一件做完才做下一件。

### 結束觀看時先切斷，再告訴對方

排隊的事不能等對方：鄉民端可能連著卻不收資料（網路卡住時就會這樣），等它的話後面的「不給看了」「撤銷註冊」就輪不到了。所以結束一位鄉民端時，先關掉視訊連線和鏡頭，再告訴它原因，而且最多等一秒就直接切斷連線。按下按鈕的當下，不用排隊就先讓畫面停止送出。畫面上的「等候中」代表視訊連線和鏡頭真的都關了。

切斷要直接關最底層的連線（`limited_door.dart` 的 `Arrival`）：dart:io 的加密連線在還有資料沒送完時，`destroy()` 不會真的斷線。

### 註冊同意的是當時那個網路

註冊代表同意讓那個網路上的人看。手機之後連到別的網路時，先不收新的鄉民端：App 在畫面上就問要不要在新的網路繼續；不在畫面上，離開原本的網路一分鐘後自動撤銷註冊並發通知。很久沒有人看也會自動撤銷。App 不在畫面上時有人加入，會用通知說，通知上可以直接按「不給看了」。規則在 `cam_board_core` 的 `network_watch.dart`。網路照位址的前三段認，兩個不同的網路剛好用同一段位址、又在一分鐘內接上時分不出來。

### 連線入口開在區域網路上，進門前先擋

入口誰都連得到，所以先拒絕幾種不該出現的連線：網頁發出的、不是從區域網路來的、同一個位址開太多條的。加密交握和開始觀看都有期限；還沒開始看的跟正在看的分開算名額，滿了就請最早來的那一條離開，不擋後來的。送來過大的資料（包含把一則訊息拆成很多小塊送的）、送得太快、或一直不收資料的會被切斷。數值和規則在 `cam_board_core` 的 `connection_limits.dart`。這些是擋掉不照規矩的連線，不是驗證身分。需要時可以打開「需要配對碼」，對方要輸入畫面上的數字才給看。有人在看時，畫面上列出每一位，旁邊的「請出去」只結束那一位；這次註冊期間從同一個網路位址再來都不收，撤銷註冊後才重新算；有要求配對碼時同時換一組新的。這是照位址認的：同一個位址後面的其他電腦會一起被擋，對方換了位址也擋不住。

### 連線有加密，但不驗證對方是誰

每次註冊會產生一把臨時金鑰和一張自己簽的憑證，訊息和抄錄的照片都走加密連線；視訊本身由 WebRTC 加密。這擋得住同一個網路上只是在旁邊監聽的人。憑證是自己簽的、電腦端不檢查，所以擋不住有人刻意假裝成看板。這是刻意的取捨：不做身分驗證，換來不用任何設定就能連。

### 鏡頭控制為什麼自己寫

縮放、對焦、擷取畫面走自己寫的 Android 程式（`android/.../CameraControl.kt`）。視訊套件自帶的控制在設定縮放或對焦時會把鏡頭的設定整組換掉、互相蓋掉，擷取出來的又是壓縮過的圖。代價是這段程式用到套件沒有公開的欄位，升級 `flutter_webrtc` 前要對照新版原始碼確認。

### 檔案結構

| 位置 | 內容 |
|---|---|
| `lib/main.dart` | 進入點，把真的服務接上 |
| `lib/board_controller.dart` | 看板端的流程 |
| `lib/screens/board_home.dart` | 畫面 |
| `lib/services/signal_server.dart` | 讓鄉民端連進來的入口 |
| `lib/services/limited_door.dart` | 自己接受連線、做加密交握，才限制得了數量、切斷得了 |
| `lib/services/guarded_socket.dart` | 升級成 WebSocket，並限制訊息的大小、速度，和堆著送不出去的資料 |
| `lib/services/tls_identity.dart` | 產生加密連線用的臨時金鑰與憑證 |
| `lib/services/board_advertiser.dart` | 在區域網路上廣播 |
| `lib/services/background_keeper.dart`、`android/.../BoardService.kt` | 註冊期間的前景服務，讓 App 在背景也能繼續 |
| `lib/services/board_alerts.dart`、`android/.../BoardAlerts.kt` | App 不在畫面上時會響的通知 |
| `lib/services/camera_source.dart`、`viewer_link.dart` | 鏡頭、對每個鄉民端的視訊連線 |
| `android/.../CameraControl.kt` | 縮放、對焦、擷取畫面 |
| `test/` | 單元測試與畫面測試，`fakes.dart` 是假的服務 |

### 已知限制

- 註冊期間通知列上會一直有一則通知，這是讓 App 退到背景、螢幕關掉後還能繼續給看的代價。把 App 從最近使用滑掉就等於結束，看板會從清單上消失。
- 不允許通知時，App 不在畫面上就看不到「有人在看」和「已經自動撤銷註冊」，但該停的照樣會停。
- 同一個區域網路上的人都連得進來，除非打開「需要配對碼」。
- 只有 Android 版。

---

# 架設 SOP / Setup Guide

## Part A. 拿到程式碼與工具

### 1. 從 meta-repo 拿程式碼

這個 app 用相對路徑引用 `cam-board-core`，單獨 clone 建不起來：

```bash
git clone --recurse-submodules https://github.com/beethoreven/cam-board.git
```

### 2. 安裝工具

需要 Android Studio（Java 用它內附的）和 FVM。FVM 是管理 Flutter 版本的工具，版本寫在 meta-repo 根目錄的 `.fvmrc`。

```bash
dart pub global activate fvm
```

```bash
fvm install
```

## Part B. 測試、執行、建置

以下都在 `cam-board-client` 資料夾裡執行。

### 1. 測試

```bash
fvm flutter analyze && fvm flutter test
```

### 2. 在手機上執行

手機用 USB 接上電腦，並在手機的開發人員選項裡打開「USB 偵錯」。

```bash
fvm flutter run
```

### 3. 建置正式版

```bash
fvm flutter build apk --release --target-platform android-arm64
```

成品在 `build/app/outputs/flutter-apk/app-release.apk`。

### 4. 用自己的金鑰簽章（選用）

Android 靠簽章判斷新版能不能蓋過舊版。照 `android/key.properties.example` 建立 `android/key.properties`，填上金鑰檔的位置、別名和密碼；這個檔不進版本控制。沒有這個檔時正式版會建置失敗，開發版不受影響。只是要在自己的手機上試正式版，加上 `-P allowDebugSigning=true` 改用開發用的金鑰簽章：裝得起來，但之後換了金鑰就得先移除舊版，也不能拿去發佈。

## Part C. 環境變數總覽

這個 app 不使用任何環境變數。

---

# English

## cam-board-client — board side (Android app "鄉民看板")

The app that runs on the phone propped up over the handwritten paper. This document has two independent parts; read whichever you need:

- **[Project Report](#project-report)**: what the app does and why a few key designs look the way they do.
- **[Setup Guide](#setup-guide)**: how to build it from scratch and install it on a phone.

The two parts are deliberately separate; do not read them interleaved. The report is background, the guide is an operating manual.

---

## Project Report

### What This Is

After "註冊" (register) is pressed, the phone advertises itself on the local network and opens an entry point for computers to connect. The camera is opened only while a computer is watching, and the picture is sent straight to it; pressing "拍照" (shoot) sends the current uncompressed frame to the computers that are recording. There is no server and no sign-in.

### System Architecture

```
cam-board/                 ← meta-repo, not deployed itself
├── cam-board-core/        ← rules shared by both sides
├── cam-board-client/      ← this repo: board side (Android)
├── cam-board-host/        ← viewer side (macOS)
└── cam-board-web/         ← website
```

`lib/board_controller.dart` wires the rules from core to the services in `lib/services/` (advertising, the entry point, the camera, video links). Every service is defined as an interface first and replaced by a fake in tests.

### Why the camera opens only when someone is watching

An open camera drains the battery and heats the phone, and nothing shows the camera while waiting. So it opens when the first viewer joins and closes when the last one leaves. This is deliberate; do not change it to open on registration.

### Why viewer requests are handled one at a time

Handling a join opens the camera and sets up a connection, with several waits in between. Without a queue, another viewer joining during a gap would open the camera twice, and the same viewer disconnecting then would leave an ownerless connection and a camera that never closes. So joins, leaves, "不給看了" (stop showing) and unregistering each finish before the next begins.

### Ending a viewing cuts first and explains afterwards

Nothing in the queue may wait for the other side. A viewer can stay connected without reading anything (a stuck network does exactly that), and waiting for it would keep "不給看了" and unregistering from ever running. So ending a viewer closes its video link and the camera first, then tells it why, and cuts the connection after one second at most. The moment a button is pressed, the picture stops being sent without waiting for the queue. "等候中" (waiting) on screen means the video links and the camera really are closed.

Cutting means closing the lowest-level connection directly (`Arrival` in `limited_door.dart`): `destroy()` on a dart:io encrypted connection does not actually disconnect while data is still waiting to be sent.

### Registering is consent for the network at that moment

Registering agrees to let people on that network watch. When the phone later joins another network, new viewers are held off: if the app is on screen it asks whether to continue there; if not, it unregisters itself one minute after leaving the original network and posts a notification. It also unregisters itself when nobody has watched for a long time. When someone joins while the app is not on screen, a notification says so and offers "不給看了" directly. The rules are in `network_watch.dart` of `cam_board_core`. A network is recognised by the first three parts of the address, so two different networks that happen to share them cannot be told apart if the phone moves between them within a minute.

### The entry point is on the local network, so it screens connections first

Anyone can reach the entry point, so a few kinds of connection are refused up front: ones made by web pages, ones not from the local network, and too many from one address. The encrypted handshake and the start of viewing each have a deadline. Connections that are not watching yet are counted separately from those that are; when they are full, the earliest one gives way instead of newcomers being refused. Connections that send oversized data (including one message split into many small pieces), send too fast, or never read are cut. The numbers and rules are in `connection_limits.dart` of `cam_board_core`. This screens out misbehaving connections; it is not identity verification. When needed, "需要配對碼" (require a pairing code) can be switched on so that a viewer must enter the digits shown on screen. While someone is watching, each viewer is listed with a "請出去" (ask to leave) button that ends only that viewer; for the rest of this registration nothing from the same network address is accepted, and unregistering resets it; if a pairing code is required, a new one is issued at the same time. This goes by address: other computers behind the same address are refused too, and a viewer who changes address is not stopped.

### The connection is encrypted, but the peer is not verified

Each registration generates a temporary key and a self-signed certificate; messages and recorded photos travel over an encrypted connection, and the video itself is encrypted by WebRTC. That keeps out anyone merely listening on the same network. The certificate is self-signed and the computer does not check it, so it does not stop someone deliberately impersonating a board. This is a deliberate trade-off: no identity verification, in exchange for connecting with no setup at all.

### Why camera control is written by hand

Zoom, focus and frame capture go through hand-written Android code (`android/.../CameraControl.kt`). The video package's own controls replace the whole camera configuration when setting zoom or focus, overwriting each other, and what they capture is a compressed image. The cost is that this code uses fields the package does not expose, so check them against the new source before upgrading `flutter_webrtc`.

### File Structure

| Location | Contents |
|---|---|
| `lib/main.dart` | Entry point; wires in the real services |
| `lib/board_controller.dart` | The board side's flow |
| `lib/screens/board_home.dart` | The screen |
| `lib/services/signal_server.dart` | The entry point viewers connect to |
| `lib/services/limited_door.dart` | Accepts connections and does the encrypted handshake itself, so they can be counted and cut |
| `lib/services/guarded_socket.dart` | Upgrades to WebSocket and caps message size, message rate and unsent data |
| `lib/services/tls_identity.dart` | Generates the temporary key and certificate for the encrypted connection |
| `lib/services/board_advertiser.dart` | Advertising on the local network |
| `lib/services/background_keeper.dart`, `android/.../BoardService.kt` | The foreground service that runs while registered, so the app keeps working in the background |
| `lib/services/board_alerts.dart`, `android/.../BoardAlerts.kt` | Audible notifications while the app is not on screen |
| `lib/services/camera_source.dart`, `viewer_link.dart` | The camera; the video link to each viewer |
| `android/.../CameraControl.kt` | Zoom, focus, frame capture |
| `test/` | Unit and widget tests; `fakes.dart` holds the fake services |

### Known Limitations

- While registered, a notification stays in the status bar; that is the price of keeping the picture going after the app is sent to the background or the screen is turned off. Swiping the app away from recents ends it, and the board disappears from the list.
- If notifications are not allowed, "someone is watching" and "unregistered automatically" cannot be seen while the app is not on screen, but whatever should stop still stops.
- Anyone on the same local network can connect unless "需要配對碼" is switched on.
- Android only.

---

# Setup Guide

## Part A. Get the code and the tools

### 1. Get the code from the meta-repo

The app references `cam-board-core` by a relative path and will not build when cloned alone:

```bash
git clone --recurse-submodules https://github.com/beethoreven/cam-board.git
```

### 2. Install the tools

You need Android Studio (use the Java bundled with it) and FVM. FVM is a Flutter version manager; the version is in `.fvmrc` at the root of the meta-repo.

```bash
dart pub global activate fvm
```

```bash
fvm install
```

## Part B. Test, run, build

Run everything below inside the `cam-board-client` folder.

### 1. Test

```bash
fvm flutter analyze && fvm flutter test
```

### 2. Run on a phone

Connect the phone by USB and switch on "USB debugging" in the phone's developer options.

```bash
fvm flutter run
```

### 3. Build the release version

```bash
fvm flutter build apk --release --target-platform android-arm64
```

The output is `build/app/outputs/flutter-apk/app-release.apk`.

### 4. Sign with your own key (optional)

Android uses the signature to decide whether a new version may replace an old one. Create `android/key.properties` following `android/key.properties.example`, filling in the key file's location, alias and passwords; this file is not under version control. Without it a release build fails; debug builds are not affected. To try a release build on your own phone only, add `-P allowDebugSigning=true` to sign with the debug key: it installs fine, but switching keys later means removing the old version first, and it must not be published.

## Part C. Environment variables

This app uses no environment variables.
