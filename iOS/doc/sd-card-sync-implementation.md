# noli 実装ロードマップ

## Completed Phases

### Phase 1: Storage Service の BLE 登録 ✅
BLEManager が Storage Service を発見し、Friend が storageInfo を公開。

### Phase 2: StorageSyncManager ✅
440-byte TLV パーサ、Opus デコード → WAV 書き込み、Combine パイプライン。

### Phase 3: 接続時自動同期 + リアルタイム並走 ✅
BLE 接続確立で自動 SD sync 開始。Live BLE と並行動作。

### Phase 4: 信頼性強化 ✅
Heartbeat、タイムアウト、DELETE、BLE 切断再開、不正 TLV スキップ。
アーキテクチャ発見: `.linked` タイミング修正、StorageInfo 原子型、Functional Core / Imperative Shell。

### Phase 4.5: Event-Sourced Recording Observability ✅
`RecordingFact` → `reduceSessionFact` → `RecordingProjectionSnapshot`。
SSOT は append-only fact journal。timeline / diagnostics / export は全て projection。

### Phase 5: Capture Timestamp SSOT ✅ (5.1-5.3)
timerStart probe、byte-rate 推定、captureRange 配線。5.4 (filename normalization) は Issue #4 で別途。

### Phase 6: Always-On Recording ✅
接続 = 録音開始。手動 start/stop 廃止。per-source tracks (BLE 青 / SD 橙)。
Observation は pipeline から独立（pure core / impure shell 分離）。

### Phase 7: Background Recording Reliability ✅
Persistent session (1 session across connections + app launches)。
Audio interruption handling。Background connect options。ScenePhase logging。

---

## Active Roadmap — 不確実性削減順

### Phase 8: Background E2E 検証 (Issue #10 7.6)

**不確実性**: silent audio keepalive で実際に何時間動くか不明。
**コード変更**: なし。純粋な検証。
**結果が決めること**: Phase 12 (firmware 改造) の優先度。

テスト行列:
- [ ] バックグラウンド 30 分 → sync + live stream 継続
- [ ] バックグラウンド 1 時間 → ファイル整合性
- [ ] バックグラウンド 4 時間 → 限界測定
- [ ] BLE 切断 (background) → 再接続 → session 継続
- [ ] OS kill → State Restoration → session 復元
- [ ] 音楽再生中 → sync + live stream 継続
- [ ] 無音バッファなし → 持続時間比較

判断基準:
- 30 分以上 → SD sync は補助。live stream がメイン
- 24 分で死 → firmware 改造 (Phase 12) が最優先に昇格
- 4 時間以上 → Limitless 相当の信頼性

---

### Phase 9: BLE 接続安定性 (Issue #7)

**不確実性**: 頻繁な "connection has timed out unexpectedly"。原因不明。
**影響範囲**: 全機能の基盤。不安定だと何も信頼できない。

調査項目:
- [ ] `CBCentralManager` connection parameters (supervision timeout, MTU)
- [ ] Omi firmware 側の BLE connection event log
- [ ] iOS 17/18 での CoreBluetooth 変更の影響
- [ ] `willRestoreState` での premature `connect()` 修正 (Issue #7 root cause)
- [ ] 接続パラメータネゴシエーション

成功基準:
- 10 分以上の安定接続が 90% 以上の確率で実現

---

### Phase 10: Opus 保存 (Issue #6)

**不確実性**: Opus → WAV デコードは CPU/バッテリー/ストレージを 10-15x 浪費。
**影響**: 長時間録音の実用性。1 時間 = ~57 MB (WAV) vs ~4 MB (Opus)。

変更:
- BLE Opus パケットをデコードせず、Ogg/Opus コンテナに直接書き込み
- SD sync の raw Opus フレームも同様
- 再生には自前デコーダ or ffmpeg 系ライブラリ
- AVAudioFile / AVAudioPlayer との互換性喪失

---

### Phase 11: Server Upload

**不確実性**: プロダクトとしての最低限の価値。録音を蓄積するだけでは意味がない。

変更:
- 録音完了 (segment close) 時にサーバーへアップロード
- WiFi/セルラー接続時のバックグラウンドアップロード
- URLSession background transfer

---

### Phase 12: Firmware 改造 — Store-and-Forward (Issue なし, Phase 8 結果次第)

**不確実性**: stock firmware は BLE 接続中に SD に書かない。
**Phase 8 の結果で優先度が決まる**:
- Background 4h+ → 低優先度
- Background 24m死 → 最優先に昇格

変更 (`transport.c`):
```c
// Before: BLE 接続中は SD に書かない
if (conn && is_subscribed) push_to_gatt(conn);
else if (!conn) write_to_storage();

// After: 常に SD に書く
write_to_storage();
if (conn && is_subscribed) push_to_gatt(conn);
```

---

### Phase 13: Filename 正規化 (Issue #4)

**不確実性**: 低。データ整合性の改善。機能に影響なし。

変更:
- SD sync: `SDSync_{captureStart}_{captureEnd}.wav`
- `Recording.extractStartDate` の `SDSync_` 対応
- SwiftData `Recording` に `captureStartDate` / `captureEndDate`

---

### Phase 14: UI Polish (Issue #8)

**不確実性**: 最低。UX 改善のみ。

変更:
- 接続中の状態表示改善
- リトライ回数表示
- 接続 / 録音 / 切断の明確な視覚的区別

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
- Phase 6 plan: `iOS/doc/phase6-always-on-plan.md`
- Phase 7 plan: `iOS/doc/phase7-background-recording-plan.md`
- Observation race research: `iOS/doc/research-observation-sharing-race.md`
- BLE measurement plan: `iOS/doc/ble-notification-measure.md`
