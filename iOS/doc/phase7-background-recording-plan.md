# Phase 7: Background Recording Reliability

## Principle

「セッション」は接続の関数ではない。セッションは **永続する意図** の関数である。
BLE 切断、audio interruption、app kill は全て **ケイパビリティの一時的喪失** であり、
セッションの終了ではない。

## Architectural Model

```
Session = persistent, survives across connections and app launches
  │
  ├─ Capability Signals (independent, each written by one concern)
  │    ├─ bleConnected: Bool        ← BLEManager
  │    ├─ audioSessionActive: Bool  ← AudioSessionManager
  │    └─ codecReady: Bool          ← Friend.$codec
  │
  ├─ CaptureAvailability = conjunction of all signals (pure derivation)
  │    ├─ all true  → pipeline running
  │    └─ any false → pipeline suspended + interruption fact
  │
  ├─ Fact Journal (append-only, persistent across launches)
  │    └─ .sessionStarted, .chunkCaptured, .interruptionStarted, ...
  │
  └─ Audio Segments (WAV files, one per pipeline activation)
       └─ All belong to the same session
```

## Current vs Target

| Aspect | Current (Phase 6) | Target (Phase 7) |
|--------|-------------------|-------------------|
| Session lifetime | 1 BLE connection | App lifetime (or longer) |
| BLE disconnect | Finalize → new session | Suspend → interruption |
| Audio interruption | Not handled | Suspend → interruption |
| Reconnect | New session + new WAV | Resume → new WAV segment, same session |
| App relaunch | Fresh session | Load journal → continue session |
| Fact journal | Per WAV file | Per session (persistent) |
| Session ID | Ephemeral (UUID per connect) | Persisted (UserDefaults) |

## Changes

### 7.1: Capability Signal Abstraction

**New file**: `CaptureAvailability.swift`

```swift
/// Each capability is an independent @Published signal.
/// CaptureAvailability is their conjunction — pure derivation.
struct CaptureAvailability: Equatable {
    let bleConnected: Bool
    let audioSessionActive: Bool
    let codecReady: Bool

    var canCapture: Bool { bleConnected && audioSessionActive && codecReady }
}
```

**RecordingManager**: replace separate handlers with availability observation.

```swift
// Instead of:
//   handleDisconnect() → finalize
//   handleReconnect() → new session
//   handleAudioInterruption() → suspend
//
// One unified reaction:
//   canCapture: true → false: suspend pipeline + appendInterruption
//   canCapture: false → true: start/resume pipeline + appendInterruptionEnded
```

Pipeline suspend/resume は `canCapture` の **edge detection** (true→false, false→true)。

### 7.2: Persistent Session

**Session ID**: `UserDefaults` に保存。app launch 時に load、存在しなければ新規作成。

**Fact journal**: session ごとに 1 ファイル（WAV とは独立）。
パスは `Documents/sessions/{sessionID}.facts.jsonl`。

**Audio segments**: pipeline activation ごとに新しい WAV ファイル。
パスは `Documents/sessions/{sessionID}/segment_{timestamp}.wav`。

**RecordingManager.handleReconnect** は新セッションを作らない:
1. persistent session を load
2. observation が nil なら journal から復元
3. pipeline を開始（新 WAV segment）
4. interruption が active なら interruptionEnded を append

### 7.3: Audio Session Interruption

**AudioSessionManager**: `AVAudioSession.interruptionNotification` を observe。
結果を `@Published var audioSessionActive: Bool` に反映。

**RecordingFact**: `.audioInterruption` を `RecordingInterruptionReason` に追加。

### 7.4: Background Connect Options

**BLEManager.swift**: `connect()` の全 3 call site に追加:
```swift
CBConnectPeripheralOptionNotifyOnConnectionKey: true,
CBConnectPeripheralOptionNotifyOnNotificationKey: true
```

### 7.5: ScenePhase Logging

**ContentView**: `.onChange(of: scenePhase)` でログのみ。

## Implementation Order

```
7.4 (connect options)     ← 最小変更、即座に効果
  ↓
7.3 (audio interruption)  ← audioSessionActive signal の確立
  ↓
7.1 (capability abstraction) ← 全 signal の統合
  ↓
7.2 (persistent session)   ← 最大の構造変更
  ↓
7.5 (scenePhase logging)   ← 検証用
  ↓
7.6 (E2E verification)    ← physical device テスト
```

## Verification

### Automated
- [ ] `xcodebuild build` 成功
- [ ] 全テスト pass
- [ ] `.audioInterruption` が RecordingFact に存在
- [ ] CaptureAvailability の unit test

### Manual (physical device)
- [ ] BLE 切断 → 同一セッション内で interruption 記録
- [ ] BLE 再接続 → 同一セッション内で resume、新 WAV segment
- [ ] 電話着信 → audioInterruption fact → 通話終了 → resume
- [ ] app background → 録音継続
- [ ] app kill → relaunch → 同一セッション journal から復元
- [ ] timeline に全 interruption と全 segment が表示

## References

- Phase 6 plan: `iOS/doc/phase6-always-on-plan.md`
- Observation race research: `iOS/doc/research-observation-sharing-race.md`
- AudioSessionManager: `iOS/noli/AudioSessionManager.swift`
- BLEManager: `iOS/noli/BLE/BLEManager.swift`
- RecordingManager: `iOS/noli/RecordingManager.swift`
