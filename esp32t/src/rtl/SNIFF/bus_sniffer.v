// ============================================================================
//  bus_sniffer : カートリッジバスの変化を記録して USB (CDC の EP3 IN) に流す
//
//  キャプチャ側 (cap_clk = hClk 16.777216 MHz)
//    A[15:0], D[7:0], CLK, CS, RD, WR, DIR を毎クロック見て、どれかが変わったら
//    「前の記録からのクロック数 + 変わった値」を 1 レコードとして FIFO に積む。
//    D はバスに実際に乗っている値 (DIR=1: カートリッジ -> FPGA なら d_in, それ以外は d_out)。
//
//  USB 側 (usb_clk = pClk 60 MHz)
//    FIFO からレコードを取り出してバイト列にし、パケット FIFO (sync_tx_pkt_fifo) 経由で
//    USB デバイスコントローラに渡す。512 バイトたまるか、少し待っても増えなければ送る。
//    EP3 OUT から来た 1 バイトコマンドで開始/停止する: 'S' = 開始, 'P' = 停止
//
//  ストリーム形式 (リトルエンディアン)。時間の単位 tick = 1 / 16.777216 MHz
//    通常レコード : H[15:0] (+ A[15:0] if H[15]) (+ D[7:0] if H[14])
//        H[15]   = A が続く        H[14]   = D が続く
//        H[13:9] = {CLK, CS, RD, WR, DIR} (このレコード時点の値)
//        H[8:0]  = 前のレコードからの tick 数 (1..511)。511 tick 何も変わらなければ
//                  変化なしのレコードを 511 で出す (時間を進めるだけ)
//    特殊レコード : H = 0x0000 のあとに種別 1 バイト + 4 バイト
//        'S' (0x53) + "GBS1"        : キャプチャ開始。時刻 0。次のレコードは A, D 付き
//        'O' (0x4F) + lost[31:0]    : FIFO があふれて記録を捨てた。lost tick 進んだ。
//                                     次のレコードは A, D 付き (状態を取り直す)
// ============================================================================
`default_nettype none

module bus_sniffer #(
    parameter FIFO_ASIZE = 11          // レコード FIFO の深さ 2^11
)(
    // ---- キャプチャ側
    input  wire        cap_clk,
    input  wire        cap_rst,
    input  wire [15:0] bus_a,
    input  wire [7:0]  bus_d_out,      // FPGA -> カートリッジ
    input  wire [7:0]  bus_d_in,       // カートリッジ -> FPGA (ピンの値)
    input  wire        bus_clk,
    input  wire        bus_cs,
    input  wire        bus_rd,
    input  wire        bus_wr,
    input  wire        bus_dir,        // 1 = カートリッジがデータを出している

    // ---- USB 側
    input  wire        usb_clk,
    input  wire        usb_rst,
    input  wire [3:0]  usb_endpt,      // デバイスコントローラが今扱っているエンドポイント
    input  wire        usb_txact,
    input  wire        usb_txpop,
    input  wire        usb_txpktfin,
    output wire [7:0]  usb_txdat,
    output wire [11:0] usb_txlen,
    output wire        usb_txcork,
    input  wire        cmd_val,        // EP3 OUT から来たバイト
    input  wire [7:0]  cmd_data,
    output reg         enabled         // (usb_clk) 'S' で 1, 'P' で 0
);
    localparam EP = 4'd3;

    // ======================================================================
    //  USB 側: コマンド
    // ======================================================================
    always @(posedge usb_clk)
        if (usb_rst)
            enabled <= 1'b0;
        else if (cmd_val) begin
            if (cmd_data == "S") enabled <= 1'b1;
            if (cmd_data == "P") enabled <= 1'b0;
        end

    // ======================================================================
    //  キャプチャ側
    // ======================================================================
    reg [1:0] en_sync;
    always @(posedge cap_clk) en_sync <= {en_sync[0], enabled};
    wire cap_en = en_sync[1];

    // 入力を 2 段で取り込む (カートリッジの D はピンなので非同期)
    reg [28:0] s1, s2;
    always @(posedge cap_clk) begin
        s1 <= {bus_a, bus_dir ? bus_d_in : bus_d_out, bus_clk, bus_cs, bus_rd, bus_wr, bus_dir};
        s2 <= s1;
    end
    wire [15:0] cur_a    = s2[28:13];
    wire [7:0]  cur_d    = s2[12:5];
    wire [4:0]  cur_ctrl = s2[4:0];

    // レコード FIFO: {len[2:0], b6..b0} (b0 が先頭)
    localparam EW = 3 + 56;
    reg  [EW-1:0] f_wdata;
    reg           f_wr;
    wire          f_afull;

    reg [28:0] prev;
    reg [8:0]  delta;          // 前のレコードからの tick
    reg        force_full;     // 次のレコードは A, D 付き
    reg [31:0] lost;           // あふれている間に進んだ tick
    localparam C_IDLE = 2'd0, C_START = 2'd1, C_RUN = 2'd2, C_DROP = 2'd3;
    reg [1:0]  cstate;

    wire [8:0]  delta_n  = delta + 9'd1;
    wire        a_chg    = (cur_a != prev[28:13]) || force_full;
    wire        d_chg    = (cur_d != prev[12:5])  || force_full;
    wire        changed  = (s2 != prev) || force_full;
    wire [15:0] hdr      = {a_chg, d_chg, cur_ctrl, delta_n};

    // 通常レコードを FIFO エントリにする
    reg  [EW-1:0] ev;
    always @(*) begin
        ev = {EW{1'b0}};
        ev[15:0] = hdr;
        case ({a_chg, d_chg})
            2'b00: ev[EW-1 -: 3] = 3'd2;
            2'b01: begin ev[23:16] = cur_d;  ev[EW-1 -: 3] = 3'd3; end
            2'b10: begin ev[31:16] = cur_a;  ev[EW-1 -: 3] = 3'd4; end
            2'b11: begin ev[31:16] = cur_a;  ev[39:32] = cur_d; ev[EW-1 -: 3] = 3'd5; end
        endcase
    end

    always @(posedge cap_clk) begin
        f_wr <= 1'b0;
        if (cap_rst || !cap_en) begin
            cstate <= C_IDLE;
            delta <= 9'd0; force_full <= 1'b1; lost <= 32'd0;
        end else begin
            case (cstate)
            C_IDLE: cstate <= C_START;
            C_START:                                   // 開始レコード
                if (!f_afull) begin
                    f_wr    <= 1'b1;
                    f_wdata <= {3'd7, "1", "S", "B", "G", "S", 16'h0000};
                    delta <= 9'd0; force_full <= 1'b1;
                    cstate <= C_RUN;
                end
            C_RUN:
                if (changed || delta_n == 9'd511) begin
                    if (f_afull) begin                 // あふれた: 捨て始める
                        lost   <= {23'd0, delta_n};
                        cstate <= C_DROP;
                    end else begin
                        f_wr    <= 1'b1;
                        f_wdata <= ev;
                        prev    <= s2;
                        delta   <= 9'd0;
                        force_full <= 1'b0;
                    end
                end else
                    delta <= delta_n;
            default: begin                             // C_DROP
                lost <= lost + 32'd1;
                if (!f_afull) begin
                    f_wr    <= 1'b1;
                    f_wdata <= {3'd7, lost + 32'd1, "O", 16'h0000};
                    delta <= 9'd0; force_full <= 1'b1;
                    cstate <= C_RUN;
                end
            end
            endcase
        end
    end

    // ======================================================================
    //  クロックをまたぐ FIFO (usb_fifo.v の clk_cross_fifo を使う)
    // ======================================================================
    wire          f_empty;
    wire [EW-1:0] f_q;
    reg           f_rd;
    clk_cross_fifo #(
        .DSIZE(EW), .ASIZE(FIFO_ASIZE), .AEMPT(1), .AFULL((1 << FIFO_ASIZE) - 4)
    ) rec_fifo (
        .WrClock(cap_clk), .Reset(cap_rst), .WrEn(f_wr), .Data(f_wdata),
        .AlmostFull(f_afull), .Full(),
        .RdClock(usb_clk), .RPReset(usb_rst), .RdEn(f_rd), .Q(f_q),
        .AlmostEmpty(), .Empty(f_empty));

    // ======================================================================
    //  USB 側: レコード -> バイト列
    //    f_rd の次のクロックで f_q が出る -> nxt に置く -> cur に移して 1 バイトずつ書く
    // ======================================================================
    reg           pending;
    reg           nxt_v, cur_v;
    reg  [EW-1:0] nxt, cur;
    reg  [2:0]    idx;
    wire          pkt_full;
    wire          b_wr   = cur_v && !pkt_full;
    wire          b_last = b_wr && (idx == cur[EW-1 -: 3] - 3'd1);
    wire          cur_free = !cur_v || b_last;
    wire [7:0]    b_data = cur[idx*8 +: 8];

    always @(*) f_rd = !f_empty && !pending && !nxt_v;

    always @(posedge usb_clk) begin
        if (usb_rst) begin
            pending <= 1'b0; nxt_v <= 1'b0; cur_v <= 1'b0; idx <= 3'd0;
        end else begin
            pending <= f_rd;
            if (pending) begin nxt <= f_q; nxt_v <= 1'b1; end
            if (b_wr) idx <= idx + 3'd1;
            if (cur_free) begin
                if (nxt_v) begin
                    cur <= nxt; cur_v <= 1'b1; idx <= 3'd0;
                    nxt_v <= pending;          // 同じクロックで次が届いたら残す
                    if (pending) nxt <= f_q;
                end else begin
                    cur_v <= 1'b0; idx <= 3'd0;
                end
            end
        end
    end

    // ======================================================================
    //  パケット FIFO (4 KiB)。USB の再送はこの中で処理される
    // ======================================================================
    localparam PA = 12;
    wire [PA:0] wrnum;
    wire        pkt_empty;
    sniff_tx_pkt_fifo #(.DSIZE(8), .ASIZE(PA)) pkt_fifo (
        .CLK(usb_clk), .RSTn(!usb_rst),
        .write(b_wr), .iData(b_data),
        .pktfin(usb_txpktfin && usb_endpt == EP),
        .txact (usb_txact    && usb_endpt == EP),
        .read  (usb_txpop    && usb_endpt == EP),
        .oData(usb_txdat), .wrnum(wrnum), .full(pkt_full), .empty(pkt_empty));

    // 512 バイトたまるまでは待つ。ただし約 50us 増えなければ短いパケットでも送る
    reg [11:0] flush_cnt;
    wire       flush = (flush_cnt == 12'd3000);
    always @(posedge usb_clk)
        if (usb_rst || pkt_empty || (usb_txpktfin && usb_endpt == EP))
            flush_cnt <= 12'd0;
        else if (!flush)
            flush_cnt <= flush_cnt + 12'd1;

    reg [11:0] txlen_r;
    reg        cork_r;
    always @(posedge usb_clk) begin
        txlen_r <= (wrnum >= 13'd512) ? 12'd512 : wrnum[11:0];
        cork_r  <= pkt_empty || (wrnum < 13'd512 && !flush);
    end
    assign usb_txlen  = txlen_r;
    assign usb_txcork = cork_r;

endmodule

`default_nettype wire

