// Exhaustive check: every 18-bit input, converted to linear by the pixel
// enhancer's degamma ROM, through gbc_color_lut must match the Python model
// (vectors.hex written by gen_color_lut.py --vectors).
`timescale 1ns/1ps
module tb_gbc_color_lut;
    localparam N = 1 << 18;
    reg clk = 0;
    always #5 clk = ~clk;

    reg  [17:0] in;
    reg         vin = 0;
    wire [11:0] lr, lg, lb;
    pe_deg64 u_r (.a(in[5:0]),   .q(lr));
    pe_deg64 u_g (.a(in[11:6]),  .q(lg));
    pe_deg64 u_b (.a(in[17:12]), .q(lb));
    wire        vout;
    wire [17:0] out;
    gbc_color_lut dut (.clk(clk), .valid_in(vin), .lin_in({lb, lg, lr}),
                       .valid_out(vout), .rgb_out(out));

    reg  [17:0] expected [0:N-1];
    integer i, errors, got;
    always @(posedge clk) if (vout) begin
        if (out !== expected[got]) begin
            if (errors < 10) $display("MISMATCH in=%05x got=%05x exp=%05x", got, out, expected[got]);
            errors = errors + 1;
        end
        got = got + 1;
    end
    initial begin
        $readmemh("vectors.hex", expected);
        errors = 0; got = 0;
        for (i = 0; i < N; i = i + 1) begin
            @(negedge clk); in = i[17:0]; vin = 1;
            @(negedge clk); vin = 0;
            @(negedge clk); @(negedge clk);
        end
        repeat (20) @(negedge clk);
        if (errors == 0 && got == N) $display("PASS: %0d inputs match the model", N);
        else $display("FAIL: %0d mismatches, %0d outputs", errors, got);
        $finish;
    end
endmodule
