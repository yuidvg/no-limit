import logging
import time
from dataclasses import dataclass
from datetime import datetime, timedelta

from deepgram import DeepgramClient, PrerecordedOptions

from app.config import settings

logger = logging.getLogger(__name__)


@dataclass(frozen=True)
class WordSegment:
    word: str
    start: float
    end: float
    confidence: float
    speaker: int | None


def _make_client() -> DeepgramClient:
    return DeepgramClient(settings.deepgram_api_key)


def _transcribe_sync(audio_bytes: bytes) -> list[WordSegment]:
    """Blocking Deepgram pre-recorded transcription. Run via executor."""
    client = _make_client()
    options = PrerecordedOptions(
        model=settings.stt_model,
        smart_format=True,
        punctuate=True,
        diarize=True,
        utterances=True,
        language=settings.stt_language,
    )
    response = client.listen.rest.v("1").transcribe_file(
        {"buffer": audio_bytes, "mimetype": "audio/ogg"},
        options,
    )
    words = (
        response.results.channels[0].alternatives[0].words
        if response.results and response.results.channels
        else []
    )
    return [
        WordSegment(
            word=w.punctuated_word or w.word,
            start=w.start,
            end=w.end,
            confidence=w.confidence,
            speaker=getattr(w, "speaker", None),
        )
        for w in words
    ]


def transcribe_recording(audio_bytes: bytes) -> list[WordSegment]:
    """Transcribe with retry (up to stt_max_retries)."""
    last_err: Exception | None = None
    for attempt in range(1 + settings.stt_max_retries):
        try:
            return _transcribe_sync(audio_bytes)
        except Exception as e:
            last_err = e
            logger.warning("Deepgram attempt %d failed: %s", attempt + 1, e)
            time.sleep(min(2 ** attempt, 8))
    raise RuntimeError(f"Deepgram failed after {1 + settings.stt_max_retries} attempts") from last_err


def words_to_absolute_timestamps(
    words: list[WordSegment],
    recording_start: datetime,
) -> list[dict]:
    """Convert relative word timestamps to absolute datetimes."""
    return [
        {
            "word": w.word,
            "start_ts": recording_start + timedelta(seconds=w.start),
            "end_ts": recording_start + timedelta(seconds=w.end),
            "confidence": w.confidence,
            "speaker": f"SPEAKER_{w.speaker:02d}" if w.speaker is not None else None,
        }
        for w in words
    ]
