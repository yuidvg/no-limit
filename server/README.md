# noli server

Chunk ingest + STT pipeline. iOS app が送信する 60 秒 Ogg/Opus チャンクを受信し、Deepgram batch STT で文字起こし、絶対タイムスタンプ付きセグメントとして PostgreSQL に保存する。

## Architecture

```
iOS → POST /api/chunks (Ogg/Opus)
        ↓
   Save to disk → INSERT chunks (status=pending) → 202
        ↓ (BackgroundTask)
   Read bytes → Deepgram pre-recorded API → relative timestamps
        ↓
   Absolute timestamp conversion (chunk_start + word.start)
        ↓
   INSERT segments → UPDATE chunk status=done

Client polls:
   GET /api/transcripts?session_id=...&after=...
```

## Prerequisites

- [Nix](https://nixos.org/) with flakes enabled
- [direnv](https://direnv.net/)

## Quick start

```bash
cd server
direnv allow          # Nix devshell: Python 3.12, PostgreSQL 16, process-compose
cp .env.example .env  # Set DEEPGRAM_API_KEY
process-compose up    # PostgreSQL + uvicorn (hot reload)
```

Server listens on `http://localhost:8000`.

## API

### `POST /api/chunks`

Ingest a single audio chunk.

| Header | Type | Description |
|--------|------|-------------|
| `X-Session-ID` | UUID | Recording session identifier |
| `X-Chunk-Index` | int | 0-based chunk sequence number |
| `X-Chunk-Start` | ISO 8601 | Chunk wall-clock start (fractional seconds) |
| `X-Chunk-End` | ISO 8601 | Chunk wall-clock end |
| `X-Sample-Rate` | int | Audio sample rate (e.g. 16000) |

Body: raw `audio/ogg` bytes.

Response: `202 Accepted`
```json
{"chunkId": "uuid", "status": "processing"}
```

Idempotent — duplicate `(session_id, chunk_index)` pairs are silently ignored.

### `GET /api/transcripts?session_id={uuid}&after={iso8601}`

Poll for transcription segments. `after` enables cursor-based pagination.

Response: `200 OK`
```json
{"segments": [...], "hasMore": false}
```

### `GET /health`

Returns `{"status": "ok"}`.

## Project structure

```
server/
  flake.nix              Nix devshell
  process-compose.yml    PostgreSQL + uvicorn process manager
  sql/001_init.sql       Schema (idempotent, applied on startup)
  app/
    main.py              FastAPI app + lifespan (asyncpg pool, schema init)
    config.py            Pydantic BaseSettings (env vars)
    db.py                asyncpg raw SQL query functions
    models.py            Pydantic request/response DTOs
    stt.py               Deepgram pre-recorded API + retry
    storage.py           Local disk chunk I/O
    routes/
      chunks.py          POST /api/chunks
      transcripts.py     GET /api/transcripts
      health.py          GET /health
  tests/                 Unit tests (mock DB, mock Deepgram)
  tests/e2e/             E2E tests (real PostgreSQL, Deepgram HTTP mocked via respx)
```

## Design decisions

- **asyncpg, no ORM** — 2 tables. SQL is the schema's single source of truth.
- **BackgroundTasks, no Celery** — Deepgram SDK (sync) wrapped in `run_in_executor`.
- **Local disk storage** — `data/chunks/{session_id}/{chunk_index}.opus`. No S3.
- **No auth** — Phase 1.
- **Idempotent ingest** — `ON CONFLICT (session_id, chunk_index) DO NOTHING`.

## Running tests

```bash
pytest tests/ -k "not e2e"   # Unit tests only (no DB required)
pytest tests/e2e/            # E2E tests (requires PostgreSQL running)
pytest                       # All tests
```

E2E tests require PostgreSQL to be running (`process-compose up` or manual).
They auto-skip if PostgreSQL is not reachable. Deepgram API is mocked at HTTP level via `respx`.
