# Reliable OMI 総合リファレンス

この文書は、Omi AI ウェアラブルの BLE 音声同期信頼性を改善するプロジェクト「Reliable OMI」に関するすべての調査結果、技術的知見、設計判断、実装ガイドを統合したものである。

---

## 1. プロジェクト概要

### 1.1 目的

Omi デバイスがキャプチャした音声を **漏れなく iPhone で受信し、自前サーバーに転送する**。

### 1.2 手段

- PAL プロジェクト（github.com/nelcea/PAL）をフォークしたネイティブ Swift iOS アプリ
- ストック Omi ファームウェアを使用（改変不要）
- Claude Code CLI をメイン開発環境とし、Xcode は実機テスト時のみ使用

### 1.3 スコープ

- 個人使用（1台の Omi + 1台の iPhone）
- 信頼性が最優先、機能は最小限
- Flutter を排除し、ネイティブ CoreBluetooth で実装

---

## 2. なぜ Omi の BLE 同期は不安定なのか

### 2.1 根本原因の階層

Omi の信頼性問題は **単一の原因ではなく、5つの要因が複合的に重なるカスケード劣化** である。

**要因1: Flutter のプラットフォームチャネルオーバーヘッド。** flutter_blue_plus の全 BLE 操作がネイティブ→Dart のシリアライゼーションを伴い、Notification 1回あたり 1〜5ms のレイテンシが追加される。ピークスループットはネイティブ比で 20〜30% 低下。

**要因2: flutter_blue_plus のバックグラウンドサポートの不完全さ。** iOS CoreBluetooth Background Processing の完全サポートは GitHub Issue #846 で要望されたまま未実装。バックグラウンドからの復帰時、Dart エンジン全体の再起動が必要で、iOS が与える約10秒の実行ウィンドウの大部分を消費する。

**要因3: リアルタイムストリーミング前提の設計。** Omi は元々「BLE が生きている間だけ音声を送る」設計で、SD カード同期は後付け。ファームウェアとアプリの転送ロジックがバースト転送に最適化されていない。

**要因4: BLE プロトコルの不安定さ。** GitHub の PR 履歴に fix→revert→fix のサイクルが多数見られる（PR #3471, #3723, #3724, #3725）。2026年2月時点でも P1（Critical）の BLE バグが複数オープン。

**要因5: L2CAP CoC へのアクセス不能。** flutter_blue_plus は GATT 操作のみ対応で、L2CAP Connection-Oriented Channels を使えない。ネイティブ CoreBluetooth なら CBL2CAPChannel でクレジットベースのフロー制御が利用可能（ただし Omi ファームウェアは未対応のため、本プロジェクトでも GATT Notification を使用）。

### 2.2 Limitless Pendant との比較が示す証拠

Limitless Pendant は独自アプリでは100時間バッテリー・安定 BLE 接続で知られていたが、Omi アプリで接続すると同様の切断問題が発生する。**同一ハードウェアが Omi アプリでのみ不安定になる事実は、問題の根本がアプリ側にあることを強く示唆する。**

Limitless の CTO Jay Hickey は Facebook Reality Labs で Ray-Ban Meta スマートグラスの初代 iOS エンジニアであり、ネイティブ Swift + CoreBluetooth でバッチオフロード型の設計を採用していた。

### 2.3 BLE 帯域はボトルネックではない

Opus 16kHz モノラルの音声は約 16kbps（2KB/s）。iOS 上の BLE 実効スループットは 32〜80kbps（保守的な見積もり）で、10倍以上の余裕がある。2M PHY + DLE では 300〜600kbps に達する。**問題はスループットではなく、接続維持とバックグラウンド実行の信頼性。**

---

## 3. Omi ハードウェアとファームウェア

### 3.1 ハードウェア仕様

| | DevKit 2 | CV1 (Consumer) |
|---|---------|----------------|
| MCU | nRF52840 (ARM Cortex-M4F, 64MHz) | nRF5340 (デュアルコア) |
| RAM | 256KB | 512KB (App) + 64KB (Net) |
| Flash | 1MB | 1MB (App) + 256KB (Net) |
| ストレージ | SD カード (8GB) | SD カード |
| RTOS | Zephyr | Zephyr |
| SDK | nRF Connect SDK v2.7.0 | nRF Connect SDK v2.9.0 |

