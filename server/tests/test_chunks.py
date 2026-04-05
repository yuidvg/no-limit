import uuid
from datetime import datetime, timezone

import pytest
from httpx import AsyncClient


@pytest.mark.asyncio
async def test_ingest_chunk_returns_202(client: AsyncClient, sample_headers):
    resp = await client.post("/api/chunks", content=b"\x00" * 100, headers=sample_headers)
    assert resp.status_code == 202
    body = resp.json()
    assert "chunkId" in body
    assert body["status"] == "processing"
    # Validate chunkId is a valid UUID
    uuid.UUID(body["chunkId"])


@pytest.mark.asyncio
async def test_ingest_chunk_missing_header_returns_422(client: AsyncClient):
    resp = await client.post("/api/chunks", content=b"\x00" * 100, headers={})
    assert resp.status_code == 422


@pytest.mark.asyncio
async def test_duplicate_chunk_is_idempotent(client: AsyncClient, sample_headers):
    resp1 = await client.post("/api/chunks", content=b"\x00" * 100, headers=sample_headers)
    assert resp1.status_code == 202

    resp2 = await client.post("/api/chunks", content=b"\x00" * 100, headers=sample_headers)
    assert resp2.status_code == 202
