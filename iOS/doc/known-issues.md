# Known Issues

## Audio session briefly disrupts other apps on launch

**Symptom**: When noli launches (or is reinstalled via Xcode), other audio apps (Spotify, Music, etc.) may produce a brief glitch ("bababa") and go silent for a few seconds before recovering automatically.

**Cause**: `AVAudioSession.setActive(true)` in `NoliApp.init()` momentarily disrupts the system audio graph. Despite `.mixWithOthers` being set, iOS needs a moment to re-route audio when a new session activates.

**Impact**: Cosmetic only. Other apps auto-recover within seconds. Normal usage (app already running in background) is unaffected — `setActive(true)` is only called on app launch and after audio interruptions.

**Location**: `NoliApp.swift:19` → `AudioSessionManager.activate()` → `AVAudioSession.setActive(true)`

## willRestoreState API MISUSE warning

**Symptom**: Console log shows `API MISUSE: <CBCentralManager> can only accept this command while in the powered on state` on app launch.

**Cause**: `willRestoreState` calls `connect()` before `centralManagerDidUpdateState` fires with `.poweredOn`. CoreBluetooth queues the command and executes it once powered on — no functional impact.

**Impact**: None. The connection succeeds after `poweredOn`. Warning is cosmetic.

**Location**: `BLEManager.swift` — `willRestoreState` → `central.connect()`
