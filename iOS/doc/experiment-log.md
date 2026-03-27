# Experiment Log — SD Card Sync 実機テスト結果

すべてのデータは Omi DevKit (fw 3.0.15, hw 5.0, model "Omi CV 1", manufacturer "Based Hardware") + iPhone で取得。

---

## Experiment 1: Phase 1 — Storage Service 発見 (2026-03-20)

**目的**: BLEManager が Storage Service を発見し、StorageInfo を読み取れるか

**結果**: ✅ 成功

```
Discovered service ... UUID = 30295780-4301-EABD-2904-2849ADFEAE43

Discovered characteristic ... UUID = 30295781-4301-EABD-2904-2849ADFEAE43, properties = 0x18
Discovered characteristic ... UUID = 30295782-4301-EABD-2904-2849ADFEAE43, properties = 0x12
Discovered characteristic ... UUID = 30295783-4301-EABD-2904-2849ADFEAE43, properties = 0x18

[StorageInfo] totalBytes=503320400 offset=0 unsynced=503320400 available=true
```

**観測データ**:
- StorageInfo response: 8 bytes (`500f001e 00000000` = totalBytes=503320400, offset=0)
- Codec type: 21 (Opus 8kHz)
- Battery: 33%
- characteristic properties: storageData=0x18 (Write+Notify), storageReadControl=0x12 (Read+Notify)

---

## Experiment 2: Phase 2 — SD Sync 初回データ受信 (2026-03-20)

**目的**: READ コマンド → ACK → 440byte TLV ブロック受信 → Opus デコード → WAV 保存

**結果**: ✅ 成功（Opus エラー問題あり、修正後に再テスト）

### Run 1: バッチ全体消失バグあり

```
[SDSync] Started: totalBytes=503320400 offset=0 unsynced=503320400
[SDSync] ACK received
(440 byte packets × 多数)
[SDSync] Heartbeat at 35200 bytes, 326 frames
The operation couldn't be completed. (Opus.Opus.Error error -4.)
[SDSync] Decode/write error: The operation couldn't be completed. (NoLimit.CodecError error 1.)
```

- Opus error -4 (INVALID_PACKET) で `reduce` 内の `try` がバッチ全体 (500 frames) を破棄
- WAV ファイルが生成されなかった（Files アプリに表示されず）

### Run 2: Opus エラー耐性修正 + Info.plist 修正後

```
[SDSync] Started: totalBytes=503320400 offset=126280 unsynced=503194120
[SDSync] Output file: /var/mobile/.../SDSync_20260320_121923.wav
[SDSync] ACK received
[SDSync] Skipped 1/501 bad frames
[SDSync] Heartbeat at 35200 bytes, 345 frames
...
[SDSync] Skipped 1/503 bad frames
...
[SDSync] Stopped manually at 1285240 bytes, 13010 frames
```

**観測データ**:
- offset=126280 (前回 Run 1 の firmware checkpoint から再開)
- スキップ率: ~0.2% (13010 frames 中 ~20 bad frames)
- Heartbeat 間隔: 35200 bytes (80 blocks × 440)
- WAV ファイル生成・再生可能 ✅
- `UIFileSharingEnabled` 追加後に Files アプリから確認可能

---

## Experiment 3: Phase 2 — リファクタ後の regression テスト (2026-03-20)

**目的**: Functional Core / Imperative Shell リファクタ後の動作確認

**結果**: ✅ Regression なし

```
[SDSync] Started: totalBytes=503320400 offset=4151400 unsynced=499169000
[SDSync] ACK received
[SDSync] Heartbeat at 35200 bytes, 331 frames
[SDSync] Skipped 1/501 bad frames
...
[SDSync] Heartbeat at 140800 bytes, 1346 frames
[SDSync] Skipped 1/500 bad frames
...
[SDSync] Stopped manually at 1441440 bytes, 13739 frames
```

**観測データ**:
- offset=4151400 (累積 checkpoint)
- 挙動は修正前と同一
- スキップ率: 13/13739 ≈ 0.09%

---

## Experiment 4: Phase 3 — 自動同期 + リアルタイム並走 (2026-03-20)

**目的**: 接続時に自動で SD sync 開始、録音ボタンでリアルタイム録音と並走

**結果**: ✅ 成功（初回は auto-start 不発 → willSet 修正後に成功）

### Run 1: CombineLatest + willSet 修正前

```
[SDSync] Waiting for storage info before auto-sync
[StorageInfo] totalBytes=503320400 offset=5595480 unsynced=497724920 available=true
(auto-sync が開始されない)
```

- `@Published` の willSet タイミングで `storageAvailable` がまだ `false` → tryStart 失敗
- 修正: `receive(on: DispatchQueue.main)` → さらに `StorageInfo?` 原子型 + `CombineLatest($codec, $storageInfo)` に改善

### Run 2: StorageInfo 原子型 + CombineLatest 修正後

