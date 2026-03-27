# BLEManager Derived State — Implementation Plan

## Overview

BLEManager の `@Published var status: BLEStatus` を mutable variable から computed property に変換する。
各 CB delegate callback が独立した事実（fact）を更新し、`status` はそれらの pure function として導出される。
これにより State Restoration と `centralManagerDidUpdateState` の race condition を**構造的に排除**する。

## Current State Analysis

### 根本問題

`status` は 8 箇所から直接代入される mutable variable。複数の CB callback が非同期に走り、互いの代入を上書きする。

具体的な race:
1. `willRestoreState`: `status = .connected` (peripheral が既に接続済み)
2. `centralManagerDidUpdateState`: `status = .active` ← **上書き**
3. ContentView `.onChange(.active)`: `reconnect()` → `forceConnect()` → `status = .connecting` ← **二重接続開始**
4. 最初の discovery 完了: `status = .linked` ← **瞬間的**
5. 二重接続の `didConnect`: `status = .connected` ← **`.linked` を上書き**
6. 結果: `wearable = nil` のまま → UI 全体が非表示

### 現在の `status` 代入箇所

| File:Line | 代入値 | Trigger |
|-----------|--------|---------|
| BLEManager.swift:112 | `.connecting` | `forceConnect()` |
| BLEManager.swift:127 | `.active` / `.off` | `centralManagerDidUpdateState` |
| BLEManager.swift:149 | `.connecting` | `willRestoreState` (未接続) |
| BLEManager.swift:156 | `.connected` | `willRestoreState` (接続済) |
| BLEManager.swift:164 | `.connected` | `didConnect` |
| BLEManager.swift:175 | `.connecting` | `didFailToConnect` |
| BLEManager.swift:194 | `.disconnected` | `didDisconnectPeripheral` |
| BLEManager.swift:256 | `.linked` | `didDiscoverCharacteristicsFor` |

### 現在の `status` 消費箇所

ContentView.swift のみ:
- Line 42: `bleManager.status == .connecting` (UI 分岐)
- Line 100: `String(describing: bleManager.status)` (debug)
- Line 136-157: `.onChange(of: bleManager.status)` (`.linked`, `.disconnected`, `.active`)

BLEScanner.swift は独自の `status` を持つ（BLEManager とは無関係）。

## Desired End State

```swift
// BLEManager — 事実のみ @Published、status は導出
@Published private(set) var radioOn = false
@Published private(set) var targetPeripheral: CBPeripheral? = nil
@Published private(set) var peripheralConnected = false
@Published private(set) var characteristicsReady = false
@Published private(set) var connectedDevice: WearableDevice? = nil

var status: BLEStatus {
    guard radioOn else { return .off }
    guard targetPeripheral != nil else { return .active }
    guard peripheralConnected else { return .connecting }
    return characteristicsReady && connectedDevice != nil ? .linked : .connected
}
```

### Race condition の構造的排除を検証

State Restoration シナリオ:

```
1. willRestoreState (接続済):
   targetPeripheral = restored, peripheralConnected = true
   → status = .off (radioOn がまだ false)

2. centralManagerDidUpdateState (.poweredOn):
   radioOn = true
   → status = .connected (全 fact を見て正しく導出)
   ※ .active にならない — targetPeripheral が既にセットされているため

3. didDiscoverCharacteristicsFor (全完了):
   characteristicsReady = true
   → status = .linked

4. ContentView .onChange fires for .linked → wearable をセット
```

**`.active` への誤った遷移が起きない** — `targetPeripheral != nil` の時点で `.active` は導出されない。
二重接続も起きない — ContentView の `.active` ハンドラが発火しない。

### `.disconnected` の扱い

`disconnected` は瞬間的な事象（event）であり、持続的な状態（state）ではない。
切断後は即座に auto-reconnect が走るため、実際の状態は `.connecting`。

- **現在**: `status = .disconnected` → ContentView が `handleDisconnect()` を呼ぶ
- **変更後**: `disconnected` を `PassthroughSubject<Void, Never>` として発行、ContentView は `.onReceive` で受ける

```swift
// BLEManager
let disconnected = PassthroughSubject<Void, Never>()

// didDisconnectPeripheral 内:
peripheralConnected = false
characteristicsReady = false
disconnected.send()
// auto-reconnect: central.connect(...)
// → status は .connecting に導出される（.disconnected という状態は存在しない）
```

### BLEStatus enum の簡素化

