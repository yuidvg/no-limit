# Limitless Pendant 完全技術解析：BLE同期からライフログパイプラインまで

**Limitless Pendant（旧Rewind AI）は、BLE経由のStore-and-Forward方式でペンダント上のフラッシュメモリに録音した音声をiPhoneへバックグラウンドで自動転送し、クラウド上のConfidential CloudでWhisper系ASR・埋め込みベースダイアライゼーション・マルチLLM要約を施してライフログ化するウェアラブルデバイスである。** 独自の特許技術はほぼ存在せず、既製のML部品を統合した製品であるが、iOSバックグラウンド制約下での信頼性高い自動同期設計と、3層バッファ構造の統合アーキテクチャは同種デバイス開発の重要な参考事例となる。2025年12月にMetaに買収され販売終了した。

---

## 1. 会社概要とアーキテクチャの全体像

Rewind AIは2020年にDan Siroker（元Optimizely共同創業者）により設立され、Apple Silicon Mac上でスクリーンとシステム音声を常時ローカル録画する製品として展開された。**2024年4月に「Limitless」へリブランドし、物理ペンダント型ウェアラブルデバイス＋クロスプラットフォームソフトウェアへと大幅に方向転換**した。a16z、First Round Capital、NEAから総額**3,300万ドル**を調達し、評価額は**3億5,000万ドル**に達した。CTOのJay Hickeyは**Ray-Ban Metaスマートグラスの創設エンジニア**（Meta Reality Labs出身）という経歴を持つ（詳細は後述）。Sam Altmanも投資家に含まれていた。

全体のデータフローは以下の通りである：

```
ペンダント（ビームフォーミングマイク → VAD → Opus圧縮 → HSM暗号化）
  → BLE Store-and-Forward → スマートフォンアプリ（バッファリング・キャッシュ）
    → インターネット → Confidential Cloud（復号 → ASR → ダイアライゼーション → LLM処理）
      → 各アプリ（Mac/Windows/Web/iOS/Android）
```

ペンダントは「ダムマイク」ではなく**独立したオンボード処理能力**を持ち、音声キャプチャ、Opusエンコーディング、ハードウェア暗号化、VADによる音声検出を行う。しかし、**ASR・ダイアライゼーション・LLM推論等の重い処理はすべてクラウド**で実行される。録音からライフログ表示までのレイテンシは**約数分〜1時間**であり、リアルタイムストリーミングではなくストア＆フォワード型バッチアーキテクチャを採用している。

---

## 2. ハードウェア：nRF5340ベースの推定構成

### SoCの特定

Limitless AIは公式にSoCを開示していないが、**Nordic Semiconductor nRF5340**がほぼ確実と推定される。根拠は3つある。第一に、競合製品Omi CV1がnRF5340 + nRF7002（Wi-Fi 6）の構成を採用しており、ユーザーがLimitless PendantにOmiファームウェアを書き込む「ジェイルブレイク」に成功している点。ファームウェア互換性は同一または極めて近いSoCを強く示唆する。第二に、FCC申請（ID: 2BL99-LSPT01、2024年12月5日出願）で**2.4GHz BLE + 5GHz Wi-Fi**の両方が確認されており、nRF5340 + nRF7002の組み合わせと一致する。第三に、公式ヘルプセンターが言及する「マルチチップ・スタンドアロン・ハードウェア暗号アプライアンス」は、nRF5340が内蔵するArm TrustZoneおよびCryptoCell-312と整合する。

nRF5340のスペックは以下の通り：デュアルArm Cortex-M33コア（アプリケーションプロセッサ128MHz、1MB Flash/512KB RAM＋ネットワークプロセッサ64MHz、256KB Flash/64KB RAM）、Bluetooth 5.3対応、PDM（パルス密度変調）オーディオインターフェース内蔵。I²SおよびPDMインターフェースによりMEMSマイク直結が可能で、DSP命令セットによりオンデバイスVAD処理も実現できる。

FCC内部写真（Document ID: 7877682）は2025年6月3日に公開されたが、42KBのPDF画像のみで、チップマーキングの機械可読テキストは含まれていない。公開されたティアダウンは現時点で存在しない。

### ストレージ・マイク・バッテリー

