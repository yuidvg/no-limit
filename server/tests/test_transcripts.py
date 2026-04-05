import uuid

import pytest
from httpx import AsyncClient


@pytest.mark.asyncio
async def test_transcripts_empty_session(client: AsyncClient):
    session_id = str(uuid.uuid4())
    resp = await client.get(f"/api/transcripts?session_id={session_id}")
    assert resp.status_code == 200
    body = resp.json()
    assert body["segments"] == []
    assert body["hasMore"] is False


@pytest.mark.asyncio
async def test_transcripts_returns_segments(client: AsyncClient, sample_headers):
    # Ingest a chunk first
    resp = await client.post("/api/chunks", content=b"\x00" * 100, headers=sample_headers)
    assert resp.status_code == 202

    # Background task runs in-process for test; give it a beat
    import asyncio
    await asyncio.sleep(0.1)

    session_id = sample_headers["X-Session-ID"]
    resp = await client.get(f"/api/transcripts?session_id={session_id}")
    assert resp.status_code == 200
    body = resp.json()
    assert isinstance(body["segments"], list)