```swift
enum BLEStatus: Equatable {
    case off        // radio off
    case active     // radio on, no target device
    case connecting // target set, not yet connected
    case connected  // connected, characteristics pending
    case linked     // fully ready
}
```

`.disconnected` と `.scanning` を削除（5 cases）。

## What We're NOT Doing

- BLEScanner の status は独立 — 変更しない
- StorageSyncManager / RecordingManager の内部設計は変えない
- BLE notification の仕組み自体は変えない
- ContentView の全面リライト — status 周りの onChange だけ変更

## Implementation Approach

1 つの fact を導入するたびにビルド・実機検証できる粒度で進める。

---

## Phase 1: Facts の導入 + status を computed property に変換

### Overview

BLEManager の `@Published var status` を削除し、5 つの独立した fact を導入。
`status` を computed property に変換。8 箇所の `status =` を fact 更新に置き換える。

### Changes Required

#### 1.1 BLEManager — fact properties 追加

**File**: `iOS/noli/BLE/BLEManager.swift`

```swift
// 削除:
// @Published var status: BLEStatus = .off

// 追加 (facts):
@Published private(set) var radioOn = false
@Published private(set) var targetPeripheral: CBPeripheral?
@Published private(set) var peripheralConnected = false
@Published private(set) var characteristicsReady = false
@Published private(set) var connectedDevice: WearableDevice?

// 追加 (derived):
var status: BLEStatus {
    guard radioOn else { return .off }
    guard targetPeripheral != nil else { return .active }
    guard peripheralConnected else { return .connecting }
    return characteristicsReady && connectedDevice != nil ? .linked : .connected
}
```

`connectedDevice` は既存の `var` を `@Published private(set) var` に昇格。

#### 1.2 BLEManager — 各 delegate callback の書き換え

**`centralManagerDidUpdateState`** (現在: line 127)
```swift
// Before: status = (central.state == .poweredOn ? .active : .off)
// After:
radioOn = (central.state == .poweredOn)
```

**`willRestoreState`** — 未接続 (現在: line 149)
```swift
// Before: status = .connecting
// After:
targetPeripheral = restored
peripheralConnected = false
```

**`willRestoreState`** — 接続済 (現在: line 156)
```swift
// Before: status = .connected
// After:
targetPeripheral = restored
peripheralConnected = true
```

**`forceConnect`** (現在: line 112)
```swift
// Before: status = .connecting
// After:
targetPeripheral = retrieved
peripheralConnected = false
```

**`didConnect`** (現在: line 164)
```swift
// Before: status = .connected
// After:
peripheralConnected = true
characteristicsReady = false
```

**`didFailToConnect`** (現在: line 175)
```swift
// Before: status = .connecting
// After:
// fact 変更なし — targetPeripheral はセット済、peripheralConnected は false のまま
// → status は .connecting に導出される
```

**`didDisconnectPeripheral`** (現在: line 194)
```swift
// Before: status = .disconnected
// After:
peripheralConnected = false
characteristicsReady = false
// targetPeripheral は保持（auto-reconnect するため）
```

**`didDiscoverCharacteristicsFor`** (現在: line 256)
```swift
// Before: status = .linked (with guard pendingServiceDiscovery <= 0)
// After:
characteristicsReady = true
// pendingServiceDiscovery のチェックは characteristicsReady の更新条件として残す
```

#### 1.3 BLEManager — `disconnect()` メソッド

手動切断時は全 fact をリセット:
```swift
func disconnect() {
    // ... existing manager.cancelPeripheralConnection ...
    targetPeripheral = nil
    peripheralConnected = false
    characteristicsReady = false
    connectedDevice = nil
}
```

#### 1.4 BLEManager — `didDiscoverServices` の connectedDevice 代入

`connectedDevice` が `@Published` になるため、既存の代入ロジックはそのまま動く。
ただし `connectedDevice` を `didDisconnectPeripheral` で nil にしない（現在と同じ — セッション層はトランスポート切断を超えて生存）。

### Success Criteria

#### Automated Verification:
- [ ] `nix develop --command lint-all` が 0 errors
- [ ] `xcodebuild build` (simulator) が成功
- [ ] `xcodebuild build` (device: yui-iphone) が成功
- [ ] `xcodebuild test` が成功

#### Manual Verification:
- [ ] Xcode Run → Omi 接続 → RecorderView と StorageSyncSection が表示される
- [ ] アプリを kill → 再起動（State Restoration）→ 自動再接続 → UI が正しく表示される
- [ ] BLE 切断 → 自動再接続 → UI が復帰する
- [ ] debug toolbar の status 表示が正しく遷移する

