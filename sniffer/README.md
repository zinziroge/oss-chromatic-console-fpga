# Chromatic カートリッジバス スニファー

公式 FPGA ファーム (chromatic_fpga) の USB-C 出力を、画面の UVC 映像から
**カートリッジバスの記録** に差し替えたもの。PC 側には記録ツールと波形ビューワーがある。

```
カートリッジバス ──> bus_sniffer.v ──> USB (CDC, EP3 IN) ──> PC: gbsniff_viewer.py
 A, D, CLK, CS, RD, WR, DIR      変化点だけを記録            COM ポートとして見える
```

![キャプチャ回路のブロック図](docs/capture_circuit.svg)

ブロック図: [SVG](docs/capture_circuit.svg) / [PNG](docs/capture_circuit.png)

## ファームの変更点

| ファイル | 変更 |
|---|---|
| `esp32t/src/rtl/SNIFF/bus_sniffer.v` | 新規。バスの変化を記録し、USB パケットにして送る |
| `esp32t/src/rtl/USB/USBUVCUART/usbuvcuart_top.v` | UVC 映像の経路を外し、CDC の EP3 IN に bus_sniffer をつないだ |
| `usb_video/usb_descriptor_video.v` ほか | ディスクリプタから UVC を削除 (残りは UAC と CDC) |
| `sync_fifo/usb_fifo.v` | EP3 IN のバッファを外した (bus_sniffer が自前で持つ) |
| `esp32t/src/top.v` | `core_cart_*` 信号をスニファーへ配線 |

- 記録は hClk (16.777216 MHz, 約 59.6 ns) ごとのサンプリング。
- バスの記録は同時に動いているゲームの邪魔をしない。読み取るだけ。
- FIFO があふれたときは捨てたことを記録に残す。ビューワーではその区間を赤い帯で示す。

### ビルド

```
cd esp32t
C:\Gowin\Gowin_V1.9.12.04_x64\IDE\bin\gw_sh.exe build.tcl
```

出力は `esp32t/impl/pnr/evt1_x2.fs`。ロジック使用率 67%、BSRAM 48/56 で、全クロックがタイミングを満たす。

### 書き込み (JTAG)

```
openFPGALoader --cable gwu2x --write-flash --reset esp32t/impl/pnr/evt1_x2.fs
```

公式ファームに戻すときは、公式の `.fs` を同じコマンドで書く。

## PC 側ツール (`sniffer/tools`)

Python 3 が必要。USB から記録するには `pip install pyserial` も入れる。

| コマンド | 内容 |
|---|---|
| `python gbsniff_viewer.py [file.gbs]` | 波形ビューワー。記録もここからできる |
| `python gbsniff_capture.py out.gbs [秒] [--port COMx]` | コマンドラインで記録する |
| `python gbsniff.py info file.gbs` | 記録の概要を表示 |
| `python gbsniff.py dump file.gbs [N]` | 先頭 N 件の変化を表示 |
| `python gbsniff.py vcd file.gbs out.vcd` | GTKWave / PulseView 用の VCD に変換 |
| `python gbsniff.py demo demo.gbs [ms]` | 動作確認用の作り物の記録を作る |

### ビューワーの操作

- **記録**: ポートを選んで「● 記録開始」を押す。止めると `tools/captures/capture_*.gbs` に保存して開く。Chromatic のポートは VID 0x374E で、自動で選ばれる。
- **範囲を拡大**: 波形の上を左ドラッグして範囲を選ぶと、その範囲を拡大表示する。「戻る」または `BackSpace` で拡大前に戻る。
- **ズーム**: ホイール、`+` / `-` キー。「全体」または `Home` で全体表示。
- **スクロール**: 中ボタン (ホイール押し込み) でドラッグ、Shift+ホイール、`←` / `→` キー。
- **カーソル C1 / C2**:
  - 左クリックで C1 (赤)、右クリックで C2 (青) を置く。置いたカーソルの線はドラッグで動かせる。
  - 「吸着」がオンのときは、近くにある信号の変化点 (6 画素以内) に吸い付く。
  - 下の欄に、C1 と C2 の時刻とその時点の値、時間差 Δ、1/Δ (周波数)、その間のバスサイクル数が出る。
  - 「C1-C2」ボタンで、2 本のカーソルの間を拡大表示する。
- **アクセス一覧**: 右のリストに、表示中の範囲のバスサイクル (CLK の立ち上がりで区切る) ごとに R/W と A、D が並ぶ。値はサイクルの終わりの直前のもの。実機の /RD はほぼずっと Low で、書き込みのときだけ High になる。クリックするとそこへ移動する。
- **検索**: アドレスを 16 進で入れる。`2000` のような 1 つの値か、`A000-BFFF` のような範囲。R / W / R/W を選び、◀ ▶ で前後のアクセスへ飛ぶ。
- **出力**: 開いている記録を「名前を付けて保存」「VCD 出力」で書き出せる。

## ストリーム形式

リトルエンディアン。1 tick = 1 / 16.777216 MHz。

- **通常レコード**: `H[15:0]`、続いて `H[15]` が 1 なら `A[15:0]`、`H[14]` が 1 なら `D[7:0]`。
  - `H[13:9]` = {CLK, CS, RD, WR, DIR}。
  - `H[8:0]` = 前のレコードからの tick 数 (1..511)。511 tick の間何も変わらなければ、時間を進めるだけのレコードが出る。
- **特殊レコード**: `H = 0x0000` のあと、種別 1 バイトと 4 バイト。
  - `'S' "GBS1"`: 記録開始。
  - `'O' lost[31:0]`: FIFO があふれて lost tick 分を捨てた。
  - どちらの後も、最初のレコードは A と D を含む。
- **USB コマンド** (EP3 OUT、COM ポートへの書き込み): `S` で開始、`P` で停止。

## 制限

- UVC (USB への画面出力) は使えなくなる。
- ESP32 の USB-UART ブリッジも止めているので、ModRetro の更新ツールなど ESP32 と USB で通信するものは動かない。COM ポートを開いても ESP32 はリセットされない。
- 必要な帯域はバスの動き次第。GB らしい連続アクセスでは約 14.5 MB/s になる。PC が追いつかないと FIFO があふれ、赤い帯の区間が記録から抜ける。
- D はバスに実際に乗っている値。DIR=1 のときはカートリッジが出した値、それ以外は FPGA が出した値。

## 検証 (`sniffer/sim`)

`run_sim.sh [FIFO_ASIZE STALLS RUN_US STALL_MASK]` は iverilog で bus_sniffer と USB FIFO を動かし、出てきたストリームを解読して、実際のバスの変化と 1 件ずつ照らし合わせる。

- 模擬 USB コントローラは、ときどきパケットの再送やホストの停止を起こす。
- 結果: 変化 16,113 件で抜けは 0。停止を多くしたケースでは、あふれの記録が正しく入ることを確認した。
- この検証で、`sync_tx_pkt_fifo` の再送時の不具合 (2 バイト目が化ける) が見つかった。共有ファイルは変更せず、修正版の `sniff_tx_pkt_fifo` を bus_sniffer.v の中に持たせた。
