# Omi ファームウェア VAD 実装状況分析

**調査日**: 2026-03-20
**対象**: `reference/omi/omi/firmware/` および `reference/omi/backend/`
**目的**: Store-and-Forward アーキテクチャに必要な on-device VAD の有無と実装可能性の評価

---

## Q1: VAD は Omi に実装されているか?

### ファームウェア（on-device）: **NO — 実装されていない**

現状のオーディオパイプライン:

```
PDM Mic (16kHz stereo)
  → mic.c: interleaved_stereo_to_mono() → 1600 samples (100ms)
  → main.c: mic_handler() → codec_receive_pcm()     ← ゲートなし。全フレーム無条件
  → codec.c: opus_encode() [CELT-only, DTX=0]
  → main.c: codec_handler() → broadcast_audio_packets()  ← 全フレーム送信
```

**根拠:**

| 設定 | 値 | ファイル | 意味 |
|---|---|---|---|
| `CODEC_OPUS_APPLICATION` | `OPUS_APPLICATION_RESTRICTED_LOWDELAY` | `config.h:27` | CELT-only モード。SILK VAD パスに到達しない |
| `CONFIG_OPUS_MODE` | `CONFIG_OPUS_MODE_CELT` | `config.h:32` | CELT エンコーダのみビルド（7180 bytes） |
| `OPUS_SET_DTX` | `0` | `codec.c:106` | DTX 明示的に無効 |

Opus ライブラリ内に SILK VAD コード (`VAD.c`) は存在するが、CELT-only 構成では**一切呼ばれない**。`mic_handler()` → `codec_receive_pcm()` の間にもいかなるゲートもない。無音フレームも含め全て encode → BLE 送信 or SD 書き込みされる。

### バックエンド（server-side）: **YES — Silero VAD が存在**

- `backend/utils/stt/vad.py` — バッチ処理（speech profile のトリミング）
- `backend/utils/stt/vad_gate.py` — リアルタイムストリーミングゲート（Deepgram 前段）
  - SILENCE / SPEECH / HANGOVER の 3 状態マシン
  - Silero VAD (PyTorch) で 512 サンプル窓ごとに推論
  - threshold: 0.65, hangover: 4000ms, pre-roll: 300ms
- **目的は STT コスト削減であり、on-device ストレージ最適化ではない**
- Developer settings で OFF がデフォルト

---

## Q2: ファームウェア書き込みで VAD を実装できるか?

### **YES — 3 つのアプローチがある**

### Approach A: Opus SILK DTX を有効化（最小工数・効果限定的）

変更箇所:
- `config.h:27`: `OPUS_APPLICATION_RESTRICTED_LOWDELAY` → `OPUS_APPLICATION_VOIP`
- `config.h:32`: `CONFIG_OPUS_MODE_CELT` → `CONFIG_OPUS_MODE_HYBRID`
- `codec.c:106`: `OPUS_SET_DTX(0)` → `OPUS_SET_DTX(1)`

結果: SILK VAD (`VAD.c`) が毎フレーム走り、200ms 連続無音で DTX 発動 → `opus_encode()` が 0 bytes を返す。

**問題点:**
- CELT → SILK/HYBRID でコーデック特性が変わる（レイテンシ、音質）
- エンコーダサイズ 7180 → 10916 bytes（RAM 増加）
- DTX の最大連続無音は 400ms（`MAX_CONSECUTIVE_DTX=20`）で強制復帰 → 長い無音の抑制には不十分
- 既存の iOS/バックエンドのデコーダとの互換性問題

### Approach B: カスタムアプリケーション層 VAD（推奨 — Store-and-Forward 向き）

`mic_handler()` の中、`codec_receive_pcm()` の前にエネルギーベース VAD を挿入:

```c
// main.c の mic_handler() に挿入するイメージ
static void mic_handler(int16_t *buffer) {
    if (!vad_is_speech(buffer, MIC_BUFFER_SAMPLES)) {
        return;  // 無音 → エンコードも SD 書き込みもスキップ
    }
    codec_receive_pcm(buffer, MIC_BUFFER_SAMPLES);
}
```

VAD 実装の候補:
1. **RMS エネルギー + 適応ノイズフロア** — SILK `VAD.c:153-228` と同じアプローチを簡略化。nRF5340 の DSP 命令で 1600 サンプルの二乗和 → ノイズレベルと比較
2. **サブバンドエネルギー** — `VAD.c` そのものを参考に 4 バンド分解 + SNR 推定（完全に CPU で実行可能）

