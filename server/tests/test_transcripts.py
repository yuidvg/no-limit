import asyncio
import uuid

import pytest
from httpx import AsyncClient


@pytest.mark.asyncio
async def test_transcripts_empty_session(client: AsyncClient):
    session_id = str(uuid.uuid4())
    resp = await client.get(f"/api/transcripts?session_id={session_id}")
    assert resp.status_code == 200
    body = resp.json()
    assert body["transcripts"] == []
    assert body["hasMore"] is False


@pytest.mark.asyncio
async def test_transcripts_returns_transcripts(client: AsyncClient, sample_recording_id, sample_headers):
    # Ingest a recording first
    resp = await client.put(
        f"/api/recordings/{sample_recording_id}",
        content=b"\x00" * 100,
        headers=sample_headers,
    )
    assert resp.status_code == 200

    # Background task runs in-process for test; give it a beat
    await asyncio.sleep(0.1)

    session_id = sample_headers["X-Session-ID"]
    resp = await client.get(f"/api/transcripts?session_id={session_id}")
    assert resp.status_code == 200
    body = resp.json()
    assert isinstance(body["transcripts"], list)
