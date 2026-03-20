# SD Card Sync 実装プラン

## Overview

Omi デバイスの SD カードから、BLE 接続中に過去の録音データを最大限吸い出す機能を実装する。現在のリアルタイムストリーミング（~24 分でバックグラウンド死）に対する根本的な解決策。

## Current State

- `RecordingPipeline` (Combine) がリアルタイム BLE ストリーミングのみ処理
- Audio Service (`19B10000`) のみ発見・登録。Storage Service (`30295780`) は未登録
- `Friend.swift` に storage 関連の UUID・コマンド一切なし
- バックグラウンド ~24 分で iOS に殺される → 切断中のデータ永久消失

## Desired End State

1. BLE 接続確立時、自動的に SD カードの未同期データ量を確認
2. リアルタイムストリーミングと並行で SD カード同期を開始
3. 440 バイト TLV ブロックから Opus フレームを抽出し、ファイルに保存
4. 転送完了 or 切断時に progress を保存し、次回接続で再開可能
5. 同期完了後に SD カードをクリア

### 検証方法

- Omi を BLE 圏外に数分置く → 圏内に戻す → SD カードから音声が回収されてファイルに保存される
- ログで転送バイト数、フレーム数、所要時間を確認

## What We're NOT Doing

- 4 層アーキテクチャへのフルリライト（後のフェーズ）
- WiFi 同期パス（ファームウェアの WiFi AP 機能）
- リアルタイムストリームとオフライン同期の統合・重複排除（Layer 3 の仕事）
- サーバーへの自動アップロード（Layer 4 の仕事）
- タイムスタンプマーカー対応（fw >= 3.0.16 のみ、初期実装では省略）

---

## Phase 1: Storage Service の BLE 登録

### Overview

BLEManager が Storage Service を発見し、characteristic を登録する。Friend デバイスが storage 関連の通知を受け取れるようにする。

### Changes Required:

#### 1.1 Friend.swift — Storage UUID 追加

**File**: `iOS/PALApp/WearableDevices/Friend.swift`

```swift
// Storage Service UUIDs (SD card sync)
static let storageServiceUUID = CBUUID(string: "30295780-4301-EABD-2904-2849ADFEAE43")
static let storageDataCharacteristicUUID = CBUUID(string: "30295781-4301-EABD-2904-2849ADFEAE43")
static let storageReadControlCharacteristicUUID = CBUUID(string: "30295782-4301-EABD-2904-2849ADFEAE43")
```

`deviceConfiguration` の `serviceUUIDs` に `storageServiceUUID` を追加。
`notifyCharacteristicsUUIDs` には storageDataCharacteristicUUID を**追加しない**（sync 開始時に明示的に subscribe）。

#### 1.2 BLEManager.swift — 複数サービスの発見

**File**: `iOS/PALApp/BLE/BLEManager.swift`

現在 `didDiscoverServices` で最初にマッチしたサービスのみ `connectedDevice` を生成している。
Storage Service も同一 peripheral 上にあるため、**全サービスの characteristic を発見・登録** する必要がある。

変更点:
- `discoverServices(nil)` は既に全サービスを発見している（現状維持）
- `didDiscoverCharacteristicsFor` で storage characteristic も `characteristicsRegistry` に登録される（既に汎用的に動作している → 変更不要の可能性が高い）

#### 1.3 Friend.swift — Storage 状態の公開

```swift
// Storage info (read from storageReadControlCharacteristic)
@Published var storageTotalBytes: UInt32 = 0
@Published var storageOffset: UInt32 = 0
@Published var storageAvailable: Bool = false
```

`valueChanges` サブスクリプションに `storageReadControlCharacteristicUUID` のハンドラを追加:
- 8+ バイトのレスポンスを `[UInt32LE, UInt32LE, UInt32LE?]` としてパース
- `storageTotalBytes`, `storageOffset` を更新
- `storageTotalBytes > storageOffset` なら `storageAvailable = true`

### Success Criteria:

#### Automated Verification:
- [ ] `xcodebuild build` が通る（コンパイルエラーなし）

#### Manual Verification:
- [ ] Xcode で実機 Run → Omi 接続 → ログに Storage Service discovered, characteristics registered が出る
- [ ] `storageTotalBytes` / `storageOffset` の値がログに出力される
- [ ] リアルタイム録音が今まで通り動作する（regression なし）

**検証手順**:
1. Omi の電源を入れ、数分間 BLE 圏外に放置（SD カードにデータが溜まる）
2. Xcode で Run → Omi に接続
3. ログで `[StorageInfo] totalBytes=XXXXX offset=YYYYY` を確認

---

## Phase 2: StorageSyncManager — SD カード同期の心臓部

### Overview

SD カードからデータを読み出す完全なコマンド・レスポンスプロトコルを実装する。

### Changes Required:

#### 2.1 StorageSyncManager.swift（新規）

**File**: `iOS/PALApp/StorageSyncManager.swift`

