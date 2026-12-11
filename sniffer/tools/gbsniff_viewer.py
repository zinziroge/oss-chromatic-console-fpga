#!/usr/bin/env python3
"""Chromatic カートリッジバス 波形ビューワー

  python gbsniff_viewer.py [capture.gbs]

  - 「記録開始」で Chromatic (スニファー版ファーム) から受信してファイルに保存し、止めると表示する
  - 左ドラッグ: 範囲を選んで拡大 / 「戻る」・BackSpace: 拡大前に戻る / ホイール: ズーム
  - 中ボタンドラッグ・Shift+ホイール・←→: 移動
  - 左クリック: カーソル C1 / 右クリック: カーソル C2 (近くの信号の変化点に吸い付く)
    カーソルの線はドラッグで動かせる。下の行に C1, C2 の値と時間差 Δ が出る
  - 右側の一覧は表示範囲内のアクセス (CLK で区切ったバスサイクルごと)。行をクリックするとそこへ移動
  - 「検索」でアドレス (例: 2000, A000-BFFF) へのアクセスを前後に探す
必要なもの: Python 3 (tkinter 付き)。記録には pip install pyserial
"""
import bisect
import os
import shutil
import sys
import threading
import time
import tkinter as tk
from array import array
from tkinter import filedialog, messagebox, ttk

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
import gbsniff  # noqa: E402

TICK_NS = gbsniff.TICK_NS
FANOUT = 16
# ctrl のビット位置 (H[13:9] = {CLK, CS, RD, WR, DIR})
BIT = {"CLK": 4, "CS": 3, "RD": 2, "WR": 1, "DIR": 0}
DIGITAL = ["CLK", "CS", "RD", "WR", "DIR"]
BUSES = ["A", "D"]
LANES = DIGITAL + BUSES
TOG_A, TOG_D = 1 << 5, 1 << 6

COL_BG, COL_GRID, COL_SIG, COL_BUS, COL_TXT = "#14161a", "#2a2e36", "#5ce08a", "#e0c35c", "#d8dce4"
COL_CUR, COL_MARK, COL_GAP, COL_BUSY = "#ff5c5c", "#5cb4ff", "#7a2a2a", "#8a8f99"
COL_SEL = "#3a6ea8"
SNAP_PX = 6          # クリック位置からこの画素数以内の変化点にカーソルを吸い付ける
GRAB_PX = 4          # カーソル線からこの画素数以内でドラッグするとカーソルを動かす