```
All characteristics discovered, setting linked
[SDSync] Waiting for storage info before auto-sync
[SDSync] Started: totalBytes=503320400 offset=6685800 unsynced=496634600
[SDSync] Output file: .../SDSync_20260320_153344.wav
[SDSync] ACK received
[SDSync] Heartbeat at 35200 bytes, 327 frames
...
Recording pipeline activated
Received audio packet of size 111
Received audio packet of size 93
...
[SDSync] Heartbeat at 528000 bytes, 5226 frames
Received audio packet of size 76
[SDSync] ACK received
Received audio packet of size 88
...
```

**観測データ**:
- 自動同期開始 ✅ (ボタン不要)
- SD sync と リアルタイム録音の interleave ✅
  - `[SDSync] Heartbeat` と `Received audio packet` が交互に出現
  - 異なる characteristic (30295781 vs 19B10001) で並走
- Battery: 53-55%

---

## Experiment 5: Phase 3 — 切断→再接続テスト (2026-03-20)

**目的**: BLE 圏外→戻る で sync が自動再開するか

### Run 1: `.linked` タイミング修正前

```
Did disconnect ... The connection has timed out unexpectedly.
Auto-reconnecting to ...
Did connect to peripheral: ...
Pipeline resumed (gate opened)
[SDSync] Already syncing, ignoring startSync
```

- `.linked` が `didDiscoverServices` で発火 → characteristics 未登録 → writeValue 空振り
- sync が stale state のまま再開されず

### Run 2: `.linked` 遅延修正後、stale sync teardown 追加

```
Did disconnect ... The connection has timed out unexpectedly.
Auto-reconnecting to ...
Did connect to peripheral: ...
[SDSync] Cleared stale sync for reconnect
writeValue failed: peripheral or characteristic 30295781... not available
[SDSync] Started: totalBytes=503320400 offset=6379120 ...
```

- stale sync の teardown ✅
- しかし characteristics がまだ空の状態で startSync → writeValue 失敗
- `.linked` が `didDiscoverServices` (characteristics 未登録) で発火する根本問題

### Run 3: `pendingServiceDiscovery` カウンタ + `.disconnected` 保持 修正後

```
[SDSync] Started: totalBytes=503320400 offset=6685800 unsynced=496634600
...
[SDSync] Heartbeat at 422400 bytes, 4050 frames
Did disconnect ... The connection has timed out unexpectedly.
Auto-reconnecting to ...
[SDSync] Disconnected
Did connect to peripheral: ...
All characteristics discovered, setting linked
[SDSync] Started: totalBytes=503320400 offset=6685800 unsynced=496634600
[SDSync] Output file: .../SDSync_20260320_145123.wav
[SDSync] ACK received
[SDSync] Heartbeat at 35200 bytes, 327 frames
...
[SDSync] Progress: 1000120 bytes, 9553 frames, 0.2%
...
[SDSync] Stopped manually at 1126400 bytes, ... frames
```

**観測データ**:
- `[SDSync] Disconnected` → handleDisconnect 発火 ✅
- `All characteristics discovered, setting linked` → characteristics 完了後に .linked ✅
- 再接続後に自動 sync 再開 ✅
- offset=6685800 → 7135040 (firmware checkpoint から再開 ✅)
- 再接続後も heartbeat + ACK サイクル安定

---

## デバイス情報まとめ

| 項目 | 値 |
|------|-----|
| Model | Omi CV 1 |
| Manufacturer | Based Hardware |
| Firmware | 3.0.15 |
| Hardware | 5.0 |
| Codec | 21 (Opus 8kHz) |
| SD Card data | ~503MB (503,320,400 bytes) |
| Battery (テスト中) | 33-55% |
| BLE peripheral UUID | 553FB635-E751-9508-6BC8-5D316AFAA1B5 |

## BLE プロトコル実測値

| 項目 | 値 |
|------|-----|
| Storage characteristic properties | Data=0x18 (Write+Notify), Info=0x12 (Read+Notify), WiFi=0x18 |
| StorageInfo response | 8 bytes (totalBytes:u32le, offset:u32le) |
| Heartbeat 間隔 | 80 blocks × 440 bytes = 35,200 bytes |
| ACK → Heartbeat レスポンス | 1 byte (0x00) |
| Opus decode skip rate | ~0.1-0.3% (500 frames 中 1-3) |
| Sync throughput (推定) | ~35 KB/s |

## StorageInfo offset の履歴 (firmware checkpoint)

| テスト | offset | 増分 |
|--------|--------|------|
| Experiment 1 | 0 | — |
| Experiment 2 Run 1 | 0 → (crashed) | — |
| Experiment 2 Run 2 | 126,280 | +126,280 |
| Experiment 3 | 4,151,400 | +4,025,120 |
| Experiment 4 Run 1 | 5,595,480 | +1,444,080 |
| Experiment 4 Run 2 | 6,685,800 | +1,090,320 |
| Experiment 5 Run 3 | 6,685,800 → 7,135,040 | +449,240 (reconnect 後) |
