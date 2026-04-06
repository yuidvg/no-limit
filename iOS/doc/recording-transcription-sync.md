# Recording → Transcription 同期設計

## 基本方針

3 つの独立した収束ループで設計する。各ループは疎結合で、互いのライフサイクルを知らない。

```
Loop A: Omi → iOS          Loop B: iOS → Server         Loop C: Server internal
 BLE audio                   Dropbox-like syncer           Deepgram STT
 → .opus files               → PUT unsynced files          → text representation
 (BLE lifecycle)             (independent timer)           (on new recording)
```

### 収束条件

1. **Omi → iOS**: BLE 音声が Recording .opus ファイルとしてディスクに存在する状態
2. **iOS → Server**: ディスク上のすべての Recording がサーバーの DB にも存在する状態
3. **Server → Transcripts**: サーバー内のすべての Recording にテキスト表現が存在する状態

### 疎結合の原則

Loop A と Loop B は **完全に独立したサイクル**。

- Loop A は BLE lifecycle で動く（接続/切断で segment が open/close）
- Loop B は Loop A を知らない。Recording のリストだけ見る
- Loop B のトリガー: 周期タイマー、foreground 復帰、手動 refresh
- Dropbox syncer と同じ: ファイルが現れたら同期する

## 設計根拠 (experiment-log.md 参照)

| 制約 | 根拠 | 設計への影響 |
|------|------|-------------|
| Recording .opus は valid (F1) | Experiment 6.3 | そのままサーバーに送れる。変換不要 |
| Deepgram は Ogg/Opus 8kHz を食える (F2) | Experiment 6.1 | サーバーでの format 変換不要 |
| Opus は stateful (F3) | Experiment 6.3-6.4 | Recording 境界 = BLE 切断。途中で切れない |
| BLE 切断ごとに segment が close (F4, F5) | Experiment 6.3 | Recording .opus は close 済みファイルのみ sync 対象 |
| Server パイプラインは動作済み (F6, F7) | Experiment 6.2 | スキーマ名の変更のみ |

## データモデル

### 不変性の原則

Recording モデルは **immutable**。sync 状態を Recording に混ぜない。

sync 状態の source of truth は **サーバー**。ローカルには「既に synced であることが確認された Recording ID の集合」をキャッシュとして持つ。

```
Recording (SwiftData, immutable)
  id: UUID
  filename: String          -- "Recording_20260405_105255.opus"
  timestamp: Date           -- segment 開始時刻
  storedDuration: Double?   -- segment 長さ (秒)。nil = open 中
  fileURL: URL              -- Documents/{filename}

Synced IDs (UserDefaults, cache)
  Set<UUID>                 -- サーバーに存在確認済みの Recording ID
```

sync 対象の述語:
```swift
// close 済み (duration != nil) かつ synced 集合にない
let unsynced = allRecordings.filter { $0.storedDuration != nil && !syncedIDs.contains($0.id) }
```

Recording は生まれたら変わらない。synced という事実は別の集合で管理。

### Server (PostgreSQL)

```sql
CREATE TABLE IF NOT EXISTS recordings (
    id UUID PRIMARY KEY,
    session_id UUID NOT NULL,
    filename TEXT NOT NULL,
    start_ts TIMESTAMPTZ NOT NULL,
    end_ts TIMESTAMPTZ NOT NULL,
    duration FLOAT NOT NULL,
    sample_rate INT NOT NULL,
    audio_path TEXT NOT NULL,
    status TEXT NOT NULL DEFAULT 'pending',
    created_at TIMESTAMPTZ DEFAULT NOW()
);

CREATE TABLE IF NOT EXISTS transcripts (
    id UUID PRIMARY KEY,
    recording_id UUID REFERENCES recordings(id),
    session_id UUID NOT NULL,
    speaker TEXT,
    text TEXT NOT NULL,
    start_ts TIMESTAMPTZ NOT NULL,
    end_ts TIMESTAMPTZ NOT NULL,
    confidence FLOAT,
    created_at TIMESTAMPTZ DEFAULT NOW()
);

CREATE INDEX IF NOT EXISTS idx_transcripts_session_time
    ON transcripts(session_id, start_ts);
```