---

## Phase 2: `.disconnected` を event に変換

### Overview

`BLEStatus.disconnected` を enum から削除し、disconnect 通知を `PassthroughSubject` event に変換。

### Changes Required

#### 2.1 BLEManager — disconnect event 追加

**File**: `iOS/noli/BLE/BLEManager.swift`

```swift
let disconnected = PassthroughSubject<Void, Never>()
```

`didDisconnectPeripheral` 内で `disconnected.send()` を追加。

#### 2.2 ContentView — `.onReceive` に変更

**File**: `iOS/noli/ContentView.swift`

```swift
// Before:
case .disconnected:
    recordingManager.handleDisconnect()
    storageSyncManager.handleDisconnect()

// After (onChange から削除、別の modifier に):
.onReceive(bleManager.disconnected) {
    recordingManager.handleDisconnect()
    storageSyncManager.handleDisconnect()
}
```

#### 2.3 BLEStatus enum から `.disconnected` を削除

```swift
enum BLEStatus: Equatable {
    case off
    case active
    case connecting
    case connected
    case linked
}
```

`.scanning` も削除（BLEScanner 専用、BLEManager では未使用）。
BLEScanner は独自の status 型を持つか、BLEStatus を引き続き使うかは BLEScanner 側で判断。

### Success Criteria

#### Automated Verification:
- [ ] `nix develop --command lint-all` が 0 errors
- [ ] `xcodebuild build` (simulator + device) が成功
- [ ] `xcodebuild test` が成功

#### Manual Verification:
- [ ] Omi を BLE 圏外に持ち出す → `Pipeline suspended` ログ
- [ ] 圏内に戻す → auto-reconnect → `Pipeline resumed` → UI 復帰
- [ ] 録音中に切断 → 再接続 → interruption fact が記録される → タイムラインに gap 表示

---

## Phase 3: StorageSyncView DELETE の修正

### Overview

Phase 1-2 で wearable が正しくセットされるようになった後、DELETE ボタンが機能することを検証。
必要に応じて StorageInfo の re-read タイミングを調整。

### Changes Required

#### 3.1 DELETE 後の StorageInfo 再読み

**File**: `iOS/noli/StorageSyncManager.swift`

`deleteStorage` で DELETE 送信後、`friend.readStorageInfo()` を呼んで StorageInfo を更新。
（Phase 1 で wearable が正しくセットされれば、ボタン自体は表示される。）

#### 3.2 StorageSyncView の表示条件

**File**: `iOS/noli/StorageSyncView.swift`

`StorageSyncSection` は `friend.storageInfo` が non-nil かつ `totalBytes > 0` で表示。
DELETE 成功後に `totalBytes == 0` になれば自然に非表示になる。これは正しい挙動。

### Success Criteria

#### Manual Verification:
- [ ] Omi 接続 → SD セクション表示（「480.0 MB (all synced)」 + 「Clear SD Card」）
- [ ] DELETE 押す → 1 秒後に StorageInfo 更新 → `totalBytes ≈ 0` → SD セクション非表示
- [ ] Omi を 5 分圏外放置 → 圏内に戻す → `unsynced > 0` → sync ボタン表示

---

## Testing Strategy

### Unit Tests:
- `BLEStatus` derivation の pure function テスト:
  - `(radioOn: false, ...) → .off`
  - `(radioOn: true, targetPeripheral: nil, ...) → .active`
  - `(radioOn: true, targetPeripheral: ✓, peripheralConnected: false) → .connecting`
  - `(radioOn: true, targetPeripheral: ✓, peripheralConnected: true, characteristicsReady: false) → .connected`
  - `(radioOn: true, targetPeripheral: ✓, peripheralConnected: true, characteristicsReady: true, connectedDevice: ✓) → .linked`

### Integration Tests:
- State Restoration シナリオの再現（`willRestoreState` → `centralManagerDidUpdateState` の順序で fact を更新し、derived status が正しいことを検証）

### Manual Testing:
1. Cold start → Omi 接続 → 全 UI 表示
2. App kill → State Restoration → auto-reconnect → 全 UI 表示
3. BLE 切断 → auto-reconnect → recording 継続
4. SD DELETE → StorageInfo 更新 → 圏外放置 → sync

## References

- Root cause analysis: この plan と同一セッションで特定
- SD Card Sync 実装プラン: `iOS/doc/sd-card-sync-implementation.md`
- Recording Observability: `iOS/noli/RecordingProjection.swift`, `RecordingFact.swift`
