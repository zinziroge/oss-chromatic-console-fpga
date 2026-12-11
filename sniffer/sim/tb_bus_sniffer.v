`timescale 1ns/1ps
// bus_sniffer のテストベンチ (Icarus Verilog)
//   - GB らしいバスの動き (1 マシンサイクル = 16 tick) + ときどきランダムな変化を入れる
//   - USB デバイスコントローラの代わりに、パケットを読み出す簡単なモデルを置く
//     ときどき送信失敗 (pktfin なしで txact を落とす) -> 同じデータが再送されるか
//     ときどき長く止まる -> FIFO があふれたときの 'O' レコード
//   - スニファーが見た値 (dut.s2) の変化を truth.txt に、USB で受け取ったバイトを stream.bin に書く
//     check_sim.py が両方を突き合わせる
module tb;
    parameter FIFO_ASIZE = 7;          // あふれを起こしやすいよう小さめ
    parameter STALLS     = 1;          // 1: USB 側をときどき長く止める
    parameter RUN_US     = 3000;
    parameter STALL_MASK = 1023;       // 長く止まる確率 1/(STALL_MASK+1)

    reg cap_clk = 0, usb_clk = 0;
    always #29.802 cap_clk = ~cap_clk;   // 16.777 MHz
    always #8.333  usb_clk = ~usb_clk;   // 60 MHz

    reg cap_rst = 1, usb_rst = 1;
    reg [15:0] a = 0;
    reg [7:0]  d_out = 0, d_in = 0;
    reg bclk = 0, cs = 1, rd = 1, wr = 1, dir = 1;

    reg  [3:0] endpt = 4'd3;
    reg        txact = 0, txpop = 0, txpktfin = 0;
    wire [7:0] txdat;
    wire [11:0] txlen;
    wire       txcork;
    reg        cmd_val = 0;
    reg  [7:0] cmd_data = 0;
    wire       enabled;

    bus_sniffer #(.FIFO_ASIZE(FIFO_ASIZE)) dut (
        .cap_clk(cap_clk), .cap_rst(cap_rst),
        .bus_a(a), .bus_d_out(d_out), .bus_d_in(d_in),
        .bus_clk(bclk), .bus_cs(cs), .bus_rd(rd), .bus_wr(wr), .bus_dir(dir),
        .usb_clk(usb_clk), .usb_rst(usb_rst), .usb_endpt(endpt),
        .usb_txact(txact), .usb_txpop(txpop), .usb_txpktfin(txpktfin),
        .usb_txdat(txdat), .usb_txlen(txlen), .usb_txcork(txcork),
        .cmd_val(cmd_val), .cmd_data(cmd_data), .enabled(enabled));

    // ---- バスの動き (cap_clk の立下りで変える)
    integer tick = 0, ph = 0, seed = 1;
    always @(negedge cap_clk) if (!cap_rst) begin
        tick = tick + 1;
        ph = (ph + 1) % 16;
        case (ph)
            0: begin                                  // サイクル開始: アドレスと向き
                a = $random(seed);
                dir = ($random(seed) & 3) != 0;       // 3/4 は読み出し
                bclk = 1;
            end
            2: begin cs = a[15]; rd = !dir; end
            4: if (!dir) begin wr = 0; d_out = $random(seed); end
            6: if (dir) d_in = $random(seed);
            8: bclk = 0;
            12: begin wr = 1; end
            15: begin rd = 1; cs = 1; end
        endcase
        if (($random(seed) & 63) == 0) d_in = $random(seed);   // カートリッジ側のノイズ
    end

    // ---- 正解: スニファーが見た値の変化
    integer ft, fs;
    reg [28:0] last_s2 = 29'h1FFFFFFF;
    integer cap_tick = 0;
    always @(posedge cap_clk) begin
        cap_tick <= cap_tick + 1;
        // どちらもこのクロックの直前の値で判定する (DUT と同じ見え方)
        if (dut.cstate == 2'd1 && !dut.f_afull)
            $fdisplay(ft, "S %0d", cap_tick);         // 開始レコードを書く tick = 時刻 0
        if (dut.s2 !== last_s2) begin
            $fdisplay(ft, "%0d %07h", cap_tick, dut.s2);
            last_s2 <= dut.s2;
        end
    end

    // ---- USB コントローラのモデル
    reg [7:0] pkt [0:511];
    integer i, n, got = 0, pkts = 0, retries = 0, idle;
    reg fail;
    initial begin
        ft = $fopen("truth.txt", "w");
        fs = $fopen("stream.bin", "wb");
        #200 cap_rst = 0; usb_rst = 0;
        #1000;
        @(posedge usb_clk); cmd_val <= 1; cmd_data <= "S";
        @(posedge usb_clk); cmd_val <= 0;
    end

    initial begin : host
        #2000;
        forever begin
            @(posedge usb_clk);
            idle = $random(seed) & 31;
            if (STALLS && ($random(seed) & STALL_MASK) == 0) idle = 6000 + ($random(seed) & 4095);
            repeat (idle) @(posedge usb_clk);
            if (!txcork) begin
                n = txlen;
                fail = ($random(seed) & 15) == 0;
                txact <= 1;
                repeat (3) @(posedge usb_clk);
                for (i = 0; i < n; i = i + 1) begin
                    txpop <= 1;
                    @(negedge usb_clk);
                    pkt[i] = txdat;                    // txpop と同じクロックのデータ
                    @(posedge usb_clk);
                end
                txpop <= 0;
                repeat (2) @(posedge usb_clk);
                if (fail) begin
                    retries = retries + 1;             // ACK が来なかった: 捨てて再送を待つ
                end else begin
                    txpktfin <= 1; @(posedge usb_clk); txpktfin <= 0;
                    for (i = 0; i < n; i = i + 1) $fwrite(fs, "%c", pkt[i]);
                    got = got + n; pkts = pkts + 1;
                end
                txact <= 0;
                repeat (2) @(posedge usb_clk);
            end
        end
    end

    initial begin
        #(RUN_US * 1000);
        @(posedge usb_clk); cmd_val <= 1; cmd_data <= "P";
        @(posedge usb_clk); cmd_val <= 0;
        #200000;                                       // 残りを出し切る
        $display("bytes=%0d packets=%0d retries=%0d", got, pkts, retries);
        $fclose(fs); $fclose(ft);
        $finish;
    end
endmodule
