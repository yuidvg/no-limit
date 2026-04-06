import uuid

import pytest
from httpx import AsyncClient


@pytest.mark.asyncio
async def test_put_recording_returns_200(client: AsyncClient, sample_recording_id, sample_headers):
    resp = await client.put(
        f"/api/recordings/{sample_recording_id}",
        content=b"\x00" * 100,
        headers=sample_headers,
    )
    assert resp.status_code == 200
    body = resp.json()
    assert body["id"] == sample_recording_id
    assert body["status"] == "pending"


@pytest.mark.asyncio
async def test_put_recording_missing_header_returns_422(client: AsyncClient):
    recording_id = str(uuid.uuid4())
    resp = await client.put(
        f"/api/recordings/{recording_id}",
        content=b"\x00" * 100,
        headers={},
    )
    assert resp.status_code == 422


@pytest.mark.asyncio
async def test_duplicate_recording_is_idempotent(client: AsyncClient, sample_recording_id, sample_headers):
    resp1 = await client.put(
        f"/api/recordings/{sample_recording_id}",
        content=b"\x00" * 100,
        headers=sample_headers,
    )
    assert resp1.status_code == 200

    resp2 = await client.put(
        f"/api/recordings/{sample_recording_id}",
        content=b"\x00" * 100,
        headers=sample_headers,
    )
    assert resp2.status_code == 200
    assert resp2.json()["id"] == sample_recording_id