CEO Dan Sirokerが執筆したヘルプセンター記事で、オンデバイスストレージは**連続発話35時間分**と明記されている。VADにより無音部分は保存されないため、発話率50%の環境では実質70時間以上の録音が可能。Opus 16kbpsで計算すると35時間≒**約252MB**であり、**256MB QSPI NOR フラッシュチップ**が搭載されていると推定される（nRF5340のQSPIインターフェースと整合）。

マイクは**ビームフォーミング対応の複数MEMS**。公式マーケティングで「beam-forming microphones that capture voices while reducing background noise」と説明されている。Omi CV1がTDK/InvenSense T5838 PDM MEMSマイクをデュアル搭載していることから、Limitlessも同種のPDM MEMSマイクを使用している可能性が高い。

バッテリーは公式で**100時間**と謳われているが、これはVAD有効時のスタンバイ込み録音時間である。ユーザーレビューでは**連続BLE同期＋録音で6〜7時間**という報告が複数あり、「終日使用は可能だが毎晩充電が必要」というのが実態である。USB-C充電だが、**PD（Power Delivery）充電器の使用は厳禁**とされており、高電力充電によるペンダントの永久損傷リスクが警告されている。

### ハードウェア仕様一覧

| 仕様 | 詳細 |
|------|------|
| 寸法 | 約31.75mm × 15.75mm |
| 素材 | アルミニウム、磁気クラスプ |
| 防水 | IP54（防塵・防滴） |
| 充電 | USB-C（PD充電器使用厳禁） |
| バッテリー | 公称100時間（実使用6-10時間） |
| 接続 | BLE 5.3 + Wi-Fi（2.4GHz/5GHz） |
| SoC | Nordic nRF5340 + nRF7002（推定） |
| ストレージ | 256MB QSPI NOR フラッシュ（推定） |
| 音声 | ビームフォーミングMEMSマイクアレイ |
| セキュリティ | マルチチップハードウェア暗号アプライアンス（CryptoCell-312 + TrustZone） |
| 価格 | $99（初期）→ $199（Amazon小売） |

---

## 3. BLE転送プロトコル：Store-and-Forward方式の全容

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

## 4. iOSアプリ実装：CoreBluetooth＋AccessorySetupKit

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

## 5. ASRエンジン：Whisperからクラウドへの進化

### Rewind時代（2022-2024）：ローカルWhisper

2022年12月のKevin Chenによる逆解析で、Rewindアプリの音声認識パイプラインが詳細に判明した。アプリバンドル内に`ggml-base.en.bin`（SHA-1: `137c40403d78fd54d454da0f9bd998f78703390c`）が確認され、これは**OpenAI Whisper base.enモデル**のggerganov/whisper.cpp実装である。当時の処理は完全にApple Silicon上のローカル推論であった。

データベーススキーマ（SQLCipher暗号化SQLite）の`transcript_word`テーブルには、単語単位で`timeOffset`、`duration`、`speechSource`（"me" vs 他者）が記録されていた。音声は**30秒チャンク**（Whisperのネイティブアーキテクチャ）で処理され、画面キャプチャは**2秒間隔のPNGスクリーンショット → H.264動画（0.5fps、約5分チャンク）** にFFmpeg（libx264）で変換されていた。

### Limitless時代（2024-2025）：クラウドベースASR

ペンダントへの転換後、音声認識は**Confidential Cloud**上で処理される方式に移行した。Glassdoorの求人情報（Research Engineer, Applied AI）には、必要経験として「**foundation models（例：Whisper、GPT、BERT）**」および「ASR、diarization関連分野の専門知識」が明記されており、**Whisperの使用継続が強く示唆される**（おそらくlarge-v3またはturboなどの大型バリアント）。Deepgram、AssemblyAI、Google Speech-to-Textの使用を示す証拠は発見されなかった。

音声フォーマットは開発者APIにより**Ogg Opus**（`Content-Type: audio/ogg`）であることが確認済みである。Opusは低ビットレート（12-24 kbps）でも優れた音声品質を維持でき、BLE帯域制限下の常時録音に最適なコーデックである。ASR処理用のサンプルレートは**16kHz mono**（Whisperとpyannoteの標準入力）と推定される。

### ストリーミング vs バッチ

**LimitlessはリアルタイムストリーミングASRを採用していない。** ユーザーレポートによれば、会議後にトランスクリプトが表示されるまで約1時間を要する。これはWhisperの30秒チャンク処理アーキテクチャ（本質的にストリーミング非対応）と一致する。ペンダントでの録音はオンデバイスにバッファリングされ、BLE経由でスマートフォンに同期、その後クラウドにアップロードされるバッチ処理フローである。

