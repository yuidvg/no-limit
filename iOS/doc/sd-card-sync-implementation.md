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

**File**: `iOS/no-limit/WearableDevices/Friend.swift`

```swift
// Storage Service UUIDs (SD card sync)
static let storageServiceUUID = CBUUID(string: "30295780-4301-EABD-2904-2849ADFEAE43")
static let storageDataCharacteristicUUID = CBUUID(string: "30295781-4301-EABD-2904-2849ADFEAE43")
static let storageReadControlCharacteristicUUID = CBUUID(string: "30295782-4301-EABD-2904-2849ADFEAE43")
```

`deviceConfiguration` の `serviceUUIDs` に `storageServiceUUID` を追加。
`notifyCharacteristicsUUIDs` には storageDataCharacteristicUUID を**追加しない**（sync 開始時に明示的に subscribe）。

#### 1.2 BLEManager.swift — 複数サービスの発見

**File**: `iOS/no-limit/BLE/BLEManager.swift`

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

**File**: `iOS/no-limit/StorageSyncManager.swift`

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

**File**: `iOS/no-limit/RecordingManager.swift`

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

**File**: `iOS/no-limit/ContentView.swift`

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

## Phase 4: 信頼性強化 ✅ (実装済)

### Overview

Heartbeat、タイムアウト、エラー回復、同期完了後の SD カードクリアを実装した。

### 実装状態

| 項目 | 状態 | 備考 |
|------|------|------|
| 4.1 Heartbeat 送信 (80 blocks ごと) | ✅ 実装済・テスト済 | SyncEffect.sendHeartbeat |
| 4.2 UserDefaults offset 永続化 | **スキップ** | firmware heartbeat checkpoint で十分 |
| 4.3 転送完了 → DELETE | ✅ コード追加済 | executeEffects 内で tearDown 前に送信。未テスト |
| 4.4a Info read でサイズ 0 → skip | ✅ | controlActions に `4: .terminal(.completed)` |
| 4.4b READ 後 10 秒データなし → timeout | ✅ コード追加済 | DispatchQueue.main.asyncAfter。未テスト |
| 4.4c 途中 BLE 切断 → 再接続再開 | ✅ テスト済 | handleReconnect が stale sync を tearDown → 再開 |
| 4.4d 不正 TLV → スキップ | ✅ テスト済 | compactMap + skipped count ログ (~0.2%) |
| 4.4e DELETE 失敗 → ログのみ | ✅ | fire-and-forget |

### アーキテクチャ上の発見（Phase 4 実装中に判明）

- **BLEManager の `.linked` タイミング修正**: `didDiscoverServices` → `didDiscoverCharacteristicsFor` 完了後に移動。全 characteristic 登録保証。
- **`.disconnected` の SwiftUI 可視性修正**: `didDisconnectPeripheral` で `.connecting` への即時上書きを除去。
- **StorageInfo 原子型**: 3 つの独立 `@Published` → `StorageInfo?` に統合。CombineLatest で willSet timing 問題を構造的に排除。
- **Functional Core / Imperative Shell**: SyncAccumulator (immutable) + reduceSyncPacket (pure) + SyncEffect (ADT)。副作用の記述と実行を分離。

---

## Phase 4.5: Facts First — Event-Sourced Recording Observability

### Overview

現状の問題は、UI のタイマー表示だけではない。録音という時間依存ドメインの「事実」が消えており、最後に残る WAV の長さだけを真実のように扱っていることが本質的な破綻点。

この phase では、`sessionRange` や `capturedSegments` を直接 mutable state として持つのではなく、まず append-only な `RecordingFact` を SSOT として記録し、必要な見え方は pure projection で導出する設計に切り替える。

この方針にすると:
- 録音中タイマー
- 保存後の実録音時間
- タイムライン UI の「撮れている区間」
- 欠損区間
- packet gap / BLE 切断 / app suspend などのデバッグ情報

を、同じ事実列から一貫して再構成できる。

### なぜ event-sourcing 的に取るのか

このドメインでは、単なる現在値よりも「何が、どの順序で起きたか」が重要。長時間録音・BLE 切断・バックグラウンド移行・SD sync 再開のような問題は、最終状態だけ見ても原因が分からない。

`Facts -> Reducer -> Projection` に分けることで:
- デバッグ時に replay できる
- projection ロジックを後から差し替えられる
- `missingSegments` を事実として保存せず、`capturedSegments` から導出できる
- 将来 `capture timestamp` の真値が取れたときに、同じ fact stream に richer な clock source を足せる

