# Recording → Transcription 同期設計

## 基本方針

3 つの独立した収束ループで設計する。各ループは疎結合で、互いのライフサイクルを知らない。

```
Loop A: Omi → iOS          Loop B: iOS → Server         Loop C: Server internal
 BLE audio                   Dropbox-like syncer           Deepgram STT
 → packets (events)          → PUT completed files         → text representation
 → .opus files (projection)  (independent timer)           (on new recording)
 (connection lifecycle)
```

### 収束条件

1. **Omi → iOS**: BLE 音声パケットが Recording .opus ファイルとしてディスクに存在する状態
2. **iOS → Server**: 完成したすべての Recording がサーバーの DB にも存在する状態
3. **Server → Transcripts**: サーバー内のすべての Recording にテキスト表現が存在する状態

### 疎結合の原則

- Loop A は BLE connection lifecycle で動く
- Loop B は Loop A を知らない。完成した Recording ファイルだけ見る
- Loop C は Loop B を知らない。DB の recordings テーブルだけ見る

## 設計根拠 (experiment-log.md 参照)

| 制約 | 根拠 | 設計への影響 |
|------|------|-------------|
| Recording .opus は valid (F1) | Experiment 6.3 | そのままサーバーに送れる。変換不要 |
| Deepgram は Ogg/Opus 8kHz を食える (F2) | Experiment 6.1 | サーバーでの format 変換不要 |
| Opus は stateful (F3) | Experiment 6.3-6.4 | Connection 境界 = ファイル境界 |
| BLE 切断ごとに Connection が切れる (F4, F5) | Experiment 6.3 | Connection = パケット蓄積単位 |
| Ogg/Opus はフレーム間ギャップを表現できない (F9) | Ogg spec | Connection 間のギャップはファイル間ギャップとして自然に保存 |
| SD sync + live audio 並走で BLE supervision timeout (F10) | Experiment 6.6 | heartbeat throttling で緩和 |

## Loop A: Event Sourcing による Recording 生成

### パケットは events、ファイルは projection

Recording ファイルは BLE パケット列からの **projection**。パケット (events) が 0 個なら projection は生成されない。

```
Connection start → パケット蓄積 (メモリ内 events)
                   ...パケット受信中...
Connection end   → パケット > 0 ? ファイル化 (projection) : 何もしない

次の Connection → 新しいパケット蓄積開始
```

### なぜ Connection 境界 = ファイル境界か

1. **Opus は stateful**: 新しい Connection ではエンコーダ状態がリセットされる。ファイルの先頭からデコーダが状態を構築できる
2. **ギャップの保存**: Connection 間のギャップ (BLE 切断中) はファイル間の時間差として自然に表現される。1 ファイルに詰めるとギャップが圧縮されてタイムスタンプがずれる
3. **SD sync との共存**: BLE 切断中は SD sync が過去の音声を転送中。その音声は別ファイル (SD sync recording) として timeline に並ぶ

### 0 秒ファイルが生まれない理由

現状: Connection start でファイルを open → BLE 即切断 → 空ファイル

提案: Connection end でパケットがあれば初めてファイル作成。パケット 0 = ファイルなし。

### ファイル名

```
20260406T170419+0900-stream.opus    ← BLE live recording
20260406T170430+0900-sd.opus        ← SD sync recording
```

ISO 8601 タイムスタンプ + ソース種別。

## データモデル

### iOS (SwiftData) — Recording は immutable

```
Recording
  id: UUID
  filename: String            -- "20260406T170419+0900-stream.opus"
  timestamp: Date             -- 最初のパケット受信時刻
  storedDuration: Double?     -- nil = 未完成, > 0 = 完成済み
  fileURL: URL                -- Documents/{filename}
```

sync 状態は別集合 (syncedIDs: Set<UUID> in UserDefaults)。

### Server (PostgreSQL) — 変更なし

```sql
recordings (id, session_id, filename, start_ts, end_ts, duration, ...)
transcripts (id, recording_id, session_id, speaker, text, start_ts, end_ts, ...)
```

## Loop B: Dropbox-like Sync — 変更なし

10 秒タイマーで `storedDuration != nil && !syncedIDs.contains(id)` の Recording を PUT。

## Loop C: Server → Transcripts — 変更なし

PUT 受信 → Deepgram → transcripts INSERT。

### Deepgram 結果の粒度

現状: word-level (日本語だと 1 文字ずつ)。
改善: Deepgram `utterances` を使い、発話単位でまとめて INSERT。

## SD Sync の throttling

heartbeat 送信を 200ms 遅延させることで、live audio と SD sync の BLE 帯域共有を緩和。
ファームウェア変更不要。

## Timeline View

全 Recording (stream + SD sync) を時系列順に表示:

```
2026-04-06 17:04:19  stream  2m30s  ● synced
2026-04-06 17:04:30  sd      5m00s  ↑ syncing
2026-04-06 17:07:37  stream  0m42s  ○ unsynced
2026-04-06 17:08:22  stream  0m27s  … recording
```

ギャップは行間の時間差として可視。

## 排除するもの

| 排除 | 理由 |
|------|------|
| Connection start でのファイル作成 | event sourcing。パケットが来て初めて materialize |
| Recording モデルの mutable 状態 | immutable。sync 事実は別集合 |
| RecordingManager → SyncService 直接呼び出し | 結合度ゼロ |
| Connection 境界を跨ぐパケット結合 | ギャップが圧縮される。Opus state 問題 |
| RecordingPipeline という名前 | Connection が実態に近い (リネーム候補) |