---

## 6. 話者ダイアライゼーション：ボイスプリント登録と未解決の課題

### ダイアライゼーション手法

Limitlessは**埋め込みベースのダイアライゼーション**を採用しており、オンボーディング時にユーザーが**20秒間の音声サンプル**を録音してボイスプリントキャリブレーションを行う。公式サイトには「**20秒の音声をラベリングするだけで、今後の会話で自動認識**」と記載されている。このワークフローから、**ECAPA-TDNN、ResNet系、またはWeSpeaker系の話者埋め込みモデル**を使用して固定長ベクトルを抽出し、コサイン類似度で新規音声セグメントと照合していることがほぼ確実である。

求人情報でダイアライゼーションが明示的にR&Dフォーカスとして挙げられていること、およびpyannote.audioが支配的なオープンソースフレームワーク（月間4,500万ダウンロード）であることから、pyannote系のパイプライン（VAD → 話者セグメンテーション → 埋め込み抽出 → クラスタリング）を使用している可能性がある。ただし、直接的な確認はない。

### 品質問題：クロスセッション一貫性の困難

ユーザーフィードバックフォーラム（feedback.limitless.ai）では、**深刻なダイアライゼーション問題**が報告されている：

- 「複数回ラベリングした人物を識別できない。更新した日だけ機能する」
- 「他の話者の声を自分のものと誤認識し、結論や洞察が損なわれる」
- 「翌日になると人物を忘れているようだ」

これは**クロスセッション話者一貫性**が本番環境で未解決であることを示している。環境変動（部屋、背景騒音）、話者の音声変動（疲労、感情）、埋め込みドリフトなど、この問題は業界全体の未解決課題である。最良のプラクティスとしては、複数の登録サンプルの保存、埋め込み平均化/正規化、信頼度閾値の設定とフォールバックとしての手動ラベリングが挙げられる。

---

## 7. トピックセグメンテーション：無音検出からLLM構造化まで

### Limitlessのセグメンテーション手法

Limitlessは具体的なアルゴリズムを公開していないが、API構造とユーザーフィードバックから三層のセグメンテーション戦略が推定される。

**第1層（粗粒度）：会話境界の検出。** 主に**無音期間（VADに基づくExtended Silence）**による分割である。App Storeレビュー（2025年10月）に「背景で行われるセグメンテーションがもっとクリーンであるべき…一つの会話が複数ブロックに分割されることがある」との報告があり、これは無音ベースセグメンテーションが会話中の長いポーズを誤検出する典型的な問題パターンである。デスクトップアプリ経由の会議については、**カレンダーイベントの開始/終了時刻**がセグメンテーション境界として使用される。

**第2層（細粒度）：トピック構造化。** API仕様で各ライフログエントリが`heading1` → `heading2` → `blockquote`の階層構造を持つことが確認されている。これは**LLMによるポストプロセッシング**で、トランスクリプトをトピック別に構造化していることを示唆する。LLMがトランスクリプト全体を受け取り、トピックヘディングの生成と話者発言のブロッククォート化を行っていると推定される。

**第3層（手動）：ユーザーブックマーク。** ペンダントのタップ操作でモーメントをフラグ付けできる。

### 最先端のトピックセグメンテーション手法

類似システムの実装に最も適したアプローチは以下の通りである：

- **DialSTART**（Gao et al., SIGIR 2023）：教師なし対話トピックセグメンテーションのSOTA。近傍発話マッチング（NUM）と擬似セグメンテーションでトピック認識発話表現を学習する
- **発話ペアコヒーレンススコアリング**（SIGdial 2021）：BERTのNSPをファインチューンし、コヒーレンススコアにTextTilingを適用してトピック境界を検出
- **LLMベースセグメンテーション**：GPT-4/Claudeへの直接プロンプティングでトピック境界を識別。最高品質だがコスト高
- **SBERTペアワイズ類似度行列**：文埋め込みのコサイン類似度マトリクスを構築し、深度スコアやコントラスティブ手法で境界検出

実用的には、**LLMベースのセグメンテーション＋構造化出力**がLimitless相当の品質を最も簡単に実現できる手法である。コスト面ではSBERT + TextTilingの組み合わせが効率的である。

---

## 8. 要約エンジン：マルチLLM構成可能ルーティング