### 3.2 ファームウェアの動作モード

ファームウェア（v3.0.13時点）は **デュアルモード** で動作する。`transport.c` 内の `use_storage` フラグが制御。

- **BLE 接続中**: PDM マイク → Opus エンコード → GATT Notification で iPhone にリアルタイム送信
- **BLE 切断時**: PDM マイク → Opus エンコード → SD カード（FatFS, FAT32）に自動書き込み

切り替えは **ファームウェアが自律的に行う**。アプリ側のアクションは不要。再接続後、アプリがストレージサービスにコマンドを送信すれば、SD カードから未同期音声を回収できる。

### 3.3 ファームウェアの改変は不要

SD カード録音と同期機能は 2025年10月に公式リリース済み（アプリ v1.0.74+440「Offline Storage & Sync」）。既知バグ（CV1 認識問題等）は v3.0.13 で主要な修正が入っている。**ストック Omi ファームウェアのまま、iOS 側の実装だけで信頼性を改善できる。**

### 3.4 Flash Kit

- **DevKit**: UF2 ドラッグ＆ドロップ（Flash Kit 不要）。RST ダブルクリック → USB ドライブとしてマウント → zephyr.uf2 コピー
- **CV1**: Segger J-Link プログラマ + SWD ケーブル。ネットワークコアを先にフラッシュ、次にアプリケーションコア

---

## 4. BLE プロトコル仕様

### 4.1 GATT サービス

| サービス | UUID | 説明 |
|---------|------|------|
| Battery Service | `0x180F` | バッテリーレベル (0-100, Notify) |
| Device Information | `0x180A` | ファームウェアバージョン等 |
| Audio Streaming | `19B10000-E8F2-537E-4F6C-D104768A1214` | 音声ストリーミング |
| Storage (非公開) | `19B1xxxx-E8F2-537E-4F6C-D104768A1214` | SD カード同期 |

Audio Streaming Service の Characteristic:

| 名称 | UUID | Property | 説明 |
|------|------|----------|------|
| Audio Data | `19B10001-...1214` | Notify | Opus 音声パケット |
| Codec Type | `19B10002-...1214` | Read | コーデック種別 |
| Speaker | `19B10003-...1214` | Write | 未使用 |

### 4.2 音声パケットフォーマット

- コーデック: Opus (SILK モード, 可変ビットレート)
- サンプルレート: 16kHz
- チャネル: モノラル
- フレーム長: 160サンプル = 10ms
- ビットレート: 約 16kbps (2KB/s)

各 BLE Notification の構造:

```
[3バイトヘッダ][Opus ペイロード]

ヘッダ:
  Byte 0: シーケンス番号 下位バイト
  Byte 1: シーケンス番号 上位バイト (16ビット, 0-65535, 巡回)
  Byte 2: フラグメントインデックス (MTU分割時の番号)
```

### 4.3 SD カード同期プロトコル

公式ドキュメント未記載。ファームウェアの `storage.c` に実装。コマンド・レスポンス型:

1. アプリ → ストレージ Characteristic に書き込みコマンド
2. ファームウェア → `read_audio_data()` で SD カードから読み出し
3. ファームウェア → `bt_gatt_notify()` でチャンク転送
4. 転送完了時に終了マーカー

リファレンス実装:
- ファームウェア側: `firmware/omi/src/storage.c` の `storage_write_handler()`, `parse_storage_command()`
- Flutter アプリ側: `app/lib/services/devices/omi/omi_connection.dart`

### 4.4 デバイス検出

```swift
let audioServiceUUID = CBUUID(string: "19B10000-E8F2-537E-4F6C-D104768A1214")
centralManager.scanForPeripherals(withServices: [audioServiceUUID])
```

デバイス名は通常 "Omi" または "Friend" で始まる。

---

## 5. iOS CoreBluetooth の挙動

### 5.1 バックグラウンド実行モデル

`bluetooth-central` バックグラウンドモード有効時:
- バックグラウンドでも BLE デリゲートコールバックが発火する
- GATT Notification を継続受信できる
- ただし **約10秒の実行ウィンドウ** 制限がある
- iOS はメモリ圧迫時にアプリを終了できる
- ユーザーの強制終了、Bluetooth トグル、デバイス再起動では State Restoration が無効

