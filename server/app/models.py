from datetime import datetime
from uuid import UUID

from pydantic import BaseModel


class ChunkAccepted(BaseModel):
    chunkId: str
    status: str = "processing"


class SegmentOut(BaseModel):
    id: str
    chunk_id: str
    session_id: str
    speaker: str | None
    text: str
    start_ts: datetime
    end_ts: datetime
    confidence: float | None


class TranscriptsResponse(BaseModel):
    segments: list[SegmentOut]
    hasMore: bool
