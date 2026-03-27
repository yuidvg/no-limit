# Phase 5: Capture Timestamp SSOT — 録音時刻の正規化

## Overview

SD sync で取得した音声のファイル名・メタデータが「転送時刻」になっており、
「デバイスが実際にキャプチャした時刻」ではない。
Phase 6 で live + SD sync が並走すると、capture timestamp なしではデータの identity が失われる。

**原則**: capture timestamp が SSOT。sync 時刻・受信時刻はメタデータ。

## Current State

| 項目 | 現状 | 問題 |
|------|------|------|
| `StorageInfo` | `totalBytes` + `offset` のみ | bytes 8-11 (timerStart?) を捨てている |
| SD sync `captureClock` | `.estimated(endTime, .storageTransferCompletion)` | 転送時刻 = キャプチャ時刻から数時間ズレうる |
| SD sync `captureRange` | 転送完了時刻から逆算 | 実際の録音時刻ではない |
| SD sync ファイル名 | `SDSync_{転送時刻}.wav` | 誤解を招く |
| `Recording.extractStartDate` | `Recording_` プレフィックスのみ対応 | `SDSync_` は `Date()` にフォールバック |
| `.device(Date)` | 定義済だが未使用 | — |

## What We're NOT Doing

- Phase 6（常時録音）— 独立して後で実装
- ファームウェア改造（Phase 9）
- タイムライン UI の最終デザイン
- live BLE の captureRange 変更（receive time ≈ capture time で十分正確）

---

## Phase 5.1: timerStart の probe

### Overview

ファームウェア fw 3.0.15 が StorageInfo レスポンスの 3rd word に epoch 秒を返すか確認する。
コード変更は最小限 — ログ出力のみ。

### Changes Required

#### 5.1.1 StorageInfo に timerStart を追加

**File**: `iOS/noli/WearableDevices/Friend.swift`

`StorageInfo` 構造体に optional フィールドを追加:

```swift
struct StorageInfo: Equatable, Sendable {
    let totalBytes: UInt32
    let offset: UInt32
    let timerStart: UInt32?    // epoch 秒 (fw >= 3.0.16?)。nil = fw が返さない

    var unsyncedBytes: UInt32 { totalBytes > offset ? totalBytes - offset : 0 }
    var hasUnsyncedData: Bool { totalBytes > offset }
}
```

#### 5.1.2 storageInfoUpdated で 3rd word をパース

**File**: `iOS/noli/WearableDevices/Friend.swift` — `storageInfoUpdated(data:)`

```swift
private func storageInfoUpdated(data: Data) {
    guard data.count >= 8 else {
        log.warning("[StorageInfo] Response too short: \(data.count) bytes")
        return
    }
    let total: UInt32 = data.withUnsafeBytes { $0.load(fromByteOffset: 0, as: UInt32.self) }
    let syncedOffset: UInt32 = data.withUnsafeBytes { $0.load(fromByteOffset: 4, as: UInt32.self) }
    let timerStart: UInt32? = data.count >= 12
        ? data.withUnsafeBytes { $0.load(fromByteOffset: 8, as: UInt32.self) }
        : nil
    let info = StorageInfo(totalBytes: total, offset: syncedOffset, timerStart: timerStart)
    storageInfo = info
    log.info("[StorageInfo] totalBytes=\(total) offset=\(syncedOffset) unsynced=\(info.unsyncedBytes) timerStart=\(String(describing: timerStart)) dataBytes=\(data.count)")
}
```

### Success Criteria

#### Automated Verification:
- [ ] `xcodebuild build` (device) 成功

#### Manual Verification:
- [ ] Xcode Run → Omi 接続 → ログに `[StorageInfo] ... timerStart=...` が出る
- [ ] `timerStart` の値を確認:
  - `nil` → fw が 8 バイトしか返さない（3rd word なし）
  - 数値あり → epoch 秒として妥当か確認（2026年 ≈ 1.77 × 10⁹）
  - `0` → fw が返すが未実装 or リセット後
- [ ] `dataBytes=` でレスポンスの実バイト数を確認（8 or 12 or それ以外）
- [ ] 既存機能に regression なし（録音、SD sync、DELETE）

**判断基準**:
- timerStart が妥当な epoch → Phase 5.3 で `.device(Date)` を使う
- timerStart が 0 or nil → Phase 5.2 の推定ロジックに進む

---

## Phase 5.2: capture start の推定（timerStart が取れない場合）

*Phase 5.1 の結果に基づいて詳細化する。概要のみ記載。*

### Overview

`estimatedCaptureStart = now - (totalBytes / bytesPerSecond)` で推定。
Opus 8kHz: ~8000 bytes/sec → `totalBytes / 8000` 秒前。

### 検証方法

Omi を既知の時刻に BLE 圏外に置く → 圏内に戻す → 推定値と実際の差を測定。

---

## Phase 5.3: SD sync fact に正しい captureClock を配線

*Phase 5.1/5.2 の結果に基づいて詳細化する。概要のみ記載。*

### Overview

StorageSyncManager が `captureRange` と `captureClock` を構築する際に、
timerStart（または推定値）を使う。

変更対象:
- `StorageSyncManager+Internals.swift` — `appendChunkCapturedFact`
- `StorageSyncManager.swift` — sync 開始時に `StorageInfo.timerStart` を読む

---

## Phase 5.4: ファイル名をキャプチャ時刻ベースに正規化 + マイグレーション

*Phase 5.3 の後に詳細化する。概要のみ記載。*

### Overview

- 新規 SD sync ファイル: `SDSync_{captureStart}_{captureEnd}.wav`
- 既存ファイルのマイグレーション:
  - `Recording.extractStartDate` を `SDSync_` 対応にする
  - 既存 `SDSync_*.wav` の journal から実際の captureRange を再計算してリネーム
  - SwiftData の `Recording` モデルに `captureStartDate` / `captureEndDate` を追加
- `Recording` model の `timestamp` を capture 時刻ベースに統一

---

## References

- SD Card Sync 実装プラン: `iOS/doc/sd-card-sync-implementation.md`
- BLE Derived State プラン: `iOS/doc/ble-derived-state-plan.md`
- Omi firmware storage: `reference/omi/omi/firmware/devkit/src/storage.c`
- StorageInfo パース: `iOS/noli/WearableDevices/Friend.swift:98-109`
- SD sync fact 発行: `iOS/noli/StorageSyncManager+Internals.swift:185-200`
- Recording ファイル名: `iOS/noli/Storage/Recording.swift:69-74`
