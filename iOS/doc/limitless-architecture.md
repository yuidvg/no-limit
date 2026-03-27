# Limitless PendantのBLEオーディオ同期アーキテクチャ完全解析

**Limitless Pendantは、BLE経由のStore-and-Forward方式で、ペンダント上のフラッシュメモリに録音した音声をiPhoneへバックグラウンドで自動転送するウェアラブルデバイスである。** nRF5340（推定）SoCに約256MBのフラッシュストレージを搭載し、音声活動検知（VAD）で発話部分のみを**Opus圧縮**して保存。iPhone近接時にBLEで自動オフロードし、さらにクラウドへアップロードする3層バッファ構造を採用している。2025年12月にMetaに買収され販売終了したが、そのアーキテクチャは同種デバイス開発の重要な参考事例となる。

---

## ハードウェア：nRF5340ベースの推定構成

### SoCの特定

Limitless AIは公式にSoCを開示していないが、**Nordic Semiconductor nRF5340**がほぼ確実と推定される。根拠は3つある。第一に、競合製品Omi CV1がnRF5340 + nRF7002（Wi-Fi 6）の構成を採用しており、ユーザーがLimitless PendantにOmiファームウェアを書き込む「ジェイルブレイク」に成功している点。ファームウェア互換性は同一または極めて近いSoCを強く示唆する。第二に、FCC申請（ID: 2BL99-LSPT01、2024年12月5日出願）で**2.4GHz BLE + 5GHz Wi-Fi**の両方が確認されており、nRF5340 + nRF7002の組み合わせと一致する。第三に、公式ヘルプセンターが言及する「マルチチップ・スタンドアロン・ハードウェア暗号アプライアンス」は、nRF5340が内蔵するArm TrustZoneおよびCryptoCell-312と整合する。

nRF5340のスペックは以下の通り：デュアルArm Cortex-M33コア（アプリケーションプロセッサ128MHz、1MB Flash/512KB RAM＋ネットワークプロセッサ64MHz、256KB Flash/64KB RAM）、Bluetooth 5.3対応、PDM（パルス密度変調）オーディオインターフェース内蔵。I²SおよびPDMインターフェースによりMEMSマイク直結が可能で、DSP命令セットによりオンデバイスVAD処理も実現できる。

FCC内部写真（Document ID: 7877682）は2025年6月3日に公開されたが、42KBのPDF画像のみで、チップマーキングの機械可読テキストは含まれていない。公開されたティアダウンは現時点で存在しない。

### ストレージ・マイク・バッテリー

CEO Dan Sirokerが執筆したヘルプセンター記事で、オンデバイスストレージは**連続発話35時間分**と明記されている。VADにより無音部分は保存されないため、発話率50%の環境では実質70時間以上の録音が可能。Opus 16kbpsで計算すると35時間≒**約252MB**であり、**256MB QSPI NOR フラッシュチップ**が搭載されていると推定される（nRF5340のQSPIインターフェースと整合）。

マイクは**ビームフォーミング対応の複数MEMS**。公式マーケティングで「beam-forming microphones that capture voices while reducing background noise」と説明されている。Omi CV1がTDK/InvenSense T5838 PDM MEMSマイクをデュアル搭載していることから、Limitlessも同種のPDM MEMSマイクを使用している可能性が高い。

バッテリーは公式で**100時間**と謳われているが、これはVAD有効時のスタンバイ込み録音時間である。ユーザーレビューでは**連続BLE同期＋録音で6〜7時間**という報告が複数あり、「終日使用は可能だが毎晩充電が必要」というのが実態である。USB-C充電だが、**PD（Power Delivery）充電器の使用は厳禁**とされており、高電力充電によるペンダントの永久損傷リスクが警告されている。

---

## BLE転送プロトコル：Store-and-Forward方式の全容

### Dan Sirokerの公式説明

ヘルプセンターの「Pendant Storage」記事（Dan Siroker著）に、BLE同期の核心が記述されている：

> 「The pendant is designed to record conversations continuously 24/7. You never need to turn it off. This is possible because **the pendant automatically offloads audio data it records to your phone in the background using Bluetooth**. Then your phone uploads that to the cloud to be processed and stored. This effectively offers you **infinite storage**.」

切断時の動作についても明確に説明されている：

> 「If your pendant is not near your phone or if you have bluetooth off on your phone then the pendant will store the audio locally in memory. The pendant can store 35 hours of continuous speech.」

ストレージ満杯時は**録音停止＋赤LED点滅**で通知され、iPhoneの近くに持っていくと自動でオフロードが再開される。

### 3層バッファアーキテクチャ

Limitlessの同期アーキテクチャは、3段階のバッファカスケードで構成される。

