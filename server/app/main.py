import logging
from contextlib import asynccontextmanager

import asyncpg
from fastapi import FastAPI

from app.config import settings
from app.db import init_schema
from app.routes import health, recordings, transcripts

logging.basicConfig(
    level=logging.INFO,
    format="%(asctime)s %(levelname)s %(name)s: %(message)s",
)


@asynccontextmanager
async def lifespan(app: FastAPI):
    dsn = settings.database_url
    pool = await asyncpg.create_pool(dsn=dsn, min_size=2, max_size=10)
    await init_schema(pool)
    app.state.db = pool
    logging.getLogger(__name__).info("DB pool ready, schema applied")
    yield
    await pool.close()


app = FastAPI(title="noli", lifespan=lifespan)
app.include_router(health.router)
app.include_router(recordings.router, prefix="/api")
app.include_router(transcripts.router, prefix="/api")