```swift
/// SD カードからの音声データ同期を管理する。
/// BLEManager.valueChanges を購読し、Storage Data Characteristic の
/// notification から 440 バイト TLV ブロックを受信・パースする。
final class StorageSyncManager: ObservableObject {
    @Published private(set) var syncState: SyncState = .idle
    @Published private(set) var progress: SyncProgress = .zero

    // Combine pipeline: valueChanges → filter(storageDataUUID) → parse TLV → extract frames
}
```

**SyncState**:
```swift
enum SyncState {
    case idle
    case querying        // info characteristic を read 中
    case syncing         // データ受信中
    case completed       // 転送完了
    case error(String)   // エラー
}
```

**SyncProgress**:
```swift
struct SyncProgress {
    let totalBytes: UInt32
    let receivedBytes: UInt32
    let frameCount: Int
    let startedAt: Date

    static let zero = SyncProgress(totalBytes: 0, receivedBytes: 0, frameCount: 0, startedAt: .now)
}
```

#### 2.2 Storage Protocol — コマンド送信

BLEManager に characteristic への write メソッドを追加（または既存の `writeValue` を使用）。

**READ コマンド** (6 bytes):
```
[0x00, 0x01, offset>>24, offset>>16, offset>>8, offset&0xFF]
```

**STOP コマンド** (6 bytes):
```
[0x03, 0x01, 0x00, 0x00, 0x00, 0x00]
```

**DELETE コマンド** (6 bytes):
```
[0x01, 0x01, 0x00, 0x00, 0x00, 0x00]
```

#### 2.3 Storage Protocol — 440 バイト TLV パーサ

Combine パイプラインの中間ステージとして実装:

```swift
/// 440 バイトブロックから Opus フレームを抽出する純粋関数
let parseTLVBlock: (Data) -> [Data] = { block in
    // packageOffset = 0
    // while packageOffset < block.count - 1:
    //   size = block[packageOffset]
    //   if size == 0: skip (padding)
    //   if size == 0xFF: skip 5 bytes (timestamp marker, Phase 4 で対応)
    //   frame = block[packageOffset+1 ..< packageOffset+1+size]
    //   emit frame
    //   packageOffset += size + 1
}
```

#### 2.4 受信データのファイル書き込み

`Recording.swift` と同じ Opus デコード → WAV 書き込みパスを再利用。
ただし SD カード同期は**別ファイル**に書く（`SDSync_yyyyMMdd_HHmmss.wav`）。

### Success Criteria:

#### Automated Verification:
- [ ] `xcodebuild build` が通る

#### Manual Verification:
- [ ] Omi を数分 BLE 圏外に放置 → 圏内に戻す
- [ ] アプリから手動で sync 開始（UI ボタンまたはログトリガー）
- [ ] ログに `[SDSync] READ command sent, offset=0` → `[SDSync] Received block N, frames=M` → `[SDSync] Transfer complete, total frames=XXX` の流れが出る
- [ ] `SDSync_*.wav` ファイルが Documents に生成され、再生可能

**検証手順**:
1. Omi を BLE 圏外に 5 分放置
2. Xcode Run → 接続
3. (暫定) デバッグ用ボタンで sync 開始
4. `log stream --predicate 'subsystem == "com.pluralreality.pal"'` でログ確認
5. Files アプリまたは Xcode Device で WAV ファイルを取り出して再生

---

## Phase 3: 接続時自動同期 + リアルタイム並走

### Overview

BLE 接続確立時に自動で SD カード同期を開始し、リアルタイムストリーミングと並行動作させる。

### Changes Required:

#### 3.1 RecordingManager への統合

**File**: `iOS/PALApp/RecordingManager.swift`

```swift
// 新しいプロパティ
private(set) var storageSyncManager: StorageSyncManager?
```

`handleReconnect(device:)` に SD カード同期開始を追加:
1. `pipeline?.resume()` (既存)
2. `friend.enableAudioNotify()` (既存)
3. **NEW**: `storageSyncManager?.startSync()` — storage info を read → 未同期データがあれば READ コマンド発行

`handleDisconnect()` に同期中断を追加:
1. `pipeline?.suspend()` (既存)
2. **NEW**: `storageSyncManager?.handleDisconnect()` — 現在の offset を保存

#### 3.2 並行動作の保証

リアルタイムストリーミングと SD カード同期は **異なる GATT Characteristic** を使う:
- リアルタイム: `19B10001` (Audio Data)
- SD カード: `30295781` (Storage Data)

`BLEManager.valueChanges` は全 characteristic の更新を publish するため、UUID でフィルタすれば自然に分離される。追加のロック・排他制御は不要。

#### 3.3 ContentView の更新

**File**: `iOS/PALApp/ContentView.swift`

同期状態の表示を追加:
- `syncState == .syncing` → プログレスバーまたはテキスト表示
- `syncState == .completed` → 完了表示 + 同期されたファイル数

