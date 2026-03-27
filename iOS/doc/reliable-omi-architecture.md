# Reliable OMI: レイヤード・アーキテクチャ設計書

## 設計原則

このプロジェクトの目的は **「Omi デバイスの音声を漏れなく取得し、サーバーに届ける」** である。

BLE の不安定さ、iOS のバックグラウンド制約、Omi ファームウェアの癖――これらはすべて **実装詳細** であり、上位レイヤーに露出してはならない。各レイヤーは下位の不完全さを完全に吸収し、上位に対して純粋なインターフェースだけを公開する。

```
                    ┌─────────────────────────┐
        Layer 4     │     Delivery            │  「音声をサーバーに届ける」
                    │     (ServerUploader)     │   入力: AudioSegment
                    └────────────┬────────────┘   出力: DeliveryReceipt
                                 │
                    ┌────────────┴────────────┐
        Layer 3     │     Continuity          │  「音声の連続性を保証する」
                    │     (AudioTimeline)     │   入力: TaggedPacket (from any source)
                    └────────────┬────────────┘   出力: AudioSegment (gap-free, ordered)
                                 │
                    ┌────────────┴────────────┐
        Layer 2     │     Acquisition         │  「デバイスから音声を取得する」
                    │     (DeviceAudioSource) │   入力: (none — push-based)
                    └────────────┬────────────┘   出力: TaggedPacket (seq, timestamp, opus)
                                 │
                    ┌────────────┴────────────┐
        Layer 1     │     Transport           │  「バイト列を運ぶ」
                    │     (BLETransport)      │   入力: (none — notification-driven)
                    └─────────────────────────┘   出力: Raw Data
```

**上位レイヤーは下位レイヤーの存在を知らない。** Layer 4 は「BLE」という単語すら知らない。Layer 3 は「パケットが来る」ことだけを知り、それが BLE 経由か SD カード同期経由かを区別しない。

---

## Layer 1: Transport — 「バイト列を運ぶ」

### 責務

物理的なバイト転送。BLE の接続管理、CoreBluetooth のデリゲート処理、再接続、バックグラウンド維持を **完全にカプセル化** する。

### 公開インターフェース

```swift
/// 透過的なデータ転送チャネル。
/// BLE であることを上位に露出しない。
protocol TransportChannel {
    /// データが届いたときのストリーム。
    /// 切断・再接続は内部で処理され、上位には見えない。
    var incomingData: AsyncStream<Data> { get }

    /// 接続状態（観測用。制御には使わない）
    var isConnected: Bool { get }

    /// チャネルの生存期間。
    /// start() したら、明示的に stop() するまで
    /// あらゆる障害から自律的に回復し続ける。
    func start() async
    func stop()
}
```

### 内部実装（上位には非公開）

- CoreBluetooth の CBCentralManager + CBPeripheralDelegate
- `bluetooth-central` バックグラウンドモード
- AVAudioSession によるプロセス生存維持
- State Preservation & Restoration
- 指数バックオフ付き自動再接続
- BLE Notification の受信とバッファリング

### このレイヤーの契約

**「start() を呼んだら、可能な限りデータを流し続ける。途切れたら自力で復旧する。上位は何もしなくていい。」**

途切れの存在自体は隠さない（完全に隠すのは嘘になる）が、**途切れへの対処は Layer 1 が自律的に行う**。上位にリトライや再接続を要求しない。

---

## Layer 2: Acquisition — 「デバイスから音声を取得する」

### 責務

Transport から届いた生バイト列を、意味のある音声パケットに変換する。Omi 固有のプロトコル（3バイトヘッダ、Opus エンコーディング、フラグメンテーション）を解釈し、**デバイスプロトコルの詳細を吸収** する。

さらに、リアルタイムストリームと SD カード同期という **2つの取得経路を統合** する。上位レイヤーにとっては、どちらの経路から来たパケットかは区別不要。

### 公開インターフェース

