from datetime import datetime
from uuid import UUID

from fastapi import APIRouter, Query, Request

from app import db
from app.models import TranscriptOut, TranscriptsResponse

router = APIRouter()

LIMIT = 200


@router.get("/transcripts", response_model=TranscriptsResponse)
async def get_transcripts(
    request: Request,
    session_id: UUID = Query(...),
    after: datetime | None = Query(None),
):
    pool = request.app.state.db
    rows = await db.fetch_transcripts(pool, session_id, after, limit=LIMIT)
    has_more = len(rows) > LIMIT
    transcripts = [
        TranscriptOut(
            id=str(r["id"]),
            recording_id=str(r["recording_id"]),
            session_id=str(r["session_id"]),
            speaker=r["speaker"],
            text=r["text"],
            start_ts=r["start_ts"],
            end_ts=r["end_ts"],
            confidence=r["confidence"],
        )
        for r in rows[:LIMIT]
    ]
    return TranscriptsResponse(transcripts=transcripts, hasMore=has_more)
