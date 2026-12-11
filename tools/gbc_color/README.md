# GBC color LUT for Chromatic

LCDパネル出力の「色補正」を、プリセットから生成するLUTパイプラインに置き換える改造です。

## 仕組み

```
コア出力 RGB555 ─(フレームブレンド)→ 6bit/ch (0..62) ─(OSD合成)→ pixel_enhance
  → [1] degamma ROM   64×12bit   各chをリニア光 0..4095 へ（pixel_enhance 内）
        ディザ解除 / MLAA のブレンドもこのリニア値のまま行う
  → [2] 3×3 行列      Q3.10      彩度・LCD風の色混ざり・ホワイトバランス・明るさ
  → [3] >>>10, clamp  0..4095
  → [4] encode ROM    4096×6bit  パネル(ST7785, RGB666)のコード値へ（R/G/Bで1個を共有）
```

見た目の違いは2つのROMと行列の中身だけで決まります。新しい「見た目」を作るときはスクリプトを
再実行するだけで、RTLの構造は変わりません。

- 本体の設定メニューの「色補正」ON → LUT、OFF → 従来通りの無補正
- USBキャプチャ(UVC)側の色補正は変更していません
- OSD/バッテリー/タイマーのオーバーレイは pixel_enhance の手前で合成するので、遅延は自動的に揃います
  （そのぶん OSD の色も色補正されます）
- ディザ解除・MLAA（`pixel_enhance.v`）については `tools/dedither/README.md` の
  「Hardware (pixel_enhance)」を参照してください

## 使い方

```sh
python3 tools/gbc_color/gen_color_lut.py --list                 # プリセット一覧
python3 tools/gbc_color/gen_color_lut.py --preset balanced      # RTL 生成
tools/gbc_color/verify.sh balanced                              # 全262144入力でRTLとモデルを照合（リニア入力）
python3 tools/gbc_color/gen_color_lut.py --preview tools/gbc_color/preview \
        --image my_screenshot.png                               # プリセット比較画像
```

プレビューはRTLと完全に同じ整数演算をしたうえで、パネルの値を8bitに伸ばしてPNGにしています。
PCモニタとChromaticのパネルではガンマや色域が違うため、最終判断は実機で行ってください。
`--image` には自分で撮ったスクリーンショット（160×144推奨）を渡せます。

独自プリセットを作るときは、`PRESETS` に1つ追加してください。各パラメータの意味は次の通りです。

| パラメータ | 意味 |
|---|---|
| `in_gamma`   | 入力をリニア化するガンマ。大きいほど中間調が締まる |
| `out_gamma`  | パネルのガンマ（推定値 2.2）|
| `lcd_mix`    | 0 = 色混ざりなし、1 = GBC液晶風の行列 |
| `saturation` | リニア光での彩度（1.0 = そのまま）|
| `white`      | R,G,Bゲイン（ホワイトバランス）|
| `brightness` | 全体ゲイン |

## ビルド上の注意（未検証の点）

- Gowin EDAでの合成と実機での動作は未確認です。iverilogでのシミュレーションのみ通しています。
- `evt1_x2.gprj` に `gbc_color_lut.v` を追加済みです。
- encode ROM（4096×6）は R/G/B で1個を時分割で共有し、BSRAM 推論を想定しています（`syn_romstyle = "block_rom"`、2ブロック程度）。
  そのため入力の valid は4クロック以上の間隔が必要です（GBのドットは4クロック間隔）。
  LUTロジックに展開されてリソースが溢れる場合は、Gowin IPの pROM で置き換えてください。
- 乗算は 13×14bit の定数乗算が9個です（hClk ≈ 16.8MHz なのでタイミングには余裕があるはずです）。