Limitlessは**複数のLLMプロバイダーを構成可能なルーティング**で使用している。Amazon製品リスティングには「**GPT-5、Claude、Gemini**を含む構成可能なモデルルーティング」と記載されている。「Confidential Cloud」アーキテクチャでは「関連データのみ」が「LLMパートナー（複数形）」に転送されると説明されており、複数のプロバイダーを同時に活用していることが確認される。

生成される要約は以下の構造化出力を含む：

- **アクションアイテム**（責任者の自動識別付き）
- **主要な決定事項**と根拠
- **優先事項と課題の要約**
- **日次サマリー**（前日の全会話を集約、翌朝プッシュ通知）
- **事前ミーティング準備ブリーフ**（Gmail、Googleカレンダー、過去の会議から生成）

Skyworkのレビューでは「約1時間後にアプリを確認すると、完全なタイムスタンプ付きトランスクリプトと簡潔な要約があり、**3つの重要な決定と5つのアクションアイテム**が正しくハイライトされ、各担当者まで提案されていた」と報告されている。

### Confidential Cloudとセキュリティ

Dan Sirokerは「雇用主、ソフトウェアプロバイダー、政府は、召喚状があっても許可なしにデータを復号できない」と主張し、**Leviathan Security Group**による第三者監査を受けたと述べている。技術的には**ハードウェアTEE（Trusted Execution Environment）**、おそらくAMD SEVまたはIntel TDXベースのConfidential VMを使用していると推定される。

### 検索機能

検索機能は**ハイブリッド検索**（キーワード＋セマンティック検索）を実装しており、求人情報からは**埋め込み＋RAG（Retrieval-Augmented Generation）**パイプラインの使用が確認されている。

---

## 9. リバースエンジニアリングと知的財産の実態

### Kevin Chenによる逆解析（2022年、Rewind時代）

2022年12月の逆解析で判明したRewindアプリの技術スタック：

- **ASR**: whisper.cpp（ggml-base.en.bin）
- **画面キャプチャ**: 2秒間隔PNG → FFmpeg libx264でH.264動画化（0.5fps、約5分チャンク）
- **OCR**: Apple VisionKit
- **データベース**: SQLCipher暗号化SQLite + FTS4全文検索
- **スキーマ**: `transcript_word`テーブルに単語単位の`timeOffset`、`duration`、`speechSource`

すべて既製品の組み合わせであり、独自MLコンポーネントは確認されなかった。

### Omiプロジェクトによるペンダント逆解析

Metaによる買収後、オープンソースプロジェクト**Omi（旧Friend、Based Hardware社）** がLimitless PendantのBLEプロトコルをリバースエンジニアリングし、自社アプリへのサポートを追加した。これは公開されている唯一のBLEプロトコルレベルの逆解析事例である。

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

### 「独自技術ゼロ」という内部者の証言

Hacker Newsでの匿名コメント（2025年12月、jonaguiar2）は以下のように述べている：

> 「そこで働く2人を知っている。独自技術はゼロだ。ハードウェアは標準的なマイクとBluetooth。アプリは録音をGPTとClaude APIに送っているだけ。事業成長の失敗を良い出口に見せかけるためのリップコードだ。」

この主張は検証不能だが、以下の事実と一致する：

- **特許未申請**：Dan SirokerのJustia特許プロファイルには前会社Optimizely関連の特許のみ。Rewind AI/Limitless AI名義の音声認識・ダイアライゼーション・ライフログ関連特許は**一切発見されなかった**
- **Kevin Chenの2022年逆解析**：使用技術はすべて既製品（whisper.cpp、Apple VisionKit OCR、FFmpeg、SQLCipher、SQLite FTS4）
- **Omiによるペンダントの逆解析成功**：Omiチームがペンダントの**BLEプロトコルを解読**し、Omiアプリとのペアリングに成功。ファクトリーリセットしたLimitlessペンダントをOmiのオープンソースAIスタックで使用可能

これらの証拠から、Limitlessの価値は**独自ML技術ではなく、製品統合の質と使い勝手**にあったと結論づけられる。Metaによる買収は主にチーム（特にウェアラブルAI経験者のJay Hickey等）のアクイハイアーであった可能性が高い。

---

## 10. Meta買収とRay-Ban Metaのアーキテクチャ的示唆

### 買収とハードウェア終了