### Success Criteria:

#### Automated Verification:
- [ ] `xcodebuild build` が通る

#### Manual Verification:
- [ ] Omi を 5 分圏外放置 → 圏内に戻す → **自動的に** SD カード同期が始まる
- [ ] 同期中にリアルタイム録音ボタンを押す → 両方が同時動作する
- [ ] 同期中に BLE 切断 → 再接続 → 同期が前回の offset から再開する
- [ ] UI に同期進捗が表示される

---

## Phase 4: 信頼性強化

### Overview

Heartbeat、中断再開、エラー回復、同期完了後の SD カードクリアを実装する。

### Changes Required:

#### 4.1 Heartbeat 送信

100 ブロック受信ごとに HEARTBEAT コマンド (`[0x32, 0x01]`) を送信。
ファームウェアが offset をフラッシュに保存するトリガーになる。

#### 4.2 中断からの再開

`StorageSyncManager` に offset 永続化を追加:
- `UserDefaults` に `lastSyncOffset` と `lastSyncTotalBytes` を保存
- 次回接続時: info read → `totalBytes` が前回と一致 → `lastSyncOffset` から再開
- `totalBytes` が変わっていれば新しいデータが書かれた → offset 0 から再開

#### 4.3 同期完了後の SD カードクリア

全データ受信完了（firmware から `0x64` 受信）後:
1. 受信データの整合性確認（フレーム数 × 平均サイズ ≈ totalBytes）
2. DELETE コマンド送信 (`[0x01, 0x01, 0x00, 0x00, 0x00, 0x00]`)
3. DELETE 成功 (`0xC8` 受信) を確認

#### 4.4 エラー回復

| 状況 | 対処 |
|------|------|
| Info read でファイルサイズ 0 | sync skip、idle に戻る |
| READ 後 5 秒データなし | timeout → retry 1 回 → 失敗なら error |
| 途中で BLE 切断 | offset 保存、再接続時に再開 |
| 不正な TLV ブロック | ブロックスキップ、ログ警告 |
| DELETE 失敗 | ログ警告のみ（次回接続時に再同期される、データは無事） |

### Success Criteria:

#### Automated Verification:
- [ ] `xcodebuild build` が通る

#### Manual Verification:
- [ ] 5 分圏外 → 接続 → 同期完了 → SD カードクリア → 再接続で `totalBytes ≈ 0`
- [ ] 同期途中で Omi の電源 OFF → ON → 再接続 → 前回の offset から再開
- [ ] 30 分以上の圏外データ → 接続 → 全量同期成功（ログで確認）
- [ ] 同期中にアプリをバックグラウンドに → 同期継続（24 分制限内）

---

## Protocol Reference

### Storage Service UUIDs

| Role | UUID |
|------|------|
| Service | `30295780-4301-EABD-2904-2849ADFEAE43` |
| Data/Command (write+notify) | `30295781-4301-EABD-2904-2849ADFEAE43` |
| Info/Read (read+notify) | `30295782-4301-EABD-2904-2849ADFEAE43` |

### Commands (App → Firmware, write to `30295781`)

| Command | Bytes | Format |
|---------|-------|--------|
| READ | 6 | `[0x00, fileNum, offset_BE[3..0]]` |
| DELETE | 6 | `[0x01, fileNum, 0, 0, 0, 0]` |
| NUKE | 6 | `[0x02, fileNum, 0, 0, 0, 0]` |
| STOP | 6 | `[0x03, fileNum, 0, 0, 0, 0]` |
| HEARTBEAT | 2 or 6 | `[0x32, fileNum, ...]` |

### Response Codes (Firmware → App, notify on `30295781`)

| Byte | Meaning |
|------|---------|
| `0x00` | Command accepted |
| `0x03` | Invalid file size / out of range |
| `0x04` | File is empty (zero size) |
| `0x05` | Offset > file size |
| `0x06` | Invalid command |
| `0x64` (100) | **Transfer complete** |
| `0xC8` (200) | DELETE succeeded |

### 440-Byte TLV Block

```
[size:u8][opus_frame:bytes]   ← repeated
[0x00]                        ← padding (skip)
[0xFF][epoch:u32le]           ← timestamp marker (fw >= 3.0.16)
```

### Info Characteristic Read (`30295782`)

Response: 8-12 bytes
```
[totalBytes:u32le][syncedOffset:u32le][?timerStart:u32le]
```

## References

- Omi firmware storage: `reference/omi/omi/firmware/devkit/src/storage.c`
- Omi Flutter sync: `reference/omi/app/lib/services/wals/sdcard_wal_sync.dart`
- Current iOS app: `iOS/PALApp/RecordingPipeline.swift`, `Friend.swift`, `BLEManager.swift`
- Architecture design: `iOS/doc/reliable-omi-architecture.md`
- Limitless research: `iOS/doc/limitless-architecture.md`
