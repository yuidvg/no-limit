---
date: 2026-03-28T16:30:00+09:00
git_commit: 19965d9
branch: 5-phase-6-always-on-recording-live-+-sd-sync-coexistence
repository: plural-reality/no-limit
topic: "SD sync トラックが CaptureStatusView に表示されない原因"
tags: [research, observation-sharing, race-condition, architecture]
status: complete
---

# SD sync トラックが表示されない — Observation 共有の設計上の問題

## 問題

CaptureStatusView に liveBLE トラックは表示されるが、sdSync トラックが表示されない。

## 原因: 2つの独立した Observation セッション

### データフロー全景

```
ContentView .onChange(.linked)
  │
  ├─ recordingManager.handleReconnect(device:)
  │    └─ friend.$codec … .receive(on: .main) … .sink → startRecording()
  │       └─ observation = RecordingObservationSession(...)  ← [A] live session
  │
  └─ storageSyncManager.handleReconnect(friend:, bleManager:)
       └─ CombineLatest(friend.$codec, friend.$storageInfo) … .sink → startSync()
            └─ attachObservation(fileURL:)
                 └─ observationProvider?.activeRecordingObservation  ← [B] チェック
```

### タイミング問題

`RecordingManager.handleReconnect` は `.receive(on: DispatchQueue.main)` で **次の run loop に遅延** する。
`StorageSyncManager.handleReconnect` は `CombineLatest` で codec + storageInfo が揃い次第、**同じ run loop** で発火する。

```
時間軸:
  T0: .linked → handleReconnect() x 2 がセットアップ
  T1: codec / storageInfo 到着 → SD sync の CombineLatest が即座に fire
       → attachObservation() → observationProvider?.activeRecordingObservation
       → pipeline == nil → isRecording == false → nil が返る
       → standalone observation [B] を作成
  T2: (次の run loop) → RecordingManager.startRecording()
       → observation [A] を作成
```

**結果**: [A] と [B] は別々の RecordingObservationSession。

### UI が [A] しか見ない

```
CaptureStatusView
  └─ recordingManager.observation?.latestSnapshot  ← [A] のみ
       └─ RecordingTimelineView
            └─ snapshot.timeline.tracks  ← [A] の tracks のみ
```

SD sync の `.chunkCaptured(source: .sdSync)` は [B] に書かれるが、
[B] は CaptureStatusView に接続されていない。

### コード参照

| 場所 | 何が起きるか |
|------|------------|
| `RecordingManager.swift:212-216` | `.receive(on: .main)` で遅延 |
| `RecordingManager.swift:28` | `activeRecordingObservation` = `isRecording ? observation : nil` |
| `StorageSyncManager.swift:72-86` | `CombineLatest` で即座に fire |
| `StorageSyncManager+Internals.swift:52-57` | `attachObservation` が shared を nil と判定 → standalone |
| `RecorderView.swift:26` | `recordingManager.observation?.latestSnapshot` — [A] のみ |

## 設計上の根本問題

**「共有 observation」のメカニズムが、RecordingManager の pipeline 存在に依存している。**

```swift
// RecordingManager.swift:28
var activeRecordingObservation: RecordingObservationSession? {
    isRecording ? observation : nil  // pipeline が nil なら nil
}
```

これは元の手動 start/stop モデルでは問題にならなかった:
- ユーザーが先に Start → pipeline 存在 → SD sync が後から attach

Always-on モデルでは:
- pipeline 作成が非同期（codec 到着待ち + run loop 遅延）
- SD sync の方が先に fire しうる
- observation 共有の前提が崩れる

## 付随する問題

1. **standalone session の fact journal** は SD sync の WAV ファイル横に作られ、live session とは別ファイル
2. **RecordingsListView** には live と SD sync が別 Recording として表示される（2つの WAV、2つの journal）
3. **coverageRatio** は live session のみから計算され、SD sync の coverage を含まない