**2025年12月5日**、MetaがLimitless AI（旧Rewind AI）を買収。財務条件は非公開。買収と同時にペンダントの新規販売は即座に停止。既存ユーザーには1年以上のサポートと無料プラン（Unlimited Plan）が提供された。EU、英国、ブラジル、中国など複数地域ではサービス自体が2025年12月19日に終了。

Dan Sirokerの声明：「Meta recently announced a new vision to bring personal superintelligence to everyone and a key part of that vision is building incredible AI-enabled wearables. We share this vision and we'll be joining Meta to bring this shared vision to life.」チームはReality Labsのウェアラブル部門に合流した。

業界分析では「Meta's acquisition signals the death of the category and that the future AI pendant experiences will live inside glasses, earbuds, watches, and phones」（Sacra）と評価されている。

### Ray-Ban Metaから学ぶBLE設計思想

Jay HickeyがMeta時代に構築したRay-Ban Storiesのコンパニオンアプリは、**BLE + Wi-Fi Directのハイブリッドアーキテクチャ**を採用していた。BLEはペアリング・制御・低帯域通信に、Wi-Fi Directは写真・動画などの大容量メディア転送とファームウェアアップデートに使用される。「When importing captures or installing firmware updates, the app will connect directly to your glasses' temporary Wi-Fi network」という設計は、BLEの帯域制限を現実的に回避する手法である。

Limitless PendantもBLE + Wi-Fiの両方をサポートしている（FCC申請で確認済み）。音声データの日常的なオフロードにはBLEを使用し、ファームウェアアップデートや大量データ転送にはWi-Fiを使用していると考えられる。

---

## 11. オープンソース代替システムの技術比較

### Omi（旧Friend）：最も近い完全OSS代替

GitHubで最も活発なオープンソースAIウェアラブルプロジェクトであり、約30万以上のユーザーを持つ。アーキテクチャはLimitlessと極めて類似している。

- **ASR**：Deepgram（クラウドAPI）、代替としてSpeechmatics、Soniox
- **VAD**：Silero VAD（GPU上）
- **ダイアライゼーション**：GPU上のダイアライザー（話者埋め込みベース）
- **バックエンド**：Python + FastAPI、Firebase（Firestore）、Pinecone（ベクトル検索）、Redis
- **リアルタイム通信**：Pusher（WebSocket）
- **モバイルアプリ**：Flutter（iOS/Android）
- **ファームウェア**：C言語（BLEウェアラブル）

ペンダント価格は**$89**（Limitlessの$99と同等）。完全オープンソースのため、ハードウェアファームウェア、モバイルアプリ、バックエンドすべてがフォーク・カスタマイズ可能である。

### WhisperX：ASR + ダイアライゼーション統合パイプライン

**GitHubスター数20,900以上**の主要プロジェクトで、以下を統合：

- **ASR**：faster-whisper（CTranslate2バックエンド、OpenAI Whisperの**4倍高速**）
- **ダイアライゼーション**：pyannote-audio
- **強制アライメント**：音素ベースの単語レベルタイムスタンプ
- **VAD前処理**：ハルシネーション低減
- **セグメンテーション**：NLTK文分割

**処理速度**はバッチ推論で**60-70倍リアルタイム**。ダイアライゼーションは60分音声で約8.5分（RTX A6000上）。約5%のテキストが誤った話者に帰属するという精度課題がある。

### pyannote.audio 4.0：業界標準のダイアライゼーション

月間**4,500万HuggingFaceダウンロード**を誇る支配的フレームワーク。最新バージョンの性能：

| データセット | Legacy 3.1 | community-1（OSS） | precision-2（有料） |
|------------|-----------|-------------------|-------------------|
| AMI（IHM） | 18.8% DER | 17.0% | 12.9% |
| AMI（SDM） | 22.7% | 19.9% | 15.6% |
| AliMeeting | 24.5% | 20.3% | 15.2% |

新しい「exclusive」モードでは、任意の時点で一人の話者のみアクティブとし、STTアライメントを簡素化している。

### その他の注目プロジェクト

- **Scriberr**：WhisperXベースのセルフホスト型音声書き起こしプラットフォーム。Plaudのクラウド依存に不満を持つ開発者が作成。Docker展開可能
- **Meetily**（7,000+スター）：100%ローカル処理。Whisper.cpp + Ollama。Zoom/Teams/Google Meet対応
- **Rev Reverb**：200,000時間の人手書き起こしデータで訓練されたASRモデル＋26,000時間でファインチューンしたpyannoteダイアライゼーション。非商用ライセンス
- **NVIDIA NeMo Sortformer**：エンドツーエンドTransformerエンコーダによるダイアライゼーション。到着時間順で話者ラベルを直接予測、最大4話者対応