### 5.2 3層防御アーキテクチャ

**第1層: AVAudioSession（最重要）。** `audio` バックグラウンドモード + アクティブな AVAudioSession でアプリを無期限にバックグラウンド稼働させる。Apple DTS 公式回答で「BLE 音声ストリーミングアプリはアクティブな AVAudioSession により活性化を維持できる」と確認済み。

**第2層: bluetooth-central バックグラウンドモード。** CoreBluetooth の標準バックグラウンドサポート。Notification 受信、接続管理、再接続が可能。

**第3層: State Preservation & Restoration。** `CBCentralManagerOptionRestoreIdentifierKey` でオプトイン。iOS がアプリを終了した場合でも、BLE イベント発生時にバックグラウンドで再起動される。

実効的なデータキャプチャ率の見積もり:
- 3層防御 + SD カード同期: **95%以上リアルタイム + 残りは SD カード回収**
- bluetooth-central のみ: 70〜85%
- ユーザー強制終了の最悪ケース: 30〜50%（SD カード同期で後から回収可能）

### 5.3 接続パラメータ

- iOS は接続間隔を最低 15ms（15ms の倍数）に制限する
- 実際には 30ms にネゴシエートされることが多い
- Supervision timeout は iOS が 720ms に設定（Android の 5000ms と比較して短い）
- MTU は iOS 14+ で通常 247バイトをネゴシエート
- iOS 16.0 の MTU リグレッション（517→247→23）は 16.1 で修正済み

### 5.4 CBError コード一覧

| Code | 名前 | 意味 |
|------|------|------|
| 0 | Unknown | 不明なエラー |
| 6 | ConnectionTimeout | 接続タイムアウト |
| 7 | PeripheralDisconnected | デバイス側が切断 |
| 14 | PeerRemovedPairingInfo | ペアリング情報削除 |
| 15 | EncryptionTimedOut | 暗号化タイムアウト (iOS 14+) |

### 5.5 HCI 切断理由コード

| Code | 名前 | 意味 |
|------|------|------|
| 0x08 | Connection Timeout | Supervision timeout 超過 |
| 0x13 | Remote User Terminated | デバイス側が意図的に切断 |
| 0x16 | Local Host Terminated | iOS 側が切断 |
| 0x22 | LL Response Timeout | Link Layer 応答なし |
| 0x28 | Instant Passed | パラメータ更新の同期失敗 |
| 0x3E | Connection Failed to Establish | 接続確立失敗 |

### 5.6 CoreBluetooth 実装の鉄則

- **async/await を CoreBluetooth コールバック内で使わない。** デリゲートベースのみ。非決定論的動作を引き起こす。
- **BLE 関連コードは専用の serial DispatchQueue で実行する。**
- **Opus デコーダはセッション中使い回す。** パケットごとに生成すると深刻な歪み。
- **`didDisconnectPeripheral` で即座に `connect()` を呼ぶ。** iOS の `connect()` にタイムアウトはなく、システムが接続管理する。
- **切断時に AsyncStream を close しない。** データが流れないだけで、ストリーム自体は生存。
- **L2CAP CoC は使わない。** バックグラウンドでの信頼性に問題があり、Omi ファームウェアも未対応。

---

## 6. 既存プロジェクトと SDK

### 6.1 PAL（フォーク元）

- リポジトリ: github.com/nelcea/PAL
- 作者: Eric Bariaux
- ライセンス: MIT
- 実装済み: CoreBluetooth 接続、Audio Characteristic 購読、Opus デコード（alta/swift-opus）、WAV 録音
- 未実装: バックグラウンド BLE、State Restoration、自動再接続、SD カード同期、サーバー転送
- 参考ブログ: ericbariaux.com（Opus デコードの技術的落とし穴が詳細に記録）

### 6.2 公式 Swift SDK（omi_lib）

- ドキュメント: docs.omi.me/doc/developer/sdk/swift
- 提供 API: `OmiManager` クラス（`startScan`, `endScan`, `connectToDevice`, `connectionUpdated`, `getLiveTranscription`, `getLiveAudio`）
- オンデバイス Whisper 文字起こし機能あり
- バックグラウンド BLE、State Restoration は未実装
- プロダクション品質には程遠いが、Whisper 統合が有用

