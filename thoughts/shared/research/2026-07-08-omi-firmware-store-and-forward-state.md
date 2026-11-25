---
date: 2026-07-08T05:40:42+0900
researcher: claude
git_commit: fb123e4
branch: main
repository: plural-reality/no-limit
topic: "Omi 公式ファームウェアは store-and-forward になったか？なる兆候はあるか？（カスタムファーム要否の判断材料）"
tags: [research, firmware, ble, store-and-forward, sd-card, sync, omi, limitless, ring-buffer]
status: complete
last_updated: 2026-07-08
last_updated_by: claude
---

# Research: Omi 公式ファームウェアの store-and-forward 化の現状

## Research Question

Omi の最新公式ファームウェアは store-and-forward（Limitless 型: ローカル録音がプライマリ、opportunistic なバッチ同期）になったか？なる兆候はあるか？
→ ファームウェアを自前で書き換えて Limitless 型にする必要があるかの判断材料。

## 調査方法

2026-07-07 に multi-agent workflow で実施。4 方向の並行調査（firmware repo / app 側 sync / roadmap シグナル / Limitless ベースライン）→ 主要クレームを独立エージェントが一次ソースで敵対的検証。コード引用はすべて main HEAD `51db883338fb618a05c3025404bd611984917a64`（2026-07-07 commit）に固定。

検証ステータスの読み方:
- **confirmed** = 敵対的検証エージェントが一次ソースを再取得して確認済み
- **unverified** = 検証エージェントがセッション上限で落ちたため単独調査のまま。ただし pusher() の分岐など中核クレームは 3 エージェントが独立に同一 HEAD を読んで一致

## Summary（結論）

**公式ファームは store-and-forward に「なっていない」— ただし実質 8 割まで来ており、フルのカスタムファーム自作の必要性は低い。**

1. **デフォルトは今もデュアルモード**: BLE 接続+subscribed → ライブストリーム / 未接続 → フラッシュ書き込み / 接続済みだが未 subscribe → **パケット破棄**。「接続中もローカル常時録音」するモード・Kconfig は存在しない。
2. **オフライン経路は 2025-10 以降、公式の投資先**: v3.0.12 でオンデバイスストレージ有効化 → v3.0.17 でバックグラウンド自動同期（手動操作不要、デフォルト ON）→ v3.0.18 で VAD/DCDC「3 日バッテリー」。
3. **未リリース firmware 3.0.20**（PR #7216, 2026-06-28 merge）で **raw NAND リングバッファ + durable consumer offset** という Limitless 型の転送層が main に入った。アプリ側クライアント・リリース CI も整備済み。ただし**書き込みの供給元は依然「切断時のみ」**。
4. 「ローカル録音をデフォルト化する」という公式宣言は**存在しない**（明示的に探して不在確認）。公式 FAQ は 2026-01 時点で「streaming audio live, not syncing offline (yet)」。
5. **落とし穴 2 つ**: RTC 未同期だとオフライン録音は **silent drop**（`rtc_is_valid()` ゲート）。VAD ゲートが shipped config で有効（無音時にマイクスリープ）。
6. 真の Limitless 型（接続中も常時フラッシュ録音）が要件なら改造は依然必要だが、3.0.20 ベースなら **`pusher()` の 1 分岐を変える程度**。ゼロから書く必要はない。offline-first フォーク（john-gitdev/omi-offline）も存在する。

## Detailed Findings

### 1. ファームウェア現状（main HEAD `51db883`, 2026-07-07）

**デュアルモードのまま** [high / core / unverified — ただし 3 エージェント独立一致]

`omi/firmware/omi/src/lib/core/transport.c` の `pusher()`（~L1188-1228）:

```c
if (conn && is_subscribed) { push_to_gatt(conn); }
else if (!conn)            { ... write_to_storage(); }
else                       { bt_conn_unref(conn); k_sleep(K_MSEC(10)); }  // 破棄
```

