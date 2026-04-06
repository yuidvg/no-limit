from pathlib import Path
from uuid import UUID

from app.config import settings


def recording_path(session_id: UUID, recording_id: UUID) -> Path:
    return settings.data_dir / "recordings" / str(session_id) / f"{recording_id}.opus"


def save_recording(session_id: UUID, recording_id: UUID, data: bytes) -> Path:
    path = recording_path(session_id, recording_id)
    path.parent.mkdir(parents=True, exist_ok=True)
    path.write_bytes(data)
    return path


def read_recording(session_id: UUID, recording_id: UUID) -> bytes:
    return recording_path(session_id, recording_id).read_bytes()
