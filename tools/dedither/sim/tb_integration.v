// End-to-end: GB-timed pixels -> pixel_enhance -> color_correction (LUT)
// -> ST7785_panel_master. Logs the pixels the panel master actually reads
// out of its line buffer: "R <panel row> <col> <pixel>", and "F" per frame.
`timescale 1ns/1ps
module tb_integration;
    parameter NF = 1;
    reg hClk = 0, gClk = 0;
    always #30 hClk = ~hClk;                    // ~16.7 MHz
    always @(posedge hClk) gClk <= ~gClk;       // hClk / 2

    reg         rst = 1, en = 0;
    reg         in_valid = 0, in_hsync = 0, in_vsync = 0;
    reg  [17:0] in_pixel = 0;

    wire        peValid, peHsync, peVsync;
    wire [17:0] pePixel;
    wire [35:0] peLin;
    pixel_enhance u_pe (
        .clk(hClk), .rst(rst), .enable(en),
        .in_valid(in_valid), .in_pixel(in_pixel), .in_hsync(in_hsync), .in_vsync(in_vsync),
        .out_valid(peValid), .out_pixel(pePixel), .out_lin(peLin),
        .out_hsync(peHsync), .out_vsync(peVsync));

    wire        cV, cH, cS;
    wire [17:0] cLCD, cUVC;
    color_correction u_cc (
        .hClk(hClk), .hCorrectLCD(en), .hCorrectUVC(1'b0),
        .hValid(peValid), .hHsync(peHsync), .hVsync(peVsync),
        .hColorPixel(pePixel), .hLinPixel(peLin),
        .hValidCorrected(cV), .hHsyncCorrected(cH), .hVsyncCorrected(cS),
        .hColorPixelCorrected(cLCD), .hColorPixelUVCCorrected(cUVC));

    wire LCD_DE, LCD_HSYNC, LCD_VSYNC, LCD_GENLOCK;
    wire [5:0] LCD_DB;
    ST7785_panel_master u_pm (
        .appear_off(1'b0), .gClk(gClk), .nRST(~rst), .hClk(hClk),
        .hColorPixel(cLCD), .lcd_on(1'b1), .hVsync(cS), .hHsync(cH), .hValid(cV),
        .LCD_EN(1'b1), .LCD_DE(LCD_DE), .LCD_HSYNC(LCD_HSYNC), .LCD_VSYNC(LCD_VSYNC),
        .LCD_GENLOCK(LCD_GENLOCK), .LCD_DB(LCD_DB));

    reg [17:0] frames [0:NF*144*160-1];
    reg        ens    [0:NF-1];
    integer fd, f, line, x, used, stall, seed;
    reg pvs = 0;

    // a pixel is consumed when the read pointer advances (phase 1)
    always @(posedge gClk) begin
        pvs <= u_pm.pGbVsyncRising;
        if (u_pm.pGbVsyncRising) $fwrite(fd, "F\n");
        if (u_pm.LCD_HSYNC && u_pm.LCD_DEI && (u_pm.V_PixelCount >= 4) && u_pm.phase == 1
            && u_pm.hoffset >= 41 && u_pm.lineBuffer_rdCount <= 159)
            $fwrite(fd, "R %0d %0d %05x\n", u_pm.V_PixelCount - 4, u_pm.lineBuffer_rdCount,
                    u_pm.color_pixelp);
    end

    task cycles(input integer nn);
        integer ii;
        for (ii = 0; ii < nn; ii = ii + 1) @(posedge hClk);
    endtask

    initial begin
        $readmemh("frames.hex", frames);
        $readmemh("en.hex", ens);
        fd = $fopen("panel.txt", "w");
        seed = 7;
        cycles(5); rst = 0; cycles(5);
        for (f = 0; f < NF; f = f + 1) begin
            en = ens[f];
            for (line = 0; line < 154; line = line + 1) begin
                in_vsync <= (line == 0);
                used = 0;
                if (line < 144) begin
                    in_hsync <= 1; cycles(320); used = used + 320;
                    for (x = 0; x < 160; x = x + 1) begin
                        in_valid <= 1; in_pixel <= frames[(f*144 + line)*160 + x];
                        cycles(1); in_valid <= 0;
                        stall = 3;
                        if (($random(seed) & 15) == 0) stall = stall + ($random(seed) & 3);
                        if (($random(seed) & 63) == 0) stall = stall + 20;
                        cycles(stall); used = used + 1 + stall;
                    end
                    in_hsync <= 0;
                end
                cycles(1824 - used);
            end
        end
        // one more (blank) frame so the panel finishes scanning the last one
        for (line = 0; line < 154; line = line + 1) begin
            in_vsync <= (line == 0); cycles(1824);
        end
        $fclose(fd);
        $finish;
    end
endmodule