// ============================================================================
//  sniff_tx_pkt_fifo : USB IN 用のパケット FIFO
//  esp32t/src/rtl/USB/USBUVCUART/sync_fifo/sync_tx_pkt_fifo.v (Gowin) のコピーで、
//  送信失敗で巻き戻すときに rp_next も戻すよう直したもの。
// ============================================================================
module sniff_tx_pkt_fifo
#(
    parameter DSIZE = 8,
    parameter ASIZE = 9
)
(
    input        CLK,
    input        RSTn,
    input        write,
    input        pktfin,
    input        txact,
    input        read,
    input  [7:0] iData,
    
    output [7:0] oData,
    output reg [ASIZE:0] wrnum,
    output       full,
    output       empty
);

reg [ASIZE:0] wp;          //write point should add 1 bit(N+1) 
reg [ASIZE:0] pkt_rp;      //write point should add 1 bit(N+1) 
reg [ASIZE:0] rp;          //read point
reg [ASIZE:0] rp_next;          //read point
reg [DSIZE - 1:0] RAM [0:(1<<ASIZE) - 1];  //deep 512, 8 bit RAM
reg [DSIZE - 1:0] oData_reg;   //regsiter of oData
reg [DSIZE - 1:0] oData_next;   //regsiter of oData
reg  txact_d0;
wire txact_rise;
wire txact_fall;
reg  req_d0;

