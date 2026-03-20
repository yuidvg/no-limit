# 実験1: BLE バックグラウンド受信の持続時間計測

## 目的

iOS バックグラウンドで Omi デバイスからの BLE Notification を **何時間継続受信できるか** を実測する。この数値がプロジェクト全体の設計を決定する。

## 前提

- PAL (github.com/nelcea/PAL) をフォーク済み
- Omi デバイス（DevKit or CV1）が手元にある
- iPhone が手元にある
- Xcode 26+ がインストール済み
- Claude Code CLI が使える

## やらないこと（スコープ外）

- Opus デコード
- サーバー送信
- SD カード同期
- UI のデザイン
- レイヤード・アーキテクチャの全体実装

**最小限の計測コードだけを書く。**

---

## Step 1: PAL をフォーク＆クローン

```bash
# GitHub で nelcea/PAL をフォーク後
git clone git@github.com:<your-username>/PAL.git reliable-omi
cd reliable-omi
```

## Step 2: プロジェクト構造の確認

PAL のコードベースを読んで、以下を把握する:

1. Xcode プロジェクトファイルの場所（.xcodeproj or .xcworkspace）
2. BLE 接続を行っているファイル（CoreBluetooth の CBCentralManager がどこにあるか）
3. Omi の Audio Service UUID `19B10000-E8F2-537E-4F6C-D104768A1214` への接続コード
4. Audio Data Characteristic `19B10001-E8F2-537E-4F6C-D104768A1214` の Notification 購読コード
5. swift-opus パッケージの依存関係（SPM）
6. Info.plist の場所

まず `find . -name "*.swift" | head -20` と `cat` でコードを読むこと。

## Step 3: Info.plist にバックグラウンドモードを追加

既存の Info.plist に以下を追加（既に存在しない場合）:

```xml
<key>UIBackgroundModes</key>
<array>
    <string>bluetooth-central</string>
    <string>audio</string>
</array>

<key>NSBluetoothAlwaysUsageDescription</key>
<string>Omi デバイスから音声を受信するために Bluetooth を使用します</string>
```

**注意:** Xcode でプロジェクトを開いて Signing & Capabilities から追加する方法もあるが、Info.plist を直接編集する方が Claude Code で完結する。ただし Xcode がこの変更を正しく認識するか確認が必要。うまくいかなければ、ここだけ Xcode GUI で設定する。

## Step 4: 計測用の BLEExperiment クラスを新規作成

既存の PAL のコードは**なるべく触らない**。新しいファイルを追加する形で実験コードを書く。

### `BLEExperiment.swift` を作成

以下の機能を持つクラスを1ファイルで実装する:

```
BLEExperiment
├── CBCentralManager の初期化
│   ├── bluetooth-central バックグラウンドモード
│   ├── CBCentralManagerOptionRestoreIdentifierKey: "com.reliableomi.experiment"
│   └── 専用の serial DispatchQueue
│
├── Omi デバイスのスキャン
│   └── serviceUUIDs: [19B10000-E8F2-537E-4F6C-D104768A1214]
│
├── 接続＋サービス探索＋Characteristic 購読
│   └── Audio Data (19B10001-...) の Notification を有効化
│
├── パケット受信ログ
│   └── 受信ごとに OSLog で以下を記録:
│       - シーケンス番号（3バイトヘッダの最初の2バイト、リトルエンディアン）
│       - パケットサイズ
│       - UIApplication.shared.applicationState (0=active, 1=inactive, 2=background)
│       - 受信時刻
│
├── 切断時の自動再接続
│   └── didDisconnectPeripheral で即座に connect()
│
├── State Restoration
│   └── willRestoreState で peripheral を回復
│
└── AVAudioSession
    └── .playAndRecord + .allowBluetooth + .mixWithOthers をアクティブ化
```

### OSLog の設定

```swift
import os

private let logger = Logger(subsystem: "com.reliableomi.experiment", category: "ble")
```

受信ログのフォーマット:

