# Recording → Transcription 同期設計

## 基本方針

3 つの収束条件で設計する。命令的な「アップロード」ではなく、状態が宣言的に収束する。

### 収束条件

1. **Recording 同期**: ローカルに存在するすべての Recording が、サーバーの DB にも存在する状態
2. **Transcription 生成**: サーバー内のすべての Recording に対して、テキスト表現が存在する状態
3. **Transcription 表示**: iOS がサーバーの Transcription をクエリし、UI に表示する状態

```
iOS (local)                    Server (PostgreSQL)
┌──────────────┐    PUT      ┌──────────────┐   Deepgram   ┌──────────────┐
│  Recordings  │ ──────────→ │  recordings  │ ──────────→  │ transcripts  │
│  (.opus)     │  idempotent │  (audio ref) │  converge    │ (text + ts)  │
└──────────────┘             └──────────────┘              └──────────────┘
                                                                 │
iOS (UI)                                                         │
┌──────────────┐                                                 │
│  Timeline    │ ←───────────── GET /api/transcripts ───────────┘
└──────────────┘
```

## 設計根拠 (experiment-log.md 参照)

| 制約 | 根拠 | 設計への影響 |
|------|------|-------------|
| Recording .opus は valid (F1) | Experiment 6.3 | そのままサーバーに送れる。変換不要 |
| Deepgram は Ogg/Opus 8kHz を食える (F2) | Experiment 6.1 | サーバーでの format 変換不要 |
| Opus は stateful (F3) | Experiment 6.3-6.4 | chunk 再 mux は不可。Recording 単位が自然な境界 |
| BLE 切断ごとに segment が close (F4, F5) | Experiment 6.3 | Recording segment = 同期単位 |
| Server パイプラインは動作済み (F6, F7) | Experiment 6.2 | スキーマ名の変更のみ |

## データモデル

### iOS (SwiftData) — 変更なし

```
Recording
  id: UUID
  filename: String        -- "Recording_20260405_105255.opus"
  timestamp: Date         -- segment 開始時刻
  storedDuration: Double? -- segment 長さ (秒)
  fileURL: URL            -- Documents/{filename}
```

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

旧スキーマからの変更:
- `chunks` → `recordings`: iOS の Recording と 1:1。chunk という中間概念を排除
- `segments` → `transcripts`: 名前を揃える

## HTTP コントラクト

### 収束条件 1: Recording 同期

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

→ 200 OK {"id": "uuid", "status": "pending"}       新規作成、STT をバックグラウンドで開始
→ 200 OK {"id": "uuid", "status": "transcribed"}   既に存在し処理済み（冪等）
→ 200 OK {"id": "uuid", "status": "error"}         既に存在し処理失敗
```

PUT + Recording.id でべき等。iOS は何度でも同じ Recording を送れる。

### 収束条件 2: Transcription 生成（サーバー内部）

PUT 受信後、BackgroundTask で:
1. .opus をディスクに保存 (`data/recordings/{session_id}/{recording_id}.opus`)
2. Deepgram pre-recorded API (`nova-3`, `language=ja`, `diarize=true`)
3. 相対タイムスタンプ → 絶対タイムスタンプ変換: `recording.start_ts + word.start`
4. `INSERT INTO transcripts` (バッチ)
5. `UPDATE recordings SET status = 'transcribed'`
6. エラー時: `status = 'error'`、ログ出力

### 収束条件 3: Transcription クエリ

```
GET /api/transcripts?session_id={uuid}&after={iso8601}

→ 200 {
    "transcripts": [
        {
            "id": "uuid",
            "recording_id": "uuid",
            "session_id": "uuid",
            "speaker": "SPEAKER_00",
            "text": "こんにちは",
            "start_ts": "2026-04-05T10:00:05.000Z",
            "end_ts": "2026-04-05T10:00:06.500Z",
            "confidence": 0.95
        }
    ],
    "hasMore": false
}
```

`after` パラメータでカーソルベースのインクリメンタル取得。

## iOS 実装

### RecordingSyncService

ChunkUploadService を置き換える。セマンティクスの変更:
- 旧: 「チャンクをアップロードする」（命令的）
- 新: 「Recording をサーバーに存在させる」（収束的）

Recording segment が close されるたびに enqueue。PUT はべき等なので、
アプリ再起動時に未同期の Recording を再送しても安全。

```swift
// RecordingManager.closeSegment() 内:
recordingSyncService?.sync(recording, sessionID: activeSessionID)
```

### TranscriptionService — 変更なし

5 秒ポーリングで `GET /api/transcripts?session_id=...&after=...`。

### TranscriptionTimelineView — 変更なし

## 排除するもの

| 排除 | 理由 |
|------|------|
| ChunkAssembler | Recording が同期単位。chunk という中間概念は不要 |
| OpusTranscoder / re-encode | Recording .opus がそのまま valid。変換不要 (F1, F3) |
| OggOpusWriter のチャンク生成 | 同上 |
| chunk_index による順序管理 | Recording.id + timestamp で自然に順序付く |
| 60 秒固定分割 | BLE segment 長が自然な区切り (F4, F5) |

## 実装順序

1. **Server**: スキーマ変更 (`sql/001_init.sql`: chunks→recordings, segments→transcripts)
2. **Server**: `PUT /api/recordings/{id}` エンドポイント、既存ルートのリネーム
3. **Server**: テスト更新
4. **iOS**: ChunkUploadService → RecordingSyncService (PUT、Recording ベース)
5. **iOS**: RecordingManager.closeSegment() → sync 呼び出し
6. **iOS**: ChunkAssembler 削除
7. **検証**: 実機 Omi → 録音 → BLE 切断 → PUT → Deepgram → GET → Timeline 表示