```swift
/// シーケンス番号とタイムスタンプが付与された音声パケット。
/// エンコーディングフォーマットやデバイスプロトコルの情報を含まない。
struct TaggedPacket {
    let sequenceNumber: UInt32
    let capturedAt: Date          // デバイス側のキャプチャ時刻（推定）
    let receivedAt: Date          // iPhone 側の受信時刻
    let opusFrame: Data           // デコード前の Opus フレーム
    let source: PacketSource      // .realtime | .offlineSync
}

enum PacketSource {
    case realtime       // BLE リアルタイムストリーム
    case offlineSync    // SD カードからの後追い同期
}

/// デバイスから音声パケットを取得する。
/// 取得経路（リアルタイム / オフライン同期）は内部で管理される。
protocol AudioPacketSource {
    /// 取得された音声パケットの統合ストリーム。
    /// リアルタイムとオフライン同期の両方が混在する。
    var packets: AsyncStream<TaggedPacket> { get }

    func start() async
    func stop()
}
```

### 内部実装（上位には非公開）

- 3バイトヘッダの解析（シーケンス番号、フラグメントインデックス）
- フラグメントの再組み立て（MTU 分割された Opus フレームの結合）
- 16ビットシーケンス番号 → 32ビット単調増加番号への変換（巡回対応）
- Omi ストレージ GATT サービスへのコマンド送信と応答受信
- リアルタイムストリームのギャップ検出 → SD カード同期のトリガー

### このレイヤーの契約

**「デバイスがキャプチャした音声を、順序付きのパケット列として届ける。取得手段は問わない。」**

リアルタイムストリームに欠落があれば、SD カード同期で補完する。この判断と実行は Layer 2 の内部で完結する。上位はただパケットを受け取るだけ。

---

## Layer 3: Continuity — 「音声の連続性を保証する」

### 責務

Layer 2 から届くパケット列を、**ギャップのない、時系列順の音声セグメント** に組み立てる。パケットの重複排除、順序修正、ギャップの検出と充填を行う。Opus デコードもここで実行し、上位には PCM またはエンコード済み音声の連続セグメントとして渡す。

### 公開インターフェース

```swift
/// 連続した音声の区間。ギャップがないことが保証されている。
struct AudioSegment {
    let id: UUID
    let startTime: Date
    let endTime: Date
    let duration: TimeInterval
    let audio: Data               // Opus エンコード済み連続データ
    let metadata: SegmentMetadata
}

struct SegmentMetadata {
    let packetCount: Int
    let recoveredFromSync: Int    // SD 同期で補完されたパケット数
    let totalGapDuration: TimeInterval  // 補完不可能だったギャップの合計
}

/// 連続した音声セグメントを生成する。
/// 入力パケットの順序や欠落は内部で処理される。
protocol AudioTimeline {
    /// ギャップのない音声セグメントのストリーム。
    /// 一定時間（例: 30秒）または無音区間で区切られる。
    var segments: AsyncStream<AudioSegment> { get }

    func start() async
    func stop()
}
```

### 内部実装（上位には非公開）

- シーケンス番号ベースの順序バッファ（ジッタバッファ）
- 重複パケットの排除
- ギャップ検出と Layer 2 への同期リクエスト（内部チャネル経由）
- Opus デコーダの管理（セッション中インスタンス再利用）
- 無音区間検出によるセグメント分割
- ローカルファイルへの永続化（iPhone 側のセーフティネット）

### このレイヤーの契約

**「連続した音声セグメントを提供する。パケットロスがあっても、可能な限り復元する。復元できなかったギャップは metadata で報告するが、セグメント自体は常に連続している。」**

---

## Layer 4: Delivery — 「音声をサーバーに届ける」

### 責務

音声セグメントをサーバーに確実に届ける。ネットワーク障害時のリトライ、ローカルキューイング、配信順序の保証を行う。

### 公開インターフェース