**第1層（ペンダント）：** オンデバイスフラッシュに最大35時間分の発話音声を保存。VADにより無音区間はスキップされ、HSMバックの鍵交換による暗号化が施される。「Audio is never decrypted on the Pendant, and has been penetration tested by top hardware security researchers」とされている。

**第2層（iPhone）：** BLEで受信した音声をローカルストレージに保持。インターネット未接続時もローカルに蓄積し、「the amount of audio you can store locally on your phone depends on your phone's available storage but in practice is several weeks of audio」と説明されている。

**第3層（クラウド）：** iPhoneからWi-Fi/セルラーでクラウドにアップロードし、文字起こし・要約・AI処理が行われる。Limitless開発者APIは音声を**Ogg Opus形式**で配信しており、これがネイティブの録音・保存フォーマットであることを裏付けている。

### 同期ラグと実際の動作

ユーザーレポートによると、BLE接続中の同期ラグは**「数分」**程度。Substackのレビューでは「the app has to be open and syncing live; it's pretty quick, lagging by a few minutes」と報告されている。公式ドキュメントでは「Pendant recordings sync to the iOS when you open the iOS app」とも記載されており、完全なバックグラウンド自動同期と、アプリ起動時同期の両方の動作モードが存在する可能性がある。

BLE範囲は標準的な**約10メートル（30フィート）**。ヘルプセンターでは「if you're seeing the pendant as connected in app, then it's definitely nearby and probably somewhere within 30 feet of you」と説明されている。

---

## iOSアプリ実装：CoreBluetooth＋AccessorySetupKit

### Jay Hickeyの経歴と技術的バックグラウンド

CTO Jay Hickeyは、Limitlessの技術アーキテクチャを理解する上で最重要人物である。彼のキャリアは以下の通り：

**Meta Reality Labs（2018年6月〜2022年6月）** でStaff Software Engineerとして、**Ray-Ban Meta スマートグラスのiOSコンパニオンアプリの創設エンジニア**を務めた。公式サイト（jayhickey.com）には「Founding engineer for Ray-Ban Meta smart glasses, leading iOS app development from initial prototype through public launch. Created a mobile plugin platform to support future wearable products」と記載されている。この「mobile plugin platform」は、将来のウェアラブル製品を想定した拡張可能なフレームワークを意味し、Limitless Pendant向けアーキテクチャに直接的な知見をもたらしたと考えられる。

それ以前には**Uber ATG（2016〜2018年）** で自動運転Uberの車載iPadエクスペリエンスを構築。GitHubでは**Cirrus**（269スター）というCloudKit同期ライブラリをSwiftで公開しており、Apple純正フレームワークへの深い理解を示している。**公開テックトークやBLE関連ブログ記事は見つかっていない**が、Ray-Ban Storiesのコンパニオンアプリ開発経験は、BLEウェアラブルとiOS間のデータ転送に関する第一級の実践知識を意味する。

### AccessorySetupKit（iOS 18）の採用が濃厚

Limitless iOSアプリは**iOS 18以上を要求**している。この要件の技術的根拠として、**AccessorySetupKit**（WWDC 2024で発表、iOS 18で新規導入）の利用が最も有力な仮説である。

AccessorySetupKitの核心的メリットは以下の通り：

- **Bluetoothパーミッションプロンプトが不要**：従来のCoreBluetoothでは「このアプリにBluetoothの使用を許可しますか？」という汎用ダイアログが表示されたが、AccessorySetupKit使用時はこれがスキップされる
- **ワンタップペアリング**：AirPodsのように、近くのアクセサリが専用ピッカーに表示され、タップするだけでペアリング完了
- **プログラマティックなボンド管理**：アプリからBLEボンドのライフサイクルを制御可能
- **プライバシーサンドボックス**：アプリはペアリング済みアクセサリのみ検出可能で、周辺の全BLEデバイスは見えない

Limitlessが「Pair your Pendant through the iOS or Android app, not via your phone's Bluetooth settings」と指示している点は、AccessorySetupKit採用と完全に整合する。ペアリング後のBLE通信には標準のCoreBluetoothが引き続き使用される。

### バックグラウンドBLE通信の技術的制約と解決策

iOSでBLEウェアラブルからのバックグラウンドデータ受信を実現するには、以下の技術要素が**必須**となる：

**`bluetooth-central`バックグラウンドモード：** `Info.plist`の`UIBackgroundModes`に宣言。これによりバックグラウンドでもBLEペリフェラルの検出・接続・データ受信が可能になる。ただし、バックグラウンドスキャンでは`CBCentralManagerScanOptionAllowDuplicatesKey`が無視され、スキャン間隔も増加する。

**State Preservation and Restoration：** `CBCentralManagerOptionRestoreIdentifierKey`による状態保存が**決定的に重要**。アプリがメモリ解放でターミネートされた後も、BLEイベント（ペリフェラル検出、接続、通知）発生時にシステムがアプリを再起動する。Appleの公式ドキュメントによると「Core Bluetooth will even store aspects of your Bluetooth manager instance when the app is no longer running. The app can be quickly restored in the background and react to a BLE event that occurs hours or even days later」。ただし**ユーザーがアプリを強制終了した場合は機能しない**。

