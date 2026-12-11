#!/usr/bin/env python3
"""Chromatic カートリッジバス スニファーのストリームを解読するライブラリ兼コマンド。

ストリーム形式は esp32t/src/rtl/SNIFF/bus_sniffer.v の先頭コメントを参照。

コマンド:
  python gbsniff.py info  capture.gbs           # 概要
  python gbsniff.py dump  capture.gbs [N]       # 先頭 N 件の変化を表示
  python gbsniff.py vcd   capture.gbs out.vcd   # GTKWave / PulseView 用の VCD に変換
  python gbsniff.py demo  demo.gbs [ミリ秒]      # 動作確認用の作り物の記録を作る
標準ライブラリだけで動きます。
"""
import sys
from array import array

TICK_HZ = 16_777_216                  # hClk
TICK_NS = 1e9 / TICK_HZ
START_MAGIC = b"\x00\x00SGBS1"
CTRL_NAMES = ("CLK", "CS", "RD", "WR", "DIR")   # ctrl の bit4..bit0


class Capture:
    """変化点の列。t[i] の時点から a[i], d[i], c[i] になった。

    gaps: (t_from, t_to) の列。FIFO があふれて記録が抜けている区間。
    """

    def __init__(self):
        self.t = array("q")
        self.a = array("H")
        self.d = array("B")
        self.c = array("B")
        self.gaps = []
        self.records = 0
        self.bytes = 0
        self.skipped = 0      # 先頭の START より前に捨てたバイト数
        self.errors = []

    def __len__(self):
        return len(self.t)

    @property
    def end(self):
        return self.t[-1] if self.t else 0

    def ctrl_bit(self, i, name):
        return (self.c[i] >> (4 - CTRL_NAMES.index(name))) & 1


class Decoder:
    """少しずつ届くバイト列を解読する (ライブキャプチャ用にも使う)。"""

    def __init__(self, cap=None):
        self.cap = cap or Capture()
        self.buf = bytearray()
        self.synced = False
        self.time = 0
        self.a = 0
        self.d = 0
        self.c = 0

    def feed(self, data):
        cap = self.cap
        cap.bytes += len(data)
        buf = self.buf
        buf += data
        pos = 0
        n = len(buf)
        if not self.synced:
            k = buf.find(START_MAGIC)
            if k < 0:
                keep = max(0, n - len(START_MAGIC) + 1)
                cap.skipped += keep
                del buf[:keep]
                return
            cap.skipped += k
            pos = k
        t, a, d, c = self.time, self.a, self.d, self.c
        T, A, D, C = cap.t, cap.a, cap.d, cap.c
        records = 0
        while pos + 2 <= n:
            h = buf[pos] | (buf[pos + 1] << 8)
            if h == 0:                                   # 特殊レコード
                if pos + 7 > n:
                    break
                kind = buf[pos + 2]
                if kind == 0x53 and buf[pos + 3:pos + 7] == b"GBS1":
                    if self.synced and T:
                        cap.gaps.append((t, t))          # 2 回目以降の開始: 区切りだけ入れる
                    self.synced = True
                elif kind == 0x4F:
                    lost = int.from_bytes(buf[pos + 3:pos + 7], "little")
                    cap.gaps.append((t, t + lost))
                    t += lost
                else:
                    cap.errors.append(f"unknown special record 0x{kind:02X} at byte {cap.bytes - n + pos}")
                pos += 7
                records += 1
                continue
            need = 2 + (2 if h & 0x8000 else 0) + (1 if h & 0x4000 else 0)
            if pos + need > n:
                break
            p = pos + 2
            if h & 0x8000:
                a = buf[p] | (buf[p + 1] << 8)
                p += 2
            if h & 0x4000:
                d = buf[p]
            delta = h & 0x1FF
            if delta == 0:
                cap.errors.append(f"zero delta at byte {cap.bytes - n + pos}")
            t += delta
            nc = (h >> 9) & 0x1F
            if h & 0xC000 or nc != c or not T:
                c = nc
                if T and T[-1] == t:                      # 念のため同じ時刻は上書き
                    A[-1], D[-1], C[-1] = a, d, c
                else:
                    T.append(t); A.append(a); D.append(d); C.append(c)
            pos += need
            records += 1
        del buf[:pos]
        cap.records += records
        self.time, self.a, self.d, self.c = t, a, d, c


def load(path):
    dec = Decoder()
    with open(path, "rb") as f:
        while True:
            chunk = f.read(1 << 20)
            if not chunk:
                break
            dec.feed(chunk)
    return dec.cap


def fmt_time(ticks):
    us = ticks * TICK_NS / 1000
    if us < 1000:
        return f"{us:.3f} us"
    if us < 1e6:
        return f"{us / 1000:.6f} ms"
    return f"{us / 1e6:.6f} s"