nRF5340 Cortex-M33 は DSP 拡張（SIMD, MAC 命令）を持ち、16kHz 1600 samples のエネルギー計算は数十 us で完了する。

**利点:**
- CELT エンコーダ（低遅延・高品質）をそのまま維持
- SD カード書き込みも完全にスキップ → ストレージ寿命延長
- Limitless と同等の「発話部分のみ保存」が実現可能
- バックエンドとの互換性に影響なし

### Approach C: Opus CELT + DTX（CELT 内蔵 VAD の活用）

`config.h:32` は CELT のまま、`codec.c:106` で `OPUS_SET_DTX(1)` にする。

CELT にも独自の無音検出がある（`opus_encoder.c` の `is_digital_silence()` + `decide_dtx_mode()` の `analysis_info.activity_probability`）。ただし:
- `is_digital_silence()` は全サンプルが 0 の場合のみ → 実質使えない
- `decide_dtx_mode()` の MLP ベース分析は `activity_probability > 0.1` で判定 → 効果はあるが不確実

**結論: Approach B が最適。** CELT 維持 + 外部 VAD で、Limitless 同等の Store-and-Forward が実現可能。

---

## ストレージへの影響試算

| 条件 | 32kbps CELT 連続 | VAD 有効（発話率 50%） |
|---|---|---|
| 1 時間 | 14.4 MB | ~7.2 MB |
| SD カード 8GB | ~4.5 日 | ~9 日 |
| SD カード 32GB | ~18 日 | ~36 日 |
| フラッシュ 256MB (Limitless 相当) | ~18 時間 | ~35 時間 |

---

## 実装する場合の主要ファイル

| ファイル | 変更内容 |
|---|---|
| `firmware/omi/src/main.c:78-89` | `mic_handler()` に VAD ゲート挿入 |
| 新規: `firmware/omi/src/lib/core/vad.c/.h` | VAD ロジック（エネルギー計算 + 適応ノイズフロア + ヒステリシス） |
| `firmware/omi/src/lib/core/config.h` | VAD パラメータ定数（threshold, hangover frames, pre-roll frames） |
| `firmware/omi/Kconfig` | `CONFIG_OMI_ENABLE_VAD` オプション追加 |
| `firmware/omi/CMakeLists.txt` | `vad.c` のビルド追加 |

参考実装: `opus-1.2.1/VAD.c:82-296` の `silk_VAD_GetSA_Q8_c()` がサブバンドエネルギー VAD の完全なリファレンス実装。

---

## バックエンド VAD 詳細（参考）

### Streaming VAD Gate (`vad_gate.py`) の状態遷移

| From | Condition | To | Action |
|---|---|---|---|
| SILENCE | `is_speech=True` | SPEECH | pre-roll バッファ flush + 現チャンク送信 |
| SILENCE | `is_speech=False` | SILENCE | pre-roll にバッファ、送信スキップ |
| SPEECH | `is_speech=False` | HANGOVER | チャンク送信、`hangover_finalized=False` |
| SPEECH | `is_speech=True` | SPEECH | チャンク送信 |
| HANGOVER | `is_speech=True` | SPEECH | チャンク送信 |
| HANGOVER | 無音 > 4000ms | SILENCE | `finalize()` 送信、送信停止 |
| HANGOVER | 無音 >= 300ms, 未 finalize | HANGOVER | `finalize()` 送信、送信継続 |

### Silero VAD 推論パス

1. `_convert_for_vad()`: stereo → mono, resample to 16kHz, int16 → float32
2. `_run_vad()`: 512 サンプル窓ごとに Silero モデル推論
3. 確率 > 0.65 → speech 判定
4. セッション毎に LSTM state を独立管理（モデルプール共有）

### 主要パラメータ

| パラメータ | 値 | 意味 |
|---|---|---|
| `VAD_GATE_SPEECH_THRESHOLD` | 0.65 | Silero 確率閾値 |
| `VAD_GATE_HANGOVER_MS` | 4000 | 発話後の無音猶予 |
| `VAD_GATE_PRE_ROLL_MS` | 300 | 発話開始前のバッファ |
| `VAD_GATE_FINALIZE_SILENCE_MS` | 300 | Deepgram finalize までの無音 |
| `VAD_GATE_KEEPALIVE_SEC` | 5 | 無音時の DG keepalive 間隔 |
| `VAD_GATE_MODEL_POOL_SIZE` | 16 | Silero モデルプールサイズ |
