---
date: 2026-04-08T11:27:05+0900
researcher: claude
git_commit: 559b568
branch: main
repository: plural-reality/no-limit
topic: "SD sync chunking: firmware recording format, BLE transfer protocol, and iOS-side splitting strategy"
tags: [research, firmware, ble, sd-card, ios, recording-pipeline, chunking]
status: complete
last_updated: 2026-04-08
last_updated_by: claude
---

# Research: SD Sync Chunking Architecture

## Research Question

SD カードからの転送は「2時間で1ファイル」という単位でしか受け取れないのか？ストリームと同様に5分ごとに分割して信頼性を上げたい。ファームウェア・iOS 両面の現状と、ベストな分割戦略は何か。

## Summary

### 現状

| | Stream (BLE live) | SD Sync |
|---|---|---|
| ファームウェア側 | Opus フレーム → BLE notify (19B10001) | Opus フレーム → 440B ブロック → `/SD:/audio/a01.txt` に連続追記 |
| iOS 側 | パケット → opusFrameBuffer[] → 切断時に1ファイル書き出し | 440B BLE通知 → TLVパース → 500フレームごとに flush → **1ファイル** |
| ファイル境界 | BLE 接続/切断サイクルごと | sync セッションごと（= 全未転送データで1ファイル） |
| タイムスタンプ | BLE パケットヘッダに sequence number あり | **なし** — 生バイナリ、時刻情報ゼロ |

**回答: はい、2時間録音すると2時間分が1ファイルとして転送される。**

### ファームウェアの制約

1. SD ファイル (`a01.txt`) にはタイムスタンプが一切ない
2. ファイルは1つだけ — 接続/切断を繰り返しても同じファイルに追記される
3. BLE 転送は offset ベースのバイトストリーム — フレーム境界の概念がない
4. BLE live と SD write は **排他** (`pusher()` の if/else) — 同時には動かない
5. BLE live と SD **transfer** は **並行** (別スレッド、別 GATT characteristic)

### 分割の実現可能性

**ファームウェア変更不要。iOS 側だけで分割可能。**

理由:
- iOS は TLV パース済みの Opus フレーム列を受け取っている (`StorageSyncCore.reduceDataBlock`)
- フレーム数からの経過時間推定が可能 (codec frame duration = 20ms for omi variant)
- 現在の flush 単位 (500 フレーム) を「ファイル切り替え」境界に昇格させるだけ

## Detailed Findings

### 1. Firmware: SD Recording Format

**File:** `reference/omi/omi/firmware/omi/src/lib/core/transport.c:789-823`

`write_to_storage()` は各 Opus フレームを `[1-byte size][payload]` で 440B ブロックに詰めて SD に書く。

```
[size1][opus_bytes_1...][size2][opus_bytes_2...]...[padding to 440B]
```

- ブロックサイズ: `MAX_WRITE_SIZE = 440`
- バッチ書き込み: 10 ブロック = 4400B ごとに `fs_write()` (`sd_card.c:401-451`)
- fsync: 20KB ごと (`SD_FSYNC_THRESHOLD = 20000`)
- 最大容量: 480MB (`MAX_STORAGE_BYTES = 0x1E000000`)
- **メタデータ: なし** — wall clock, sequence number, session boundary すべて不在

**File:** `reference/omi/omi/firmware/omi/src/sd_card.c:337-345`

ファイルは起動時に `FS_O_CREATE | FS_O_RDWR` で開かれ、seek to end。以降ずっと追記。

### 2. Firmware: BLE Transfer Protocol

**File:** `reference/omi/omi/firmware/omi/src/lib/core/storage.c:178-227`

Phone → Device コマンド (characteristic `30295781`):
- `[0x00, 0x01, offset[3:0]]` — READ from offset (6 bytes)
- `[0x01, 0x01]` — DELETE file
- `[0x03]` — STOP transfer
- `[0x32]` — HEARTBEAT

Device → Phone データ:
- 440B の生バイナリ通知 (シーケンス番号なし)
- 完了時: 1-byte `100` 通知
- オフセットは 440B 境界にアライン (`offset - offset % 440`)

### 3. iOS: Stream Path (RecordingPipeline)

**File:** `iOS/noli/RecordingPipeline.swift:149-253`

```
BLE notify (19B10001)
  → filter(audioUUID)
  → parsePacketHeader (3-byte: [seqNum:u16][index:u8][payload])
  → scan(accumulateFrame) — マルチパケットフレーム再組立
  → collect(100) — 100フレームバッチ
  → Opus: opusFrameBuffer に append (メモリのみ)
  → tearDown() で writeAllFrames() → 1ファイル原子的書き出し
```

