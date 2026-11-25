# noli pendant firmware

XIAO nRF54LM20A Sense（V1.0 基板）向けのファームウェア。設計は [docs/architecture/v2.md](../docs/architecture/v2.md)。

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