### 現在確認されている問題

1. リアルタイムの録音中、タイマーがずっと `0` のままで、何分録音できているのか分からない。
2. 録音時間が本来より短くなる場合が多い。
   - 例えば、8 時間ぐらい録音していても、15 分や 6 時間分しか録れていない。
   - 何時から何時までが録音できていて、どこが録れていないのかというデータが完全に消失している。
   - バックグラウンドのリアルタイムで計測していた時間よりも、保存された録音ファイルの方がなぜか短くなっている。

### 現在の実装ギャップ

- 録音の truth が「ファイル長」や「現在メモリ上にある state」に寄りすぎている。
- `PacketCounter` は sequence gap を検知しているが、現在は `invalidSequenceNumber` がその場で捨てられ、後で replay できる事実として残らない。
- BLE live stream と SD sync が同じ「録音 timeline」の一部として統合されていない。
- elapsed time, capture time, receive time, export time が明示的に分離されていない。

### コア原則

**SSOT は事実 (`RecordingFact`)。**

以下は fact ではなく projection:
- `sessionRange`
- `sessionElapsed`
- `capturedSegments`
- `missingSegments`
- `capturedAudioDuration`
- `coverageRatio`
- export 後の summary

特に `missingSegments` は補集合であり、一次事実として保存しない。一次事実は「撮れた」「切れた」「再開した」「gap が観測された」で十分。

### Changes Required

#### 4.5.1 `RecordingFact` の導入

録音ドメイン専用の append-only event log を導入する。アプリ全体を event-sourcing 化する必要はない。対象は recording / BLE / SD sync / export の境界だけでよい。

```swift
struct EventTime {
    let wallClock: Date
    let uptime: TimeInterval
}

struct TimeRange {
    let startedAt: Date
    let endedAt: Date
}

enum AudioSource {
    case liveBLE
    case sdSync
}

enum CaptureClock {
    case device(Date)
    case received(Date)
    case estimated(Date, basis: EstimationBasis)
}

enum RecordingFact {
    case sessionStarted(sessionID: UUID, at: EventTime)
    case sessionEnded(sessionID: UUID, at: EventTime)
    case chunkCaptured(
        sessionID: UUID,
        source: AudioSource,
        captureRange: TimeRange,
        captureClock: CaptureClock,
        byteCount: Int,
        sampleCount: Int
    )
    case interruptionStarted(sessionID: UUID, at: EventTime, reason: InterruptionReason)
    case interruptionEnded(sessionID: UUID, at: EventTime)
    case packetGapObserved(sessionID: UUID, at: EventTime, expected: UInt16, actual: UInt16)
    case exportFinalized(sessionID: UUID, at: EventTime, fileDuration: TimeInterval, sampleCount: Int)
}
```

重要なのは:
- fact は append-only
- fact は immutable
- fact は「観測したこと」だけを書く
- 推定値を書く場合は `CaptureClock.estimated` のように**推定であることを型に残す**

#### 4.5.2 EventTime は wall clock と monotonic clock を両方持つ

`Date` だけでは、NTP 補正・タイムゾーン変更・スリープ復帰で elapsed が壊れる。逆に monotonic だけではユーザー向け timeline を描けない。

したがって各 fact には:
- `wallClock`: 人間向け表示と export metadata 用
- `uptime` または monotonic time: timeout, elapsed, ordering, diagnostics 用

の 2 軸を持たせる。

**原則**:
- 録音中タイマー、timeout 判定、gap 幅 = monotonic ベース
- カレンダー UI、ファイル名、日付 grouping = wall clock ベース

#### 4.5.3 Fact Store は append-only に限定する

最初の実装は大げさな DB でなくてよい。デバッグ容易性を優先し、1 session ごとの JSONL sidecar または SQLite append-only table で十分。

要求:
- 追記専用
- event version を持つ
- session ごとに分離できる
- クラッシュ後も replay 可能

`sessionRange` や `capturedSegments` を直接上書き保存するのではなく、必要なら reducer の checkpoint/snapshot を別ファイルに持つ。

#### 4.5.4 Projection を pure reducer で定義する

`RecordingFact` から少なくとも次の projection を導出する。

1. `SessionProjection`
   - `sessionStartedAt`
   - `sessionEndedAt`
   - `sessionElapsed`
   - `interruptionRanges`

