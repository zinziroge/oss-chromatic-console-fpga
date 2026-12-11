#!/usr/bin/env python3
"""tb_bus_sniffer の結果確認: stream.bin を解読して truth.txt (スニファーが見た値) と突き合わせる。"""
import bisect
import os
import sys

sys.path.insert(0, os.path.join(os.path.dirname(os.path.abspath(__file__)), "..", "tools"))
import gbsniff  # noqa: E402


def main(dirpath="."):
    start = None
    tt, tv = [], []
    with open(os.path.join(dirpath, "truth.txt")) as f:
        for line in f:
            p = line.split()
            if p[0] == "S":
                if start is None:
                    start = int(p[1])
            elif "x" not in p[1]:
                tt.append(int(p[0]))
                tv.append(int(p[1], 16))
    cap = gbsniff.load(os.path.join(dirpath, "stream.bin"))
    print(f"stream: {cap.bytes} bytes, {cap.records} records, {len(cap)} changes, "
          f"{len(cap.gaps)} overflow gaps, span {gbsniff.fmt_time(cap.end)}")
    errors = list(cap.errors)
    if start is None:
        errors.append("no start in truth.txt")

    def truth_at(tick):
        i = bisect.bisect_right(tt, tick) - 1
        return tv[i] if i >= 0 else None

    # 1. 記録された変化点の値が正しいか
    dec_t = list(cap.t)
    for i in range(len(cap)):
        v = (cap.a[i] << 13) | (cap.d[i] << 5) | cap.c[i]
        want = truth_at(start + cap.t[i])
        if v != want:
            errors.append(f"t={cap.t[i]}: decoded {v:07x}, truth {want:07x}")
            if len(errors) > 10:
                break

    # 2. 抜けていない区間の変化がすべて記録されているか
    gaps = [(g0, g1 + 1) for g0, g1 in cap.gaps]
    missing = 0
    checked = 0
    for k in tt:
        t = k - start
        if t <= cap.t[0] or t > cap.end:
            continue
        if any(g0 < t <= g1 for g0, g1 in gaps):
            continue
        checked += 1
        j = bisect.bisect_left(dec_t, t)
        if j >= len(dec_t) or dec_t[j] != t:
            missing += 1
            if missing <= 5:
                errors.append(f"change at t={t} ({k}) not recorded")
    lost = sum(g1 - g0 for g0, g1 in cap.gaps)
    print(f"checked {checked} truth changes, {len(cap)} decoded changes, "
          f"lost {lost} ticks in gaps, missing {missing}")

    for e in errors[:15]:
        print("ERROR:", e)
    print("PASS" if not errors else f"FAIL ({len(errors)} errors)")
    return 0 if not errors else 1


if __name__ == "__main__":
    sys.exit(main(*sys.argv[1:]))