def write_vcd(cap, path):
    """1 tick = 1 時間単位 (timescale は ns の小数を避けて 1 tick = 59.6ns を ps で書く)。"""
    ps = 1e12 / TICK_HZ
    with open(path, "w", newline="\n") as f:
        f.write("$timescale 1ps $end\n$scope module cart $end\n")
        ids = {"A": "a", "D": "d", "CLK": "k", "CS": "s", "RD": "r", "WR": "w", "DIR": "x", "GAP": "g"}
        f.write("$var wire 16 a A $end\n$var wire 8 d D $end\n")
        for n in CTRL_NAMES:
            f.write(f"$var wire 1 {ids[n]} {n} $end\n")
        f.write("$var wire 1 g LOST $end\n$upscope $end\n$enddefinitions $end\n")
        gaps = sorted(cap.gaps)
        gi = 0
        prev = None
        for i in range(len(cap)):
            t = cap.t[i]
            while gi < len(gaps) and gaps[gi][0] <= t:
                g0, g1 = gaps[gi]
                f.write(f"#{round(g0 * ps)}\n1g\n#{round(g1 * ps)}\n0g\n")
                gi += 1
            f.write(f"#{round(t * ps)}\n")
            a, d, c = cap.a[i], cap.d[i], cap.c[i]
            if prev is None or prev[0] != a:
                f.write(f"b{a:016b} a\n")
            if prev is None or prev[1] != d:
                f.write(f"b{d:08b} d\n")
            for k, n in enumerate(CTRL_NAMES):
                bit = (c >> (4 - k)) & 1
                if prev is None or ((prev[2] >> (4 - k)) & 1) != bit:
                    f.write(f"{bit}{ids[n]}\n")
            prev = (a, d, c)
        f.write(f"#{round((cap.end + 1) * ps)}\n")


class Encoder:
    """bus_sniffer.v と同じ形式でレコードを書く (demo とテスト用)。"""

    def __init__(self):
        self.out = bytearray(START_MAGIC)
        self.prev = None
        self.last_t = 0

    def sample(self, t, a, d, c):
        st = (a, d, c)
        while t - self.last_t > 511:                       # 何も変わらない間の時間送り
            self.last_t += 511
            pc = self.prev[2] if self.prev else 0
            self.out += ((pc << 9) | 511).to_bytes(2, "little")
        if st == self.prev and t - self.last_t < 511:
            return
        full = self.prev is None
        fa = full or a != self.prev[0]
        fd = full or d != self.prev[1]
        h = (fa << 15) | (fd << 14) | (c << 9) | (t - self.last_t)
        self.out += h.to_bytes(2, "little")
        if fa:
            self.out += a.to_bytes(2, "little")
        if fd:
            self.out.append(d)
        self.prev, self.last_t = st, t

    def overflow(self, t_from, lost):
        self.out += b"\x00\x00O" + (t_from + lost - self.last_t).to_bytes(4, "little")
        self.last_t = t_from + lost
        self.prev = None


def demo(path, ms=20):
    """GB らしいバス: 16 tick で 1 マシンサイクル。ROM 読み出し、たまに RAM 書き込みとバンク切り替え。"""
    import random
    rnd = random.Random(1)
    enc = Encoder()
    pc = 0x0150
    t = 1
    cycles = int(ms * 1e-3 * TICK_HZ / 16)
    for cyc in range(cycles):
        if cyc == cycles // 2:                              # 途中で一度あふれたことにする
            enc.overflow(t, 3000)
            t += 3001                                     # 再開後の最初のレコードは delta>=1
        kind = rnd.random()
        if kind < 0.75:
            addr, wr, data = pc, False, rnd.randrange(256)
            pc = (pc + 1) & 0x7FFF if rnd.random() > 0.05 else rnd.randrange(0x0150, 0x7FFF)
        elif kind < 0.95:
            addr, wr, data = 0xC000 + rnd.randrange(0x2000), rnd.random() < 0.4, rnd.randrange(256)
        else:
            addr, wr, data = 0x2000, True, rnd.randrange(1, 32)    # MBC のバンク切り替え
        cs = 0 if 0xA000 <= addr < 0xFE00 else 1
        dir_ = 0 if wr else 1
        seq = [(0, 1, 1, 1, 1), (2, 1, cs, 0 if not wr else 1, 1), (4, 1, cs, 0 if not wr else 1, 0 if wr else 1),
               (8, 0, cs, 0 if not wr else 1, 0 if wr else 1), (12, 0, cs, 0 if not wr else 1, 1), (15, 0, 1, 1, 1)]
        for off, clk, cs_, rd, wr_ in seq:
            c = (clk << 4) | (cs_ << 3) | (rd << 2) | (wr_ << 1) | dir_
            d = data if off >= 4 else (data if wr else 0xFF)
            enc.sample(t + off, addr, d, c)
        t += 16
    with open(path, "wb") as f:
        f.write(enc.out)
    return len(enc.out)


def main(argv):
    if len(argv) >= 3 and argv[1] == "demo":
        n = demo(argv[2], float(argv[3]) if len(argv) > 3 else 20)
        print(f"wrote {argv[2]} ({n} bytes)")
        return 0
    if len(argv) < 3 or argv[1] not in ("info", "dump", "vcd"):
        print(__doc__)
        return 1
    cap = load(argv[2])
    if argv[1] == "info":
        print(f"bytes={cap.bytes} records={cap.records} changes={len(cap)} "
              f"span={fmt_time(cap.end)} gaps={len(cap.gaps)} skipped={cap.skipped}")
        for e in cap.errors[:10]:
            print("ERROR:", e)
    elif argv[1] == "dump":
        n = int(argv[3]) if len(argv) > 3 else 50
        for i in range(min(n, len(cap))):
            flags = " ".join(nm if cap.ctrl_bit(i, nm) else nm.lower() for nm in CTRL_NAMES)
            print(f"{cap.t[i]:>10} {fmt_time(cap.t[i]):>16}  A={cap.a[i]:04X} D={cap.d[i]:02X}  {flags}")
    else:
        write_vcd(cap, argv[3])
        print("wrote", argv[3])
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv))
