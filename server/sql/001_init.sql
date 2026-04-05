CREATE TABLE IF NOT EXISTS chunks (
    id UUID PRIMARY KEY,
    session_id UUID NOT NULL,
    chunk_index INT NOT NULL,
    start_ts TIMESTAMPTZ NOT NULL,
    end_ts TIMESTAMPTZ NOT NULL,
    sample_rate INT NOT NULL,
    audio_path TEXT NOT NULL,
    status TEXT NOT NULL DEFAULT 'pending',
    created_at TIMESTAMPTZ DEFAULT NOW(),
    UNIQUE(session_id, chunk_index)
);

CREATE TABLE IF NOT EXISTS segments (
    id UUID PRIMARY KEY,
    chunk_id UUID REFERENCES chunks(id),
    session_id UUID NOT NULL,
    speaker TEXT,
    text TEXT NOT NULL,
    start_ts TIMESTAMPTZ NOT NULL,
    end_ts TIMESTAMPTZ NOT NULL,
    confidence FLOAT,
    created_at TIMESTAMPTZ DEFAULT NOW()
);

CREATE INDEX IF NOT EXISTS idx_segments_session_time ON segments(session_id, start_ts);
