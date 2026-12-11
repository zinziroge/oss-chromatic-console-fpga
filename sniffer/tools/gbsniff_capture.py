#!/usr/bin/env python3
"""Chromatic (スニファー版ファーム) から USB でバスの記録を受け取ってファイルに保存する。

  python gbsniff_capture.py out.gbs [秒数] [--port COMx]

秒数を省略すると Ctrl+C まで記録する。Chromatic は COM ポート (CDC) として見える。
必要なもの: pip install pyserial
"""
import argparse
import sys
import threading
import time

import serial
import serial.tools.list_ports

CHROMATIC_VID = 0x374E


def find_port():
    """Chromatic らしい COM ポートを探す (VID 0x374E)。見つからなければ None。"""
    for p in serial.tools.list_ports.comports():
        if p.vid == CHROMATIC_VID:
            return p.device
    return None


def list_ports():
    return [(p.device, p.description, p.vid == CHROMATIC_VID) for p in serial.tools.list_ports.comports()]


class Recorder:
    """別スレッドで COM ポートを読み、ファイルに書き続ける。"""

    def __init__(self, port, path):
        self.port, self.path = port, path
        self.bytes = 0
        self.error = None
        self._stop = threading.Event()
        self._thread = None
        self.started = None

    def start(self):
        self.ser = serial.Serial(self.port, timeout=0.05)
        try:
            self.ser.set_buffer_size(rx_size=1 << 22)   # Windows: 受信バッファを大きく
        except (AttributeError, serial.SerialException):
            pass
        # 前回の残りを捨ててから開始
        self.ser.write(b"P")
        t_end = time.time() + 0.3
        while time.time() < t_end:
            self.ser.read(1 << 16)
        self.ser.reset_input_buffer()
        self.file = open(self.path, "wb")
        self.ser.write(b"S")
        self.started = time.time()
        self._thread = threading.Thread(target=self._run, daemon=True)
        self._thread.start()

    def _run(self):
        try:
            ser, f = self.ser, self.file
            while not self._stop.is_set():
                data = ser.read(max(ser.in_waiting, 1 << 16))
                if data:
                    f.write(data)
                    self.bytes += len(data)
            ser.write(b"P")                      # 停止して、FPGA に残っている分を受け取る
            quiet = time.time()
            while time.time() - quiet < 0.3:
                data = ser.read(1 << 16)
                if data:
                    f.write(data)
                    self.bytes += len(data)
                    quiet = time.time()
        except Exception as e:                   # noqa: BLE001 - GUI に見せる
            self.error = e
        finally:
            self.file.close()
            self.ser.close()

    def stop(self):
        self._stop.set()
        if self._thread:
            self._thread.join(timeout=5)

    @property
    def running(self):
        return self._thread is not None and self._thread.is_alive()


def main():
    ap = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    ap.add_argument("out")
    ap.add_argument("seconds", nargs="?", type=float)
    ap.add_argument("--port")
    args = ap.parse_args()
    port = args.port or find_port()
    if not port:
        print("Chromatic の COM ポートが見つかりません (--port で指定できます)。")
        for dev, desc, _ in list_ports():
            print(f"  {dev}: {desc}")
        return 1
    rec = Recorder(port, args.out)
    rec.start()
    print(f"{port} から記録中 -> {args.out}  (Ctrl+C で終了)")
    try:
        last = 0
        while rec.running:
            time.sleep(0.5)
            el = time.time() - rec.started
            rate = (rec.bytes - last) * 2 / 1e6
            last = rec.bytes
            print(f"\r  {el:6.1f} s  {rec.bytes / 1e6:8.2f} MB  {rate:6.2f} MB/s ", end="", flush=True)
            if args.seconds and el >= args.seconds:
                break
    except KeyboardInterrupt:
        pass
    rec.stop()
    print(f"\n保存しました: {args.out} ({rec.bytes} bytes)")
    if rec.error:
        print("ERROR:", rec.error)
        return 1
    return 0


if __name__ == "__main__":
    sys.exit(main())