```swift
/// サーバーへの配信結果。
struct DeliveryReceipt {
    let segmentId: UUID
    let deliveredAt: Date
    let serverAcknowledged: Bool
}

/// 音声セグメントをサーバーに届ける。
/// ネットワーク障害は内部でリトライされる。
protocol AudioDelivery {
    /// セグメントを配信キューに追加する。
    /// 即時配信を試み、失敗した場合はローカルに保持してリトライする。
    func enqueue(_ segment: AudioSegment) async

    /// 配信結果のストリーム。
    var receipts: AsyncStream<DeliveryReceipt> { get }

    /// 未配信セグメント数。
    var pendingCount: Int { get }
}
```

### 内部実装（上位には非公開）

- HTTP/WebSocket によるサーバー送信
- ローカル永続キュー（Core Data or ファイルベース）
- 指数バックオフ付きリトライ
- ネットワーク到達性監視（NWPathMonitor）
- バックグラウンドでの URLSession アップロード

### このレイヤーの契約

**「enqueue されたセグメントは、いつか必ずサーバーに届く。順序は保証される。届いたら receipt で通知する。」**

---

## レイヤー間の依存関係

```swift
/// アプリケーションの組み立て（Composition Root）
/// ここだけが全レイヤーの具体型を知っている。
class ReliableOmiApp {
    func buildPipeline() -> AudioDelivery {
        // Layer 1: Transport
        let transport = BLETransportChannel(
            serviceUUID: OmiConstants.audioServiceUUID,
            characteristicUUID: OmiConstants.audioDataUUID,
            restoreIdentifier: "com.reliableomi.central"
        )

        // Layer 2: Acquisition
        let realtimeSource = OmiRealtimeAudioSource(transport: transport)
        let syncSource = OmiStorageSyncSource(transport: transport)
        let packetSource = MergedAudioPacketSource(
            realtime: realtimeSource,
            sync: syncSource
        )

        // Layer 3: Continuity
        let timeline = BufferedAudioTimeline(
            source: packetSource,
            segmentDuration: 30.0
        )

        // Layer 4: Delivery
        let delivery = PersistentAudioDelivery(
            timeline: timeline,
            endpoint: URL(string: "https://api.example.com/audio")!
        )

        return delivery
    }
}
```

**各レイヤーは Protocol（インターフェース）にのみ依存し、具体的な実装には依存しない。**

テスト時は各レイヤーをモックに差し替え可能:

```swift
// BLE なしでテスト可能
let mockTransport = MockTransportChannel(replayFile: "test-session.bin")
let source = OmiRealtimeAudioSource(transport: mockTransport)

// ネットワークなしでテスト可能
let mockDelivery = InMemoryAudioDelivery()
```

---

## レイヤーとスキルの対応

先ほどの3つのスキルは、このレイヤー構造に対して以下のように機能する:

```
                                    Skills
                                    ──────
Layer 4: Delivery                   (スキル不要 — 標準的な HTTP)
Layer 3: Continuity                 (スキル不要 — 純粋なデータ処理)
Layer 2: Acquisition                omi-protocol
Layer 1: Transport                  ios-background-ble
Cross-cutting: デバッグ              ble-debug
```

- **omi-protocol** は Layer 2 の内部実装でのみ参照される。Layer 3 以上は Omi という名前すら知らない。
- **ios-background-ble** は Layer 1 の内部実装でのみ参照される。Layer 2 以上は BLE という単語すら知らない。
- **ble-debug** は全レイヤー横断のデバッグ時に使う。本番コードには影響しない。

スキルは**低レイヤーの最適化ヒント**であり、アーキテクチャの構成要素ではない。

---

## 不変条件（Invariants）

### 全レイヤー共通

1. **各レイヤーは start/stop のライフサイクルのみ公開する。** 内部状態のリセット、リトライ、再接続を上位に要求しない。
2. **エラーは吸収するか、メタデータとして報告する。** 例外を上位に throw しない（ストリームが止まるため）。
3. **AsyncStream を主要な出力インターフェースとする。** Pull ではなく Push。上位はストリームを `for await` で消費するだけ。

