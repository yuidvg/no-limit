import asyncio
import uuid
from collections.abc import AsyncGenerator
from datetime import datetime, timezone
from unittest.mock import AsyncMock, MagicMock, patch

import pytest
import pytest_asyncio
from httpx import ASGITransport, AsyncClient

from app.stt import WordSegment


@pytest.fixture(scope="session")
def event_loop():
    loop = asyncio.new_event_loop()
    yield loop
    loop.close()


def _mock_pool():
    """In-memory mock of asyncpg.Pool for unit tests."""
    pool = AsyncMock()
    pool._chunks: dict[uuid.UUID, dict] = {}
    pool._segments: list[dict] = []

    conn = AsyncMock()

    async def _execute(sql, *args):
        sql_lower = sql.strip().lower()
        if sql_lower.startswith("insert into chunks"):
            chunk_id = args[0]
            pool._chunks[chunk_id] = {
                "id": args[0],
                "session_id": args[1],
                "chunk_index": args[2],
                "start_ts": args[3],
                "end_ts": args[4],
                "sample_rate": args[5],
                "audio_path": args[6],
                "status": "pending",
            }
        elif sql_lower.startswith("update chunks"):
            status, chunk_id = args[0], args[1]
            if chunk_id in pool._chunks:
                pool._chunks[chunk_id]["status"] = status

    async def _executemany(sql, rows):
        for row in rows:
            pool._segments.append({
                "id": row[0],
                "chunk_id": row[1],
                "session_id": row[2],
                "speaker": row[3],
                "text": row[4],
                "start_ts": row[5],
                "end_ts": row[6],
                "confidence": row[7],
            })

    async def _fetch(sql, *args):
        session_id = args[0]
        after = args[1] if len(args) > 1 else None
        limit = args[2] if len(args) > 2 else 200
        matching = [
            s for s in pool._segments
            if s["session_id"] == session_id
            and (after is None or s["start_ts"] > after)
        ]
        matching.sort(key=lambda s: s["start_ts"])
        return matching[:limit]

    async def _fetchrow(sql, *args):
        chunk_id = args[0]
        return pool._chunks.get(chunk_id)

    conn.execute = _execute
    conn.executemany = _executemany
    conn.fetch = _fetch
    conn.fetchrow = _fetchrow

    class _AcquireCtx:
        async def __aenter__(self):
            return conn
        async def __aexit__(self, *_):
            pass

    pool.acquire = _AcquireCtx
    return pool


MOCK_WORDS = [
    WordSegment(word="Hello", start=0.5, end=0.9, confidence=0.98, speaker=0),
    WordSegment(word="world.", start=1.0, end=1.4, confidence=0.95, speaker=0),
]


@pytest.fixture()
def mock_deepgram():
    with patch("app.stt._transcribe_sync", return_value=MOCK_WORDS) as m:
        yield m


@pytest_asyncio.fixture()
async def client(mock_deepgram) -> AsyncGenerator[AsyncClient, None]:
    pool = _mock_pool()

    with patch("app.main.asyncpg") as mock_apg:
        mock_apg.create_pool = AsyncMock(return_value=pool)

        from app.main import app
        app.state.db = pool

        transport = ASGITransport(app=app)
        async with AsyncClient(transport=transport, base_url="http://test") as c:
            yield c


@pytest.fixture()
def sample_headers():
    return {
        "Content-Type": "audio/ogg",
        "X-Session-ID": str(uuid.uuid4()),
        "X-Chunk-Index": "0",
        "X-Chunk-Start": datetime.now(timezone.utc).isoformat(),
        "X-Chunk-End": datetime.now(timezone.utc).isoformat(),
        "X-Sample-Rate": "16000",
    }
