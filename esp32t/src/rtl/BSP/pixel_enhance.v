// ---------------------------------------------------------------------------
// pixel_enhance: checkerboard de-dither for the Chromatic LCD path.
//
// Bit-exact model: tools/dedither/hwmodel.py (verified by tools/dedither/
// verify_pe.py, which runs this RTL in iverilog under GB-like timing).
//
// Data flow (per output pixel, all on hClk):
//   capture line (GB timing) -> [S1 checker centre] -> [S2 confirm]
//   -> [S3 member/partner] -> [S4 parity+hole fill] -> [S5 linear blend]
//   -> 12-bit linear + 6-bit code out
//
// Streaming scheme
//   * Each finished GB line triggers a "slot": a burst of T ticks, 4 clocks
//     per tick. Slot n feeds input line n and outputs line n-ROW_LAG.
//     After line 143 the scheduler adds ROW_LAG flush slots (in vblank),
//     spaced like real lines, so every frame is complete before the next
//     vsync. Output sync signals are regenerated, so the panel and USB paths
//     simply see a stream that is ROW_LAG (4) lines late (~0.4 ms).
//   * Every plane has a line buffer (pe_bank) that is read for all its lines
//     at the current column in phases 0-2 and written in phase 3, then the
//     column is shifted into the consumer's window registers at tick end.
//   * Window cells carry a valid bit derived from coordinates, so off-screen
//     pixels never compare equal to anything, whatever the RAM holds.
//
// Coordinates during tick tau of slot n (see hwmodel.py for the algorithms):
//   K  live (n, tau)        S1 -> C  (n-1, tau-2)   S2 -> CF (n-2, tau-4)
//   S3 -> MP (n-3, tau-6)   S4, S5 -> out (n-4, tau-8)
// ---------------------------------------------------------------------------
module pixel_enhance #(
    parameter T    = 192,          // ticks per slot (>= 160 + 9)
    parameter PER0 = 1824          // default line period in clocks
)(
    input             clk,
    input             rst,
    input             enable,      // sampled at vsync: 0 = pass-through
    // input: GB pixel stream
    input             in_valid,
    input      [17:0] in_pixel,    // {B,G,R} 6 bit each
    input             in_hsync,    // lcd_mode[1]: high in OAM scan + transfer
    input             in_vsync,
    // output: same format, ROW_LAG lines later, plus linear light
    output reg        out_valid,
    output reg [17:0] out_pixel,
    output reg [35:0] out_lin,     // {B,G,R} 12 bit linear each
    output reg        out_hsync,
    output reg        out_vsync
);
    localparam ROWS = 144, COLS = 160;
    localparam ROW_LAG = 4;

    // ======================================================= capture ======
    reg  [17:0] capbuf [0:511];
    integer ci;
    initial for (ci = 0; ci < 512; ci = ci + 1) capbuf[ci] = 0;
    reg  [7:0]  line_cnt;
    reg  [7:0]  cap_x;
    reg         hs_d, vs_d;
    wire        vs_rise = in_vsync & ~vs_d;
    wire        hs_rise = in_hsync & ~hs_d;
    wire        hs_fall = ~in_hsync & hs_d;

    always @(posedge clk)
        if (in_valid && cap_x < COLS && line_cnt < ROWS)
            capbuf[{line_cnt[0], cap_x}] <= in_pixel;

    // ===================================================== scheduler ======
    reg         start;
    reg  [7:0]  start_n;
    reg  [11:0] per, since;
    reg  [3:0]  flush_left;
    reg         en_frame;

    always @(posedge clk) begin
        hs_d  <= in_hsync;
        vs_d  <= in_vsync;
        start <= 1'b0;
        if (rst) begin
            line_cnt   <= ROWS;
            cap_x      <= COLS;
            flush_left <= 0;
            per        <= PER0;
            since      <= 0;
            en_frame   <= 1'b0;
        end else begin
            if (since != 12'hFFF) since <= since + 1'b1;
            if (hs_rise)
                cap_x <= 0;
            else if (in_valid && cap_x < COLS)
                cap_x <= cap_x + 1'b1;

            if (vs_rise) begin
                line_cnt   <= 0;
                flush_left <= 0;
                en_frame   <= enable;
            end else if (hs_fall && line_cnt < ROWS) begin
                start    <= 1'b1;
                start_n  <= line_cnt;
                line_cnt <= line_cnt + 1'b1;
                if (line_cnt != 0 && since > 12'd800 && since < 12'd3000)
                    per <= since;
                since <= 0;
                if (line_cnt == ROWS - 1) flush_left <= ROW_LAG;
            end else if (flush_left != 0 && since >= per) begin
                start      <= 1'b1;
                start_n    <= ROWS + ROW_LAG - flush_left;
                flush_left <= flush_left - 1'b1;
                since      <= 0;
            end
        end
    end

    // ========================================================== burst =====
    reg         busy;
    reg  [7:0]  n;
    reg  [7:0]  tau;
    reg  [1:0]  ph;
    wire        adv = start & ~busy;
    wire        tick_end = busy & (ph == 2'd3);

    always @(posedge clk) begin
        if (rst) begin
            busy <= 1'b0;
            ph   <= 2'd0;
        end else if (adv) begin
            busy <= 1'b1;
            n    <= start_n;
            tau  <= 0;
            ph   <= 0;
        end else if (busy) begin
            ph <= ph + 1'b1;
            if (ph == 2'd3) begin
                tau <= tau + 1'b1;
                if (tau == T - 1) busy <= 1'b0;
            end
        end
    end

    // coordinate validity helpers (signed arithmetic on 10 bits)
    function rowv(input [7:0] nn, input integer off);
        integer r;
        begin r = nn - off; rowv = (r >= 0) && (r < ROWS); end
    endfunction
    function colv(input [7:0] tt, input integer off);
        integer c;
        begin c = tt - off; colv = (c >= 0) && (c < COLS); end
    endfunction
    function [8:0] bcol(input [7:0] tt, input integer off);   // bank column
        integer c;
        begin c = tt - off; bcol = (c >= 0 && c < T) ? c[8:0] : 9'h1FF; end
    endfunction

    // =================================================== stage 0: K =======
    // Window cells are packed into flat vectors (so that every combinational
    // block sees them as plain operands): cell (r, j) of a window with J
    // columns and cell width CW starts at bit ((r*J + j-1) * CW).
    reg  [17:0] kq;
    always @(posedge clk) if (busy && ph == 2'd0) kq <= capbuf[{n[0], tau}];
    wire kv_live = rowv(n, 0) && colv(tau, 0);

    wire [5*18-1:0] k_hist;
    pe_bank #(.WD(18), .N(5), .T(T)) u_kbank (
        .clk(clk), .adv(adv), .busy(busy), .ph(ph), .col(bcol(tau, 0)),
        .wdata(kq), .rdata(k_hist));

    // K window: rows n-r (r=0..5), columns tau-j (j=1..9); bit 18 = valid
    `define KI(r,j) ((((r)*9)+(j)-1)*19)
    reg [6*9*19-1:0] KW;
    integer r, j;
    always @(posedge clk) if (tick_end) begin
        for (r = 0; r < 6; r = r + 1)
            for (j = 9; j > 1; j = j - 1)
                KW[`KI(r,j) +: 19] <= KW[`KI(r,j-1) +: 19];
        KW[`KI(0,1) +: 19] <= {kv_live, kq};
        for (r = 1; r < 6; r = r + 1)
            KW[`KI(r,1) +: 19] <= {rowv(n, r) && colv(tau, 0), k_hist[(r-1)*18 +: 18]};
    end

    function eqk(input [18:0] a, input [18:0] b);
        eqk = a[18] & b[18] & (a[17:0] == b[17:0]);
    endfunction

    // ============================================ stage 1: centre C =======
    // centre (n-1, tau-2) = K(1,2)
    wire [18:0] s1A = KW[`KI(1,2) +: 19], s1B = KW[`KI(1,3) +: 19];
    wire c_live = en_frame & s1A[18] & s1B[18] & (s1A[17:0] != s1B[17:0])
                & eqk(KW[`KI(2,2) +: 19], s1B) & eqk(KW[`KI(0,2) +: 19], s1B)
                & eqk(KW[`KI(1,1) +: 19], s1B)
                & eqk(KW[`KI(2,3) +: 19], s1A) & eqk(KW[`KI(2,1) +: 19], s1A)
                & eqk(KW[`KI(0,3) +: 19], s1A) & eqk(KW[`KI(0,1) +: 19], s1A);

    wire [1:0] c_hist;         // previous two lines at column tau-2 (u_bitbank)

    // C window: rows n-1-r, columns tau-2-j (r=0..2, j=1..3)
    `define I3(r,j) (((r)*3)+(j)-1)
    reg [8:0] CW;
    always @(posedge clk) if (tick_end) begin
        for (r = 0; r < 3; r = r + 1)
            for (j = 3; j > 1; j = j - 1)
                CW[`I3(r,j)] <= CW[`I3(r,j-1)];
        CW[`I3(0,1)] <= c_live;
        CW[`I3(1,1)] <= c_hist[0] & rowv(n, 2) & colv(tau, 2);
        CW[`I3(2,1)] <= c_hist[1] & rowv(n, 3) & colv(tau, 2);
    end

    // =========================================== stage 2: confirm CF ======
    // centre (n-2, tau-4) = C(1,2)
    wire cf_live = CW[`I3(1,2)] & (CW[`I3(2,2)] | CW[`I3(0,2)] | CW[`I3(1,3)] | CW[`I3(1,1)]);

    wire [1:0] cf_hist;        // previous two lines at column tau-4 (u_bitbank)

    // CF window: rows n-2-r, columns tau-4-j
    reg [8:0] CFW;
    always @(posedge clk) if (tick_end) begin
        for (r = 0; r < 3; r = r + 1)
            for (j = 3; j > 1; j = j - 1)
                CFW[`I3(r,j)] <= CFW[`I3(r,j-1)];
        CFW[`I3(0,1)] <= cf_live;
        CFW[`I3(1,1)] <= cf_hist[0] & rowv(n, 3) & colv(tau, 4);
        CFW[`I3(2,1)] <= cf_hist[1] & rowv(n, 4) & colv(tau, 4);
    end

    // ======================================== stage 3: member / partner ===
    // q = (n-3, tau-6): CF(1-dy, 2-dx); centre colour K(3-dy, 6-dx),
    // its left neighbour K(3-dy, 7-dx); first hit in raster order wins.
    reg        mp_mem;
    reg [17:0] mp_partner, s3a, s3b;
    integer dy, dx;
    always @* begin
        mp_mem = 1'b0;
        s3a = 18'd0;
        s3b = 18'd0;
        for (dy = 1; dy >= -1; dy = dy - 1)          // reverse raster order:
            for (dx = 1; dx >= -1; dx = dx - 1)      // the last assignment is
                if (CFW[`I3(1-dy, 2-dx)]) begin      // the first hit
                    mp_mem = 1'b1;
                    s3a = KW[`KI(3-dy, 6-dx) +: 18];
                    s3b = KW[`KI(3-dy, 7-dx) +: 18];
                end
        mp_partner = (KW[`KI(3,6) +: 18] == s3a) ? s3b : s3a;
    end
    wire [18:0] mp_live = {mp_mem, mp_partner};

    // 2 x 18 bit fills one 36-bit wide BSRAM; the member bits are in u_bitbank
    wire [2*18-1:0] mp_hist;
    wire [1:0]      mm_hist;
    pe_hist #(.WD(36), .T(T)) u_mpbank (
        .clk(clk), .busy(busy), .ph(ph), .rcol(bcol(tau, 6)), .wcol(bcol(tau, 6)),
        .wdata({mp_hist[17:0], mp_partner}), .rdata(mp_hist));

    // C, CF and member bits share one BSRAM (the GW5A-25 has no LUTRAM). The
    // word {mm, cf, c} x {2 lines older, 1 line older} is read once, at the
    // earliest column needed (tau-2, for C), and delayed to tau-4 for CF and
    // tau-6 for the member bits. It is written back at column tau-6, when the
    // last of the three new bits is known.
    wire [5:0] hq;
    reg  [5:0] hq1, hq2, hq3, hq4;
    reg  [3:0] cl_d;                              // c_live, 1..4 ticks ago
    reg  [1:0] cfl_d;                             // cf_live, 1..2 ticks ago
    always @(posedge clk) if (tick_end) begin
        {hq4, hq3, hq2, hq1} <= {hq3, hq2, hq1, hq};
        cl_d  <= {cl_d[2:0], c_live};
        cfl_d <= {cfl_d[0], cf_live};
    end
    assign c_hist  = hq[1:0];
    assign cf_hist = hq2[3:2];
    assign mm_hist = hq4[5:4];
    pe_hist #(.WD(6), .T(T)) u_bitbank (
        .clk(clk), .busy(busy), .ph(ph), .rcol(bcol(tau, 2)), .wcol(bcol(tau, 6)),
        .wdata({hq4[4], mp_mem, hq4[2], cfl_d[1], hq4[0], cl_d[3]}), .rdata(hq));

    // MP window: rows n-3-r, columns tau-6-j; bit 18 = member (& valid)
    `define MI(r,j) ((((r)*3)+(j)-1)*19)
    reg [9*19-1:0] MPW;
    always @(posedge clk) if (tick_end) begin
        for (r = 0; r < 3; r = r + 1)
            for (j = 3; j > 1; j = j - 1)
                MPW[`MI(r,j) +: 19] <= MPW[`MI(r,j-1) +: 19];
        MPW[`MI(0,1) +: 19] <= mp_live;
        MPW[`MI(1,1) +: 19] <= {mm_hist[0] & rowv(n, 4) & colv(tau, 6), mp_hist[17:0]};
        MPW[`MI(2,1) +: 19] <= {mm_hist[1] & rowv(n, 5) & colv(tau, 6), mp_hist[35:18]};
    end

    // ===================================== stage 4: parity + hole fill ====
    // q = (n-4, tau-8): MP(1,2), K(4,8); neighbours up, down, left, right
    wire [18:0] kq4  = KW[`KI(4,8) +: 19];
    wire [18:0] knb0 = KW[`KI(5,8) +: 19], knb1 = KW[`KI(3,8) +: 19];
    wire [18:0] knb2 = KW[`KI(4,9) +: 19], knb3 = KW[`KI(4,7) +: 19];
    wire [18:0] mq4  = MPW[`MI(1,2) +: 19];
    wire [18:0] mnb0 = MPW[`MI(2,2) +: 19], mnb1 = MPW[`MI(0,2) +: 19];
    wire [18:0] mnb2 = MPW[`MI(1,3) +: 19], mnb3 = MPW[`MI(1,1) +: 19];

    function [17:0] mn(input [17:0] a, input [17:0] b); mn = (a < b) ? a : b; endfunction
    function [17:0] mx(input [17:0] a, input [17:0] b); mx = (a < b) ? b : a; endfunction
    // hole-fill test for neighbour pair (1, 2): returns 1 if q takes pair 1
    function hole(input [18:0] q, input [18:0] k1, input [18:0] m1,
                  input [18:0] k2, input [18:0] m2);
        hole = m1[18] & m2[18]
             & (mn(k1[17:0], m1[17:0]) == mn(k2[17:0], m2[17:0]))
             & (mx(k1[17:0], m1[17:0]) == mx(k2[17:0], m2[17:0]))
             & q[18] & ((q[17:0] == k1[17:0]) | (q[17:0] == m1[17:0]));
    endfunction

    reg        cand_v, own, good, ptake, has_pair, inp;
    reg [17:0] ca, cb, other, pa, pb;
    reg [2:0]  cnt;
    reg [18:0] kn;
    integer k;
    always @* begin
        cand_v = 1'b1;
        ca = 18'd0; cb = 18'd0;
        if      (mnb0[18]) begin ca = knb0[17:0]; cb = mnb0[17:0]; end
        else if (mnb1[18]) begin ca = knb1[17:0]; cb = mnb1[17:0]; end
        else if (mnb2[18]) begin ca = knb2[17:0]; cb = mnb2[17:0]; end
        else if (mnb3[18]) begin ca = knb3[17:0]; cb = mnb3[17:0]; end
        else cand_v = 1'b0;
        own   = cand_v & kq4[18] & ((kq4[17:0] == ca) | (kq4[17:0] == cb));
        other = (kq4[17:0] == ca) ? cb : ca;
        good  = 1'b1;
        cnt   = 3'd0;
        for (k = 0; k < 4; k = k + 1) begin
            kn  = (k == 0) ? knb0 : (k == 1) ? knb1 : (k == 2) ? knb2 : knb3;
            inp = cand_v & kn[18] & ((kn[17:0] == ca) | (kn[17:0] == cb));
            if (inp && kn[17:0] != other) good = 1'b0;
            if (inp && kn[17:0] == other) cnt = cnt + 1'b1;
        end
        ptake = ~mq4[18] & own & good & (cnt >= 3'd2);

        has_pair = kq4[18];
        pa = kq4[17:0]; pb = mq4[17:0];
        if (mq4[18]) begin
            pa = kq4[17:0]; pb = mq4[17:0];
        end else if (ptake) begin
            pa = ca; pb = cb;
        end else if (hole(kq4, knb2, mnb2, knb3, mnb3)) begin
            pa = knb2[17:0]; pb = mnb2[17:0];
        end else if (hole(kq4, knb0, mnb0, knb1, mnb1)) begin
            pa = knb0[17:0]; pb = mnb0[17:0];
        end else
            has_pair = 1'b0;
    end

    // ======================================== stage 5: linear blend, out ==
    // channel = phase (0 R, 1 G, 2 B). An unpaired pixel is blended with
    // itself, which gives its exact linear value. The linear output is not
    // re-quantised; the 6-bit code (USB, uncorrected LCD) comes from enc6,
    // whose result arrives one phase later.
    wire [17:0] qa5 = has_pair ? pa : kq4[17:0];
    wire [17:0] qb5 = has_pair ? pb : kq4[17:0];
    wire [5:0]  s5_a = (ph == 2'd0) ? qa5[5:0] : (ph == 2'd1) ? qa5[11:6] : qa5[17:12];
    wire [5:0]  s5_b = (ph == 2'd0) ? qb5[5:0] : (ph == 2'd1) ? qb5[11:6] : qb5[17:12];
    wire [11:0] s5_la, s5_lb;
    pe_deg64 u_deg_s5a (.a(s5_a), .q(s5_la));
    pe_deg64 u_deg_s5b (.a(s5_b), .q(s5_lb));
    wire [12:0] s5_sum = s5_la + s5_lb;
    wire [11:0] s5_lin = s5_sum[12:1];

    wire [5:0]  enc_q;
    pe_enc6_rom u_enc6 (.clk(clk), .addr(s5_lin[11:1]), .q(enc_q));

    reg [11:0] lin_r, lin_g, lin_b;
    reg [5:0]  cod_r, cod_g;
    always @(posedge clk) begin
        if (busy && ph == 2'd0) lin_r <= s5_lin;
        if (busy && ph == 2'd1) begin lin_g <= s5_lin; cod_r <= enc_q; end
        if (busy && ph == 2'd2) begin lin_b <= s5_lin; cod_g <= enc_q; end

        out_valid <= tick_end & kq4[18];
        if (tick_end) begin
            out_lin   <= {lin_b, lin_g, lin_r};
            out_pixel <= has_pair ? {enc_q, cod_g, cod_r} : kq4[17:0];
        end
        out_hsync <= busy && (n >= ROW_LAG) && (n < ROWS + ROW_LAG);
        out_vsync <= busy && (n == ROW_LAG);
    end

    // power-up state (FPGA registers start at 0; keeps simulation X-free)
    initial begin
        KW = 0; CW = 0; CFW = 0; MPW = 0; kq = 0;
        hq1 = 0; hq2 = 0; hq3 = 0; hq4 = 0; cl_d = 0; cfl_d = 0;
    end
endmodule

// ---------------------------------------------------------------------------
// Line buffer bank: N (<= 5) lines of 192 entries. Every tick (4 clocks) it
// reads all N lines at column `col` (2 per clock in phases 0-2: k=1,2 / 3,4 /
// 5) and writes `wdata` to the current line in phase 3. rdata[k-1] holds the
// row k lines older than the one being written; valid during phase 3.
// ---------------------------------------------------------------------------
module pe_bank #(
    parameter WD = 18,
    parameter N  = 2,
    parameter T  = 192
)(
    input               clk,
    input               adv,
    input               busy,
    input      [1:0]    ph,
    input      [8:0]    col,       // 0x1FF = off the line: no write
    input      [WD-1:0] wdata,
    output     [N*WD-1:0] rdata
);
    localparam AW = (N * T > 512) ? 10 : 9;
    reg [WD-1:0] mem [0:N*T-1];
    reg [3:0]    wl = 0;
    integer mi;
    initial for (mi = 0; mi < N*T; mi = mi + 1) mem[mi] = 0;
    always @(posedge clk) if (adv) wl <= (wl == N - 1) ? 4'd0 : wl + 1'b1;

    // line holding the row kk lines older than the one being written (kk > N
    // is never used; it is clamped). 192 = 128 + 64, so no multiplier.
    function [AW-1:0] line_addr(input [3:0] w, input [8:0] c, input [2:0] kk);
        reg [3:0]  l;
        reg [10:0] base;
        begin
            l = (kk >= N) ? w : (w >= kk) ? w - kk : w + N - kk;
            base = {l, 7'd0} + {l, 6'd0};
            line_addr = base + (c == 9'h1FF ? 9'd0 : c);
        end
    endfunction

    wire [AW-1:0] addr_a = line_addr(wl, col, ph == 2'd0 ? 3'd1 : ph == 2'd1 ? 3'd3 : 3'd5);
    wire [AW-1:0] addr_b = line_addr(wl, col, ph == 2'd0 ? 3'd2 : ph == 2'd1 ? 3'd4 : 3'd0);
    wire          we_b   = busy && ph == 2'd3 && col != 9'h1FF;

    reg [WD-1:0] qa, qb;
    always @(posedge clk) qa <= mem[addr_a];
    // Port B: write-first ("normal" mode). GW5A BSRAM has no read-before-write.
    // qb after a phase-3 write is never used: rdata is taken at phase 3, from
    // the phase-2 reads, and the phase-0 read replaces qb before phase 1.
    always @(posedge clk) begin
        if (we_b) begin
            mem[addr_b] <= wdata;
            qb <= wdata;
        end else
            qb <= mem[addr_b];
    end

    reg [WD-1:0] r1, r2, r3, r4;
    always @(posedge clk) begin
        if (ph == 2'd1) begin r1 <= qa; r2 <= qb; end
        if (ph == 2'd2) begin r3 <= qa; r4 <= qb; end
    end
    wire [5*WD-1:0] all = {qa, r4, r3, r2, r1};
    assign rdata = all[N*WD-1:0];
endmodule

// ---------------------------------------------------------------------------
// Per-column history word: one read (phase 0, rdata valid from phase 1) and
// one write (phase 3) per tick. The word holds the last lines side by side,
// so the caller shifts them along when writing back.
// ---------------------------------------------------------------------------
module pe_hist #(
    parameter WD = 6,
    parameter T  = 192
)(
    input               clk,
    input               busy,
    input      [1:0]    ph,
    input      [8:0]    rcol,
    input      [8:0]    wcol,      // 0x1FF = off the line: no write
    input      [WD-1:0] wdata,
    output reg [WD-1:0] rdata
);
    reg [WD-1:0] mem [0:T-1] /* synthesis syn_ramstyle = "block_ram" */;
    integer i;
    initial begin
        rdata = 0;
        for (i = 0; i < T; i = i + 1) mem[i] = 0;
    end
    wire       we = busy && ph == 2'd3 && wcol != 9'h1FF;
    wire [7:0] ra = (rcol == 9'h1FF) ? 8'd0 : rcol[7:0];
    always @(posedge clk) if (we) mem[wcol[7:0]] <= wdata;
    always @(posedge clk) if (ph == 2'd0) rdata <= mem[ra];
endmodule