always @ ( posedge CLK or negedge RSTn )
begin                  //write to RAM
    if (!RSTn)
    begin
        wp <= 'd0;
    end
    else if ( write & (~full))
    begin
        RAM[wp[ASIZE - 1:0]] <= iData;
        wp <= wp + 1'b1;
    end
end

always @ ( posedge CLK or negedge RSTn )
begin                  // read from RAM
    if (!RSTn)
    begin
        rp <= 'd0;
        rp_next <= 'd1;
    end
    //else if ( txact_rise ) begin
    else if ( txact_fall ) begin
        // 送信が終わった/失敗した: 確定した位置まで戻す。
        // 元の sync_tx_pkt_fifo は rp_next を戻さないため、再送パケットの 2 バイト目が化ける
        if ( read & (~empty)  ) begin
            rp <= pkt_rp + 1'b1;
            rp_next <= pkt_rp + 2'd2;
        end
        else begin
            rp <= pkt_rp;
            rp_next <= pkt_rp + 1'b1;
        end
    end
    else if ( read & (~empty)  ) begin
        rp <= rp + 1'b1;
        rp_next <= rp + 2'd2;
    end
end
always @ ( posedge CLK or negedge RSTn )
begin                  // read from RAM
    if (!RSTn) begin
        req_d0 <= 1'b0;
    end
    else begin
        req_d0 <= (read & (~empty));
    end