### 6.3 Omi リポジトリ構造

```
BasedHardware/omi/
├── firmware/
│   ├── omi/          # CV1 用 (nRF5340, NCS v2.9.0)
│   └── devkit/       # DevKit 用 (nRF52840, NCS v2.7.0)
├── app/              # Flutter アプリ (iOS/Android/macOS)
├── backend/          # Python FastAPI + Firebase
├── sdks/
│   ├── swift/        # Swift SDK (omi_lib)
│   └── react-native/ # React Native SDK
└── docs/             # docs.omi.me
```

### 6.4 その他の関連プロジェクト

- **PLAUD SDK**: iOS バイナリフレームワーク。Store-and-forward の本番品質参照実装だがソース非公開
- **OpenEarable**: nRF5340 オープンソースイヤラブル。BLE 48kHz 音声対応だがアプリは Flutter
- **Owl Project**: カスタム「Bee」デバイス用。ネイティブ iOS アプリ含む
- **alta/swift-opus**: Swift Package Manager 対応の Opus バインディング

---

## 7. アーキテクチャ設計

### 7.1 レイヤー構造

```
Layer 4: Delivery      「音声をサーバーに届ける」
Layer 3: Continuity    「音声の連続性を保証する」
Layer 2: Acquisition   「デバイスから音声を取得する」
Layer 1: Transport     「バイト列を運ぶ」
```

**上位レイヤーは下位レイヤーの存在を知らない。** Layer 4 は BLE という単語を知らない。Layer 3 は Omi という名前を知らない。

### 7.2 各レイヤーのインターフェース

**Layer 1: TransportChannel**
```swift
protocol TransportChannel {
    var incomingData: AsyncStream<Data> { get }
    var isConnected: Bool { get }
    func start() async
    func stop()
}
```

**Layer 2: AudioPacketSource**
```swift
struct TaggedPacket {
    let sequenceNumber: UInt32
    let capturedAt: Date
    let receivedAt: Date
    let opusFrame: Data
    let source: PacketSource  // .realtime | .offlineSync
}

protocol AudioPacketSource {
    var packets: AsyncStream<TaggedPacket> { get }
    func start() async
    func stop()
}
```

**Layer 3: AudioTimeline**
```swift
struct AudioSegment {
    let id: UUID
    let startTime: Date
    let endTime: Date
    let duration: TimeInterval
    let audio: Data
    let metadata: SegmentMetadata
}

protocol AudioTimeline {
    var segments: AsyncStream<AudioSegment> { get }
    func start() async
    func stop()
}
```

**Layer 4: AudioDelivery**
```swift
protocol AudioDelivery {
    func enqueue(_ segment: AudioSegment) async
    var receipts: AsyncStream<DeliveryReceipt> { get }
    var pendingCount: Int { get }
}
```

### 7.3 不変条件

1. 各レイヤーは start/stop のみ公開。内部のリトライ・再接続を上位に要求しない
2. エラーは吸収するか metadata で報告。throw しない
3. AsyncStream が主要出力。上位は `for await` で消費するだけ
4. BLE 切断中も AsyncStream は close しない
5. Layer 2 で 16ビットシーケンス番号を 32ビット単調増加に正規化
6. Layer 3 の出力は常に時系列順、ギャップなし

### 7.4 ディレクトリ構造

```
reliable-omi/
├── CLAUDE.md
├── .mcp.json
├── Sources/
│   ├── App/              # Composition Root + UI
│   ├── Delivery/         # Layer 4
│   ├── Continuity/       # Layer 3
│   ├── Acquisition/      # Layer 2
│   └── Transport/        # Layer 1
└── Tests/
    ├── DeliveryTests/
    ├── ContinuityTests/
    ├── AcquisitionTests/
    └── TransportTests/
```

**Sources 配下に BLE、Bluetooth、CoreBluetooth という単語は現れない。**

### 7.5 テスト戦略

| レイヤー | 実機要否 | モック |
|---------|---------|-------|
| Layer 4 | 不要 | MockAudioTimeline |
| Layer 3 | 不要 | MockAudioPacketSource |
| Layer 2 | 不要 | MockTransportChannel |
| Layer 1 | **実機必須** | モック不可 |

