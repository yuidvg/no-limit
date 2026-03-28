# Phase 6: Always-On Recording

## Principle

録音は user intent ではなく device presence の関数。
接続 = キャプチャ開始。切断 = ファイル確定。再接続 = 新ファイルで再開。
デバイスは常に SD に録音し続けている。アプリは接続中に live stream を受け、切断中の穴を SD sync で埋める。

## Current Architecture

```
User taps Start ──► RecordingManager.startRecording()
                      ├─ creates Recording (WAV file)
                      ├─ creates RecordingObservationSession (fact journal)
                      └─ creates RecordingPipeline (Combine subscription)

BLE connected ──► RecordingManager.handleReconnect()
                    └─ guards pipeline != nil (no-op if not recording)
                  StorageSyncManager.handleReconnect()
                    └─ auto-starts SD sync

User taps Stop ──► RecordingManager.stopRecording()
                     ├─ closes WAV file
                     ├─ finalizes session
                     └─ inserts Recording into SwiftData
```

**問題**: live recording は手動開始が必要。SD sync は自動だが、live が走っていないと `observationProvider?.activeRecordingObservation` が nil → standalone session になる。

## Target Architecture

```
BLE .linked ──► CaptureSession auto-starts
                  ├─ live pipeline (BLE audio → WAV)
                  ├─ SD sync (parallel, same or standalone observation)
                  └─ fact journal captures both sources

BLE disconnect ──► CaptureSession finalizes
                     ├─ closes WAV, saves to SwiftData
                     ├─ SD sync interrupted
                     └─ session archived

BLE reconnect ──► New CaptureSession auto-starts
                    ├─ new WAV file, new session ID
                    ├─ SD sync resumes (covers disconnected period)
                    └─ fresh pipeline
```

**1 connect period = 1 CaptureSession = 1 WAV file + 1 fact journal.**

デバイス側は常に SD に録音。SD sync がカバーする時間帯は live と重複しうるが、projection 層の `mergeCapturedSegments` が論理統合する（audio file の dedup は不要）。

## Changes

### 6.1: RecordingManager — connection-driven lifecycle

`handleReconnect` が pipeline の有無を問わず自動で録音開始する。
`handleDisconnect` がファイルを閉じて SwiftData に保存する。

```
handleReconnect(device:, modelContext:)
  pipeline == nil → startRecording() (auto)
  pipeline != nil → resume() (already implemented)

handleDisconnect(modelContext:)
  pipeline != nil → stopRecording(modelContext:) (auto-finalize)
```

**Key change**: `startRecording()` を `handleReconnect` 内部から呼ぶ。外部 API としては消す。
**Key change**: `stopRecording()` を `handleDisconnect` 内部から呼ぶ。ModelContext の注入が必要。

### 6.2: ContentView wiring

- `RecorderView` (手動 start/stop ボタン) を削除
- 代わりに recording status indicator (elapsed time, coverage) を表示
- `handleReconnect` に `modelContext` を渡す
- `handleDisconnect` に `modelContext` を渡す

### 6.3: Always-on status UI

RecorderView のボタンを除去し、接続中は自動で:
- elapsed time
- coverage ratio
- source indicators (liveBLE / sdSync)
を表示。切断中は "Waiting for device..." 的な表示。

## What We're NOT Doing

- Audio-level dedup (projection-level merge で十分)
- Session spanning multiple connections (1 connect = 1 session)
- Periodic file rotation (将来の最適化)
- Background execution improvements (別 issue)
- UI redesign beyond status indicator

## Migration

- 既存の `Recording_*.wav` と `SDSync_*.wav` はそのまま
- 新しい session は接続ごとに自動生成
- `RecorderView` の手動トグルが消えるだけ

## Verification

### Automated
- [x] `xcodebuild build` 成功

### Manual
- [x] アプリ起動 → デバイス接続 → 自動で録音開始（ボタン操作なし）
- [ ] 録音中に切断 → WAV ファイル自動保存 → SwiftData に挿入
- [ ] 再接続 → 新しいセッション自動開始 + SD sync が gap を埋める
- [ ] timeline に liveBLE + sdSync の両方が表示される
- [ ] `mergeCapturedSegments` が重複時間帯を正しくマージ