```swift
// 毎パケット（10ms間隔で来るので大量に出る）
logger.debug("PKT seq=\(seq) size=\(data.count) state=\(UIApplication.shared.applicationState.rawValue)")

// 1秒ごとのサマリー（パケットカウンタをリセット）
logger.info("SUMMARY packets=\(packetsInLastSecond) gaps=\(gapsInLastSecond) state=\(appState)")

// 接続イベント
logger.info("CONNECTED \(peripheral.identifier)")
logger.warning("DISCONNECTED error=\(error?.localizedDescription ?? "none") state=\(appState)")
logger.info("RECONNECTING")
logger.info("RESTORED peripherals=\(peripherals.count)")
```

**1秒サマリーが重要。** 毎パケットのログだけだと `log stream` の出力が膨大になる。1秒サマリーで「毎秒何パケット受信できているか」が一目でわかるようにする。

### ギャップ検出

```swift
private var lastSeq: UInt16 = 0
private var totalPackets: UInt64 = 0
private var totalGaps: UInt64 = 0

func onPacketReceived(_ data: Data) {
    guard data.count >= 3 else { return }
    
    let seq = UInt16(data[0]) | (UInt16(data[1]) << 8)
    
    if totalPackets > 0 {
        let expected = lastSeq &+ 1  // 16ビット巡回を考慮
        if seq != expected {
            let gap = (seq &- lastSeq) &- 1
            totalGaps += UInt64(gap)
            logger.warning("GAP detected: expected=\(expected) got=\(seq) missed=\(gap)")
        }
    }
    
    lastSeq = seq
    totalPackets += 1
}
```

### 1秒サマリータイマー

```swift
private var packetsThisSecond: Int = 0
private var gapsThisSecond: Int = 0
private var experimentStartTime: Date = Date()

func startSummaryTimer() {
    Timer.scheduledTimer(withTimeInterval: 1.0, repeats: true) { [weak self] _ in
        guard let self else { return }
        let elapsed = Date().timeIntervalSince(self.experimentStartTime)
        let lossRate = self.totalPackets > 0 
            ? Double(self.totalGaps) / Double(self.totalPackets + self.totalGaps) * 100 
            : 0
        
        logger.info("TICK elapsed=\(Int(elapsed))s packets/s=\(self.packetsThisSecond) totalPkts=\(self.totalPackets) totalGaps=\(self.totalGaps) loss=\(String(format: "%.2f", lossRate))% state=\(UIApplication.shared.applicationState.rawValue)")
        
        self.packetsThisSecond = 0
        self.gapsThisSecond = 0
    }
}
```

## Step 5: 最小限の UI

SwiftUI で1画面だけ。以下の情報をリアルタイム表示:

- 接続状態（スキャン中 / 接続中 / 切断）
- 経過時間
- 受信パケット数（累計）
- ギャップ数（累計）
- パケットロス率（%）
- 現在のアプリ状態（foreground / background）
- 直近1秒のパケット数

**Start / Stop ボタンのみ。** 他の機能は不要。

## Step 6: AppDelegate の設定

SwiftUI の App struct または AppDelegate で:

1. AVAudioSession を configure（`application:didFinishLaunchingWithOptions` 内）
2. BLEExperiment を初期化
3. BLE から起動された場合のハンドリング（`launchOptions?[.bluetoothCentrals]`）

## Step 7: ビルドと実機デプロイ

```bash
# ビルド（シミュレータ向け — BLE は動かないが構文チェック用）
xcodebuild -project PAL.xcodeproj -scheme PAL \
  -destination 'platform=iOS Simulator,name=iPhone 16' \
  -quiet build

# 実機向けビルド（署名設定後）
xcodebuild -project PAL.xcodeproj -scheme PAL \
  -destination 'platform=iOS,name=YuiのiPhone' \
  -quiet build
```

**初回は Xcode GUI で Signing を設定する必要がある:**
1. Xcode でプロジェクトを開く
2. Signing & Capabilities で Team を選択
3. Bundle Identifier をユニークなものに変更（例: com.yui.reliableomi.experiment）
4. Background Modes が bluetooth-central と audio で有効になっていることを確認

この作業は1回だけ。以降は `xcodebuild` CLI でビルド可能。

## Step 8: 実験実行

### 準備

