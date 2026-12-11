// Drives pixel_enhance with Game Boy style line timing and logs its output.
//   frames.hex : NF*144*160 input pixels ({B,G,R} 6 bit each)
//   en.hex     : NF enable bits
// Log (out.txt): "F" at output vsync rise, "L" at output hsync fall,
//                "P <pixel> <lin>" for every output pixel.
`timescale 1ns/1ps
module tb_pixel_enhance;
    parameter NF = 1;
    reg clk = 0;
    always #5 clk = ~clk;

    reg         rst = 1;
    reg         en = 0;
    reg         in_valid = 0, in_hsync = 0, in_vsync = 0;
    reg  [17:0] in_pixel = 0;
    wire        out_valid, out_hsync, out_vsync;
    wire [17:0] out_pixel;
    wire [35:0] out_lin;

    pixel_enhance dut (
        .clk(clk), .rst(rst), .enable(en),
        .in_valid(in_valid), .in_pixel(in_pixel), .in_hsync(in_hsync), .in_vsync(in_vsync),
        .out_valid(out_valid), .out_pixel(out_pixel), .out_lin(out_lin),
        .out_hsync(out_hsync), .out_vsync(out_vsync));

    reg [17:0] frames [0:NF*144*160-1];
    reg        ens    [0:NF-1];
    integer fd, f, line, x, c, used, stall, seed;
    reg hs_d = 0, vs_d = 0;

    always @(posedge clk) begin
        hs_d <= out_hsync;
        vs_d <= out_vsync;
        if (out_vsync && !vs_d) $fwrite(fd, "F\n");
        if (!out_hsync && hs_d) $fwrite(fd, "L\n");
        if (out_valid) $fwrite(fd, "P %05x %09x\n", out_pixel, out_lin);
    end

    task cycles(input integer nn);
        integer ii;
        for (ii = 0; ii < nn; ii = ii + 1) @(posedge clk);
    endtask

    initial begin
        $readmemh("frames.hex", frames);
        $readmemh("en.hex", ens);
        fd = $fopen("out.txt", "w");
        seed = 12345;
        cycles(5);
        rst = 0;
        cycles(5);
        for (f = 0; f < NF; f = f + 1) begin
            en = ens[f];
            for (line = 0; line < 154; line = line + 1) begin
                in_vsync <= (line == 0);
                used = 0;
                if (line < 144) begin
                    in_hsync <= 1;                       // mode 2
                    cycles(320); used = used + 320;
                    for (x = 0; x < 160; x = x + 1) begin  // mode 3
                        in_valid <= 1;
                        in_pixel <= frames[(f*144 + line)*160 + x];
                        cycles(1);
                        in_valid <= 0;
                        stall = 3;
                        if (($random(seed) & 15) == 0) stall = stall + ($random(seed) & 3);
                        if (($random(seed) & 63) == 0) stall = stall + 20;   // sprite fetch
                        cycles(stall);
                        used = used + 1 + stall;
                    end
                    in_hsync <= 0;                       // mode 0
                end
                cycles(1824 - used);
            end
        end
        in_vsync <= 1;                                   // next frame start
        cycles(2000);
        $fclose(fd);
        $finish;
    end
endmodule
