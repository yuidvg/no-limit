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

CREATE INDEX IF NOT EXISTS idx_transcripts_session_time ON transcripts(session_id, start_ts);
