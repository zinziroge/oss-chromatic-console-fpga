#!/bin/sh
# bus_sniffer 単体のシミュレーション (MSYS2 の Icarus Verilog)
#   引数: FIFO_ASIZE STALLS RUN_US STALL_MASK (省略時 7 1 3000 1023)
cd "$(dirname "$0")"
R=../../esp32t/src/rtl
iverilog -g2012 -o tb.vvp -P tb.FIFO_ASIZE=${1:-7} -P tb.STALLS=${2:-1} -P tb.RUN_US=${3:-3000} -P tb.STALL_MASK=${4:-1023} \
    tb_bus_sniffer.v $R/SNIFF/bus_sniffer.v $R/USB/USBUVCUART/sync_fifo/usb_fifo.v \
    $R/USB/USBUVCUART/sync_fifo/sync_rx_pkt_fifo.v $R/USB/USBUVCUART/sync_fifo/sync_tx_pkt_fifo.v && vvp -n tb.vvp | grep -v finish && python check_sim.py