```bash
# デバイスの UDID を確認
xcrun devicectl list devices

# ログストリームを開始（別ターミナル）
log stream --device <UDID> \
  --predicate 'subsystem == "com.reliableomi.experiment"' \
  --level debug \
  | tee ~/Desktop/experiment1-$(date +%Y%m%d-%H%M%S).log
```

### テストシナリオ

以下を順にテスト。各シナリオ最低5分、理想は30分以上:

**シナリオ A: フォアグラウンド基準値**
- アプリを開いたまま Omi を装着
- 5分間のパケットロス率を計測
- これがベースライン（ほぼ 0% になるはず）

**シナリオ B: バックグラウンド（ホーム画面）**
- アプリを開いた状態で Start → ホームボタン/スワイプでバックグラウンドに
- 30分放置
- TICK ログの packets/s が継続しているか確認

**シナリオ C: バックグラウンド（他アプリ使用）**
- バックグラウンドにした後、Safari、カメラ、動画再生など負荷の高いアプリを使う
- 15分
- メモリ圧迫でアプリが殺されるか観察

**シナリオ D: 画面ロック**
- 画面をロックして放置
- 30分
- ロック中も TICK が出続けるか

**シナリオ E: 低電力モード**
- 設定 → バッテリー → 低電力モード ON
- バックグラウンドで 15分
- 低電力モードが BLE 受信に影響するか

**シナリオ F: 距離テスト**
- Omi を別の部屋に持っていく（5m, 10m, 壁越し）
- 切断→自動再接続が動作するか
- 再接続にかかる時間

**シナリオ G: 長時間テスト**
- 夜間に開始して朝まで放置（6〜8時間）
- 最も重要なテスト

### 計測すべき数値

各シナリオ後、ログファイルから以下を抽出:

```bash
# 総パケット数とギャップ数
tail -1 ~/Desktop/experiment1-*.log | grep TICK

# 切断回数
grep -c "DISCONNECTED" ~/Desktop/experiment1-*.log

# 再接続回数と復帰時間
grep "CONNECTED\|DISCONNECTED\|RECONNECTING" ~/Desktop/experiment1-*.log

# State Restoration 発生回数
grep -c "RESTORED" ~/Desktop/experiment1-*.log

# バックグラウンドでの最長連続受信時間
grep "TICK" ~/Desktop/experiment1-*.log | grep "state=2" | \
  awk '{print $0}' | head -5  # state=2 = background
```

## Step 9: 結果の記録

`docs/experiment1-results.md` に以下のフォーマットで記録:

```markdown
# 実験1結果: BLE バックグラウンド受信持続時間

## 環境
- デバイス: Omi [DevKit/CV1], ファームウェア v[X.X.X]
- iPhone: [モデル], iOS [バージョン]
- 日時: [YYYY-MM-DD]

## シナリオ A: フォアグラウンド基準値
- 時間: X分
- 総パケット: XXXXX
- ギャップ: XX
- ロス率: X.XX%
- 切断回数: X

## シナリオ B: バックグラウンド（ホーム画面）
...

## 結論
- バックグラウンド受信の実効持続時間: X時間X分
- AVAudioSession の効果: [あり/なし/部分的]
- SD カード同期の緊急度: [高/中/低]
```

## 成功基準

- シナリオ B で **30分以上** 継続受信できれば、リアルタイム受信がメイン経路として成立する
- シナリオ G で **4時間以上** 持続すれば、SD カード同期は補助的な位置づけでよい
- **30分未満** で止まる場合、SD カード同期を最優先で実装する必要がある

---

## 注意事項

- **AVAudioSession を設定しない場合のテストも1回やる。** 効果の有無を確認するため。Info.plist から `audio` を外して同じテストを実行し、差分を見る。
- **実験中は Omi の公式アプリを完全に終了しておく。** 2つのアプリが同時に同じデバイスに接続しようとすると競合する。
- **バッテリー消費も記録する。** iPhone と Omi の両方。1時間あたりの消費率を算出。
- **テスト結果はすべて git にコミットする。** ログファイルは大きくなるので `.gitignore` に入れつつ、サマリーは `docs/` にコミット。