2. `CaptureTimelineProjection`
   - `capturedSegments`
   - `coverageRatio`
   - `latestCaptureAt`

3. `DiagnosticsProjection`
   - `packetGapCount`
   - `disconnectCount`
   - `interruptionReasons`
   - `estimatedLostDuration`

4. `ExportProjection`
   - `capturedAudioDuration`
   - `exportedFileDuration`
   - `deltaBetweenSessionAndExport`

これにより:
- リアルタイム UI は `SessionProjection`
- タイムライン UI は `CaptureTimelineProjection`
- バグ調査は `DiagnosticsProjection`
- 保存結果の妥当性確認は `ExportProjection`

に責務分離できる。

#### 4.5.5 タイムライン UI は `capturedSegments` を主役にする

ユーザーが見たいのは「どこが撮れているか」。したがって UI の第一表現は `missingSegments` ではなく `capturedSegments`。

表示ルール:
- ベースライン: `sessionRange`
- 実線バー: `capturedSegments`
- gap 表示: 必要なら補助的に灰色ハッチや細線で表現
- 詳細表示: tap で interruption reason / packet gap summary / source (`liveBLE` or `sdSync`)

重要なのは、UI 用に coarse-grain 化すること。20ms 単位の packet loss をそのまま timeline に出すと可読性が死ぬ。

したがって projection では:
- `mergeGapThreshold` を設ける
- 例えば 1 秒未満の gap は 1 本の `capturedSegment` に結合
- 生の fact は細かく残し、UI projection だけ粗くする

#### 4.5.6 録音時間は 1 つではなく複数の projection として持つ

今の不具合は、「録音時間」という 1 語に複数の意味が混ざっていることに起因する。

分離すべき値:
- `sessionElapsed`: ユーザーが録音を試みていた時間
- `capturedAudioDuration`: 実際に取れた音声長
- `exportedFileDuration`: 書き出されたファイル長
- `estimatedLostDuration`: `sessionElapsed - capturedAudioDuration`

リアルタイムタイマーに表示するのは `sessionElapsed`。保存後 summary に出すべきなのは `capturedAudioDuration` と `estimatedLostDuration`。

#### 4.5.7 live BLE と SD sync を同じ fact stream に寄せる

Phase 6 以降では live stream と SD sync が並走する。ここで別々の state モデルを持つと、最終的な timeline が再び分裂する。

したがって:
- live BLE から来た chunk → `source: .liveBLE`
- SD sync から復元した chunk → `source: .sdSync`

として、同じ `RecordingFact.chunkCaptured` に流し込む。timeline 側は source を意識せず `captureRange` だけで統合できる。

#### 4.5.8 既存コードへの適用ポイント

- `RecordingManager.start...` → `sessionStarted`
- `RecordingPipeline` で frame/batch が `Recording` に append される地点 → `chunkCaptured`
- `PacketCounter` の sequence 異常 → `packetGapObserved`
- `pipeline.suspend()` / `resume()` と BLE disconnect/reconnect → `interruptionStarted` / `interruptionEnded`
- `Recording.closeRecording()` / export 完了 → `sessionEnded` / `exportFinalized`
- `StorageSyncManager` で SD 側 block を確定した地点 → `chunkCaptured(source: .sdSync, ...)`

現在 `PacketCounterError.invalidSequenceNumber` が ephemeral な例外に留まっている部分は、diagnostic fact に昇格させる。

### 落とし穴と anti-pattern

1. **アプリ全体を event-sourcing 化する**
   - 過剰。録音ドメインだけでよい。

2. **event 粒度を細かくしすぎる**
   - 生 packet 全件永続化はコストが高い。durable fact は chunk / interruption / gap の粒度に寄せる。
   - 低レベル packet trace が欲しい場合は ring buffer か debug build 限定に分離する。

3. **推定値を事実のふりをして保存する**
   - `estimatedCaptureStart` を観測値として扱うと、後で replay 不能になる。
   - 推定は `CaptureClock.estimated` のように明示する。

4. **wall clock だけで elapsed を計算する**
   - 時計の補正で壊れる。elapsed は monotonic。

5. **projection を writable state として再び真実扱いする**
   - truth を二重化すると必ずズレる。projection は捨てて再計算できることが条件。

6. **raw event をそのまま UI に流す**
   - UI は projection を読む。raw event はデバッグ用。