**GATTノーティフィケーション vs L2CAP CoC：** ここが同種デバイス開発者にとって最も重要な設計判断ポイントとなる。Apple Developer Forumsのエンジニア回答によると：

> 「While it is possible to use L2CAP when the app is in the background, using an L2CAP channel will NOT prevent your app from suspension, or wake a suspended app like GATT does.」

つまり、**L2CAP CoC単独ではサスペンド状態のアプリを起動できない**。一方、**GATTのノーティフィケーション/インディケーションはサスペンド状態のアプリを起動可能**である。したがってLimitlessのアーキテクチャは、以下のいずれかのパターンをとっている可能性が高い：

1. **GATTノーティフィケーション単独方式**：大きなMTU（iOS 10以降で最大185バイト、それ以上も交渉可能）を使用し、GATTノーティフィケーションのみで音声データを転送
2. **ハイブリッド方式**：GATTノーティフィケーションでアプリを起動し、起動後にL2CAP CoCチャネルを確立して高スループット転送（iOS Central側で最大**60KB/s**、15ms接続間隔時）

L2CAP CoC の実測スループットは、iOS Central時で**36〜60KB/s**。Opus 16kbpsで圧縮された1時間分の音声は約7.2MBであり、60KB/sなら**約2分で転送完了**する。Store-and-Forward方式にとって十分な速度である。

---

## Omiプロジェクトによるリバースエンジニアリング

### 唯一の公開された逆解析事例

Metaによる買収後、オープンソースプロジェクト**Omi（旧Friend、Based Hardware社）** がLimitless PendantのBLEプロトコルをリバースエンジニアリングし、自社アプリへのサポートを追加した。これは公開されている唯一のリバースエンジニアリング事例である。

Omiの統合ドキュメント（docs.omi.me/doc/integrations）には、サードパーティデバイスのBLEプロトコル解析手法が詳述されている：

1. **Android HCI Snoopログ**を有効化（開発者オプション → Bluetooth HCIスヌープログを有効化）
2. 対象デバイスをベンダーアプリとペアリングし、録音開始・停止等の操作を実行
3. `btsnoop_hci.log`を取得し**Wireshark**で解析
4. GATTサービスUUID、キャラクタリスティックUUID、ペイロードパターンを特定
5. 音声データはOpusの場合、TOCバイト`b8`が40バイトごとに繰り返すパターンで識別可能
6. **Python + Bleakライブラリ**で検証スクリプトを作成し確認

### Omi連携時の動作特性

Omiアプリ経由でLimitless Pendantに接続した場合、**ネイティブのStore-and-Forward機能は利用できず、リアルタイムBLEオーディオストリーミング**として動作する。ヘルプセンターには「Keep your phone within a few feet of the pendant — it's streaming audio live, not syncing offline (yet)」と明記されている。PR #3712「Limitless offline sync」がマージされており、Store-and-Forward対応も進行中と見られる。

Omiのアーキテクチャは**Dart/Flutter**ベースで、デバイス接続は`DeviceConnection`抽象クラスを継承するモジュラー構造。各デバイスは固有のGATTサービスUUIDとキャラクタリスティックUUIDを定数として持ち、`DeviceConnectionFactory`で動的にインスタンス化される。OmiデバイスのオーディオストリーミングサービスUUIDは`19B10000-E8F2-537E-4F6C-D104768A1214`だが、**Limitless Pendantは独自のUUID**を使用しているはずである。残念ながら、Limitless固有のUUIDはGitHubのコード検索制限により直接確認できなかった。リポジトリをクローンして`app/lib/services/devices/`配下を調査する必要がある。

---

## Meta買収とRay-Ban Metaのアーキテクチャ的示唆

### 買収とハードウェア終了

**2025年12月5日**、MetaがLimitless AI（旧Rewind AI）を買収。財務条件は非公開だが、Limitlessはa16z、First Round Capital、NEAから3300万ドル以上を調達しており、Sam Altmanも投資家に含まれていた。買収と同時にペンダントの新規販売は即座に停止。既存ユーザーには1年以上のサポートと無料プラン（Unlimited Plan）が提供された。EU、英国、ブラジル、中国など複数地域ではサービス自体が2025年12月19日に終了。

Dan Sirokerの声明：「Meta recently announced a new vision to bring personal superintelligence to everyone and a key part of that vision is building incredible AI-enabled wearables. We share this vision and we'll be joining Meta to bring this shared vision to life.」チームはReality Labsのウェアラブル部門に合流した。

