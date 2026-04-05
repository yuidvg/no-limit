# Deep Research: Near-Real-Time Transcription Pipeline for BLE Audio Wearables

## Research Question

How do BLE audio wearable products (Limitless Pendant, Omi/Friend, Plaud, Tab, Bee AI) achieve near-real-time transcription (< 5 minute latency) while recording continuously? Specifically:

1. **Chunked upload architecture**: How is audio split into uploadable chunks during an ongoing recording session? Is it time-based (e.g., every 30 seconds), silence-based (VAD boundaries), or size-based?

2. **Limitless Pendant specifics**:
   - The iOS app shows transcriptions "within a few minutes" of speech. How?
   - Is audio uploaded to the cloud in chunks during BLE streaming, or only after a full recording session ends?
   - Does the iOS app do any on-device transcription (e.g., Apple Speech framework), or is everything server-side?
   - What is the observed latency from speech → visible transcription in the app?
   - The API serves audio as Ogg/Opus — are these chunked files or full session recordings?

3. **Server-side pipeline**:
   - What transcription services do these products use? (Deepgram, AssemblyAI, Whisper, custom?)
   - Do they use streaming transcription APIs (WebSocket-based real-time) or batch transcription on chunks?
   - How are partial transcription results merged into a coherent timeline?
   - How is speaker diarization handled for chunked audio?

4. **iOS implementation patterns**:
   - How do apps upload audio chunks in the background without being suspended?
   - Is `URLSession` background upload used? Or does the BLE background mode also keep the upload path alive?
   - How do apps handle the transition: BLE audio arrives → chunk assembled → HTTP upload → transcription result received → UI updated?
   - Any evidence of on-device buffering strategies (ring buffer, sliding window)?

5. **Omi/Friend open-source reference**:
   - Examine `BasedHardware/omi` GitHub repo, specifically:
     - `app/lib/services/` — how audio is chunked and uploaded
     - Server API endpoints for audio ingestion
     - Any WebSocket-based streaming transcription
     - `app/lib/providers/` — how transcription results are received and displayed
   - What is their observed latency?

## Sources to Investigate

- Limitless iOS app behavior reports (Reddit r/limitlessai, Product Hunt reviews, YouTube reviews with screen recordings)
- Limitless Developer API documentation (api.limitless.ai) — audio format, chunk endpoints
- Omi GitHub repo: `BasedHardware/omi` — the only open-source implementation of this pattern
- Plaud AI technical blog posts
- Apple Developer Forums — background upload + BLE patterns
- Deepgram/AssemblyAI documentation on streaming vs batch transcription
- WWDC sessions on `URLSession` background transfers and `BGTaskScheduler`

## Expected Output

A technical architecture document describing:
1. The standard chunked-upload pattern for BLE audio wearables
2. Concrete latency numbers from real products
3. Recommended server-side transcription pipeline (streaming vs batch, service choices)
4. iOS implementation pattern for background chunk upload alongside BLE reception
5. How to merge chunked transcription results into a unified conversation timeline