## Loop B: iOS → Server 同期 (RecordingSyncService)

### セマンティクス

Dropbox syncer。周期的にスキャンし、未同期の Recording を PUT する。

```
every 10 seconds:
  allRecordings = SwiftData query
  syncedIDs = UserDefaults cache
  unsynced = allRecordings.filter { duration != nil && !syncedIDs.contains(id) }
  for each unsynced:
    PUT /api/recordings/{id}
    if 200: syncedIDs.insert(id)
```

### RecordingManager との結合度

**ゼロ。** RecordingManager は RecordingSyncService を知らない。
RecordingSyncService は SwiftData の Recording を読むだけ。
結合点は SwiftData のみ（read-only）。

### open 中の Recording を除外する方法

Recording pipeline が open 中のファイルは `storedDuration == nil`。
close 時に `storedDuration` が設定される。
したがって `storedDuration != nil` が「完成した Recording」の述語。
PUT は冪等なので、同じ Recording を再送しても安全（syncedIDs キャッシュが消えた場合のリカバリ）。

## HTTP コントラクト

### PUT /api/recordings/{id}

```
PUT /api/recordings/{id}
Content-Type: audio/ogg
X-Session-ID: {uuid}
X-Filename: {string}
X-Start-Ts: {iso8601 fractional seconds}
X-End-Ts: {iso8601}
X-Duration: {float seconds}
X-Sample-Rate: {int}
Body: raw Ogg/Opus bytes

→ 200 OK {"id": "uuid", "status": "pending"}       新規作成
→ 200 OK {"id": "uuid", "status": "transcribed"}   既に存在し処理済み
→ 200 OK {"id": "uuid", "status": "error"}         既に存在し処理失敗
```

### GET /api/transcripts

```
GET /api/transcripts?session_id={uuid}&after={iso8601}

→ 200 {
    "transcripts": [...],
    "hasMore": false
}
```

## Loop C: Server → Transcripts (サーバー内部)

PUT 受信後、BackgroundTask で:
1. .opus をディスクに保存
2. Deepgram pre-recorded API (nova-3, language=ja, diarize=true)
3. 相対タイムスタンプ → 絶対タイムスタンプ変換
4. INSERT INTO transcripts (バッチ)
5. UPDATE recordings SET status = 'transcribed'
6. エラー時: status = 'error'

## UI への反映

Recording list に sync 状態を表示できる（syncedIDs 集合から導出）:

```
Recording_20260406_134619.opus    ● synced     (id ∈ syncedIDs)
Recording_20260406_134748.opus    ○ unsynced   (id ∉ syncedIDs, duration != nil)
Recording_20260406_144917.opus    … recording  (duration == nil, open 中)
```

TranscriptionTimelineView は変更なし（GET /api/transcripts のポーリング）。

## 排除するもの

| 排除 | 理由 |
|------|------|
| Recording モデルへの mutable 状態追加 | immutable。sync 事実は別集合 |
| RecordingManager → SyncService の直接呼び出し | 結合度ゼロ。SwiftData が唯一の接点 |
| closeSegment() での sync トリガー | Loop B は独立タイマーで動く |
| ChunkAssembler | 排除済み |
| BLE イベントと sync の結合 | 疎結合の原則 |
| PendingRecording manifest JSON | syncedIDs (UserDefaults) + SwiftData query で十分 |

## 実装順序

1. RecordingSyncService を書き換え: タイマー駆動、SwiftData query、syncedIDs キャッシュ
2. RecordingManager から sync 呼び出しを削除（closeSegment の sync コード除去）
3. ContentView: RecordingSyncService に ModelContext を渡す
4. UI: Recording list に sync 状態インジケータ（syncedIDs から導出）
5. 検証: Omi → 録音 → BLE 切断 → 10 秒以内に自動 sync → Deepgram → Timeline 表示