7. **event schema を version なしで固定する**
   - 後で capture timestamp source や firmware version 差分を入れた瞬間に詰む。

8. **長時間 session で毎回フル replay する**
   - reducer checkpoint が必要。append-only facts + snapshot の 2 層にする。

9. **privacy / storage cost を無視する**
   - デバッグに必要なのは音声本体ではなく metadata。fact log には音声 payload 自体を入れない。

### What We're NOT Doing in 4.5

- CQRS/EventStoreDB のような大規模基盤導入
- アプリ全 state の event 化
- 1 audio packet ごとの本番永続化
- timeline UI の最終デザイン確定

この phase の目的は、録音ドメインの truth を「再生可能な事実列」に戻すこと。

### Success Criteria

#### Manual Verification:

- [ ] 録音開始後、リアルタイムタイマーが `0` のまま止まらず、fact replay でも同じ `sessionElapsed` が再現される
- [ ] 長時間録音後、保存ファイルが短い場合でも `capturedSegments` と interruption/gap facts から「どこが撮れていたか」を再構成できる
- [ ] live BLE と SD sync の両方が同じ timeline projection に載る
- [ ] `sessionElapsed`, `capturedAudioDuration`, `exportedFileDuration`, `estimatedLostDuration` が別値として UI / ログ / metadata に現れる
- [ ] packet gap / BLE disconnect / app suspend が replay 可能な diagnostic fact として残る
- [ ] projection を削除しても fact log から同じ timeline / summary を再生成できる

---

## Phase 5: Capture Timestamp SSOT — 録音時刻の正規化

### Overview

Phase 4.5 で facts と projections を分離した。ここでの目的は、その fact stream の `captureClock` を「受信時刻ベースの近似」から「デバイスが実際にキャプチャした時刻」へ正規化すること。

現状、ファイル名は「iPhone 側の操作時刻」を反映しており、「デバイスが音声をキャプチャした時刻」ではない。SD sync で数時間前の音声が今日の timestamp で保存される。Phase 6 で live stream + SD sync の 2 経路が同時に動くと、capture timestamp なしではデータの identity が失われる。

**原則**: capture timestamp が SSOT。sync 時刻・受信時刻はメタデータ。

### 実験 5.1: fw 3.0.15 で timerStart が取れるか

StorageInfo read (`30295782`) の 3rd word (byte 8-11) が存在するか確認。

**変更**: `Friend.storageInfoUpdated` で `data.count >= 12` の場合に 3rd u32 をログ出力。

```swift
let timerStart: UInt32? = data.count >= 12
    ? data.withUnsafeBytes { $0.load(fromByteOffset: 8, as: UInt32.self) }
    : nil
log.info("[StorageInfo] timerStart=\(String(describing: timerStart))")
```

**検証**: ログで `timerStart` が epoch 秒として妥当な値か確認（2026 年 = ~1.77 × 10⁹）。

### 実験 5.2: timerStart が取れない場合の推定精度

`estimatedCaptureStart = now - (totalBytes / frameSize / fps)` で推定し、実際の録音開始時刻と比較。

- Omi を既知の時刻に BLE 圏外に置く → 圏内に戻す → 推定値と実際の差を測定
- Opus 8kHz: frameSize ≈ 80 bytes, fps = 100 → 1 秒 ≈ 8000 bytes

### 実験 5.3: ファイル名とメタデータの正規化

実験 5.1/5.2 の結果に基づき:
- SD sync ファイル: `SDSync_{captureStart}_{captureEnd}.wav` または epoch ベース
- リアルタイム録音: `Recording_{captureStart}.wav`（現状とほぼ同じ、BLE 受信時刻 ≈ capture time）
- `RecordingFact.chunkCaptured.captureClock` を `.device` 優先で埋める
- `ExportProjection` / 録音メタデータに `captureStartDate` / `captureEndDate` を反映

### Success Criteria:

#### Manual Verification:
- [ ] StorageInfo の 3rd word の有無が判明
- [ ] SD sync ファイルの名前が capture 時刻を反映
- [ ] 推定精度が ±1 分以内（許容範囲の判断材料）

---

## Phase 6: 常時録音 — データ消失ゼロへ

### Overview

**Phase 4 実装中の核心的な発見**: Omi ファームウェアは BLE 接続中かつ Audio CCC OFF の場合、新規音声を**ドロップ**する（SD にも BLE にも行かない）。現在の実装では sync 中に録音ボタンを押さないと音声が消失する。

