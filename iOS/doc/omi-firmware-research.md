Omi SD Card Sync Protocol — 完全仕様

  BLE UUID

  ┌─────────────────────────────┬──────────────────────────────────────┐
  │            役割             │                 UUID                 │
  ├─────────────────────────────┼──────────────────────────────────────┤
  │ Storage Service             │ 30295780-4301-EABD-2904-2849ADFEAE43 │
  ├─────────────────────────────┼──────────────────────────────────────┤
  │ Data/Command (write+notify) │ 30295781-4301-EABD-2904-2849ADFEAE43 │
  ├─────────────────────────────┼──────────────────────────────────────┤
  │ Info/Read (read+notify)     │ 30295782-4301-EABD-2904-2849ADFEAE43 │
  └─────────────────────────────┴──────────────────────────────────────┘

  プロトコルフロー

  1. READ info char (30295782)
     → [totalBytes:u32le, syncedOffset:u32le, timerStart?:u32le]

  2. WRITE command char (30295781): 6 bytes
     [0x00, 0x01, offset_MSB, ..., offset_LSB]  ← READ command, file#1, offset big-endian

  3. RECEIVE 1-byte ACK notify (30295781)
     → 0x00 = success, 0x03/0x04/0x06 = error

  4. RECEIVE 440-byte data notifications (30295781)
     → TLV packed Opus frames: [len_byte][opus_data]... repeated
     → len=0xFF: timestamp marker (next 4 bytes = epoch LE)
     → len=0x00: padding, skip

  5. RECEIVE 1-byte end marker: value 100 (0x64) → transfer complete

  6. Heartbeat: app must write [50, 1] every 100 packets to checkpoint progress

  7. Erase: write [0x01, 0x01] after successful sync

  440 バイトブロックの内部構造

  [opus_len:u8][opus_frame:bytes]  ← 繰り返し
  [0xFF][epoch:u32le]              ← タイムスタンプマーカー (fw >= 3.0.16)
  [0x00]                           ← パディング（スキップ）

  ファームウェアの挙動

  - 接続中: リアルタイムストリーミング（Audio Service 経由）
  - 切断中: SD カードに Opus フレームを書き続ける（440 バイトセクタ単位）
  - 同期中: storage_is_on = true で SD 書き込みを一時停止し、読み出し専用に
  - 切断時: 現在の offset を /SD:/info.txt に保存 → 次回再開可能

  結論: プロトコルは単純な command-response + notification stream。Flutter 実装は 1650 行だが、本質的なロジックは iOS
  の Combine パイプラインで遥かにコンパクトに書ける。次は実装設計に入るか？