- ローカル録音は fallback であり primary ではない。接続済み+未 subscribe は音声が**捨てられる**。
- 旧 `use_storage` フラグは vestigial（L1150 に未使用の `static bool use_storage = true;` が残るのみ）。omi-protocol スキルの記述はこの点で古い。
- Source: <https://raw.githubusercontent.com/BasedHardware/omi/51db883338fb618a05c3025404bd611984917a64/omi/firmware/omi/src/lib/core/transport.c>

**offline-first の Kconfig / コードパスは存在しない** [high / core / unverified]

- `omi/firmware/omi/Kconfig` L11-15: `OMI_ENABLE_OFFLINE_STORAGE`（default n、CV1 ビルドの omi.conf L322 で =y）は「切断時 fallback ストレージ」をコンパイルインするだけ。
- ファームウェア起点の opportunistic upload は無い — ドレインはすべてアプリ起点（`CMD_RING_READ`）。
- offline-first / always-record / record-while-connected 系のオプションを Kconfig と transport.c で grep して**ゼロ件**。

**オフライン録音の silent-loss ゲート 2 つ** [high / core / unverified] — **noli に直結**

1. **RTC ゲート**: `sd_card.c process_write_data_req()` — `if (!rtc_is_valid()) { return; }` + `timestamp < 1700000000U` チェックで**書き込みを黙って破棄**。電話から一度も時刻同期していないデバイスはオフライン録音が全損する。LED 赤点滅が唯一のシグナル（`main.c set_led_state()`）。
2. **VAD ゲート**: `CONFIG_OMI_ENABLE_VAD_GATE=y`（omi.conf L331-335）、10s hold、T5838 AAD、1.2s preroll バッファ（commit 6fb68253, 2026-04-19）。無音時はマイクがスリープする。

### 2. リリース履歴タイムライン（CV1）

[high / core / release 履歴部分は roadmap 側で confirmed]

