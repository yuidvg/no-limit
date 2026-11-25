# noli pendant firmware

XIAO nRF54LM20A Sense（V1.0 基板）向けのファームウェア。設計は [docs/architecture/v2.md](../docs/architecture/v2.md)。

本番のファームは **Rust（Embassy）** で `pendant/` に書く。`app/` は nRF Connect SDK（C）の確認用アプリで、Nordic 純正スタックとの比較（消費電流など）の基準として残している。

## Rust（`pendant/`）

| 要素 | 版 | 入れ方 |
|---|---|---|
| Rust | `pendant/rust-toolchain.toml` で固定 | Nix（`rust-overlay` がこのファイルを読む） |
| Embassy（`embassy-nrf` 0.11、feature `nrf54lm20-app-s`） | crates.io | Cargo |
| BLE コントローラ（`nrf-sdc` / `nrf-mpsl` 0.4） | crates.io。Nordic の SoftDevice Controller（バイナリ）を Rust から使う | Cargo |
| probe-rs / flip-link | nixpkgs | Nix |

```bash
cd firmware/pendant
cargo run --release --bin blinky   # 赤 LED 点滅 + RTT ログ
cargo run --release --bin adv      # "noli" として BLE アドバタイズ + 緑 LED 点滅
tools/record.sh mic.wav            # マイクで 8 秒録って WAV に保存（青 LED の間に話す）
cargo run --release --bin pendant  # 本体: マイク → ページリング → GATT（v2.md §7）
```

`tools/ble-client.py` は §7 の受け側のテスト用（bleak）。ページを組み立てて CRC を確かめ、ACK を返し、PCM を WAV に書く。macOS では、ターミナルを起動したアプリに Bluetooth の許可が無いと何も言わずに落ちる。

`tools/record.sh` は `mic` バイナリを書き込み、RAM に残った録音を `probe-rs read` で吸い出して WAV にする（`tools/dump-audio.sh`）。

`cargo run` は probe-rs でオンボードデバッガ経由に書き込み、defmt のログをそのまま表示する。

注意:

- **GRTC の残留設定を起動時に掃除している**（`board::reset_retained_grtc`）。GRTC はシステムリセットでは初期化されず、前に書いた別のファーム（Zephyr 版は比較チャンネル 6 を使う）の割り込みが残る。Embassy は自分のチャンネル 11 しか扱わないので、掃除しないと割り込みが鳴り続けて何も動かない
- critical-section の実装は `nrf-mpsl`（feature `critical-section-impl`）が持つ。BLE を使わないバイナリでも `use nrf_mpsl as _;` でリンクする
- `nrf-sdc` 0.4.0 は `bt-hci` 0.10 に依存している。`bt-hci` を上げるときは `nrf-sdc` 側と揃える
- `embassy-nrf` 0.11 の PDM ドライバは nRF54L 系では無効（未実装）なので、`src/pdm.rs` に自前で書いている
- **PDM は STOP → START のたびにクロック設定を書き直す。** 書き直さないと分周が最小（PCLK32M/4）に戻り、16 kHz のつもりが 100 kHz で録れる。PRESCALER の読み値は変わらないので気付きにくい
- マイクの電源は nPM1300 の LDO1（IMU と共有）。PMIC の I2C（P1.18 SDA / P1.17 SCL）は TWIM のクロックピンでないので、`src/pmic.rs` が GPIO でビットバングしている
- trouble-host は `default-features = false` で使う。既定の central 機能が入ると nrf-sdc（peripheral 版）に無いシンボルでリンクが失敗する
- `probe-rs run` を開いたまま別の `probe-rs` を叩くと接続に失敗する。先に止める

## C / nRF Connect SDK（`app/`）

## 構成

| 要素 | 版 | 入れ方 |
|---|---|---|
| nRF Connect SDK | v3.4.2（Zephyr 4.4.2） | west（`app/west.yml`） |
| ボード定義 `xiao_nrf54lm20a` | Seeed `platform-seeedboards` @ `a6fd41d` | west。`app/zephyr/module.yml` が `modules/seeed-boards/zephyr/nrf` をボードルートとして登録 |
| Zephyr SDK（GNU ARM） | 1.0.1 | Nix（`zephyr-nix`） |
| cmake / ninja / dtc / gperf / OpenOCD / Python 3.12 / uv | nixpkgs | Nix |
| west と Python 依存 | NCS の requirements に従う | `fw-setup` が `.venv` に入れる |

Python 依存だけは Nix の外（`.venv`）に置いている。NCS の requirements には nixpkgs に無いもの（`nrf-regtool` など）が含まれ、NCS の版を上げるたびに追従するのが重いため。版は NCS 側の requirements ファイルで決まる。

west のプロジェクトは `name-allowlist` で絞り、浅いクローン（depth 1）で取る。モジュールが足りないとビルドが言ったら `app/west.yml` の allowlist に足して `fw-setup` を再実行する。

## 初回

```bash
cd firmware
direnv allow      # または nix develop
fw-setup          # NCS を取得し .venv に west と依存を入れる（数 GB、数分）
```

## ビルドと書き込み

```bash
west build -b xiao_nrf54lm20a/nrf54lm20a/cpuapp app
west flash        # オンボード SAMD11（CMSIS-DAP）経由で OpenOCD が書き込む
```

ログはオンボードデバッガの UART ブリッジに出る（115200 bps）。`screen` などで開く。

```bash
screen /dev/cu.usbmodem* 115200
```

## 注意

- **初回の書き込みでチップが全消去される。** 工場出荷時は書き込み保護（AP lock）がかかっていて、OpenOCD が解除のために全消去する。初回の `west flash` はそこで終わることがあるので、もう一度 `west flash` する
- ボード定義はアプリの `CMakeLists.txt` ではなく `app/zephyr/module.yml` で登録している。sysbuild がアプリより先にボードを探すため
- USB-C ケーブルは**データ転送対応**のものを使う。充電専用だと LED は点くが Mac から見えない
- 書き込み先の基板は V1.0（USB-C の先がオンボードデバッガ）。V2.0 ではボード名が `xiao_nrf54lm20a@2.0.0/...` になり、書き込み方法も違う