end
always @ ( posedge CLK or negedge RSTn )
begin                  // read from RAM
    if (!RSTn)
    begin
        oData_reg <= 'd0;
    end
    //else if ( read & (~empty)  ) begin
    //    oData_reg <= oData_next;
    //end
    else begin
        oData_reg <= RAM[rp[ASIZE - 1:0]];
    end
end
always @ ( posedge CLK or negedge RSTn )
begin                  // read from RAM
    if (!RSTn)
    begin
        oData_next <= 'd0;
    end
    else begin
        oData_next <= RAM[rp_next[ASIZE - 1:0]];
    end
end

always @ ( posedge CLK or negedge RSTn ) begin    // 
    if (!RSTn) begin
        txact_d0 <= 'd0;
    end
    else begin
        txact_d0 <= txact;
    end
end
assign txact_rise = txact&(!txact_d0);
assign txact_fall = txact_d0&(!txact);

always @ ( posedge CLK or negedge RSTn ) begin    // 
    if (!RSTn) begin
        pkt_rp <= 'd0;
    end
    else if (pktfin) begin
        pkt_rp <= rp;
    end
end
always @ ( posedge CLK or negedge RSTn ) begin    // 
    if (!RSTn) begin
        wrnum <= 'd0;
    end
    else begin
        //if (wp[ASIZE - 1 : 0] > pkt_rp[ASIZE - 1 : 0]) begin
        //    wrnum <= wp[ASIZE - 1 : 0] - pkt_rp[ASIZE - 1 : 0];
        //end
        if (wp[ASIZE : 0] >= pkt_rp[ASIZE : 0]) begin
            wrnum <= wp[ASIZE : 0] - pkt_rp[ASIZE : 0];
        end
        else begin
            wrnum <= {1'b1,wp[ASIZE - 1 : 0]} - {1'b0,pkt_rp[ASIZE - 1 : 0]};
        end
    end
end
assign full = ( (wp[ASIZE] ^ pkt_rp[ASIZE]) & (wp[ASIZE - 1:0] == pkt_rp[ASIZE - 1:0]) );
assign empty = ( wp == pkt_rp );
//assign oData = oData_reg;
assign oData = req_d0 ? oData_next : oData_reg;//RAM[rp[ASIZE - 1:0]];

endmodule
