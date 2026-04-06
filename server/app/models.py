from datetime import datetime

from pydantic import BaseModel


class RecordingAccepted(BaseModel):
    id: str
    status: str = "pending"


class TranscriptOut(BaseModel):
    id: str
    recording_id: str
    session_id: str
    speaker: str | None
    text: str
    start_ts: datetime
    end_ts: datetime
    confidence: float | None


class TranscriptsResponse(BaseModel):
    transcripts: list[TranscriptOut]
    hasMore: bool
