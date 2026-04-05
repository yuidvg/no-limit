from pydantic_settings import BaseSettings
from pathlib import Path


class Settings(BaseSettings):
    database_url: str = "postgresql://localhost:5432/noli"
    deepgram_api_key: str = ""
    data_dir: Path = Path("./data")
    stt_max_retries: int = 2
    stt_model: str = "nova-3"
    stt_language: str = "ja"

    model_config = {"env_file": ".env", "env_file_encoding": "utf-8"}


settings = Settings()
