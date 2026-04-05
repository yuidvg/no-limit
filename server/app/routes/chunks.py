import asyncio
import logging
from datetime import datetime
from uuid import UUID, uuid4

import asyncpg
from fastapi import APIRouter, BackgroundTasks, Header, Request, Response

from app import db, storage
from app.models import ChunkAccepted
from app.stt import transcribe_chunk, words_to_absolute_timestamps

logger = logging.getLogger(__name__)
router = APIRouter()


async def _process_chunk(pool: asyncpg.Pool, chunk_id: UUID, session_id: UUID, chunk_index: int, chunk_start: datetime) -> None:
    try:
        audio_bytes = await asyncio.get_event_loop().run_in_executor(
            None, storage.read_chunk, session_id, chunk_index
        )
        words = await asyncio.get_event_loop().run_in_executor(
            None, transcribe_chunk, audio_bytes
        )
        abs_words = words_to_absolute_timestamps(words, chunk_start)
        rows = [
            (uuid4(), chunk_id, session_id, w["speaker"], w["word"], w["start_ts"], w["end_ts"], w["confidence"])
            for w in abs_words
        ]
        if rows:
            await db.insert_segments(pool, rows)
        await db.update_chunk_status(pool, chunk_id, "done")
        logger.info("Chunk %s done: %d segments", chunk_id, len(rows))
    except Exception:
        logger.exception("Chunk %s processing failed", chunk_id)
        await db.update_chunk_status(pool, chunk_id, "error")


@router.post("/chunks", status_code=202, response_model=ChunkAccepted)
async def ingest_chunk(
    request: Request,
    background_tasks: BackgroundTasks,
    x_session_id: str = Header(...),
    x_chunk_index: int = Header(...),
    x_chunk_start: str = Header(...),
    x_chunk_end: str = Header(...),
    x_sample_rate: int = Header(...),
):
    session_id = UUID(x_session_id)
    chunk_start = datetime.fromisoformat(x_chunk_start)
    chunk_end = datetime.fromisoformat(x_chunk_end)
    body = await request.body()

    chunk_id = uuid4()
    audio_path = await asyncio.get_event_loop().run_in_executor(
        None, storage.save_chunk, session_id, x_chunk_index, body
    )

    pool: asyncpg.Pool = request.app.state.db
    await db.insert_chunk(
        pool,
        chunk_id=chunk_id,
        session_id=session_id,
        chunk_index=x_chunk_index,
        start_ts=chunk_start,
        end_ts=chunk_end,
        sample_rate=x_sample_rate,
        audio_path=str(audio_path),
    )

    background_tasks.add_task(_process_chunk, pool, chunk_id, session_id, x_chunk_index, chunk_start)
    return ChunkAccepted(chunkId=str(chunk_id))
