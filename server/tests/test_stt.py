from datetime import datetime, timezone
from unittest.mock import patch

from app.stt import UtteranceSegment, transcribe_recording, utterances_to_absolute_timestamps


MOCK_UTTERANCES = [
    UtteranceSegment(text="Hello world.", start=0.5, end=1.4, confidence=0.97, speaker=0),
    UtteranceSegment(text="How are you?", start=1.5, end=2.3, confidence=0.95, speaker=1),
]


def test_utterances_to_absolute_timestamps():
    base = datetime(2025, 1, 1, 12, 0, 0, tzinfo=timezone.utc)
    result = utterances_to_absolute_timestamps(MOCK_UTTERANCES, base)
    assert len(result) == 2
    assert result[0]["text"] == "Hello world."
    assert result[0]["speaker"] == "SPEAKER_00"
    assert result[1]["speaker"] == "SPEAKER_01"
    # 0.5s offset
    assert result[0]["start_ts"].second == 0
    assert result[0]["start_ts"].microsecond == 500000


def test_utterances_to_absolute_timestamps_no_speaker():
    utterances = [UtteranceSegment(text="test sentence", start=0.0, end=0.5, confidence=0.9, speaker=None)]
    base = datetime(2025, 1, 1, 0, 0, 0, tzinfo=timezone.utc)
    result = utterances_to_absolute_timestamps(utterances, base)
    assert result[0]["speaker"] is None


def test_transcribe_recording_retries():
    call_count = 0

    def _fail_then_succeed(audio_bytes):
        nonlocal call_count
        call_count += 1
        if call_count < 2:
            raise RuntimeError("transient error")
        return MOCK_UTTERANCES

    with patch("app.stt._transcribe_sync", side_effect=_fail_then_succeed):
        result = transcribe_recording(b"\x00")
        assert result == MOCK_UTTERANCES
        assert call_count == 2


def test_transcribe_recording_exhausts_retries():
    with patch("app.stt._transcribe_sync", side_effect=RuntimeError("permanent")):
        try:
            transcribe_recording(b"\x00")
            assert False, "Should have raised"
        except RuntimeError as e:
            assert "failed after" in str(e).lower()
