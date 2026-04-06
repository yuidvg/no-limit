from datetime import datetime
from pathlib import Path
from uuid import UUID

import asyncpg

SQL_INIT = Path(__file__).resolve().parent.parent / "sql" / "001_init.sql"


async def init_schema(pool: asyncpg.Pool) -> None:
    async with pool.acquire() as conn:
        await conn.execute(SQL_INIT.read_text())


async def upsert_recording(
    pool: asyncpg.Pool,
    *,
    recording_id: UUID,
    session_id: UUID,
    filename: str,
    start_ts: datetime,
    end_ts: datetime,
    duration: float,
    sample_rate: int,
    audio_path: str,
) -> asyncpg.Record | None:
    """Insert recording or return existing row (idempotent PUT)."""
    async with pool.acquire() as conn:
        await conn.execute(
            """
            INSERT INTO recordings (id, session_id, filename, start_ts, end_ts, duration, sample_rate, audio_path, status)
            VALUES ($1, $2, $3, $4, $5, $6, $7, $8, 'pending')
            ON CONFLICT (id) DO NOTHING
            """,
            recording_id,
            session_id,
            filename,
            start_ts,
            end_ts,
            duration,
            sample_rate,
            audio_path,
        )


async def update_recording_status(
    pool: asyncpg.Pool, recording_id: UUID, status: str
) -> None:
    async with pool.acquire() as conn:
        await conn.execute(
            "UPDATE recordings SET status = $1 WHERE id = $2",
            status,
            recording_id,
        )


async def get_recording(pool: asyncpg.Pool, recording_id: UUID) -> asyncpg.Record | None:
    async with pool.acquire() as conn:
        return await conn.fetchrow("SELECT * FROM recordings WHERE id = $1", recording_id)


async def insert_transcripts(
    pool: asyncpg.Pool,
    rows: list[tuple[UUID, UUID, UUID, str | None, str, datetime, datetime, float | None]],
) -> None:
    async with pool.acquire() as conn:
        await conn.executemany(
            """
            INSERT INTO transcripts (id, recording_id, session_id, speaker, text, start_ts, end_ts, confidence)
            VALUES ($1, $2, $3, $4, $5, $6, $7, $8)
            """,
            rows,
        )


async def fetch_transcripts(
    pool: asyncpg.Pool,
    session_id: UUID,
    after: datetime | None = None,
    limit: int = 200,
) -> list[asyncpg.Record]:
    async with pool.acquire() as conn:
        return (
            await conn.fetch(
                """
                SELECT id, recording_id, session_id, speaker, text, start_ts, end_ts, confidence
                FROM transcripts
                WHERE session_id = $1 AND ($2::timestamptz IS NULL OR start_ts > $2)
                ORDER BY start_ts ASC
                LIMIT $3
                """,
                session_id,
                after,
                limit + 1,
            )
        )
