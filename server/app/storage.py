from pathlib import Path
from uuid import UUID

from app.config import settings


def chunk_path(session_id: UUID, chunk_index: int) -> Path:
    return settings.data_dir / "chunks" / str(session_id) / f"{chunk_index}.opus"


def save_chunk(session_id: UUID, chunk_index: int, data: bytes) -> Path:
    path = chunk_path(session_id, chunk_index)
    path.parent.mkdir(parents=True, exist_ok=True)
    path.write_bytes(data)
    return path


def read_chunk(session_id: UUID, chunk_index: int) -> bytes:
    return chunk_path(session_id, chunk_index).read_bytes()
