# Recording → Transcription 同期設計

## 基本方針

3 つの収束条件で設計する。命令的な「アップロード」ではなく、ローカルとサーバーの状態が宣言的に収束する。

### 収束条件

1. **Recording 同期**: ローカルに存在するすべての Recording は、サーバーの DB にも存在する
2. **Transcription 生成**: サーバー内のすべての Recording に対して、テキスト表現 (Transcription) が存在する
3. **Transcription 表示**: iOS は サーバーの Transcription をクエリし、UI に表示する

```
iOS (local)                    Server (PostgreSQL)
┌──────────────┐    sync     ┌──────────────┐    derive    ┌──────────────┐
│  Recordings  │ ──────────→ │  recordings  │ ──────────→ │ transcripts  │
│  (.opus)     │  converge   │  (audio ref) │  converge   │ (text + ts)  │
└──────────────┘             └──────────────┘             └──────────────┘
                                                                │
iOS (UI)                                                        │
┌──────────────┐                                                │
│  Timeline    │ ←───────────── query ─────────────────────────┘
└──────────────┘
```

## 検証済みの事実 (2026-04-05)

| 事実 | 根拠 |
|------|------|
| Omi BLE → iOS の Recording .opus ファイルは valid | `Recording_20260405_110404.opus` を再生して音声確認済み |
| Deepgram nova-3 は Ogg/Opus (8kHz) を正しく transcribe する | macOS TTS → Opus → Deepgram で日本語 confidence 0.997 |
| Opus は stateful codec。途中のフレームを新しい Ogg ストリームに入れるとノイズになる | ChunkAssembler で再 mux した .opus はノイズ、Recording パスの .opus は正常 |
| BLE は頻繁に切断する（数秒〜数十秒ごと）。切断ごとに Recording segment が close される | iOS ログで確認 |

## データモデル

### iOS (SwiftData)

既存の `Recording` モデルをそのまま使う。追加フィールドなし。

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
CREATE TABLE recordings (
    id UUID PRIMARY KEY,          -- iOS の Recording.id と同一
    session_id UUID NOT NULL,
    filename TEXT NOT NULL,
    start_ts TIMESTAMPTZ NOT NULL,
    end_ts TIMESTAMPTZ NOT NULL,
    duration FLOAT NOT NULL,
    sample_rate INT NOT NULL,
    audio_path TEXT NOT NULL,      -- ディスク上の .opus パス
    status TEXT NOT NULL DEFAULT 'pending',  -- pending → transcribed | error
    created_at TIMESTAMPTZ DEFAULT NOW(),
    UNIQUE(id)
);

CREATE TABLE transcripts (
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

CREATE INDEX idx_transcripts_session_time ON transcripts(session_id, start_ts);
```

変更点:
- `chunks` → `recordings`: iOS の Recording と 1:1 対応。chunk という中間概念を排除
- `segments` → `transcripts`: Recording から派生したテキスト表現

## HTTP コントラクト

### 収束条件 1: Recording 同期

```
PUT /api/recordings/{id}
Content-Type: audio/ogg
X-Session-ID: {uuid}
X-Filename: {string}
X-Start-Ts: {iso8601}
X-End-Ts: {iso8601}
X-Duration: {float}
X-Sample-Rate: {int}
Body: raw Ogg/Opus bytes

→ 200 OK {"status": "pending"}     -- 新規作成
→ 200 OK {"status": "transcribed"} -- 既に存在 (冪等)
```

PUT + Recording ID で冪等。何度送っても同じ結果。

### 収束条件 2: Transcription 生成 (サーバー内部)

PUT を受けた後、BackgroundTask で:
1. .opus をディスクに保存
2. Deepgram pre-recorded API に送信
3. 相対タイムスタンプ → 絶対タイムスタンプ変換
4. transcripts テーブルに INSERT
5. recordings.status = 'transcribed'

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

## iOS 実装

### RecordingSyncService

Recording segment が close されるたびに、その Recording を PUT する。

```swift
// RecordingManager.closeSegment() の最後で:
syncService.enqueue(recording, sessionID: activeSessionID)
```

SyncService は:
- 未同期の Recording をキューに保持
- サーバー URL が設定されていれば PUT を試行
- 失敗時はリトライ（既存の ChunkUploadService のロジックをそのまま流用）
- PUT は冪等なので、同じ Recording を何度送っても安全

### TranscriptionService (既存)

変更なし。5 秒ポーリングで `GET /api/transcripts?session_id=...&after=...` を叩く。

### TranscriptionTimelineView (既存)

変更なし。

## 何が変わるか

| Before (chunk パイプライン) | After (Recording 同期) |
|---|---|
| BLE Opus → ChunkAssembler → re-encode → 別ファイル → upload | Recording .opus をそのまま PUT |
| ChunkAssembler が Opus の stateful 問題に直面 | 問題自体が消滅 |
| chunk という中間概念が存在 | Recording が唯一のエンティティ |
| chunk index で順序管理 | Recording.id + timestamp で自然に順序 |
| 60 秒固定チャンク | BLE segment 長（自然な区切り） |

## 実装順序

1. サーバー: スキーマ変更 (chunks → recordings, segments → transcripts)
2. サーバー: `PUT /api/recordings/{id}` エンドポイント追加
3. iOS: ChunkUploadService → RecordingSyncService にリネーム/簡素化
4. iOS: RecordingManager.closeSegment() から sync 呼び出し
5. テスト: 実機で Omi → 録音 → BLE 切断 → PUT → Deepgram → GET → 表示
