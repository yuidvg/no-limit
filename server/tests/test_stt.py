from datetime import datetime, timezone
from unittest.mock import patch

from app.stt import WordSegment, transcribe_recording, words_to_absolute_timestamps


MOCK_WORDS = [
    WordSegment(word="Hello", start=0.5, end=0.9, confidence=0.98, speaker=0),
    WordSegment(word="world.", start=1.0, end=1.4, confidence=0.95, speaker=1),
]


def test_words_to_absolute_timestamps():
    base = datetime(2025, 1, 1, 12, 0, 0, tzinfo=timezone.utc)
    result = words_to_absolute_timestamps(MOCK_WORDS, base)
    assert len(result) == 2
    assert result[0]["word"] == "Hello"
    assert result[0]["speaker"] == "SPEAKER_00"
    assert result[1]["speaker"] == "SPEAKER_01"
    # 0.5s offset
    assert result[0]["start_ts"].second == 0
    assert result[0]["start_ts"].microsecond == 500000


def test_words_to_absolute_timestamps_no_speaker():
    words = [WordSegment(word="test", start=0.0, end=0.5, confidence=0.9, speaker=None)]
    base = datetime(2025, 1, 1, 0, 0, 0, tzinfo=timezone.utc)
    result = words_to_absolute_timestamps(words, base)
    assert result[0]["speaker"] is None


def test_transcribe_recording_retries():
    call_count = 0

    def _fail_then_succeed(audio_bytes):
        nonlocal call_count
        call_count += 1
        if call_count < 2:
            raise RuntimeError("transient error")
        return MOCK_WORDS

    with patch("app.stt._transcribe_sync", side_effect=_fail_then_succeed):
        result = transcribe_recording(b"\x00")
        assert result == MOCK_WORDS
        assert call_count == 2


def test_transcribe_recording_exhausts_retries():
    with patch("app.stt._transcribe_sync", side_effect=RuntimeError("permanent")):
        try:
            transcribe_recording(b"\x00")
            assert False, "Should have raised"
        except RuntimeError as e:
            assert "failed after" in str(e).lower()