Limitless Pendant の `audio → buffer → iPhone` モデルが理想だが、stock firmware では不可能（routing logic がハードコード）。stock firmware での最善策: **常に Audio CCC を ON にし、RecordingPipeline を自動起動** する。

### ファームウェアの routing logic（変更不可）

| BLE 状態 | Audio CCC | 新規音声の行先 |
|---|---|---|
| 切断 | — | SD カード |
| 接続 + CCC OFF | — | **ドロップ（消失）** |
| 接続 + CCC ON | ON | BLE live stream |

### Changes Required:

#### 5.1 接続時に自動で Audio CCC ON + RecordingPipeline 起動

`RecordingManager.handleReconnect` で pipeline がなければ自動生成。
上位レイヤー (ContentView) は変更不要 — 常時録音ポリシーは RecordingManager に閉じる。

```swift
// RecordingManager.handleReconnect — 変更後:
pipeline == nil ? startRecording() : pipeline?.resume()
friend.enableAudioNotify()
```

#### 5.2 録音ボタンの意味の変更

Before: 録音ボタン = 「録音開始/停止」
After: 録音ボタン = 不要（常時録音）。UI は状態表示のみ。

### Success Criteria:

#### Manual Verification:
- [ ] 接続するだけで Audio CCC ON になり、`Received audio packet` ログが出る
- [ ] 録音ボタンを押さなくても WAV ファイルが生成される
- [ ] sync + live stream が同時動作する
- [ ] 切断 → SD 録音 → 再接続 → 過去データ sync + 新規データ live stream が並走

---

## Phase 7: SD カードクリーンサイクル — 小量データで全工程検証

### Overview

480MB の全量同期はテストに 2+ 時間かかる。まず SD カードを DELETE で空にし、数分録音 → 小量データで full cycle（sync → 完了 → DELETE → 再接続で totalBytes ≈ 0）を検証する。

### 実験手順

1. アプリから DELETE コマンドを手動送信 → SD カードクリア
2. Omi を 5 分圏外放置（SD に ~600KB 程度の小量データ蓄積）
3. 圏内に戻す → 自動 sync → transfer complete (0x64) → auto DELETE
4. 再接続 → `[StorageInfo] totalBytes ≈ 0` を確認

### 実装状態と Gap

| 項目 | 状態 |
|------|------|
| Heartbeat 送信 (80 blocks) | ✅ 実装済・テスト済 |
| 転送完了 → DELETE | ✅ コード追加済・未テスト |
| Timeout (10s) | ✅ コード追加済・未テスト |
| BLE 切断 → 再開 | ✅ テスト済 |
| 不正 TLV スキップ | ✅ テスト済 |
| DELETE 失敗 → ログのみ | ✅ fire-and-forget |
| UserDefaults offset 永続化 | **スキップ** — firmware heartbeat checkpoint で十分 |

### Success Criteria:

#### Manual Verification:
- [ ] DELETE 送信 → `[StorageInfo] totalBytes ≈ 0` になる
- [ ] 5 分圏外 → sync 開始 → transfer complete → auto DELETE → 再接続で totalBytes ≈ 0
- [ ] Omi 電源 OFF/ON → 再接続 → firmware checkpoint offset から再開

---

## Phase 8: バックグラウンド耐久テスト

### Overview

AVAudioSession keep-alive + bluetooth-central バックグラウンドモードで、アプリがバックグラウンドでも sync + live stream を継続できるか検証。24 分制限の実態を測定する。

### 実験手順

`iOS/doc/ble-notification-measure.md` の測定計画に準拠。

1. アプリを起動 → Omi 接続 → sync + live stream 開始
2. ホームボタンでバックグラウンドに
3. `log stream` で BLE notification の受信継続を監視
4. 30 分、1 時間、4 時間のマイルストーンで確認

### 判断基準

- 30 分以上継続 → SD sync は補助的。live stream がメイン
- 24 分で死ぬ → SD sync が生命線。sync スループットの最適化が重要
- 4 時間以上継続 → Limitless 相当の信頼性達成

### Omi アプリとの比較ベースライン (2026-03-21 調査)

Omi (Flutter) の実態を調査した結果、**SD sync はフォアグラウンド・手動起動のみ**。バックグラウンドでの SD sync は一切実装されていない。BLE 維持は `bluetooth-central` BGモードのみに依存し、`flutter_foreground_task` による位置情報ポーリング（5分毎）が Dart isolate を延命させる副作用で多少持っている程度。つまり Phase 8 で 30 分持てば Omi の全能力を超える。

