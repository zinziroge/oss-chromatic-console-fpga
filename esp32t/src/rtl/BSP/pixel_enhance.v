// ---------------------------------------------------------------------------
// pixel_enhance: de-dither + MLAA for the Chromatic LCD path.
//
// Bit-exact model: tools/dedither/hwmodel.py (verified by tools/dedither/
// verify_pe.py, which runs this RTL in iverilog under GB-like timing).
//
// Data flow (per output pixel, all on hClk):
//   capture line (GB timing) -> [S1 checker centre] -> [S2 confirm]
//   -> [S3 member/partner] -> [S4 parity+hole fill, S5 blend code]
//   -> [S6 MLAA flags] -> [S7 MLAA runs + blend] -> linear + 6-bit out
//
// Streaming scheme
//   * Each finished GB line triggers a "slot": a burst of T ticks, 4 clocks
//     per tick. Slot n feeds input line n and outputs line n-ROW_LAG.
//     After line 143 the scheduler adds ROW_LAG flush slots (in vblank),
//     spaced like real lines, so every frame is complete before the next
//     vsync. Output sync signals are regenerated, so the panel and USB paths
//     simply see a stream that is ROW_LAG (9) lines late (~1 ms).
//   * Every plane has a line buffer (pe_bank) that is read for all its lines
//     at the current column in phases 0-2 and written in phase 3, then the
//     column is shifted into the consumer's window registers at tick end.
//   * Window cells carry a valid bit derived from coordinates, so off-screen
//     pixels never compare equal to anything, whatever the RAM holds.
//
// Coordinates during tick tau of slot n (see hwmodel.py for the algorithms):
//   K  live (n, tau)        S1 -> C  (n-1, tau-2)   S2 -> CF (n-2, tau-4)
//   S3 -> MP (n-3, tau-6)   S4 -> P  (n-4, tau-8)   S6 -> F  (n-6, tau-11)
//   S7 -> out (n-9, tau-20), presented one tick later.
// ---------------------------------------------------------------------------
module pixel_enhance #(
    parameter T    = 192,          // ticks per slot (>= 160 + 21)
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
    localparam MAXH = 8, MAXV = 3;
    localparam ROW_LAG = 6 + MAXV;                 // 9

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

    wire [1:0] c_hist;
    pe_bank #(.WD(1), .N(2), .T(T)) u_cbank (
        .clk(clk), .adv(adv), .busy(busy), .ph(ph), .col(bcol(tau, 2)),
        .wdata(c_live), .rdata(c_hist));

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

    wire [1:0] cf_hist;
    pe_bank #(.WD(1), .N(2), .T(T)) u_cfbank (
        .clk(clk), .adv(adv), .busy(busy), .ph(ph), .col(bcol(tau, 4)),
        .wdata(cf_live), .rdata(cf_hist));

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

    wire [2*19-1:0] mp_hist;
    pe_bank #(.WD(19), .N(2), .T(T)) u_mpbank (
        .clk(clk), .adv(adv), .busy(busy), .ph(ph), .col(bcol(tau, 6)),
        .wdata(mp_live), .rdata(mp_hist));

    // MP window: rows n-3-r, columns tau-6-j; bit 18 = member (& valid)
    `define MI(r,j) ((((r)*3)+(j)-1)*19)
    reg [9*19-1:0] MPW;
    always @(posedge clk) if (tick_end) begin
        for (r = 0; r < 3; r = r + 1)
            for (j = 3; j > 1; j = j - 1)
                MPW[`MI(r,j) +: 19] <= MPW[`MI(r,j-1) +: 19];
        MPW[`MI(0,1) +: 19] <= mp_live;
        MPW[`MI(1,1) +: 19] <= {mp_hist[18] & rowv(n, 4) & colv(tau, 6), mp_hist[17:0]};
        MPW[`MI(2,1) +: 19] <= {mp_hist[37] & rowv(n, 5) & colv(tau, 6), mp_hist[36:19]};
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

    // ================================== stage 5: blend in linear, code ====
    // channel = phase (0 R, 1 G, 2 B); enc6 port A, result next phase
    wire [5:0]  s5_a = (ph == 2'd0) ? pa[5:0] : (ph == 2'd1) ? pa[11:6] : pa[17:12];
    wire [5:0]  s5_b = (ph == 2'd0) ? pb[5:0] : (ph == 2'd1) ? pb[11:6] : pb[17:12];
    wire [11:0] s5_la, s5_lb;
    pe_deg64 u_deg_s5a (.a(s5_a), .q(s5_la));
    pe_deg64 u_deg_s5b (.a(s5_b), .q(s5_lb));
    wire [12:0] s5_sum = s5_la + s5_lb;
    wire [11:0] s5_lin = s5_sum[12:1];

    wire [5:0]  enc_qa, enc_qb;
    reg  [10:0] enc_ab;
    pe_enc6_rom u_enc6 (.clk(clk), .addr_a(s5_lin[11:1]), .q_a(enc_qa),
                        .addr_b(enc_ab), .q_b(enc_qb));
    reg [5:0] s5_r, s5_g;
    always @(posedge clk) begin
        if (busy && ph == 2'd1) s5_r <= enc_qa;
        if (busy && ph == 2'd2) s5_g <= enc_qa;
    end
    // valid during phase 3
    wire [17:0] p_live  = has_pair ? {enc_qa, s5_g, s5_r} : kq4[17:0];
    wire        pv_live = kq4[18];

    wire [6*18-1:0] p_hist;
    pe_bank #(.WD(18), .N(6), .T(T)) u_pbank (
        .clk(clk), .adv(adv), .busy(busy), .ph(ph), .col(bcol(tau, 8)),
        .wdata(p_live), .rdata(p_hist));

    // P window: rows n-4-r (r=0..6), columns tau-8-j (j=1..13)
    `define PI(r,j) ((((r)*13)+(j)-1)*19)
    reg [7*13*19-1:0] PW;
    always @(posedge clk) if (tick_end) begin
        for (r = 0; r < 7; r = r + 1)
            for (j = 13; j > 1; j = j - 1)
                PW[`PI(r,j) +: 19] <= PW[`PI(r,j-1) +: 19];
        PW[`PI(0,1) +: 19] <= {pv_live, p_live};
        for (r = 1; r < 7; r = r + 1)
            PW[`PI(r,1) +: 19] <= {rowv(n, 4 + r) && colv(tau, 8), p_hist[(r-1)*18 +: 18]};
    end

    // ============================================ stage 6: MLAA flags =====
    // centre (n-6, tau-11): P at offset (dy, dx) = P(2-dy, 3-dx)
    `define P6(dy,dx) PW[`PI(2-(dy), 3-(dx)) +: 19]
    wire [18:0] T6 = `P6(0,0), Bh6 = `P6(1,0), Bv6 = `P6(0,1);
    wire Eh = en_frame & T6[18] & Bh6[18] & (T6[17:0] != Bh6[17:0]);
    wire Sh = Eh & eqk(`P6(0,-1), T6) & eqk(`P6(1,-1), Bh6);
    wire Ev = en_frame & T6[18] & Bv6[18] & (T6[17:0] != Bv6[17:0]);
    wire Sv = Ev & eqk(`P6(-1,0), T6) & eqk(`P6(-1,1), Bv6);
    // run ends (chain-checked): 1 = up, 2 = down
    wire hl_up = eqk(`P6(0,-1), Bh6) & eqk(`P6(-1,-1), T6) & eqk(`P6(0,-2), Bh6) & eqk(`P6(-1,-2), T6);
    wire hl_dn = eqk(`P6(1,-1), T6) & eqk(`P6(2,-1), Bh6) & eqk(`P6(1,-2), T6) & eqk(`P6(2,-2), Bh6);
    wire hr_up = eqk(`P6(0,1), Bh6) & eqk(`P6(-1,1), T6) & eqk(`P6(0,2), Bh6) & eqk(`P6(-1,2), T6);
    wire hr_dn = eqk(`P6(1,1), T6) & eqk(`P6(2,1), Bh6) & eqk(`P6(1,2), T6) & eqk(`P6(2,2), Bh6);
    wire vu_up = eqk(`P6(-1,0), Bv6) & eqk(`P6(-1,-1), T6) & eqk(`P6(-2,0), Bv6) & eqk(`P6(-2,-1), T6);
    wire vu_dn = eqk(`P6(-1,1), T6) & eqk(`P6(-1,2), Bv6) & eqk(`P6(-2,1), T6) & eqk(`P6(-2,2), Bv6);
    wire vd_up = eqk(`P6(1,0), Bv6) & eqk(`P6(1,-1), T6) & eqk(`P6(2,0), Bv6) & eqk(`P6(2,-1), T6);
    wire vd_dn = eqk(`P6(1,1), T6) & eqk(`P6(1,2), Bv6) & eqk(`P6(2,1), T6) & eqk(`P6(2,2), Bv6);
    wire [1:0] Lh = Eh ? (hl_up ? 2'd1 : hl_dn ? 2'd2 : 2'd0) : 2'd0;
    wire [1:0] Rh = Eh ? (hr_up ? 2'd1 : hr_dn ? 2'd2 : 2'd0) : 2'd0;
    wire [1:0] Uv = Ev ? (vu_up ? 2'd1 : vu_dn ? 2'd2 : 2'd0) : 2'd0;
    wire [1:0] Dv = Ev ? (vd_up ? 2'd1 : vd_dn ? 2'd2 : 2'd0) : 2'd0;
    wire thin_v = T6[18] & ~eqk(`P6(-1,0), T6) & ~eqk(`P6(1,0), T6);
    wire thin_h = T6[18] & ~eqk(`P6(0,-1), T6) & ~eqk(`P6(0,1), T6);
    // flag word: [0]Eh [1]Sh [3:2]Lh [5:4]Rh [6]Ev [7]Sv [9:8]Uv [11:10]Dv
    //            [12]thin_v [13]thin_h
    wire [13:0] f_live = {thin_h, thin_v, Dv, Uv, Sv, Ev, Rh, Lh, Sh, Eh};

    wire [5*14-1:0] f_hist;
    pe_bank #(.WD(14), .N(5), .T(T)) u_fbank (
        .clk(clk), .adv(adv), .busy(busy), .ph(ph), .col(bcol(tau, 11)),
        .wdata(f_live), .rdata(f_hist));

    // F window: rows n-6-r (r=0..5), columns tau-11-j (j=1..16); off-screen
    // cells are zero (no edges, no runs).
    `define FI(r,j) ((((r)*16)+(j)-1)*14)
    reg [6*16*14-1:0] FW;
    always @(posedge clk) if (tick_end) begin
        for (r = 0; r < 6; r = r + 1)
            for (j = 16; j > 1; j = j - 1)
                FW[`FI(r,j) +: 14] <= FW[`FI(r,j-1) +: 14];
        FW[`FI(0,1) +: 14] <= (rowv(n, 6) && colv(tau, 11)) ? f_live : 14'd0;
        for (r = 1; r < 6; r = r + 1)
            FW[`FI(r,1) +: 14] <= (rowv(n, 6 + r) && colv(tau, 11)) ? f_hist[(r-1)*14 +: 14] : 14'd0;
    end

    // power-up state (FPGA registers start at 0; keeps simulation X-free)
    initial begin
        KW = 0; CW = 0; CFW = 0; MPW = 0; PW = 0; FW = 0; kq = 0;
    end

    // ============================================ stage 7: MLAA blend =====
    // pixel (y, x) = (n-9, tau-20): flag row y is r=3, column x is j=9.
    // Horizontal run selection on one flag row (16 words, j=1..16; column
    // x+d is j=9-d). Returns {take, L[3:0], pos[2:0], z}.
    function [8:0] hsel(input [16*14-1:0] row, input [1:0] kind);
        integer qq;
        reg [4:0] i, jx, L;
        reg       stop;
        reg [1:0] le, re;
        begin
            hsel = 9'd0;
            if (row[(9-1)*14 + 0]) begin
                i = 0; stop = 0;
                for (qq = 0; qq < MAXH; qq = qq + 1)
                    if (!stop && row[(9+qq-1)*14 + 1]) i = i + 1; else stop = 1;
                jx = 0; stop = 0;
                for (qq = 1; qq <= MAXH; qq = qq + 1)
                    if (!stop && row[(9-qq-1)*14 + 1]) jx = jx + 1; else stop = 1;
                L = i + jx + 1;
                if (i < MAXH && jx < MAXH && L <= MAXH && L >= 2) begin
                    le = row[(9+i-1)*14 + 2 +: 2];
                    re = row[(9-jx-1)*14 + 4 +: 2];
                    if (!(le == 2'd0 && re == 2'd0) && le != re) begin
                        if (le == kind)
                            hsel = {1'b1, L[3:0], i[2:0], (le != 0) && (re != 0)};
                        else if (re == kind)
                            hsel = {1'b1, L[3:0], L[2:0] - 3'd1 - i[2:0], (le != 0) && (re != 0)};
                    end
                end
            end
        end
    endfunction

    // Vertical run selection on one flag column (6 words, r=0..5; row y+d
    // is r=3-d).
    function [8:0] vsel(input [6*14-1:0] cl, input [1:0] kind);
        integer qq;
        reg [4:0] i, jx, L;
        reg       stop;
        reg [1:0] le, re;
        begin
            vsel = 9'd0;
            if (cl[3*14 + 6]) begin
                i = 0; stop = 0;
                for (qq = 0; qq < MAXV; qq = qq + 1)
                    if (!stop && cl[(3+qq)*14 + 7]) i = i + 1; else stop = 1;
                jx = 0; stop = 0;
                for (qq = 1; qq <= MAXV; qq = qq + 1)
                    if (!stop && cl[(3-qq)*14 + 7]) jx = jx + 1; else stop = 1;
                L = i + jx + 1;
                if (i < MAXV && jx < MAXV && L <= MAXV && L >= 2) begin
                    le = cl[(3+i)*14 + 8 +: 2];
                    re = cl[(3-jx)*14 + 10 +: 2];
                    if (!(le == 2'd0 && re == 2'd0) && le != re) begin
                        if (le == kind)
                            vsel = {1'b1, L[3:0], i[2:0], (le != 0) && (re != 0)};
                        else if (re == kind)
                            vsel = {1'b1, L[3:0], L[2:0] - 3'd1 - i[2:0], (le != 0) && (re != 0)};
                    end
                end
            end
        end
    endfunction

    wire [16*14-1:0] frow3 = FW[`FI(3,1) +: 16*14];
    wire [16*14-1:0] frow4 = FW[`FI(4,1) +: 16*14];
    reg  [6*14-1:0]  fcol9, fcol10;
    always @* begin
        for (r = 0; r < 6; r = r + 1) begin
            fcol9 [r*14 +: 14] = FW[`FI(r,9)  +: 14];
            fcol10[r*14 +: 14] = FW[`FI(r,10) +: 14];
        end
    end
    wire [8:0] sel_dn = hsel(frow3, 2'd1);    // boundary below: pixel is top
    wire [8:0] sel_up = hsel(frow4, 2'd2);    // boundary above: pixel is bottom
    wire [8:0] sel_rt = vsel(fcol9, 2'd1);    // boundary right: pixel is left
    wire [8:0] sel_lt = vsel(fcol10, 2'd2);   // boundary left: pixel is right
    wire [6:0] wr_dn, wr_up, wr_rt, wr_lt;
    pe_wt u_wt_dn (.L(sel_dn[7:4]), .pos(sel_dn[3:1]), .z(sel_dn[0]), .w(wr_dn));
    pe_wt u_wt_up (.L(sel_up[7:4]), .pos(sel_up[3:1]), .z(sel_up[0]), .w(wr_up));
    pe_wt u_wt_rt (.L(sel_rt[7:4]), .pos(sel_rt[3:1]), .z(sel_rt[0]), .w(wr_rt));
    pe_wt u_wt_lt (.L(sel_lt[7:4]), .pos(sel_lt[3:1]), .z(sel_lt[0]), .w(wr_lt));

    wire       thv = FW[`FI(3,9) + 12];
    wire       thh = FW[`FI(3,9) + 13];
    wire [6:0] w_dn = (sel_dn[8] && !thv) ? wr_dn : 7'd0;
    wire [6:0] w_up = (sel_up[8] && !thv) ? wr_up : 7'd0;
    wire [6:0] w_rt = (sel_rt[8] && !thh) ? wr_rt : 7'd0;
    wire [6:0] w_lt = (sel_lt[8] && !thh) ? wr_lt : 7'd0;
    wire [8:0] wtot = w_dn + w_up + w_rt + w_lt;
    wire       half = wtot > 9'd128;
    wire [6:0] w0 = half ? w_dn >> 1 : w_dn;
    wire [6:0] w1 = half ? w_up >> 1 : w_up;
    wire [6:0] w2 = half ? w_rt >> 1 : w_rt;
    wire [6:0] w3 = half ? w_lt >> 1 : w_lt;

    // P cross: centre P(5,12), below P(4,12), above P(6,12),
    //          right P(5,11), left P(5,13)
    wire [17:0] pc7 = PW[`PI(5,12) +: 18];
    wire [17:0] pn0 = PW[`PI(4,12) +: 18];
    wire [17:0] pn1 = PW[`PI(6,12) +: 18];
    wire [17:0] pn2 = PW[`PI(5,11) +: 18];
    wire [17:0] pn3 = PW[`PI(5,13) +: 18];
    wire        pix_valid = rowv(n, 9) && colv(tau, 20);

    function [5:0] chs(input [17:0] p, input [1:0] c);
        chs = (c == 2'd0) ? p[5:0] : (c == 2'd1) ? p[11:6] : p[17:12];
    endfunction
    wire [11:0] dc, d0, d1, d2, d3;
    pe_deg64 u_deg7c (.a(chs(pc7, ph)), .q(dc));
    pe_deg64 u_deg70 (.a(chs(pn0, ph)), .q(d0));
    pe_deg64 u_deg71 (.a(chs(pn1, ph)), .q(d1));
    pe_deg64 u_deg72 (.a(chs(pn2, ph)), .q(d2));
    pe_deg64 u_deg73 (.a(chs(pn3, ph)), .q(d3));

    wire signed [13:0] sc  = {2'b00, dc};
    wire signed [22:0] acc = (sc <<< 7)
        + $signed({1'b0, w0}) * ($signed({2'b00, d0}) - sc)
        + $signed({1'b0, w1}) * ($signed({2'b00, d1}) - sc)
        + $signed({1'b0, w2}) * ($signed({2'b00, d2}) - sc)
        + $signed({1'b0, w3}) * ($signed({2'b00, d3}) - sc);
    wire signed [22:0] accs = acc >>> 7;
    wire [11:0] lin7 = (accs < 0) ? 12'd0 : (accs > 23'sd4095) ? 12'd4095 : accs[11:0];

    reg [11:0] l7r, l7g, l7b;
    reg [5:0]  c7r;
    always @(posedge clk) begin
        if (busy && ph == 2'd0) l7r <= lin7;
        if (busy && ph == 2'd1) l7g <= lin7;
        if (busy && ph == 2'd2) l7b <= lin7;
        if (busy && ph == 2'd2) c7r <= enc_qb;
    end
    always @* begin
        enc_ab = l7r[11:1];
        if (ph == 2'd2) enc_ab = l7g[11:1];
        if (ph == 2'd3) enc_ab = l7b[11:1];
    end

    // output: stage at the end of the tick, finish one clock later (enc B)
    reg        st_v, st_wz, st_pend;
    reg [17:0] st_p;
    reg [35:0] st_lin;
    reg [5:0]  st_cr, st_cg;
    always @(posedge clk) begin
        out_valid <= 1'b0;
        st_pend   <= 1'b0;
        if (tick_end) begin
            st_v    <= pix_valid;
            st_wz   <= (w0 | w1 | w2 | w3) == 7'd0;
            st_p    <= pc7;
            st_lin  <= {l7b, l7g, l7r};
            st_cr   <= c7r;
            st_cg   <= enc_qb;          // G result is on port B in phase 3
            st_pend <= 1'b1;
        end
        if (st_pend) begin
            out_valid <= st_v;
            out_lin   <= st_lin;
            out_pixel <= st_wz ? st_p : {enc_qb, st_cg, st_cr};
        end
        out_hsync <= busy && (n >= ROW_LAG) && (n < ROWS + ROW_LAG);
        out_vsync <= busy && (n == ROW_LAG);
    end
endmodule

// ---------------------------------------------------------------------------
// Line buffer bank: N lines of T entries. Every tick (4 clocks) it reads
// all N lines at column `col` (2 per clock in phases 0-2: k=1,2 / 3,4 / 5,6)
// and writes `wdata` to the current line in phase 3. rdata[k-1] holds the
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
    localparam AW = (N * T > 1024) ? 11 : (N * T > 512) ? 10 : 9;
    reg [WD-1:0] mem [0:N*T-1];
    reg [3:0]    wl = 0;
    integer mi;
    initial for (mi = 0; mi < N*T; mi = mi + 1) mem[mi] = 0;
    always @(posedge clk) if (adv) wl <= (wl == N - 1) ? 4'd0 : wl + 1'b1;

    // line holding the row kk lines older than the one being written
    function [AW-1:0] line_addr(input [3:0] w, input [8:0] c, input integer kk);
        integer l;
        begin
            l = (w + 8 * N - kk) % N;
            line_addr = l * T + (c == 9'h1FF ? 0 : c);
        end
    endfunction

    wire [AW-1:0] addr_a = line_addr(wl, col, ph == 2'd0 ? 1 : ph == 2'd1 ? 3 : 5);
    wire [AW-1:0] addr_b = (ph == 2'd3) ? line_addr(wl, col, 0)
                         : line_addr(wl, col, ph == 2'd0 ? 2 : ph == 2'd1 ? 4 : 6);
    wire          we_b   = busy && ph == 2'd3 && col != 9'h1FF;

    reg [WD-1:0] qa, qb;
    always @(posedge clk) qa <= mem[addr_a];
    always @(posedge clk) begin
        if (we_b) mem[addr_b] <= wdata;
        qb <= mem[addr_b];
    end

    reg [WD-1:0] r1, r2, r3, r4;
    always @(posedge clk) begin
        if (ph == 2'd1) begin r1 <= qa; r2 <= qb; end
        if (ph == 2'd2) begin r3 <= qa; r4 <= qb; end
    end
    wire [6*WD-1:0] all = {qb, qa, r4, r3, r2, r1};
    assign rdata = all[N*WD-1:0];
endmodule