---

## 8. 開発環境

### 8.1 Claude Code CLI がメイン

日常の開発は Claude Code + ターミナルで完結する:
- Swift コード生成・編集
- `xcodebuild` でビルド・テスト
- `xcrun devicectl` で実機デプロイ
- `log stream` でリアルタイム BLE ログ監視
- XcodeBuildMCP 経由のビルド自動化
- Xcode MCP ブリッジ（`xcrun mcpbridge`）で Xcode 機能にアクセス

### 8.2 Xcode が必要な場面（極少）

- 初回: Signing & Capabilities 設定（bluetooth-central, audio）
- 稀: Instruments でバッテリープロファイリング
- 稀: ブレークポイントでのステップ実行

### 8.3 nix-darwin 管理項目

- `nodejs_22`（XcodeBuildMCP の実行に必要）
- CLI 用 MCP 設定（`~/.claude.json`）
- Xcode Agent 用 MCP 設定（絶対パス版、`~/Library/Developer/Xcode/CodingAssistant/ClaudeAgentConfig/.claude`）
- commands/skills の symlink（`~/.claude/` → Xcode Agent Config）

### 8.4 Xcode Agent との設定共有

| 設定 | CLI | Xcode Agent |
|------|-----|-------------|
| `~/.claude/CLAUDE.md` | 読む | **読む** |
| プロジェクト `CLAUDE.md` | 読む | 読む |
| `~/.claude.json`（MCP） | 読む | **無視** |
| `~/.claude/commands/` | 読む | **無視**（symlink で対処） |
| `~/.claude/skills/` | 読む | **無視**（symlink で対処） |

環境判別: `CLAUDE_CONFIG_DIR` 環境変数に `Xcode/CodingAssistant` を含むかどうかで判別。プロジェクトの CLAUDE.md に記述して CLI/Xcode 両対応にする。

### 8.5 実機 BLE デバッグの CLI ワークフロー

```bash
# ビルド＋実機デプロイ
xcodebuild -project PAL.xcodeproj -scheme PAL \
  -destination 'platform=iOS,name=YuiのiPhone' build
xcrun devicectl device install app --device <UDID> build/PAL.app

# BLE ログ監視
log stream --device <UDID> \
  --predicate 'subsystem == "com.reliableomi.ble"' \
  --level debug | tee /tmp/ble-debug.log

# パケットロス率計算
grep "seq=" /tmp/ble-debug.log | awk '{print $NF}' | sort -n | \
  awk 'NR>1{gaps+=$1-prev-1; total++} {prev=$1} END{printf "Loss: %.2f%%\n", gaps*100/total}'
```

---

## 9. Claude Code スキル

3つのスキルがレイヤー構造に対応:

| スキル | 対応レイヤー | 発火条件 |
|--------|------------|---------|
| `ble-debug` | Layer 1 横断 | 切断、パケットロス、スループット低下の診断 |
| `omi-protocol` | Layer 2 内部 | Omi パケット解析、SD カード同期の実装 |
| `ios-background-ble` | Layer 1 内部 | バックグラウンド停止、State Restoration の実装 |

設置場所: `~/.claude/skills/{ble-debug,omi-protocol,ios-background-ble}/SKILL.md`

---

## 10. 実装ロードマップ

### Phase 0: 環境構築（1〜2日）

- nix-darwin で Claude Code 環境を宣言的に構築
- PAL をフォーク、CLAUDE.md と .mcp.json を配置
- ストック Omi ファームウェアで BLE 接続→パケットロス率のベースライン測定

### Phase 1: Layer 1 — Transport（1〜2週間）

- BLETransportChannel 実装（CoreBluetooth デリゲート一式）
- 3層防御（AVAudioSession + bluetooth-central + State Restoration）
- 自動再接続（指数バックオフ付き）
- 構造化 OSLog（subsystem: com.reliableomi.ble）

### Phase 2: Layer 2 — Acquisition（1〜2週間）

- OmiRealtimeAudioSource（3バイトヘッダ解析、フラグメント再組立、シーケンス正規化）
- OmiStorageSyncSource（SD カード同期プロトコル、Flutter アプリのコードをリファレンス）
- MergedAudioPacketSource（リアルタイム + オフライン同期の統合）

