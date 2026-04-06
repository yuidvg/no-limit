"""
E2E: PUT /api/recordings/{id} -> background STT -> GET /api/transcripts

Requires: real PostgreSQL (process-compose up)
Deepgram: mocked at HTTP level via respx
"""

import asyncio
import uuid
from datetime import datetime, timezone

import pytest
from httpx import AsyncClient

from tests.e2e.conftest import requires_pg


pytestmark = [requires_pg, pytest.mark.asyncio]


async def test_full_ingest_and_retrieve(
    client: AsyncClient,
    deepgram_mock,
    recording_headers: dict,
    sample_session_id: str,
    sample_recording_id: str,
):
    """PUT recording -> background STT processes -> GET transcripts returns transcripts."""
    # 1. Ingest recording
    resp = await client.put(
        f"/api/recordings/{sample_recording_id}",
        content=b"\x00" * 256,
        headers=recording_headers,
    )
    assert resp.status_code == 200
    body = resp.json()
    assert body["id"] == sample_recording_id
    assert body["status"] == "pending"

    # 2. Wait for background task to complete
    await asyncio.sleep(0.5)

    # 3. Retrieve transcripts
    resp = await client.get(f"/api/transcripts?session_id={sample_session_id}")
    assert resp.status_code == 200
    body = resp.json()
    assert body["hasMore"] is False
    transcripts = body["transcripts"]
    assert len(transcripts) == 2

    # 4. Verify transcript content (from Deepgram mock utterances)
    assert transcripts[0]["text"] == "こんにちは世界。"
    assert transcripts[1]["text"] == "お元気ですか？"
    assert transcripts[0]["speaker"] == "SPEAKER_00"

    # 5. Verify absolute timestamps are after recording start
    recording_start = datetime.fromisoformat(recording_headers["X-Start-Ts"])
    transcript_start = datetime.fromisoformat(transcripts[0]["start_ts"])
    assert transcript_start > recording_start

    # 6. Verify recording_id linkage
    assert transcripts[0]["recording_id"] == sample_recording_id


async def test_idempotent_put(
    client: AsyncClient,
    deepgram_mock,
    recording_headers: dict,
    sample_session_id: str,
    sample_recording_id: str,
):
    """Duplicate PUT with same recording_id -> returns existing status, no duplicate transcripts."""
    resp1 = await client.put(
        f"/api/recordings/{sample_recording_id}",
        content=b"\x00" * 256,
        headers=recording_headers,
    )
    assert resp1.status_code == 200
    await asyncio.sleep(0.5)

    # Second PUT: recording already exists, should return current status without re-processing
    resp2 = await client.put(
        f"/api/recordings/{sample_recording_id}",
        content=b"\x00" * 256,
        headers=recording_headers,
    )
    assert resp2.status_code == 200
    assert resp2.json()["id"] == sample_recording_id
    # Status should be transcribed since background task completed
    assert resp2.json()["status"] == "transcribed"

    resp = await client.get(f"/api/transcripts?session_id={sample_session_id}")
    transcripts = resp.json()["transcripts"]
    # Only 2 transcripts from the single processing run
    assert len(transcripts) == 2


async def test_multiple_recordings_ordering(
    client: AsyncClient,
    deepgram_mock,
    sample_session_id: str,
):
    """Multiple recordings -> transcripts ordered by absolute timestamp."""
    t0 = datetime(2025, 6, 1, 12, 0, 0, tzinfo=timezone.utc)
    t1 = datetime(2025, 6, 1, 12, 1, 0, tzinfo=timezone.utc)

    rec_id_0 = str(uuid.uuid4())
    rec_id_1 = str(uuid.uuid4())

    headers_0 = {
        "Content-Type": "audio/ogg",
        "X-Session-ID": sample_session_id,
        "X-Filename": "Recording_0.opus",
        "X-Start-Ts": t0.isoformat(),
        "X-End-Ts": t1.isoformat(),
        "X-Duration": "60.0",
        "X-Sample-Rate": "16000",
    }
    headers_1 = {
        **headers_0,
        "X-Filename": "Recording_1.opus",
        "X-Start-Ts": t1.isoformat(),
        "X-End-Ts": datetime(2025, 6, 1, 12, 2, 0, tzinfo=timezone.utc).isoformat(),
    }

    await client.put(f"/api/recordings/{rec_id_0}", content=b"\x00" * 256, headers=headers_0)
    await client.put(f"/api/recordings/{rec_id_1}", content=b"\x00" * 256, headers=headers_1)
    await asyncio.sleep(0.5)

    resp = await client.get(f"/api/transcripts?session_id={sample_session_id}")
    transcripts = resp.json()["transcripts"]
    assert len(transcripts) == 4  # 2 words per recording x 2 recordings

    # Verify chronological ordering
    timestamps = [datetime.fromisoformat(t["start_ts"]) for t in transcripts]
    assert timestamps == sorted(timestamps)
    # Recording 1 transcripts should be ~60s after recording 0
    assert (timestamps[2] - timestamps[0]).total_seconds() > 50


async def test_after_filter(
    client: AsyncClient,
    deepgram_mock,
    recording_headers: dict,
    sample_session_id: str,
    sample_recording_id: str,
):
    """GET /api/transcripts?after=... filters older transcripts."""
    await client.put(
        f"/api/recordings/{sample_recording_id}",
        content=b"\x00" * 256,
        headers=recording_headers,
    )
    await asyncio.sleep(0.5)

    # Get all transcripts
    resp = await client.get(f"/api/transcripts?session_id={sample_session_id}")
    all_transcripts = resp.json()["transcripts"]
    assert len(all_transcripts) == 2

    # Filter: after first transcript's start_ts -> only second transcript
    after = all_transcripts[0]["start_ts"]
    resp = await client.get(f"/api/transcripts?session_id={sample_session_id}&after={after}")
    filtered = resp.json()["transcripts"]
    assert len(filtered) == 1
    assert filtered[0]["text"] == "お元気ですか？"


async def test_health(client: AsyncClient):
    """Health endpoint works."""
    resp = await client.get("/health")
    assert resp.status_code == 200
    assert resp.json()["status"] == "ok"