業界分析では「Meta's acquisition signals the death of the category and that the future AI pendant experiences will live inside glasses, earbuds, watches, and phones」（Sacra）と評価されている。

### Ray-Ban Metaから学ぶBLE設計思想

Jay HickeyがMeta時代に構築したRay-Ban Storiesのコンパニオンアプリは、**BLE + Wi-Fi Directのハイブリッドアーキテクチャ**を採用していた。BLEはペアリング・制御・低帯域通信に、Wi-Fi Directは写真・動画などの大容量メディア転送とファームウェアアップデートに使用される。「When importing captures or installing firmware updates, the app will connect directly to your glasses' temporary Wi-Fi network」という設計は、BLEの帯域制限を現実的に回避する手法である。

Limitless PendantもBLE + Wi-Fiの両方をサポートしている（FCC申請で確認済み）。音声データの日常的なオフロードにはBLEを使用し、ファームウェアアップデートや大量データ転送にはWi-Fiを使用していると考えられる。

---

## 同種デバイス開発者への実装推奨事項

本調査から導出される、BLEオーディオウェアラブルの信頼性高い設計パターンを以下に整理する。

**Store-and-Forward設計の採用は必須である。** リアルタイムBLEストリーミングはiOSのバックグラウンド制約（10秒のタスク処理制限、サスペンション）と根本的に相性が悪い。Limitless方式のように、デバイス側でVAD付き録音→ローカルフラッシュ保存→BLE接続時に自動オフロードの3ステップが、iOSの制約下で最も信頼性の高いアプローチとなる。Opus 16kbpsで圧縮すれば256MBフラッシュに35時間保存でき、L2CAP CoC 60KB/sで1時間分が約2分で転送完了する。

**GATTノーティフィケーションによるアプリ起動は不可欠。** L2CAP CoCは高スループットだがサスペンド状態のアプリを起動できない。ペリフェラル（ペンダント）側からGATTノーティフィケーションを送信してアプリを起動し、その後L2CAP CoCでバルク転送に切り替えるハイブリッド方式が推奨される。あるいはGATTノーティフィケーション単独で、大きなMTU（512バイト以上交渉可能）を活用する方式も実用的である。

**CoreBluetooth State Restorationの実装は生命線。** `CBCentralManagerOptionRestoreIdentifierKey`を使用し、アプリターミネート後もBLEイベントでシステムがアプリを再起動できるようにする。ただしユーザーの強制終了（スワイプアップ）後は機能しないため、ユーザーへの教育（「アプリを強制終了しないでください」）も設計の一部となる。Limitlessのヘルプセンターでも「ensure you have the Limitless app running in the background」と繰り返し強調されている。

**iOS 18のAccessorySetupKit採用を強く推奨する。** Bluetoothパーミッションプロンプトの回避、ワンタップペアリング、プログラマティックなボンド管理により、ユーザー体験が劇的に改善される。Limitlessが iOS 18を最低要件としたのはこのフレームワークが理由である可能性が極めて高い。

**ペリフェラルのアドバタイズメントパケットにサービスUUIDを含めること。** iOSバックグラウンドスキャンではScan Responseパケットのサービスは検出されない。サービスUUIDは31バイトのアドバタイズメントパケット内に収める必要がある。

---

## 結論：解明された部分と残る謎

本調査により、Limitless PendantのBLEオーディオ同期アーキテクチャの全体像が明らかになった。**3層Store-and-Forward構造**（ペンダント→iPhone→クラウド）、**VADによるストレージ最適化**、**HSMバック暗号化**、そしておそらく**AccessorySetupKit + CoreBluetooth State Restoration**を組み合わせたiOS実装という構成である。

しかし、完全な技術的透明性には至っていない。具体的なGATTサービスUUID、L2CAP CoC使用の有無、正確なACKプロトコル/シーケンス番号方式、接続パラメータ（接続間隔、MTU交渉値）は非公開のままである。OmiプロジェクトのGitHubリポジトリ（`BasedHardware/omi`）をクローンし、`app/lib/services/devices/`配下のLimitless関連ファイルを調査することが、BLEプロトコルの具体的なUUIDやパケットフォーマットを確認する最も確実な手段である。PR #3712（「Limitless offline sync」）のdiffにはStore-and-Forward実装の詳細が含まれている可能性が高い。

HNでの内部関係者コメント「The hardware is just a standard microphone and bluetooth」は、プロトコル自体が標準的なBLE GATTベースであることを示唆している。革新は低レベルプロトコルではなく、**iOSバックグラウンド制約下での信頼性高いデータ同期のシステム設計**と、**ハードウェア暗号化＋VAD＋3層バッファの統合アーキテクチャ**にある。同種デバイス開発者にとっての真の技術的課題は、BLEプロトコル設計そのものよりも、iOSのバックグラウンド実行制約をいかに克服しつつ、ユーザーに意識させない自動同期体験を実現するかにある。