### Phase 3: Layer 3 — Continuity（1週間）

- BufferedAudioTimeline（順序バッファ、重複排除、ギャップ検出、セグメント化）
- Opus デコーダ管理
- ローカルファイル永続化

### Phase 4: Layer 4 — Delivery（1週間）

- PersistentAudioDelivery（HTTP/WebSocket サーバー送信）
- ローカル永続キュー
- リトライ + ネットワーク監視

### Phase 5: 最適化（継続的）

- 接続パラメータ最適化（DLE、2M PHY）
- バッテリー消費プロファイリング
- 長時間オフラインテスト（8時間録音→一括同期）

---

## 11. 参考リソース

### Omi 公式

- リポジトリ: github.com/BasedHardware/omi
- ドキュメント: docs.omi.me
- プロトコル仕様: docs.omi.me/doc/developer/Protocol
- Swift SDK: docs.omi.me/doc/developer/sdk/swift
- チェンジログ: feedback.omi.me/changelog
- ファームウェアビルド: docs.omi.me/doc/developer/firmware/Compile_firmware
- フラッシュ手順: docs.omi.me/doc/get_started/Flash_device

### PAL プロジェクト

- リポジトリ: github.com/nelcea/PAL
- Opus デコード解説: ericbariaux.com/posts/opus-decoding-in-swift/
- プロジェクト解説: ericbariaux.com/posts/the-pal-project

### Apple 公式

- CoreBluetooth バックグラウンド処理: developer.apple.com/library/archive/documentation/.../CoreBluetoothBackgroundProcessingForIOSApps
- BLE 接続パラメータガイドライン: developer.apple.com/library/archive/qa/qa1931
- PacketLogger: Additional Tools for Xcode からダウンロード

### BLE 技術リファレンス

- BLE スループット入門: interrupt.memfault.com/blog/ble-throughput-primer
- iOS バックグラウンド BLE ベストプラクティス: punchthrough.com/leveraging-background-bluetooth-for-a-great-user-experience
- BLE スループット最大化: punchthrough.com/ble-throughput-part-4

### Memfault / 観測性

- nRF Connect SDK 統合: docs.memfault.com/docs/mcu/nordic-nrf-connect-sdk-guide
- Memfault Diagnostic Service: docs.memfault.com/docs/mcu/mds
- nRF Cloud powered by Memfault: nordicsemi.com/Nordic-news/2025/09/...

### Claude Code / 開発環境

- XcodeBuildMCP: github.com/getsentry/XcodeBuildMCP
- Claude Code + iOS 開発ガイド: github.com/keskinonur/claude-code-ios-dev-guide
- Xcode 内 Claude Agent のリアルな使用感: marc0.dev/en/blog/xcode-26-3-claude-agent-what-actually-works-and-what-doesnt
- Xcode 26.3 + Claude Agent 設定: fatbobman.com/en/posts/xcode-263-claude
- iOS アプリの Claude Code 書き換え体験記: twocentstudios.com/2025/06/22/vinylogue-swift-rewrite
- CLI BLE デバッグループ: twocentstudios.com/2025/12/27/closing-the-loop-on-ios-with-claude-code

### Nix / MCP サーバー

- MCP サーバー Nix フレーク: github.com/natsukium/mcp-servers-nix
- MCP プリセット (home-manager): github.com/roman/mcps.nix
- AI ツール Nix パッケージ: github.com/numtide/nix-ai-tools

### Opus コーデック

- alta/swift-opus: github.com/alta/swift-opus
- Swift での Opus 扱い方: nickarner.com/notes/working-with-the-opus-audio-codec-in-swift

### コミュニティ比較レビュー

- Limitless vs Omi 実使用比較: mikecann.blog/posts/i-tried-the-limitless-ai-and-omi-ai-so-you-dont-have-to
- ウェアラブル AI 比較: umevo.ai/blogs/ume-all-posts/limitless-vs-bee-vs-omi-the-wearable-ai-showdown
- Omi リバースエンジニアリング: binhsarchive.substack.com/p/reverse-engineer-friend-by-avi-schiffmann