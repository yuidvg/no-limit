import logging
import time
from dataclasses import dataclass
from datetime import datetime, timedelta

from deepgram import DeepgramClient, PrerecordedOptions

from app.config import settings

logger = logging.getLogger(__name__)


@dataclass(frozen=True)
class UtteranceSegment:
    text: str
    start: float
    end: float
    confidence: float
    speaker: int | None


def _make_client() -> DeepgramClient:
    return DeepgramClient(settings.deepgram_api_key)


def _transcribe_sync(audio_bytes: bytes) -> list[UtteranceSegment]:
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
    utterances = (
        response.results.utterances
        if response.results and response.results.utterances
        else []
    )
    return [
        UtteranceSegment(
            text=u.transcript,
            start=u.start,
            end=u.end,
            confidence=u.confidence,
            speaker=getattr(u, "speaker", None),
        )
        for u in utterances
    ]


def transcribe_recording(audio_bytes: bytes) -> list[UtteranceSegment]:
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


def utterances_to_absolute_timestamps(
    utterances: list[UtteranceSegment],
    recording_start: datetime,
) -> list[dict]:
    """Convert relative utterance timestamps to absolute datetimes."""
    return [
        {
            "text": u.text,
            "start_ts": recording_start + timedelta(seconds=u.start),
            "end_ts": recording_start + timedelta(seconds=u.end),
            "confidence": u.confidence,
            "speaker": f"SPEAKER_{u.speaker:02d}" if u.speaker is not None else None,
        }
        for u in utterances
    ]