### 追加テストケース (2026-03-21 追加)

**実験 8a: 無音バッファなしでの動作確認**

リアルタイム音声の GATT 通知は ~20ms 間隔。この頻度なら各通知が `bluetooth-central` の実行ウィンドウをリフレッシュし続け、無音バッファなしでもサスペンドされない可能性がある。`AudioSessionManager.activate()` を呼ばずに同じ耐久テストを実施し、無音バッファが実際にどの程度「保険」として効いているか定量化する。

**実験 8b: 音楽アプリ併用テスト**

現在の実装は `.mixWithOthers` オプション付き（`AudioSessionManager.swift:30`）で、他アプリの音声と共存する設計。Apple Music / Spotify を再生しながらバックグラウンド耐久テストを実施し、(1) 音楽が中断されないこと、(2) BLE sync が影響を受けないことを検証する。

### 依存する iOS 機構

- `AVAudioSession.Category.playback` + silent playback + `.mixWithOthers` (実装済)
- `bluetooth-central` background mode (実装済)
- `CBCentralManagerOptionRestoreIdentifierKey` State Restoration (実装済)

### Success Criteria:

#### Manual Verification:
- [ ] バックグラウンドで 30 分以上 sync 継続
- [ ] バックグラウンドで BLE 切断 → 自動再接続 → sync 再開
- [ ] iOS がアプリ終了 → State Restoration → sync 再開（最も困難なケース）
- [ ] (8a) 無音バッファなしでの持続時間を測定
- [ ] (8b) 音楽再生中に sync + live stream が正常動作

---

## Phase 9: ファームウェア改造 — Store-and-Forward の正しい実装

### Overview

stock firmware の根本的制約: **BLE 接続中は SD カードに書かない**。
Limitless のように `audio → 常に SD → iPhone` にするには firmware 改造が必要。

### 問題の本質

```
stock firmware:
  接続中 + CCC ON  → BLE live (SD に書かない)
  接続中 + CCC OFF → ドロップ (どこにも行かない)
  切断中            → SD カード

理想 (Limitless):
  常に              → SD カード (canonical buffer)
  接続中            → SD → iPhone へ転送
```

stock firmware では「接続中の録音」と「SD からの sync」が排他的リソース。
Live stream + SD sync の並走は可能だが、live stream のデータは SD を経由しない。
つまり live stream が途切れた瞬間のデータは SD にも iPhone にも残らない。

### ファームウェア変更の概要

`transport.c` の `pusher()` を改造:

```c
// Before (omi variant):
if (conn && is_subscribed) {
    push_to_gatt(conn);       // live only, no SD
} else if (!conn) {
    write_to_storage();       // SD only when disconnected
}

// After (Store-and-Forward):
write_to_storage();           // ALWAYS write to SD first
if (conn && is_subscribed) {
    push_to_gatt(conn);       // also stream live (optional)
}
```

### 必要な調査

- Omi DevKit の UF2 フラッシュ手順の確認
- nRF Connect SDK v2.7.0 のビルド環境構築 (Nix で管理)
- `write_to_storage()` と `push_to_gatt()` の同時呼び出しで SD 書き込み性能に影響がないか
- SD カードへの書き込みと読み出しの同時実行が安全か（mutex の確認）

### 前提条件

- Phase 7 (clean cycle) と Phase 8 (background) の結果次第で優先度が変わる
- Phase 8 でバックグラウンドが 4 時間以上持つなら、firmware 改造の urgency は低い
- Phase 8 で 24 分で死ぬなら、firmware 改造が最優先になる

### Success Criteria:

#### Manual Verification:
- [ ] 改造 firmware をビルド → DevKit にフラッシュ → 起動確認
- [ ] BLE 接続中に `write_to_storage()` ログが出る（SD 書き込み継続）
- [ ] BLE 接続中の SD sync が正常動作（同時読み書きの安全性）
- [ ] 切断 → 再接続 → SD に切断中 + 接続中の全データが残っている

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
- Current iOS app: `iOS/no-limit/RecordingPipeline.swift`, `Friend.swift`, `BLEManager.swift`
- Architecture design: `iOS/doc/reliable-omi-architecture.md`
- Limitless research: `iOS/doc/limitless-architecture.md`