### 商用比較

| 機能 | Limitless | Omi | Bee AI | Plaud | Otter.ai |
|------|-----------|-----|--------|-------|----------|
| OSS | ✗ | **✓** | ✗ | ✗ | ✗ |
| リアルタイム | 準（～1h遅延） | ✓ | ✓ | ✗（バッチ） | ✓ |
| ASR | Whisper系（推定） | Deepgram | 自社ホスト | GPT-5.2/Claude | 独自 |
| 対応言語 | 33+ | 多言語 | 40 | **112** | 英語のみ |
| バッテリー | 6-10h実使用 | 類似 | **7日間** | 20h連続 | N/A |

### 最新ASRモデルの性能比較（2025-2026年）

| モデル | WER | RTF倍速 | パラメータ | 最適用途 |
|--------|-----|---------|-----------|---------|
| NVIDIA Canary Qwen 2.5B | 5.63% | 418x | 2.5B | 最高精度 |
| IBM Granite Speech 3.3 8B | 5.85% | - | 8B | ノイズ耐性 |
| Whisper Large-v3 | ~6.4% | 68.6x | 1.55B | 多言語ベースライン |
| Whisper Large-v3 Turbo | ~6.5% | ~370x | ~0.8B | 速度＋多言語 |
| NVIDIA Parakeet TDT 0.6B | ~6.7% | 2,000x+ | 0.6B | リアルタイム/ストリーミング |

---

## 12. 同種デバイス開発者への実装推奨事項

本調査から導出される、BLEオーディオウェアラブル＋ライフログパイプラインの設計パターンを以下に整理する。

### BLE同期アーキテクチャ

**Store-and-Forward設計の採用は必須である。** リアルタイムBLEストリーミングはiOSのバックグラウンド制約（10秒のタスク処理制限、サスペンション）と根本的に相性が悪い。Limitless方式のように、デバイス側でVAD付き録音→ローカルフラッシュ保存→BLE接続時に自動オフロードの3ステップが、iOSの制約下で最も信頼性の高いアプローチとなる。Opus 16kbpsで圧縮すれば256MBフラッシュに35時間保存でき、L2CAP CoC 60KB/sで1時間分が約2分で転送完了する。

**GATTノーティフィケーションによるアプリ起動は不可欠。** L2CAP CoCは高スループットだがサスペンド状態のアプリを起動できない。ペリフェラル（ペンダント）側からGATTノーティフィケーションを送信してアプリを起動し、その後L2CAP CoCでバルク転送に切り替えるハイブリッド方式が推奨される。あるいはGATTノーティフィケーション単独で、大きなMTU（512バイト以上交渉可能）を活用する方式も実用的である。

**CoreBluetooth State Restorationの実装は生命線。** `CBCentralManagerOptionRestoreIdentifierKey`を使用し、アプリターミネート後もBLEイベントでシステムがアプリを再起動できるようにする。ただしユーザーの強制終了（スワイプアップ）後は機能しないため、ユーザーへの教育（「アプリを強制終了しないでください」）も設計の一部となる。Limitlessのヘルプセンターでも「ensure you have the Limitless app running in the background」と繰り返し強調されている。

**iOS 18のAccessorySetupKit採用を強く推奨する。** Bluetoothパーミッションプロンプトの回避、ワンタップペアリング、プログラマティックなボンド管理により、ユーザー体験が劇的に改善される。Limitlessが iOS 18を最低要件としたのはこのフレームワークが理由である可能性が極めて高い。

**ペリフェラルのアドバタイズメントパケットにサービスUUIDを含めること。** iOSバックグラウンドスキャンではScan Responseパケットのサービスは検出されない。サービスUUIDは31バイトのアドバタイズメントパケット内に収める必要がある。

### ライフログパイプラインアーキテクチャ

以上の分析に基づく推奨パイプラインアーキテクチャを3パターン提示する。

**パターンA：クラウド依存型（最高品質）**