### Layer 1 固有

4. **接続状態の遷移は外部に通知しない（ログを除く）。** 上位が接続状態に基づいて挙動を変える設計は禁止。
5. **BLE 切断中もストリームは close しない。** データが流れないだけで、ストリーム自体は生きている。再接続すればデータが再開する。

### Layer 2 固有

6. **リアルタイムストリームと SD カード同期は単一の出力に合流する。** 上位は区別しなくてよい（metadata で確認は可能）。
7. **シーケンス番号は Layer 2 で 32 ビットに正規化される。** 16 ビット巡回の処理は Layer 2 で完結する。

### Layer 3 固有

8. **出力される AudioSegment は常に時系列順。** 逆転は許容しない。
9. **ギャップのあるセグメントは出力しない。** ギャップ部分は無音か、SD カード同期を待つ。待ちきれない場合は metadata.totalGapDuration に記録した上でセグメントを確定する。

### Layer 4 固有

10. **enqueue されたセグメントは永続化される。** アプリが終了しても、再起動後に配信が再開される。
11. **配信順序はセグメントの startTime 順。** ネットワーク都合で逆転しない。

---

## ディレクトリ構造

```
reliable-omi/
├── CLAUDE.md                          # プロジェクト概要 + 環境判別
├── .mcp.json                          # MCP 設定
│
├── Sources/
│   ├── App/
│   │   ├── ReliableOmiApp.swift       # Composition Root
│   │   └── ContentView.swift          # 最小 UI（状態表示のみ）
│   │
│   ├── Delivery/                      # Layer 4
│   │   ├── AudioDelivery.swift        # Protocol 定義
│   │   └── PersistentAudioDelivery.swift
│   │
│   ├── Continuity/                    # Layer 3
│   │   ├── AudioTimeline.swift        # Protocol 定義
│   │   ├── AudioSegment.swift         # 値型
│   │   └── BufferedAudioTimeline.swift
│   │
│   ├── Acquisition/                   # Layer 2
│   │   ├── AudioPacketSource.swift    # Protocol 定義
│   │   ├── TaggedPacket.swift         # 値型
│   │   ├── OmiRealtimeAudioSource.swift
│   │   ├── OmiStorageSyncSource.swift
│   │   └── MergedAudioPacketSource.swift
│   │
│   └── Transport/                     # Layer 1
│       ├── TransportChannel.swift     # Protocol 定義
│       └── BLETransportChannel.swift  # CoreBluetooth 実装
│
├── Tests/
│   ├── DeliveryTests/
│   ├── ContinuityTests/
│   ├── AcquisitionTests/
│   └── TransportTests/
│       └── Mocks/
│           └── MockTransportChannel.swift
│
└── docs/
    └── architecture.md                # この文書
```

**Sources 配下のディレクトリ名にBLE、Bluetooth、CoreBluetooth という単語は現れない。** Transport/ の内部実装にのみ存在する。

---

## テスト戦略

| レイヤー | テスト対象 | 実機要否 | モック |
|---------|-----------|---------|-------|
| Layer 4 | 配信キュー、リトライ、永続化 | 不要 | MockAudioTimeline |
| Layer 3 | 順序修正、ギャップ検出、セグメント化 | 不要 | MockAudioPacketSource |
| Layer 2 | ヘッダ解析、フラグメント再組立、シーケンス正規化 | 不要 | MockTransportChannel |
| Layer 1 | CoreBluetooth 接続、バックグラウンド維持 | **実機必須** | （モック不可） |

**Layer 2〜4 はシミュレータ上で完全にテスト可能。** BLE 実機テストは Layer 1 のみ。

Layer 1 のテストには事前に記録した BLE パケットダンプ（`test-session.bin`）を MockTransportChannel に再生させることで、Layer 2 以上の結合テストも実機なしで実施できる。