**ファイル境界 = BLE 接続サイクル**。切断時にファイルが生成される。0フレームなら生成しない。

### 4. iOS: SD Sync Path (StorageSyncManager)

**File:** `iOS/noli/StorageSyncCore.swift:107-127`

```
BLE notify (30295781, 440B blocks)
  → parseStorageTLVBlock — [size][payload] を繰り返しパース
  → reduceDataBlock — pendingFrames に追加
  → pendingFrames.count >= 500 → .flush effect
  → flushFramesToDisk → OggOpusWriter に書き込み
  → 転送完了 (100 byte) → tearDown → ファイルクローズ
```

**ファイル境界 = sync セッション全体**。途中で BLE が切断されると tearDown されるが、次回は新しいファイルで続きのオフセットから再開。

### 5. Pusher Thread: BLE vs SD の排他性

**File:** `reference/omi/omi/firmware/omi/src/lib/core/transport.c:864-907`

```c
if (conn && is_subscribed) {
    push_to_gatt(conn);      // BLE 接続中 → ライブストリーム
} else if (!conn) {
    write_to_storage();       // BLE 未接続 → SD に書き込み
}
```

**重要**: BLE 接続中は SD への書き込みが停止する。つまり SD に蓄積されるのは「BLE 未接続だった時間帯」の音声のみ。

## Architecture: Chunking Strategy

### 時間推定の根拠

Opus codec 設定:
- `CODEC_PACKAGE_SAMPLES = 320` (omi variant, `config.h:25`)
- Sample rate: 16000 Hz
- → **1フレーム = 20ms**

5分 = 300秒 = **15,000 フレーム**

### iOS-side splitting approach

`StorageSyncCore.reduceDataBlock` がフレームを数えている。現在の `flushThreshold = 500` を活用:

1. フレームカウンタを持つ (既に `pendingFrames.count` がある)
2. 累積フレーム数が 15,000 に達したら `.segmentBoundary` effect を emit
3. Effect handler で: 現在の OggOpusWriter を finalize → Recording を保存 → 新しいファイルを開く
4. タイムスタンプは `estimatedCaptureStart + frameCount * 0.02s` で計算

### ストリーム path との対称性

Stream path の設計思想:
- **パケット = イベント** → メモリに蓄積
- **ファイル = プロジェクション** → 切断時に実体化

SD sync path を同じ思想にすると:
- **440B TLV ブロック = イベント** → パース → フレーム列
- **5分ファイル = プロジェクション** → フレームカウント境界で実体化

両方とも「イベントストリームからの区間射影」として統一される。

## Code References

| File | Line | Description |
|------|------|-------------|
| `reference/omi/.../transport.c` | 789-823 | `write_to_storage()` — SD 書き込みフォーマット |
| `reference/omi/.../transport.c` | 864-907 | `pusher()` — BLE/SD 排他ルーティング |
| `reference/omi/.../storage.c` | 178-227 | BLE transfer コマンドパーサ |
| `reference/omi/.../storage.c` | 341-360 | `write_to_gatt()` — 440B BLE 通知送信 |
| `reference/omi/.../sd_card.c` | 337-345 | SD ファイルオープン (単一ファイル) |
| `reference/omi/.../config.h` | 25 | `CODEC_PACKAGE_SAMPLES = 320` (20ms/frame) |
| `iOS/noli/StorageSyncCore.swift` | 107-127 | `reduceDataBlock` — フレーム蓄積と flush |
| `iOS/noli/StorageSyncCore.swift` | 76-89 | `parseStorageTLVBlock` — TLV パーサ |
| `iOS/noli/StorageSyncManager+Internals.swift` | 190-230 | `flushFramesToDisk` — ディスク書き込み |
| `iOS/noli/RecordingPipeline.swift` | 228-242 | Stream Opus buffering (比較用) |

## Open Questions

1. VBR による時間推定の誤差 — 32kbps VBR なのでフレームごとのバイト数は一定でないが、フレーム数は codec 設定で固定 (20ms/frame)。フレーム数ベースの推定は正確。
2. SD 転送が途中で切断された場合の再開 — 現在の offset ベースプロトコルで途中再開可能。分割ファイルの最後のフレームオフセットを記録すれば、次回そこから続行できる。
3. 複数セッション (接続/切断の繰り返し) が1つの SD ファイルに混在する — ファームウェアにセッション境界マーカーがないため、iOS 側では区別不可能。時間ベースの分割で実用上は問題ない。