```
音声キャプチャ（BLEウェアラブル or マイク）
  → Silero VAD（音声検出）
  → Deepgram Nova-3 or AssemblyAI Universal-2（ストリーミングSTT + ダイアライゼーション）
  → GPT-4o / Claude（トピックセグメンテーション + 要約）
  → Pinecone / Qdrant（ベクトルDB、セマンティック検索）
  → PostgreSQL（メタデータ、全文検索）
```

**パターンB：ハイブリッド型（品質とコストのバランス）**

```
音声キャプチャ
  → Silero VAD（ローカル）
  → faster-whisper large-v3-turbo（ローカルASR、INT8量子化）
  → pyannote community-1（ローカルダイアライゼーション）
  → Claude / GPT-4o（クラウドLLMで要約・セグメンテーション）
  → SQLite + ChromaDB（ローカルストレージ + ベクトル検索）
```

**パターンC：完全ローカル型（最大プライバシー）**

```
音声キャプチャ
  → Silero VAD
  → faster-whisper or NVIDIA Parakeet TDT 0.6B（ローカルASR）
  → pyannote community-1（ローカルダイアライゼーション）
  → Ollama + Llama 3.3 / Mistral（ローカルLLM要約）
  → LanceDB / ChromaDB（ローカルベクトルDB）
```

### 実装上の重要なトレードオフ

**レイテンシ vs 品質**：Limitlessのように回顧的バッチ処理（双方向モデル使用可能、高精度）とリアルタイム処理（因果的モデル、低遅延だが低精度）のどちらを優先するか。日常会話のライフログには1時間遅延は許容範囲内である。

**コスト vs 精度**：LLMベースのトピックセグメンテーションが最高品質だが、毎分の音声に対してAPI呼び出しが必要。SBERTベースのDialSTARTは低コストで十分な精度を提供する。

**プライバシー vs 能力**：完全ローカル処理（Microsoft Recall方式）はプライバシーを最大化するが、モデルサイズとGPUメモリに制約される。クラウド処理はより強力なモデルを使用可能だが、音声データの外部送信が必要になる。

**クロスセッション話者一貫性**：これが最重要課題であり、Limitless自身も解決できていなかった。WhisperX + pyannote community-1 + LLM要約のパイプラインBをベースに、ボイスプリント登録と埋め込み平均化を追加実装することで、Limitless同等かそれ以上の品質を達成できる可能性がある。NVIDIAのSortformerやparakeet.cppなど、ASR＋ダイアライゼーションを単一モデルで処理するエンドツーエンドアプローチも急速に進化しており、マルチステージパイプラインを将来的に不要にする可能性がある。

---

## 結論：解明された全体像と残る謎

本調査により、Limitless Pendantのエンドツーエンドアーキテクチャが明らかになった。

**解明された部分：**

- **3層Store-and-Forward構造**（ペンダント→iPhone→クラウド）による信頼性高いデータ同期
- **VADによるストレージ最適化** + **Opus圧縮**で256MBに35時間保存
- **HSMバック暗号化**によるオンデバイスセキュリティ
- **AccessorySetupKit + CoreBluetooth State Restoration**を組み合わせたiOS実装（推定）
- **Whisper系ASR** + **埋め込みベースダイアライゼーション** + **マルチLLM要約**のクラウドパイプライン
- **独自技術の不在**：すべて既製品の統合であり、特許は未申請

**非公開のまま残る技術詳細：**

- 具体的なGATTサービスUUID、L2CAP CoC使用の有無
- 正確なACKプロトコル/シーケンス番号方式、接続パラメータ（接続間隔、MTU交渉値）
- Confidential Cloud内の具体的なモデルバージョンとインフラ構成
- ダイアライゼーションの具体的なモデル（pyannoteベースか独自か）

OmiプロジェクトのGitHubリポジトリ（`BasedHardware/omi`）の`app/lib/services/devices/`配下、およびPR #3712（「Limitless offline sync」）のdiffが、BLEプロトコルの具体的なUUIDやパケットフォーマットを確認する最も確実な手段である。

HNでの内部関係者コメント「The hardware is just a standard microphone and bluetooth」が示す通り、革新は低レベルプロトコルではなく、**iOSバックグラウンド制約下での信頼性高いデータ同期のシステム設計**と、**ハードウェア暗号化＋VAD＋3層バッファ＋マルチLLMパイプラインの統合アーキテクチャ**にある。Limitlessの評価額3.5億ドルは、技術の独自性ではなく、パイプライン全体の統合品質、UX設計、ハードウェアのフォームファクター、そしてチームの経験値に対するものであった。
