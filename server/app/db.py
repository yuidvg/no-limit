from datetime import datetime
from pathlib import Path
from uuid import UUID

import asyncpg

SQL_INIT = Path(__file__).resolve().parent.parent / "sql" / "001_init.sql"


async def init_schema(pool: asyncpg.Pool) -> None:
    async with pool.acquire() as conn:
        await conn.execute(SQL_INIT.read_text())


async def insert_chunk(
    pool: asyncpg.Pool,
    *,
    chunk_id: UUID,
    session_id: UUID,
    chunk_index: int,
    start_ts: datetime,
    end_ts: datetime,
    sample_rate: int,
    audio_path: str,
) -> None:
    async with pool.acquire() as conn:
        await conn.execute(
            """
            INSERT INTO chunks (id, session_id, chunk_index, start_ts, end_ts, sample_rate, audio_path, status)
            VALUES ($1, $2, $3, $4, $5, $6, $7, 'pending')
            ON CONFLICT (session_id, chunk_index) DO NOTHING
            """,
            chunk_id,
            session_id,
            chunk_index,
            start_ts,
            end_ts,
            sample_rate,
            audio_path,
        )


async def update_chunk_status(
    pool: asyncpg.Pool, chunk_id: UUID, status: str
) -> None:
    async with pool.acquire() as conn:
        await conn.execute(
            "UPDATE chunks SET status = $1 WHERE id = $2",
            status,
            chunk_id,
        )


async def get_chunk(pool: asyncpg.Pool, chunk_id: UUID) -> asyncpg.Record | None:
    async with pool.acquire() as conn:
        return await conn.fetchrow("SELECT * FROM chunks WHERE id = $1", chunk_id)


async def insert_segments(
    pool: asyncpg.Pool,
    rows: list[tuple[UUID, UUID, UUID, str | None, str, datetime, datetime, float | None]],
) -> None:
    async with pool.acquire() as conn:
        await conn.executemany(
            """
            INSERT INTO segments (id, chunk_id, session_id, speaker, text, start_ts, end_ts, confidence)
            VALUES ($1, $2, $3, $4, $5, $6, $7, $8)
            """,
            rows,
        )


async def fetch_segments(
    pool: asyncpg.Pool,
    session_id: UUID,
    after: datetime | None = None,
    limit: int = 200,
) -> list[asyncpg.Record]:
    async with pool.acquire() as conn:
        return (
            await conn.fetch(
                """
                SELECT id, chunk_id, session_id, speaker, text, start_ts, end_ts, confidence
                FROM segments
                WHERE session_id = $1 AND ($2::timestamptz IS NULL OR start_ts > $2)
                ORDER BY start_ts ASC
                LIMIT $3
                """,
                session_id,
                after,
                limit + 1,
            )
        )
