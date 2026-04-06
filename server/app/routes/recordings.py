import asyncio
import logging
from datetime import datetime
from uuid import UUID, uuid4

import asyncpg
from fastapi import APIRouter, BackgroundTasks, Header, Request

from app import db, storage
from app.models import RecordingAccepted
from app.stt import transcribe_recording, utterances_to_absolute_timestamps

logger = logging.getLogger(__name__)
router = APIRouter()


async def _process_recording(
    pool: asyncpg.Pool,
    recording_id: UUID,
    session_id: UUID,
    recording_start: datetime,
) -> None:
    try:
        audio_bytes = await asyncio.get_event_loop().run_in_executor(
            None, storage.read_recording, session_id, recording_id
        )
        utterances = await asyncio.get_event_loop().run_in_executor(
            None, transcribe_recording, audio_bytes
        )
        abs_utterances = utterances_to_absolute_timestamps(utterances, recording_start)
        rows = [
            (uuid4(), recording_id, session_id, u["speaker"], u["text"], u["start_ts"], u["end_ts"], u["confidence"])
            for u in abs_utterances
        ]
        _ = await db.insert_transcripts(pool, rows) if rows else None
        await db.update_recording_status(pool, recording_id, "transcribed")
        logger.info("Recording %s done: %d transcripts", recording_id, len(rows))
    except Exception:
        logger.exception("Recording %s processing failed", recording_id)
        await db.update_recording_status(pool, recording_id, "error")


@router.put("/recordings/{recording_id}", response_model=RecordingAccepted)
async def put_recording(
    recording_id: UUID,
    request: Request,
    background_tasks: BackgroundTasks,
    x_session_id: str = Header(...),
    x_filename: str = Header(...),
    x_start_ts: str = Header(...),
    x_end_ts: str = Header(...),
    x_duration: float = Header(...),
    x_sample_rate: int = Header(...),
):
    pool: asyncpg.Pool = request.app.state.db
    session_id = UUID(x_session_id)

    # Idempotent: if recording already exists, return its current status
    existing = await db.get_recording(pool, recording_id)
    if existing:
        return RecordingAccepted(id=str(existing["id"]), status=existing["status"])

    start_ts = datetime.fromisoformat(x_start_ts)
    end_ts = datetime.fromisoformat(x_end_ts)
    body = await request.body()

    audio_path = await asyncio.get_event_loop().run_in_executor(
        None, storage.save_recording, session_id, recording_id, body
    )

    await db.upsert_recording(
        pool,
        recording_id=recording_id,
        session_id=session_id,
        filename=x_filename,
        start_ts=start_ts,
        end_ts=end_ts,
        duration=x_duration,
        sample_rate=x_sample_rate,
        audio_path=str(audio_path),
    )

    background_tasks.add_task(_process_recording, pool, recording_id, session_id, start_ts)
    return RecordingAccepted(id=str(recording_id))
