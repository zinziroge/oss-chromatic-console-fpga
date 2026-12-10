// Exhaustive check: every 18-bit input through gbc_color_lut must match the
// Python bit-exact model (vectors.hex written by gen_color_lut.py --vectors).
`timescale 1ns/1ps
module tb_gbc_color_lut;
    localparam N = 1 << 18;
    localparam LAT = 4;            // register stages
    localparam OFS = LAT - 1;      // out after edge i+3 belongs to input i
    reg clk = 0;
    always #5 clk = ~clk;

    reg  [17:0] in;
    wire [17:0] out;
    reg  [17:0] expected [0:N-1];
    gbc_color_lut dut (.clk(clk), .rgb_in(in), .rgb_out(out));

    integer i, errors;
    initial begin
        $readmemh("vectors.hex", expected);
        errors = 0;
        for (i = 0; i < N + OFS; i = i + 1) begin
            in = i[17:0];
            @(posedge clk); #1;
            if (i >= OFS && out !== expected[i - OFS]) begin
                if (errors < 10)
                    $display("MISMATCH in=%05x got=%05x exp=%05x", i - OFS, out, expected[i - OFS]);
                errors = errors + 1;
            end
        end
        if (errors == 0) $display("PASS: %0d inputs match the model", N);
        else             $display("FAIL: %0d mismatches", errors);
        $finish;
    end
endmodule
