import asyncio
import json
import uuid
from datetime import datetime, timezone

import asyncpg
import pytest
import pytest_asyncio
import respx
from httpx import ASGITransport, AsyncClient, Response

from app.db import init_schema

TEST_DB = "noli_test"
PG_DSN = f"postgresql://localhost:5432/{TEST_DB}"

# Deepgram mock response: two words with speaker diarization
DEEPGRAM_RESPONSE = json.dumps({
    "metadata": {"request_id": "fake-request-id"},
    "results": {
        "channels": [{
            "alternatives": [{
                "transcript": "こんにちは 世界",
                "confidence": 0.97,
                "words": [
                    {
                        "word": "こんにちは",
                        "start": 0.5,
                        "end": 1.2,
                        "confidence": 0.98,
                        "speaker": 0,
                        "punctuated_word": "こんにちは",
                    },
                    {
                        "word": "世界",
                        "start": 1.3,
                        "end": 1.8,
                        "confidence": 0.95,
                        "speaker": 0,
                        "punctuated_word": "世界。",
                    },
                ],
            }],
        }],
        "utterances": [],
    },
})


def _pg_available() -> bool:
    """Check if PostgreSQL is reachable via asyncpg."""
    async def _check():
        try:
            conn = await asyncpg.connect("postgresql://localhost:5432/postgres")
            await conn.close()
            return True
        except (OSError, asyncpg.PostgresError):
            return False

    loop = asyncio.new_event_loop()
    try:
        return loop.run_until_complete(_check())
    finally:
        loop.close()


requires_pg = pytest.mark.skipif(
    not _pg_available(),
    reason="PostgreSQL not running (start with: process-compose up)",
)


def _ensure_test_db() -> None:
    """Create test DB synchronously (called once at module import)."""
    async def _create():
        sys_conn = await asyncpg.connect("postgresql://localhost:5432/postgres")
        # Terminate existing connections before dropping
        await sys_conn.execute(f"""
            SELECT pg_terminate_backend(pid) FROM pg_stat_activity
            WHERE datname = '{TEST_DB}' AND pid <> pg_backend_pid()
        """)
        await sys_conn.execute(f"DROP DATABASE IF EXISTS {TEST_DB}")
        await sys_conn.execute(f"CREATE DATABASE {TEST_DB}")
        await sys_conn.close()

    loop = asyncio.new_event_loop()
    try:
        loop.run_until_complete(_create())
    finally:
        loop.close()


if _pg_available():
    _ensure_test_db()


@pytest_asyncio.fixture()
async def db():
    """Per-test: fresh pool + schema + truncate on teardown."""
    pool = await asyncpg.create_pool(dsn=PG_DSN, min_size=2, max_size=5)
    await init_schema(pool)
    yield pool
    async with pool.acquire() as conn:
        await conn.execute("TRUNCATE transcripts, recordings CASCADE")
    await pool.close()


@pytest_asyncio.fixture()
async def client(db: asyncpg.Pool):
    """ASGI test client wired to real DB + mocked Deepgram HTTP."""
    from app.main import app
    app.state.db = db

    transport = ASGITransport(app=app)
    async with AsyncClient(transport=transport, base_url="http://test") as c:
        yield c


@pytest.fixture()
def deepgram_mock():
    """Mock Deepgram HTTP at api.deepgram.com/v1/listen."""
    with respx.mock(assert_all_called=False) as router:
        router.post("https://api.deepgram.com/v1/listen").mock(
            return_value=Response(200, text=DEEPGRAM_RESPONSE)
        )
        yield router


@pytest.fixture()
def sample_session_id() -> str:
    return str(uuid.uuid4())


@pytest.fixture()
def sample_recording_id() -> str:
    return str(uuid.uuid4())


@pytest.fixture()
def recording_headers(sample_session_id: str) -> dict:
    now = datetime.now(timezone.utc)
    return {
        "Content-Type": "audio/ogg",
        "X-Session-ID": sample_session_id,
        "X-Filename": "Recording_20260405_105255.opus",
        "X-Start-Ts": now.isoformat(),
        "X-End-Ts": now.isoformat(),
        "X-Duration": "60.0",
        "X-Sample-Rate": "16000",
    }