class Model:
    """Capture に、ズームアウト表示用の「どの信号が変わったか」の要約を足したもの。"""

    def __init__(self, cap, progress=None):
        self.cap = cap
        n = len(cap)
        t, a, d, c = cap.t, cap.a, cap.d, cap.c
        tog = array("B", bytes(n))
        acc_t, acc_i, acc_w = array("q"), array("l"), array("B")
        CLK, WR = 1 << BIT["CLK"], 1 << BIT["WR"]
        # アクセス = バスサイクル 1 回 (CLK の立ち上がりから次の立ち上がりまで)。
        # 実機の /RD はほぼずっと Low なので、RD の端ではなく CLK で区切る。
        # 値はサイクルが終わる直前 (次の立ち上がりの 1 つ前の変化点) のもの。
        # サイクル中に WR が Low になったら書き込み。記録の抜けをまたぐサイクルは捨てる。
        gap_ends = sorted(g[1] for g in cap.gaps)
        gk = 0
        started = False
        wr_seen = False
        for i in range(1, n):
            ci = c[i]
            x = ci ^ c[i - 1]
            if a[i] != a[i - 1]:
                x |= TOG_A
            if d[i] != d[i - 1]:
                x |= TOG_D
            tog[i] = x
            ti = t[i]
            if gk < len(gap_ends) and ti >= gap_ends[gk]:
                while gk < len(gap_ends) and ti >= gap_ends[gk]:
                    gk += 1
                started = False
            if x & ci & CLK:
                if started:
                    acc_t.append(ti); acc_i.append(i - 1); acc_w.append(1 if wr_seen else 0)
                started, wr_seen = True, False
            if not ci & WR:
                wr_seen = True
            if progress and (i & 0xFFFFF) == 0:
                progress(i / n)
        self.tog = tog
        self.levels = [(1, tog)]
        prev, size = tog, 1
        while len(prev) > FANOUT:
            size *= FANOUT
            lv = array("B", bytes((len(prev) + FANOUT - 1) // FANOUT))
            for j in range(len(lv)):
                m = 0
                for x in prev[j * FANOUT:(j + 1) * FANOUT]:
                    m |= x
                lv[j] = m
            self.levels.append((size, lv))
            prev = lv
        self.acc_t, self.acc_i, self.acc_w = acc_t, acc_i, acc_w

    def range_or(self, lo, hi):
        """tog[lo:hi] の OR (端は 1 ブロックぶん広めに見ることがある: 表示用なので十分)。"""
        n = hi - lo
        if n <= 0:
            return 0
        k = 0
        while k + 1 < len(self.levels) and self.levels[k + 1][0] * 4 <= n:
            k += 1
        size, lv = self.levels[k]
        m = 0
        for x in lv[lo // size:(hi - 1) // size + 1]:
            m |= x
        return m


def fmt_hz(hz):
    for unit, name in ((1e9, "GHz"), (1e6, "MHz"), (1e3, "kHz")):
        if hz >= unit:
            return f"{hz / unit:.4g} {name}"
    return f"{hz:.4g} Hz"


def nice_step(ns_min):
    step = 1.0
    while True:
        for f in (1, 2, 5):
            if step * f >= ns_min:
                return step * f
        step *= 10


def fmt_ns(ns, res=None):
    """res (ns) を渡すと、その刻みが読み取れる桁数まで出す (目盛り用)。"""
    a = abs(ns)
    unit, name = (1, "ns") if a < 1e3 else (1e3, "us") if a < 1e6 else (1e6, "ms") if a < 1e9 else (1e9, "s")
    if res is None:
        dec = {"ns": 0, "us": 3, "ms": 3, "s": 4}[name]
    else:
        dec = 0
        while dec < 9 and unit / 10 ** dec > res * 1.0001:
            dec += 1
    txt = f"{ns / unit:.{dec}f} {name}"
    return txt.replace(".000 ", " ") if name == "us" and res is None else txt


class Viewer:
    LABEL_W = 64
    RULER_H = 26
    LANE_H = 30

    def __init__(self, root, path=None):
        self.root = root
        root.title("Chromatic バス波形ビューワー")
        root.geometry("1250x600")
        self.model = None
        self.path = None
        self.t0, self.scale = 0.0, 1.0          # 左端の tick, 1 画素あたりの tick
        self.cursor = None                      # C1 (tick)
        self.cursor2 = None                     # C2 (tick)
        self.rec = None
        self._drag = None                       # 左ドラッグ中: ("sel", x0) / ("cur", 1 or 2)
        self._pan = None                        # 中ボタンドラッグ中: (x0, t0)
        self.history = []                       # 拡大前の (t0, scale)

        self._build_ui()
        if path:
            root.after(100, lambda: self.load(path))

    # ------------------------------------------------------------------ UI
    def _build_ui(self):
        top = ttk.Frame(self.root, padding=4)
        top.pack(side=tk.TOP, fill=tk.X)
        ttk.Button(top, text="開く", command=self.on_open).pack(side=tk.LEFT)
        ttk.Button(top, text="名前を付けて保存", command=self.on_save).pack(side=tk.LEFT, padx=2)
        ttk.Button(top, text="VCD 出力", command=self.on_vcd).pack(side=tk.LEFT, padx=2)
        ttk.Separator(top, orient=tk.VERTICAL).pack(side=tk.LEFT, fill=tk.Y, padx=6)
        ttk.Label(top, text="ポート").pack(side=tk.LEFT)
        self.port_var = tk.StringVar()
        self.port_box = ttk.Combobox(top, textvariable=self.port_var, width=28, state="readonly")
        self.port_box.pack(side=tk.LEFT, padx=2)
        ttk.Button(top, text="↻", width=3, command=self.refresh_ports).pack(side=tk.LEFT)
        self.rec_btn = ttk.Button(top, text="● 記録開始", command=self.on_record)
        self.rec_btn.pack(side=tk.LEFT, padx=4)
        ttk.Separator(top, orient=tk.VERTICAL).pack(side=tk.LEFT, fill=tk.Y, padx=6)
        ttk.Button(top, text="全体", command=self.fit).pack(side=tk.LEFT)
        ttk.Button(top, text="＋", width=3, command=lambda: self.zoom(0.5)).pack(side=tk.LEFT)
        ttk.Button(top, text="－", width=3, command=lambda: self.zoom(2.0)).pack(side=tk.LEFT)
        ttk.Button(top, text="戻る", width=5, command=self.back).pack(side=tk.LEFT, padx=(2, 0))
        ttk.Button(top, text="C1-C2", width=6, command=self.zoom_cursors).pack(side=tk.LEFT, padx=2)
        self.snap_var = tk.BooleanVar(value=True)
        ttk.Checkbutton(top, text="吸着", variable=self.snap_var).pack(side=tk.LEFT)
        ttk.Separator(top, orient=tk.VERTICAL).pack(side=tk.LEFT, fill=tk.Y, padx=6)
        ttk.Label(top, text="検索 アドレス").pack(side=tk.LEFT)
        self.find_var = tk.StringVar()
        ttk.Entry(top, textvariable=self.find_var, width=11).pack(side=tk.LEFT, padx=2)
        self.find_kind = tk.StringVar(value="R/W")
        ttk.Combobox(top, textvariable=self.find_kind, values=["R/W", "R", "W"], width=4,
                     state="readonly").pack(side=tk.LEFT)
        ttk.Button(top, text="◀", width=3, command=lambda: self.find(-1)).pack(side=tk.LEFT, padx=(4, 0))
        ttk.Button(top, text="▶", width=3, command=lambda: self.find(1)).pack(side=tk.LEFT)

        body = ttk.PanedWindow(self.root, orient=tk.HORIZONTAL)
        body.pack(fill=tk.BOTH, expand=True)
        self.canvas = tk.Canvas(body, bg=COL_BG, highlightthickness=0, height=self.RULER_H + self.LANE_H * len(LANES) + 44)
        body.add(self.canvas, weight=4)
        right = ttk.Frame(body)
        body.add(right, weight=1)
        self.tree = ttk.Treeview(right, columns=("t", "rw", "a", "d"), show="headings", height=12)
        for col, txt, w in (("t", "時刻", 110), ("rw", "", 30), ("a", "アドレス", 70), ("d", "データ", 50)):
            self.tree.heading(col, text=txt)
            self.tree.column(col, width=w, anchor=tk.E if col == "t" else tk.CENTER, stretch=False)
        sb = ttk.Scrollbar(right, orient=tk.VERTICAL, command=self.tree.yview)
        self.tree.configure(yscrollcommand=sb.set)
        self.tree.pack(side=tk.LEFT, fill=tk.BOTH, expand=True)
        sb.pack(side=tk.LEFT, fill=tk.Y)
        self.tree.bind("<<TreeviewSelect>>", self.on_tree)

        self.status = tk.StringVar(value="ファイルを開くか、Chromatic をつないで「記録開始」")
        ttk.Label(self.root, textvariable=self.status, anchor=tk.W, padding=(6, 2)).pack(side=tk.BOTTOM, fill=tk.X)
        self.info = tk.StringVar()
        ttk.Label(self.root, textvariable=self.info, anchor=tk.W, padding=(6, 2),
                  font=("Consolas", 10)).pack(side=tk.BOTTOM, fill=tk.X)

        c = self.canvas
        c.bind("<Configure>", lambda e: self.redraw())
        c.bind("<MouseWheel>", self.on_wheel)
        c.bind("<Shift-MouseWheel>", self.on_shift_wheel)
        c.bind("<ButtonPress-1>", self.on_press)
        c.bind("<B1-Motion>", self.on_motion)
        c.bind("<ButtonRelease-1>", self.on_release)
        c.bind("<ButtonPress-3>", self.on_right)
        c.bind("<B3-Motion>", lambda e: self._move_cursor(2, e.x))
        c.bind("<ButtonPress-2>", self.on_pan_press)
        c.bind("<B2-Motion>", self.on_pan_motion)
        c.bind("<ButtonRelease-2>", lambda e: setattr(self, "_pan", None))
        c.bind("<Motion>", self.on_hover)
        self.root.bind("<BackSpace>", lambda e: self.back())
        self.root.bind("<Left>", lambda e: self.pan(-0.25))
        self.root.bind("<Right>", lambda e: self.pan(0.25))
        self.root.bind("<plus>", lambda e: self.zoom(0.5))
        self.root.bind("<minus>", lambda e: self.zoom(2.0))
        self.root.bind("<Home>", lambda e: self.fit())
        self.refresh_ports()

    # ------------------------------------------------------------- files
    def on_open(self):
        p = filedialog.askopenfilename(filetypes=[("スニファー記録", "*.gbs *.bin"), ("すべて", "*.*")])
        if p:
            self.load(p)

    def on_save(self):
        if not self.path:
            return
        p = filedialog.asksaveasfilename(defaultextension=".gbs", filetypes=[("スニファー記録", "*.gbs")])
        if p:
            shutil.copyfile(self.path, p)
            self.status.set(f"保存しました: {p}")

    def on_vcd(self):
        if not self.model:
            return
        p = filedialog.asksaveasfilename(defaultextension=".vcd", filetypes=[("VCD", "*.vcd")])
        if p:
            self.status.set("VCD を書いています...")
            self.root.update_idletasks()
            gbsniff.write_vcd(self.model.cap, p)
            self.status.set(f"VCD を書きました: {p}")

    def load(self, path):
        self.status.set(f"読み込み中: {path}")
        result = {}

        def work():
            try:
                cap = gbsniff.load(path)
                result["model"] = Model(cap, progress=lambda f: result.__setitem__("p", f))
            except Exception as e:  # noqa: BLE001
                result["err"] = e

        th = threading.Thread(target=work, daemon=True)
        th.start()

        def poll():
            if th.is_alive():
                if "p" in result:
                    self.status.set(f"読み込み中: {path}  {result['p'] * 100:.0f}%")
                self.root.after(100, poll)
                return
            if "err" in result:
                messagebox.showerror("読み込みエラー", str(result["err"]))
                return
            self.model, self.path = result["model"], path
            cap = self.model.cap
            self.root.title(f"Chromatic バス波形ビューワー - {os.path.basename(path)}")
            msg = (f"{os.path.basename(path)}: {cap.bytes:,} bytes, 変化 {len(cap):,} 回, "
                   f"アクセス {len(self.model.acc_t):,} 回, 長さ {fmt_ns(cap.end * TICK_NS)}")
            if cap.gaps:
                msg += f", 取りこぼし {len(cap.gaps)} か所 (赤い帯)"
            if cap.errors:
                msg += f", 解読エラー {len(cap.errors)}"
            if not len(cap):
                msg += "  (データがありません)"
            self.status.set(msg)
            self.cursor = self.cursor2 = None
            self.history.clear()
            self.fit()

        poll()

    # ------------------------------------------------------------ record
    def refresh_ports(self):
        try:
            import gbsniff_capture as gc
            ports = gc.list_ports()
        except ImportError:
            self.port_box["values"] = ["(pyserial が必要: pip install pyserial)"]
            return
        vals = [f"{dev}  {desc}" for dev, desc, _ in ports]
        self.port_box["values"] = vals
        pick = next((i for i, p in enumerate(ports) if p[2]), 0 if ports else None)
        if pick is not None:
            self.port_box.current(pick)

    def on_record(self):
        import gbsniff_capture as gc
        if self.rec and self.rec.running:
            self.rec.stop()
            self.rec_btn.configure(text="● 記録開始")
            if self.rec.error:
                messagebox.showerror("記録エラー", str(self.rec.error))
            self.load(self.rec.path)
            return
        sel = self.port_var.get().split()
        if not sel or not sel[0].upper().startswith("COM") and not sel[0].startswith("/dev"):
            messagebox.showwarning("ポート", "COM ポートを選んでください")
            return
        folder = os.path.join(os.path.dirname(os.path.abspath(__file__)), "captures")
        os.makedirs(folder, exist_ok=True)
        path = os.path.join(folder, time.strftime("capture_%Y%m%d_%H%M%S.gbs"))
        self.rec = gc.Recorder(sel[0], path)
        try:
            self.rec.start()
        except Exception as e:  # noqa: BLE001
            messagebox.showerror("記録エラー", f"{sel[0]} を開けません: {e}")
            self.rec = None
            return
        self.rec_btn.configure(text="■ 記録停止")
        self._rec_last = (time.time(), 0)
        self._rec_tick()

    def _rec_tick(self):
        rec = self.rec
        if not rec or not rec.running:
            return
        now = time.time()
        t_prev, b_prev = self._rec_last
        rate = (rec.bytes - b_prev) / max(now - t_prev, 1e-3) / 1e6
        self._rec_last = (now, rec.bytes)
        self.status.set(f"記録中 {now - rec.started:6.1f} s  {rec.bytes / 1e6:8.2f} MB  {rate:5.1f} MB/s  -> {rec.path}")
        self.root.after(500, self._rec_tick)

    # ------------------------------------------------------------- view
    def width(self):
        return max(self.canvas.winfo_width() - self.LABEL_W, 10)

    def fit(self):
        if not self.model or not len(self.model.cap):
            self.redraw()
            return
        cap = self.model.cap
        self.t0 = float(cap.t[0])
        self.scale = max((cap.end - cap.t[0]) / self.width() * 1.02, 0.05)
        self.redraw()

    def zoom(self, f, x=None):
        if x is None:
            x = self.width() / 2
        tx = self.t0 + x * self.scale
        self.scale = min(max(self.scale * f, 0.01), 1e12)
        self.t0 = tx - x * self.scale
        self.redraw()

    def pan(self, frac):
        self.t0 += frac * self.width() * self.scale
        self.redraw()

    def x_of(self, t):
        return self.LABEL_W + (t - self.t0) / self.scale

    def t_of(self, x):
        return self.t0 + (x - self.LABEL_W) * self.scale

    def on_wheel(self, e):
        self.zoom(0.8 if e.delta > 0 else 1.25, e.x - self.LABEL_W)

    def on_shift_wheel(self, e):
        self.pan(-0.1 if e.delta > 0 else 0.1)

    def push_view(self):
        self.history.append((self.t0, self.scale))
        del self.history[:-50]

    def back(self):
        if self.history:
            self.t0, self.scale = self.history.pop()
            self.redraw()

    def zoom_range(self, ta, tb, push=True):
        ta, tb = min(ta, tb), max(ta, tb)
        if tb - ta < 0.5:
            return
        if push:
            self.push_view()
        span = tb - ta
        self.scale = max(span * 1.1 / self.width(), 0.01)
        self.t0 = ta - span * 0.05
        self.redraw()

    def zoom_cursors(self):
        if self.cursor is not None and self.cursor2 is not None:
            self.zoom_range(self.cursor, self.cursor2)

    def snap(self, x):
        """画面の x を tick にする。吸着が有効なら近くの変化点 (どれかの信号が変わった時刻) に合わせる。"""
        t = float(round(self.t_of(x)))                 # 記録の分解能は 1 tick
        if not self.model or not self.snap_var.get() or not len(self.model.cap):
            return t
        ct = self.model.cap.t
        k = bisect.bisect_left(ct, t)
        best = None
        for j in (k - 1, k):
            if 0 <= j < len(ct) and (best is None or abs(ct[j] - t) < abs(best - t)):
                best = ct[j]
        if best is not None and abs(best - t) <= SNAP_PX * self.scale:
            return float(best)
        return t

    def _grab(self, x):
        """x の近くにあるカーソル (1 か 2)。なければ None。"""
        hits = []
        for n, t in ((1, self.cursor), (2, self.cursor2)):
            if t is not None and abs(self.x_of(t) - x) <= GRAB_PX:
                hits.append((abs(self.x_of(t) - x), n))
        return min(hits)[1] if hits else None

    def _move_cursor(self, n, x):
        if x < self.LABEL_W:
            return
        t = self.snap(x)
        if n == 1:
            self.cursor = t
        else:
            self.cursor2 = t
        self.redraw(update_list=False)

    def on_press(self, e):
        n = self._grab(e.x)
        self._drag = ("cur", n) if n else ("sel", e.x)

    def on_motion(self, e):
        if not self._drag:
            return
        if self._drag[0] == "cur":
            self._move_cursor(self._drag[1], e.x)
            return
        x0 = self._drag[1]
        c = self.canvas
        c.delete("sel")
        if abs(e.x - x0) > 3:
            H = self.lane_y(len(LANES))
            xa, xb = sorted((max(x0, self.LABEL_W), max(e.x, self.LABEL_W)))
            c.create_rectangle(xa, self.RULER_H, xb, H, outline=COL_SEL, fill=COL_SEL, stipple="gray25", tags="sel")
            span = abs(self.t_of(e.x) - self.t_of(x0))
            c.create_text(xb - 4, self.RULER_H + 2, text=fmt_ns(span * TICK_NS), fill=COL_TXT, anchor=tk.NE,
                          font=("Consolas", 9), tags="sel")

    def on_release(self, e):
        d, self._drag = self._drag, None
        self.canvas.delete("sel")
        if not d or d[0] == "cur":
            return
        x0 = d[1]
        if abs(e.x - x0) > 3:
            self.zoom_range(self.t_of(max(x0, self.LABEL_W)), self.t_of(max(e.x, self.LABEL_W)))
        elif e.x > self.LABEL_W:
            self._move_cursor(1, e.x)

    def on_right(self, e):
        self._move_cursor(2, e.x)

    def on_pan_press(self, e):
        self._pan = (e.x, self.t0)

    def on_pan_motion(self, e):
        if self._pan:
            x0, t0 = self._pan
            self.t0 = t0 - (e.x - x0) * self.scale
            self.redraw()

    def on_hover(self, e):
        self.canvas.configure(cursor="sb_h_double_arrow" if self._grab(e.x) else "")

    def center_on(self, t):
        self.cursor = t
        self.t0 = t - self.width() / 2 * self.scale
        self.redraw()

    def on_tree(self, _e):
        sel = self.tree.selection()
        if sel:
            self.cursor = float(sel[0].split(":")[1])
            self.redraw(update_list=False)

    def find(self, direction):
        if not self.model:
            return
        s = self.find_var.get().strip().upper().replace("$", "").replace("0X", "")
        try:
            lo, hi = (int(v, 16) for v in s.split("-")) if "-" in s else (int(s, 16),) * 2
        except ValueError:
            messagebox.showwarning("検索", "アドレスを 16 進で入れてください (例: 2000 や A000-BFFF)")
            return
        kind = self.find_kind.get()
        m, cap = self.model, self.model.cap
        cur = self.cursor if self.cursor is not None else self.t0
        k = bisect.bisect_right(m.acc_t, cur) if direction > 0 else bisect.bisect_left(m.acc_t, cur) - 1
        while 0 <= k < len(m.acc_t):
            a = cap.a[m.acc_i[k]]
            w = m.acc_w[k]
            if lo <= a <= hi and (kind == "R/W" or (kind == "W") == bool(w)):
                if self.scale > 1:
                    self.scale = 0.25                # 前後数サイクルの波形が読める倍率にする
                self.center_on(float(m.acc_t[k]))
                return
            k += direction
        self.status.set(f"{s} へのアクセスはこれ以上ありません")

    # ------------------------------------------------------------- draw
    def lane_y(self, k):
        return self.RULER_H + k * self.LANE_H

    def redraw(self, update_list=True):
        c = self.canvas
        c.delete("all")
        W = self.width()
        H = self.lane_y(len(LANES))
        for k, name in enumerate(LANES):
            y = self.lane_y(k)
            c.create_text(8, y + self.LANE_H / 2, text=name, fill=COL_TXT, anchor=tk.W, font=("Consolas", 10, "bold"))
            c.create_line(0, y + self.LANE_H, self.LABEL_W + W, y + self.LANE_H, fill=COL_GRID)
        c.create_line(self.LABEL_W, 0, self.LABEL_W, H, fill=COL_GRID)
        self._draw_ruler(W, H)
        if not self.model or not len(self.model.cap):
            return
        cap = self.model.cap
        t1 = self.t0 + W * self.scale
        i0 = max(bisect.bisect_right(cap.t, self.t0) - 1, 0)
        i1 = bisect.bisect_right(cap.t, t1)
        # 取りこぼし区間
        for g0, g1 in cap.gaps:
            if g1 >= self.t0 and g0 <= t1:
                x0, x1 = max(self.x_of(g0), self.LABEL_W), min(self.x_of(g1), self.LABEL_W + W)
                c.create_rectangle(x0, self.RULER_H, max(x1, x0 + 2), H, fill=COL_GAP, outline="", stipple="gray50")
        if i1 - i0 <= 4 * W:
            self._draw_exact(i0, i1, W)
        else:
            self._draw_summary(W)
        # 記録の外側
        if self.t0 < cap.t[0]:
            c.create_rectangle(self.LABEL_W, self.RULER_H, self.x_of(cap.t[0]), H, fill="#22252b", outline="")
        if t1 > cap.end:
            c.create_rectangle(max(self.x_of(cap.end), self.LABEL_W), self.RULER_H, self.LABEL_W + W, H,
                               fill="#22252b", outline="")
        for t, col, name in ((self.cursor2, COL_MARK, "C2"), (self.cursor, COL_CUR, "C1")):
            if t is not None and self.t0 <= t <= t1:
                x = self.x_of(t)
                c.create_line(x, self.RULER_H - 8, x, H, fill=col, width=1)
                c.create_rectangle(x - 10, H, x + 10, H + 14, fill=col, outline="")
                c.create_text(x, H + 7, text=name, fill=COL_BG, font=("Consolas", 8, "bold"))
        if self.cursor is not None and self.cursor2 is not None:
            xa, xb = sorted((self.x_of(self.cursor), self.x_of(self.cursor2)))
            xa, xb = max(xa, self.LABEL_W), min(xb, self.LABEL_W + W)
            if xb - xa > 2:
                y = H + 22
                c.create_line(xa, y, xb, y, fill=COL_TXT, arrow=tk.BOTH)
                dt = abs(self.cursor2 - self.cursor)
                c.create_text((xa + xb) / 2, y + 2, text=fmt_ns(dt * TICK_NS, TICK_NS / 10), fill=COL_TXT,
                              anchor=tk.N, font=("Consolas", 9))
        self._update_info()
        if update_list:
            self._update_list(t1)

    def _draw_ruler(self, W, H):
        c = self.canvas
        ns_per_px = self.scale * TICK_NS
        step = nice_step(ns_per_px * 90)
        t0_ns = self.t0 * TICK_NS
        k = int(t0_ns // step)
        while True:
            ns = k * step
            x = self.LABEL_W + (ns - t0_ns) / ns_per_px
            if x > self.LABEL_W + W:
                break
            if x >= self.LABEL_W:
                c.create_line(x, self.RULER_H - 6, x, H, fill=COL_GRID)
                c.create_text(x + 3, 4, text=fmt_ns(ns, step), fill=COL_TXT, anchor=tk.NW, font=("Consolas", 9))
            k += 1

    def _yl(self, k, level):
        y = self.lane_y(k)
        return y + 6 if level else y + self.LANE_H - 6

    def _draw_exact(self, i0, i1, W):
        c = self.canvas
        cap = self.model.cap
        T, A, D, C = cap.t, cap.a, cap.d, cap.c
        xl, xr = self.LABEL_W, self.LABEL_W + W
        n = len(T)
        idx = range(i0 + 1, min(i1, n))
        for k, name in enumerate(DIGITAL):
            b = BIT[name]
            v = (C[i0] >> b) & 1
            pts = [xl, self._yl(k, v)]
            for i in idx:
                nv = (C[i] >> b) & 1
                if nv != v:
                    x = self.x_of(T[i])
                    pts += [x, self._yl(k, v), x, self._yl(k, nv)]
                    v = nv
            pts += [xr, self._yl(k, v)]
            c.create_line(*pts, fill=COL_SIG, width=1)
        for k, name in enumerate(BUSES, start=len(DIGITAL)):
            arr, digits = (A, 4) if name == "A" else (D, 2)
            y0, y1 = self.lane_y(k) + 5, self.lane_y(k) + self.LANE_H - 5
            ym = (y0 + y1) / 2
            seg_x, seg_v = xl, arr[i0]
            for i in list(idx) + [None]:
                if i is not None and arr[i] == seg_v:
                    continue
                x = self.x_of(T[i]) if i is not None else xr
                x = min(max(x, xl), xr)
                e = min(3, (x - seg_x) / 2)
                c.create_polygon(seg_x, ym, seg_x + e, y0, x - e, y0, x, ym, x - e, y1, seg_x + e, y1,
                                 outline=COL_BUS, fill="")
                if x - seg_x > digits * 8 + 6:
                    c.create_text((seg_x + x) / 2, ym, text=f"{seg_v:0{digits}X}", fill=COL_BUS, font=("Consolas", 9))
                if i is not None:
                    seg_x, seg_v = x, arr[i]

    def _draw_summary(self, W):
        """1 画素に何回も変化があるとき: 画素ごとに「変わったか」をまとめて描く。"""
        c = self.canvas
        m, cap = self.model, self.model.cap
        T, A, D, C = cap.t, cap.a, cap.d, cap.c
        n = len(T)
        cols = []
        j_prev = max(bisect.bisect_right(T, self.t0) - 1, 0)
        for x in range(W):
            tc1 = self.t0 + (x + 1) * self.scale
            j1 = bisect.bisect_right(T, tc1, lo=j_prev)
            mask = m.range_or(j_prev + 1, j1)
            cols.append((mask, j_prev))
            j_prev = max(j1 - 1, 0)
        xl = self.LABEL_W
        lanes = [(k, 1 << BIT[nm]) for k, nm in enumerate(DIGITAL)] + \
                [(len(DIGITAL), TOG_A), (len(DIGITAL) + 1, TOG_D)]
        for k, bitmask in lanes:
            y0, y1 = self.lane_y(k) + 5, self.lane_y(k) + self.LANE_H - 5
            run_start, run_key = 0, None
            for x in range(W + 1):
                if x < W:
                    mask, j = cols[x]
                    if mask & bitmask:
                        key = "busy"
                    elif k < len(DIGITAL):
                        key = (C[j] >> BIT[DIGITAL[k]]) & 1
                    else:
                        key = ("v", A[j] if bitmask == TOG_A else D[j])
                else:
                    key = None
                if key != run_key:
                    if run_key is not None:
                        x0, x1 = xl + run_start, xl + x
                        if run_key == "busy":
                            if k < len(DIGITAL):
                                c.create_rectangle(x0, y0, x1, y1, fill=COL_SIG, outline="", stipple="gray50")
                            else:
                                c.create_rectangle(x0, y0, x1, y1, fill=COL_BUSY, outline="", stipple="gray25")
                        elif k < len(DIGITAL):
                            yy = y0 if run_key else y1
                            c.create_line(x0, yy, x1, yy, fill=COL_SIG)
                        else:
                            c.create_rectangle(x0, y0, x1, y1, outline=COL_BUS)
                            digits = 4 if bitmask == TOG_A else 2
                            if x1 - x0 > digits * 8 + 6:
                                c.create_text((x0 + x1) / 2, (y0 + y1) / 2, text=f"{run_key[1]:0{digits}X}",
                                              fill=COL_BUS, font=("Consolas", 9))
                    run_start, run_key = x, key

    def _value_at(self, t):
        cap = self.model.cap
        i = bisect.bisect_right(cap.t, t) - 1
        return max(i, 0)

    def _cursor_text(self, name, t):
        cap = self.model.cap
        i = self._value_at(t)
        bits = " ".join(f"{nm}={(cap.c[i] >> BIT[nm]) & 1}" for nm in DIGITAL)
        return f"{name} {fmt_ns(t * TICK_NS, TICK_NS):>17}  A={cap.a[i]:04X} D={cap.d[i]:02X}  {bits}"

    def _update_info(self):
        if not self.model or (self.cursor is None and self.cursor2 is None):
            self.info.set("左クリック: C1 / 右クリック: C2 / 左ドラッグ: 範囲を拡大 / 中ドラッグ: 移動")
            return
        lines = [self._cursor_text(n, t) for n, t in (("C1", self.cursor), ("C2", self.cursor2)) if t is not None]
        if self.cursor is not None and self.cursor2 is not None:
            dt = self.cursor2 - self.cursor
            s = f"Δ  {fmt_ns(dt * TICK_NS, TICK_NS / 10):>17}  ({dt:+.0f} tick)"
            if dt:
                s += f"  1/Δ = {fmt_hz(1e9 / abs(dt * TICK_NS))}"
            lo, hi = sorted((self.cursor, self.cursor2))
            m = self.model
            s += f"  バスサイクル {bisect.bisect_right(m.acc_t, hi) - bisect.bisect_right(m.acc_t, lo)} 回"
            lines.append(s)
        self.info.set("\n".join(lines))

    def _update_list(self, t1):
        tree = self.tree
        tree.delete(*tree.get_children())
        m, cap = self.model, self.model.cap
        k0 = bisect.bisect_left(m.acc_t, self.t0)
        k1 = bisect.bisect_right(m.acc_t, t1)
        if k1 - k0 > 3000:
            tree.insert("", tk.END, iid="more:0", values=(f"{k1 - k0:,} 件", "", "拡大すると", "表示"))
            return
        for k in range(k0, k1):
            i = m.acc_i[k]
            t = m.acc_t[k]
            tree.insert("", tk.END, iid=f"{k}:{t}",
                        values=(fmt_ns(t * TICK_NS), "W" if m.acc_w[k] else "R", f"{cap.a[i]:04X}", f"{cap.d[i]:02X}"))


def main():
    root = tk.Tk()
    try:
        ttk.Style().theme_use("vista")
    except tk.TclError:
        pass
    Viewer(root, sys.argv[1] if len(sys.argv) > 1 else None)
    root.mainloop()


if __name__ == "__main__":
    main()