| リリース | 日付 | 内容 |
|---|---|---|
| v3.0.12 | 2025-10-08 | **CV1 オンデバイスストレージ有効化**（PR [#3113](https://github.com/BasedHardware/omi/pull/3113), merge 2025-10-06）。「482 MB - 24h audio storage」。PR 注記: バッテリー +50% 消費（BLE 接続・live transcribing 中でも）、スタンドアロン録音 ~8h、SD 同期は低速。app 1.0.74+ 必須 |
| v3.0.14 | 2026-01-12 | BLE 同期高速化 |
| v3.0.15 | 2026-01-30 | **Audio Wi-Fi sync 実験**（CV1 は nRF7002 Wi-Fi 6 搭載） |
| v3.0.17 | 2026-04-10 | **同期高速化・オフライン録音の near-accurate timestamps・録音と同期の同時実行・バックグラウンド自動同期**（app 1.0.528+）。**Wi-Fi は auto-sync と BLE 同期速度のため無効化**。⚠️ この OTA は SD をフォーマット、3.0.17 からのダウングレード禁止。基盤 PR: [#5897](https://github.com/BasedHardware/omi/pull/5897)（SD リファクタ+Wi-Fi 削除, 2026-04-03） |
| v3.0.18 | 2026-04-26 | **DCDC（LDO→DCDC）+ VAD スリープ**。公式クレーム「up to 3 days on a single charge」（PR #6950, 2026-04-23） |
| v3.0.19 | 2026-05-09 | **現行最新リリース** [confirmed]。BLE bond-key persistence 削除 + MTU overflow hotfix（SD-sync file-list の MTU クランプ、50 ファイル cap、STORAGE_NOT_READY ステータス追加）。アーキテクチャ変更なし |

公式 changelog（feedback.omi.me）:
- 2025-10-11「Offline Storage & Sync」: "You can now record conversations directly on your Omi device — even without your phone nearby." [confirmed] — ただし framing は「追加機能」であってデフォルト転換ではない
- 2026-04-09: "Omi automatically syncs offline recordings in the background while you use your device normally. No manual steps needed."（beta 表記）[confirmed]
- 2026-07-07 時点で 2026-04-26 より新しい changelog エントリなし [confirmed]

### 3. 未リリース firmware 3.0.20: NAND リングバッファ（PR #7216）

[high / core / 周辺事実（リリース状況・CI・アプリクライアント）は confirmed、プロトコル詳細は unverified]

PR [#7216](https://github.com/BasedHardware/omi/pull/7216) 'feat - refactor nand flash as ring buffer'（merged 2026-06-28T10:07:35Z, +1454/-2580）が FatFS/LittleFS ファイルモデルを **raw-sector NAND リングバッファ**に全面置換:

- **レコード形式**: 444 bytes = `[UTC u32 BE][440B packed Opus]`
- **GATT service**: `30295780-4301-EABD-2904-2849ADFEAE43`（新規）
- **コマンド**: `CMD_RING_INFO`/`READ`/`ADVANCE`/`CLEAR`（0x10-0x13）
- **Durable consumer offset**: read は ack しない — `CMD_RING_ADVANCE` のみが読み位置を永続化（アップロード確認後に advance する設計）。ring 上書き時は read_seq 自動 advance + dropped_packets カウント
- **実装**: `omi/firmware/omi/src/lib/core/storage.c` + `omi/firmware/omi/src/sd_card.c`（raw disk_access sectors, `RAW_META_MAGIC 0x4F4D4952`, 32-sector batches, `MAX_STORAGE_BYTES 0x1E000000` ≈ 480MB）
- **同期速度**: ~100 KB/s（commit fc647e09, 2026-05-10）
- **リリース状況** [confirmed]: main の omi.conf は依然 `CONFIG_BT_DIS_FW_REV_STR="3.0.19"`。手動 CI build/release workflow が 2026-07-01 に追加（#8502、2026-07-04 に build-only の QA 実行実績あり・リリース未発行）。CI docs の例示アセット名は `Omi_CV1_OTA_v3.0.20.zip`
- **アプリ側クライアント merge 済み** [confirmed]: `app/lib/services/wals/ring_storage_sync.dart` — ヘッダに "Ring-buffer storage sync for firmware 3.0.20+ (omi PR #7216)"

### 4. アプリ側: WAL 同期アーキテクチャ（デフォルトの向き）

**5 バックエンドの WAL 構成** [confirmed]: `app/lib/services/wals/wal_syncs.dart` — phone（LocalWalSyncImpl）/ legacy SD（fw <3.0.17）/ multi-file LittleFS（fw 3.0.17-3.0.19）/ **ring-buffer NAND（fw ≥3.0.20）** / Limitless-pendant flash pages。Phase 0（デバイスストレージ）→ Phase 1a/1b（legacy SD / flash-page）→ Phase 2（phone→cloud upload）の段階同期。

**オフライン録音の自動同期はデフォルト ON** [confirmed]: `DeviceProvider._onDeviceConnected` → `_checkAndStartAutoSync` が ring status（≥3.0.20）または file stats（≥3.0.17）を読み、オフラインデータがあればユーザー操作なしに `syncProvider.syncWals()`。`autoSyncOfflineRecordings` は defaultValue: true（opt-out、PR #5916 で 2026-03-26 導入、トグルは #7707 で 2026-06-09 追加）。

**ライブストリーミングが依然 primary** [unverified — コード引用あり]: 接続時に `captureProvider.streamDeviceRecording` が無条件実行、realtime transcription websocket が開く。`batchModeEnabled` は default false。

**同期パイプラインは production 品質** [partially-correct → 修正版]: WAL ステートマシン（inProgress→miss→uploaded(202+jobId)→synced、+corrupted）、SyncReconciler（[20,20,30,45,60,120]s の backed-off poll、失敗 job を miss に戻す）、429 fair-use SyncRateLimiter（Retry-After 尊重、account-global 永続化）、リトライ 3 回 budget（ネットワークエラー・429・backend-busy は budget を消費しない）、起動時 orphan-WAL 回復、server 確認まで local file 保持。**修正点**: アップロードのリトライはイベント駆動（起動・接続変化・次セッション）で、時間ベースの exponential backoff は実装されていない（docstring の「5s/10s/20s」は stale、`lastRetryAt` は書くだけで読まれない）。カスタム STT 利用時と opt-out 時は auto-sync 全体が無効。

**"Transcribe Later"（電話側 store-and-forward、opt-in）** [confirmed]: PR [#7981](https://github.com/BasedHardware/omi/pull/7981)（merged 2026-06-21）。ネイティブライター（Android `OmiBatchAudioWriter.kt` / iOS `BatchAudioWriter.swift`）が BLE 音声を local .bin に保存（atomic rename/fsync/crash-recovery）、transcription socket は開かず、`/v2/sync-local-files` でオンデマンド文字起こし。**ただし Omi ハードではデバイスは依然 BLE ストリーム — 電話側バッチであり、デバイス単体の store-and-forward ではない**。ホーム画面の第一級 capture-mode chip（'Live' vs 'Later'）として露出 [confirmed]、対応: omi/openglass/friendPendant/limitless。WAL スタックとは意図的に分離（"recordings are their own subsystem (not WALs)"）。

**オフライン処理はまだ live と非対等**: open bugs #7373, #7240, #7194、second-class 処理 #8006, #5906, #5747。

### 5. ロードマップ・戦略シグナル

- **「ローカル録音をデフォルト化する」公式声明・ロードマップ・founder 発言は不在** [unverified — 明示的探索の上での不在確認]: docs.omi.me llms.txt に offline/store-and-forward アーキテクチャページなし、feedback.omi.me/roadmap に該当なし、kodjima33 の X で該当ステートメント未発見。
- **公式 FAQ（Limitless Pendant 連携, 2026-01-19）** [confirmed]: "it's streaming audio live, not syncing offline (yet)" — live streaming が primary であることの公式確認。"(yet)" 自体がロードマップシグナル。
- **バッテリー戦略は Limitless 型持久力に収束中** [confirmed]: ~24h（2025-11 third-party）→ 15+ hours（2026-01 changelog）→ up to 3 days（fw 3.0.18, 2026-04-26）。
- **OmiGPT 発表（2025-03-31）**: 64GB ストレージを謳い、Nik Shevchenko が store-and-forward そのものの動作を説明（"save it on the device... once it's back online, it'll process everything"）。ただし OmiGPT はその形では未出荷。[roadmap 調査 run 1、未検証]
- **founder manifesto**: necklace フェーズを「Offline」と位置づけ（glasses が「Real-time」）、glasses ローンチ後に necklace を kill すると明言 — necklace のストリーミングアーキテクチャへの長期投資は期待しにくい。[roadmap 調査 run 1、未検証]
- **Meta による Limitless 買収（2025-12-05）後**、Omi は local-storage / open-source の受け皿としてポジショニング。アプリに Limitless pendant のサポート（flash-page drain, PR #8989, merged 2026-07-05）まで入った。
- 用語注意 [background]: 「Local Sync」（2024-10 導入の help 記事、2025-12 更新）はデバイス側 SD とは別物 — **電話側**にスニペットを保存しネット復帰時にアップロードする Developer Mode 実験機能。混同しないこと。

### 6. Limitless Pendant ベースライン（比較対象）

- **アーキテクチャ** [confirmed]: デフォルトが record-to-flash。オンデバイス 35h（voice-activity-gated なので実効はそれ以上）、電話が近くにあれば BLE でバックグラウンド自動オフロード、電話がネット無しなら電話側でバッファ。満杯時は録音停止+赤点滅。dock/Wi-Fi 同期経路なし。
- **BLE プロトコルはライブストリームも持つ** [confirmed]: store-and-forward がデフォルト姿勢だが realtime streaming が並走可能（Omi アプリの Limitless 統合 issue #5734 で「両方が同じ音声を独立処理して会話が重複」する問題が確認されている）。
- **製品としては終了** [confirmed]: Meta が 2025-12-05 に買収、新規販売終了、EU/UK 等からサービス撤退、既存顧客サポートは 2026 年内のみ。
- **バッテリー** [confirmed]: マーケティング ~100h、公式 help は「a full day of continuous recording」。いずれにせよ Omi の 10-14h を大きく上回る。

### 7. Omi ハードウェア制約

[high / core / unverified — BOM・devicetree 直読]

| | 消費者版 CV1 | DevKit2 |
|---|---|---|
| SoC | nRF5340 dual-core + nRF7002 Wi-Fi 6 | XIAO nRF52840 Sense |
| マイク | dual T5838 PDM | 1x PDM |
| ストレージ | CSNP4GCR01-DPW 4Gbit (**512MB**) SD-NAND（SPI 接続、非リムーバブル）+ 2MB P25Q16SH SPI-NOR | **8GB**（"for standalone recording"） |
| 録音時間（32kbps Opus VBR ≈ 14.4MB/h） | **~35h**（奇しくも Limitless と同値） | **~550h** |
| バッテリー | 10-14h（公称）、VAD で最大 3 日 | — |

- コーデックは **32 kbps** Opus VBR（`config.h` L28 `CODEC_OPUS_BITRATE 32000`）— 16kbps ではない。PR #3113 の「482MB ≈ 24h」とこの計算（~35h）は不一致だが、いずれにせよ**制約はストレージではなくバッテリー**。

### 8. 既存フォーク（adopt-instead-of-build 候補）

- **[john-gitdev/omi-offline](https://github.com/john-gitdev/omi-offline)** [存在・活動は gh api で直接確認済み]: "Omi Wearable Designed to be Offline First"。MIT、created 2026-03-13、**last push 2026-07-04**、star 3。調査エージェント報告では: CV1 向け offline-first rewrite、電話接続に関係なく常時 Opus を SD（LittleFS）録音、resumable ACK-gated WAL protocol over BLE で同期（"firmware oo-2.5.0 + Flutter app 0.27" という版数はタグから確認できず未検証）。
- **AaronPutting/omi** [存在確認済み]: "Press-to-listen firmware for the Omi DevKit: records only after a button press, SD-first local capture"。last push 2026-06-16。
- nelcea/PAL は 2024 年で停止した iOS クライアントであり、ファームウェアではない。

## noli への含意

1. **StorageSyncCore は 3.0.20 で壊れる**: [2026-04-08 の SD sync chunking 調査](2026-04-08-sd-sync-chunking-architecture.md) で実装した iOS 側 sync は multi-file/`a01.txt` 時代のプロトコル前提。3.0.20 は GATT service ごと新規（`30295780-...`）でコマンド体系も別（0x10-0x13）。公式 OTA を追うなら ring クライアントの実装が必要。逆に ring プロトコルは 444B 固定レコード + UTC タイムスタンプ内蔵 + durable ADVANCE で、旧方式の「タイムスタンプなし・1 ファイル追記」問題（前回調査の主要痛点）を**公式が解決済み**。
2. **RTC 時刻同期を noli 側で送らないとオフライン録音が全損する**（silent drop、LED 赤点滅のみ）。公式アプリは接続時に時刻同期するが、noli は自前実装が必要。
3. **VAD ゲート**（10s hold, 1.2s preroll）が shipped config で有効 — 「無音も含め全部録る」要件なら config 変更（=カスタムビルド）が要る。
4. **バッテリー**: ストレージ書き込みは +50% 消費（2025-10 時点の公式注記、3.0.18 の DCDC/VAD で改善）。常時フラッシュ録音化はこのコストを常時払う。

### 判断: 3 つの選択肢

| 選択肢 | 内容 | 向いているケース |
|---|---|---|
| (a) 公式のまま | 切断時録音→再接続時自動同期は出荷済み。noli には ring/storage sync クライアント + RTC 同期の実装が必要 | 「電話が近くにない間も録れていればいい」 |
| (b) 公式 3.0.20 ベースの最小パッチ | `pusher()` の分岐を「常に `write_to_storage()`」に変えるだけで真の store-and-forward。転送層・consumer offset・アプリ互換は公式のものをそのまま使う | 「接続中の BLE ドロップでも落としたくない」（推奨） |
| (c) フォーク採用 | john-gitdev/omi-offline が offline-first を実装済み | 公式追従を捨てられる場合。ただし star 3 の個人プロジェクトで、公式 3.0.20 の方向性と重複しつつある |

**フル自作（Limitless 型ファームをゼロから書く）を選ぶ理由はもう無い** — 3.0.20 の merge でその大半が公式に存在する。

## 検証ステータス一覧

| 領域 | confirmed | partially-correct | unverified |
|---|---|---|---|
| firmware-repo | 1（3.0.19 最新リリース + 3.0.20 未リリース + CI） | 0 | 5（pusher デュアルモード、ring buffer 詳細、リリース履歴、Kconfig 不在、RTC/VAD ゲート） |
| app-sync | 5（WAL 5 バックエンド、auto-sync default ON、Transcribe Later、capture chip） | 1（pipeline 成熟度 — backoff の docstring が stale） | 1（live streaming primary） |
| roadmap-signals | 4（2025-10-11 changelog、3.0.17、FAQ streaming-live、バッテリー） | 1（3.0.19 最新 — 3.0.20 merge 済みの補足付き） | 1（デフォルト化宣言の不在） |
| limitless-baseline | 5（Limitless アーキテクチャ、ライブ併存、買収、バッテリー） | 0 | 2（CV1 ハード詳細、ストレージ計算） |

unverified はセッション上限による検証エージェント失敗が原因（クレーム自体は一次ソース引用付き）。pusher() のデュアルモードは firmware-repo / app-sync / limitless-baseline の 3 エージェントが独立に同一 HEAD で確認して一致。

## 主要ソース

- Firmware HEAD: <https://github.com/BasedHardware/omi/tree/51db883338fb618a05c3025404bd611984917a64>
- PR #7216 ring buffer: <https://github.com/BasedHardware/omi/pull/7216>
- PR #3113 storage enable: <https://github.com/BasedHardware/omi/pull/3113>
- PR #7981 Transcribe Later: <https://github.com/BasedHardware/omi/pull/7981>
- PR #5916 auto offline sync: <https://github.com/BasedHardware/omi/pull/5916>
- Releases: [v3.0.12](https://github.com/BasedHardware/omi/releases/tag/Omi_CV1_v3.0.12) / [v3.0.17](https://github.com/BasedHardware/omi/releases/tag/Omi_CV1_v3.0.17) / [v3.0.18](https://github.com/BasedHardware/omi/releases/tag/Omi_CV1_v3.0.18) / [v3.0.19](https://github.com/BasedHardware/omi/releases/tag/Omi_CV1_v3.0.19)
- 公式 changelog: <https://feedback.omi.me/changelog>
- Limitless FAQ (Omi 連携): <https://help.omi.me/en/articles/13068083-faq-using-your-limitless-pendant-with-omi>
- Limitless Pendant Storage: <https://help.limitless.ai/en/articles/10761340-pendant-storage>
- offline-first fork: <https://github.com/john-gitdev/omi-offline>

## Related Research

- [2026-04-08: SD sync chunking architecture](2026-04-08-sd-sync-chunking-architecture.md) — 旧（〜3.0.19）プロトコルの詳細。本調査の PR #7216 がこの前提を置き換える。
