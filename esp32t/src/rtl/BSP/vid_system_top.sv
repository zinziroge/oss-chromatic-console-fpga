// vid_system_top.v

module vid_system_top #(parameter ISSIMU=0)
(
    input               appear_off,
    input               gClk,
    input               hClk,
    input               pClk,
    input               reset,

    input               BTN_MENU,

    output [5:0]        LCD_DB,
    output              capture_valid,
    output              capture_frame_start,
    output              capture_line_end,
    output [17:0]       capture_pixel,
    output              LCD_DOTCLK,
    output              LCD_ENABLE,
    output              LCD_HSYNC,
    output              LCD_RESET,
    output              LCD_SPI_CSX,
    output              LCD_SPI_SCLK,
    output              LCD_SPI_SDA,
    input               LCD_TE,
    input               LCD_EN,
    output              LCD_GENLOCK,
    output              LCD_VSYNC,

    input               frameBlendEnable,
    input               colorCorrectionEnableLCD,
    input               colorCorrectionEnableUVC,
    input               voltageLow,
    input [1:0]         lowBattDispMode,
    input               showTimer,
    input               runTimer,
    input               resetTimer,
    input               gSecondEna,
    input               gPercentEna,
    input [31:0]        debug_system,
    input               debug_system_on,

    output              hGBNewLine,
    output reg [22:0]   hGBAddress,
    output              hGBWrite,
    output  [15:0]      hGBData,

    output              hHsync,
    output              hVsync,
    input [15:0]        hWrBurstQ,
    input [15:0]        hWrBurstQ2,
    output  reg         hDrawOSD,

    output              LCD_INIT_DONE,
    input               gb_lcd_clkena,
    input [14:0]        gb_lcd_data,
    input [1:0]         gb_lcd_mode,
    input               gb_lcd_on,
    input               gb_lcd_vsync

);

    ODDR u_ODDR(
        .Q0(LCD_DOTCLK),
        .Q1(),
        .D0(1'd1),
        .D1(1'd0),
        .TX(1'd1),
        .CLK(gClk)
    );


    ST7785_init #(ISSIMU)
    u_ST7785_init(
        .clk(pClk),
        .reset(reset),
        .LCD_CS(LCD_SPI_CSX),
        .LCD_SCK(LCD_SPI_SCLK),
        .LCD_SDA_SDI(LCD_SPI_SDA),
        .LCD_RST(LCD_RESET),
        .LCD_INIT_DONE(LCD_INIT_DONE)
    );

    wire [14:0] hColorPixel;
    assign hHsync = gb_lcd_mode[1];
    assign hVsync = gb_lcd_vsync;


    reg hHsync_r1;
    reg hVsync_r1;
    always@(posedge hClk)
    begin
        hHsync_r1 <= hHsync;
        hVsync_r1 <= hVsync;
    end

    reg hGBFrameBufferNum;
    always@(posedge hClk)
    begin
        if(hVsync&~hVsync_r1)
        begin
           hGBAddress        <= 23'h10000;
        end
        else
            if(hGBNewLine&~hVsync)
                hGBAddress <= hGBAddress + 'd320;
    end

    assign  hGBWrite    = gb_lcd_clkena;
    assign  hGBNewLine  = ~hHsync&hHsync_r1;
    assign  hGBData     = {1'd0, gb_lcd_data[14:0]};

    reg [7:0] screenX;
    reg [7:0] screenY;
    always@(posedge hClk) begin
        if (hHsync&~hHsync_r1) begin
            screenX <= 8'd0;
            screenY <= screenY + 1'd1;
        end else if (gb_lcd_clkena) begin
            screenX <= screenX + 1'd1;
        end

        if(hVsync&~hVsync_r1) begin
            hDrawOSD <= ~BTN_MENU;
            screenY  <= 8'd0;
        end
    end
        
    wire [6:0] sum_r = {hWrBurstQ[4:0],1'd0} + {gb_lcd_data[4:0],1'd0};
    wire [6:0] sum_g = {hWrBurstQ[9:5],1'd0} + {gb_lcd_data[9:5],1'd0};
    wire [6:0] sum_b = {hWrBurstQ[14:10],1'd0} + {gb_lcd_data[14:10],1'd0};

    wire [5:0]  game_r  =   frameBlendEnable ? sum_r[6:1] : {gb_lcd_data[4:0],1'b0};
    wire [5:0]  game_g  =   frameBlendEnable ? sum_g[6:1] : {gb_lcd_data[9:5],1'b0};
    wire [5:0]  game_b  =   frameBlendEnable ? sum_b[6:1] : {gb_lcd_data[14:10],1'b0};
    
    wire [17:0] psel = {game_b,game_g,game_r};

    // OSD and overlay
    reg [17:0] overlayColor;
    reg overlayActive;
    reg overlayCrush;
    
    wire overlayActive_batteryFront;
    wire overlayActive_batteryBack;
    wire overlayActive_TimerFront;
    wire overlayActive_TimerBack;
    wire overlayActive_TimerNumber;
    wire overlayActive_debug;
    
    overlayBatteryFront u_overlayBatteryFront
    (
       .screenX       (screenX),
       .screenY       (screenY),
       .overlayActive (overlayActive_batteryFront)
    );     
    
    overlayBatteryBack u_overlayBatteryBack
    (
       .screenX       (screenX),
       .screenY       (screenY),
       .overlayActive (overlayActive_batteryBack)
    ); 
    
    overlayTimerFront u_overlayTimerFront
    (
       .screenX       (screenX),
       .screenY       (screenY),
       .overlayActive (overlayActive_TimerFront)
    );     
    
    overlayTimerBack u_overlayTimerBack
    (
       .screenX       (screenX),
       .screenY       (screenY),
       .overlayActive (overlayActive_TimerBack)
    ); 
    
    reg [3:0] timePL = 4'd0;
    reg [3:0] timePH = 4'd0;
    reg [3:0] timeSL = 4'd0;
    reg [3:0] timeSH = 4'd0;
    reg [3:0] timeML = 4'd0;
    reg [3:0] timeMH = 4'd0;
    reg [3:0] timeHL = 4'd0;
    
    // Flash the low battery indicator when configured
    localparam LB_VIS_SHOW  = 2'b00;
    localparam LB_VIS_BLINK = 2'b01;
    localparam LB_VIS_HIDE  = 2'b10;
    localparam LB_VIS_RSVD  = 2'b11;

    typedef enum reg {
        LBB_HIDE = 1'b0,
        LBB_SHOW = 1'b1
    } low_batt_blink_state_t;

    low_batt_blink_state_t LBBState = LBB_HIDE;
    reg showLowBatt = 0;

    always@(posedge gClk) begin
        if (runTimer && gPercentEna) begin
            if (timePL == 4'd9) begin
               timePH <= timePH + 1'd1;
               timePL <= 4'd0;
            end else begin
               timePL <= timePL + 1'd1;
            end
        end
        
        if (runTimer && gSecondEna) begin
            timePL <= 4'd0;
            timePH <= 4'd0;
            if (timeSL == 4'd9) begin
               timeSL <= 4'd0;
               if (timeSH == 4'd5) begin
                  timeSH <= 4'd0;
                  if (timeML == 4'd9) begin
                     timeML <= 4'd0;
                     if (timeMH == 4'd5) begin
                        timeMH <= 4'd0;
                        if (timeHL == 4'd9) begin
                           timePL <= 4'd9;
                           timePH <= 4'd9;
                           timeSL <= 4'd9;
                           timeSH <= 4'd5;
                           timeML <= 4'd9;
                           timeMH <= 4'd5;
                           timeHL <= 4'd9;
                        end else begin
                           timeHL <= timeHL + 1'd1;
                        end
                     end else begin
                        timeMH <= timeMH + 1'd1;
                     end
                  end else begin
                     timeML <= timeML + 1'd1;
                  end
               end else begin
                  timeSH <= timeSH + 1'd1;
               end
            end else begin
               timeSL <= timeSL + 1'd1;
            end
        end
        
        if (resetTimer) begin
            timePL <= 4'd0;
            timePH <= 4'd0;
            timeSL <= 4'd0;
            timeSH <= 4'd0;
            timeML <= 4'd0;
            timeMH <= 4'd0;
            timeHL <= 4'd0;
        end

        if ( lowBattDispMode == LB_VIS_BLINK ) begin
            if (gSecondEna == 1) begin
                case (LBBState)
                    LBB_HIDE: begin
                        LBBState <= LBB_SHOW;
                    end

                    LBB_SHOW: begin
                        LBBState <= LBB_HIDE;
                    end
                endcase
            end

            showLowBatt <= (LBBState == LBB_SHOW);
        end else if ( lowBattDispMode == LB_VIS_HIDE ) begin
            LBBState <= LBB_HIDE;
            showLowBatt <= 0;
        end else begin
            LBBState <= LBB_HIDE;
            showLowBatt <= ((lowBattDispMode == LB_VIS_SHOW) || (lowBattDispMode == LB_VIS_RSVD));
        end


    end
    
    wire [1:0] screenXNumber = (screenX >=  4 && screenX <=  6) ? (screenX -  4) :
                               (screenX >=  8 && screenX <=  8) ? (screenX -  8) :
                               (screenX >= 10 && screenX <= 13) ? (screenX - 10) :
                               (screenX >= 14 && screenX <= 17) ? (screenX - 14) :
                               (screenX >= 18 && screenX <= 18) ? (screenX - 18) :
                               (screenX >= 20 && screenX <= 23) ? (screenX - 20) :
                               (screenX >= 24 && screenX <= 27) ? (screenX - 24) :
                               (screenX >= 28 && screenX <= 28) ? (screenX - 28) :
                               (screenX >= 30 && screenX <= 33) ? (screenX - 30) :
                               (screenX >= 34 && screenX <= 37) ? (screenX - 34) :
                               2'd3;

    wire [2:0] screenYNumber = (screenY >= 8 && screenY <= 12) ? (screenY - 8) :
                               3'd7;
   
    wire [3:0] screenNumber =  (screenX >=  4 && screenX <=  6) ? timeHL :
                               (screenX >=  8 && screenX <=  8) ? 4'd10 :
                               (screenX >= 10 && screenX <= 13) ? timeMH :
                               (screenX >= 14 && screenX <= 17) ? timeML :
                               (screenX >= 18 && screenX <= 18) ? 4'd10 :
                               (screenX >= 20 && screenX <= 23) ? timeSH :
                               (screenX >= 24 && screenX <= 27) ? timeSL :
                               (screenX >= 28 && screenX <= 28) ? 4'd11 :
                               (screenX >= 30 && screenX <= 33) ? timePH :
                               (screenX >= 34 && screenX <= 37) ? timePL :
                               4'd15;
   
    overlayTimerNumber u_overlayTimerNumber
    (
       .screenX       (screenXNumber),
       .screenY       (screenYNumber),
       .number        (screenNumber),
       .overlayActive (overlayActive_TimerNumber)
    ); 
    
    
    
   wire [1:0] debugXNumber = (screenX >=  0 && screenX <=  3) ? (screenX -  0) :
                             (screenX >=  4 && screenX <=  7) ? (screenX -  4) :
                             (screenX >=  8 && screenX <= 11) ? (screenX -  8) :
                             (screenX >= 12 && screenX <= 15) ? (screenX - 12) :
                             (screenX >= 16 && screenX <= 19) ? (screenX - 16) :
                             (screenX >= 20 && screenX <= 23) ? (screenX - 20) :
                             (screenX >= 24 && screenX <= 27) ? (screenX - 24) :
                             (screenX >= 28 && screenX <= 31) ? (screenX - 28) :
                             2'd3;

    wire [2:0] debugYNumber = (screenY >= 136) ? (screenY - 136) :
                               3'd7;
   
    wire [3:0] debugNumber =  (screenX >=  0 && screenX <=  3) ? debug_system[31:28] :
                              (screenX >=  4 && screenX <=  7) ? debug_system[27:24] :
                              (screenX >=  8 && screenX <= 11) ? debug_system[23:20] :
                              (screenX >= 12 && screenX <= 15) ? debug_system[19:16] :
                              (screenX >= 16 && screenX <= 19) ? debug_system[15:12] :
                              (screenX >= 20 && screenX <= 23) ? debug_system[11: 8] :
                              (screenX >= 24 && screenX <= 27) ? debug_system[ 7: 4] :
                              (screenX >= 28 && screenX <= 31) ? debug_system[ 3: 0] :
                              4'd15;
   
    overlayDebug u_overlayDebug
    (
       .screenX       (debugXNumber),
       .screenY       (debugYNumber),
       .number        (debugNumber),
       .overlayActive (overlayActive_debug)
    ); 
    
    
    wire osdTransparent = (hWrBurstQ2 == 16'hF81F) ? 1'd1 : 1'd0;

    always@(posedge hClk)
    begin
        overlayColor  <= {hWrBurstQ2[4:0],hWrBurstQ2[0],hWrBurstQ2[10:6],hWrBurstQ2[6],hWrBurstQ2[15:11],hWrBurstQ2[11]};
        overlayActive <= hDrawOSD & ~osdTransparent;  
        overlayCrush  <= hDrawOSD & osdTransparent;
        
        if (~hDrawOSD) begin
            if (debug_system_on && overlayActive_debug) begin
               overlayColor  <= {6'h00, 6'h00, 6'h00}; // black
               overlayActive <= 1'b1;
            end else if (debug_system_on && screenX <= 31 && screenY >= 136) begin
               overlayColor  <= {6'h3F, 6'h3F, 6'h3F}; // white
               overlayActive <= 1'b1;            
            end else if (voltageLow && showLowBatt && overlayActive_batteryFront) begin
               overlayColor  <= {6'h00, 6'h00, 6'h3F}; // red
               overlayActive <= 1'b1;
            end else if (showTimer && (overlayActive_TimerFront || overlayActive_TimerNumber)) begin
               overlayColor  <= {6'h3F, 6'h3F, 6'h3F}; // white
               overlayActive <= 1'b1;
            end else if ((voltageLow && showLowBatt && overlayActive_batteryBack) || (showTimer && overlayActive_TimerBack)) begin
               overlayCrush  <= 1'b1;
            end
        end
    end

    // High = Blue
    // Mid = Green
    // LSBs == Red

    // ------------------------------------------------------------------
    // Overlay (OSD, battery, timer) is now mixed into the game pixel BEFORE
    // the pixel enhancer, so it travels with the delayed stream. The overlay
    // registers are one clock behind gb_lcd_clkena, as before, so pair them
    // with the pixel registered on that clock.
    // ------------------------------------------------------------------
    reg [17:0] psel_r;
    reg        psel_v;
    always@(posedge hClk)
    begin
        psel_v <= gb_lcd_clkena;
        psel_r <= psel;
    end
    wire [17:0] pselMixed = overlayCrush ? {2'd0,psel_r[17:14],2'd0,psel_r[11:8],2'd0,psel_r[5:2]} :
                            overlayActive ? overlayColor : psel_r;

    // De-dither (tools/dedither). Enabled together with the LCD
    // colour correction; when off it passes pixels through unchanged.
    // Its output is 4 GB lines later than the core, with regenerated sync.
    wire        peValid, peHsync, peVsync;
    wire [17:0] pePixel;
    wire [35:0] peLin;
    pixel_enhance u_pixel_enhance (
        .clk       (hClk),
        .rst       (reset),
        .enable    (colorCorrectionEnableLCD),
        .in_valid  (psel_v),
        .in_pixel  (pselMixed),
        .in_hsync  (gb_lcd_mode[1]),
        .in_vsync  (gb_lcd_vsync),
        .out_valid (peValid),
        .out_pixel (pePixel),
        .out_lin   (peLin),
        .out_hsync (peHsync),
        .out_vsync (peVsync)
    );

    wire hValidCorrected;
    wire hHsyncCorrected;
    wire hVsyncCorrected;
    wire [17:0] hColorPixelCorrected;
    wire [17:0] hColorPixelUVCCorrected;

    color_correction u_color_correction(
        .hClk(hClk),
        .hValid(peValid),
        .hHsync(peHsync),
        .hVsync(peVsync),
        .hCorrectLCD(colorCorrectionEnableLCD),
        .hCorrectUVC(colorCorrectionEnableUVC),
        .hColorPixel(pePixel),
        .hLinPixel(peLin),
        .hValidCorrected(hValidCorrected),
        .hHsyncCorrected(hHsyncCorrected),
        .hVsyncCorrected(hVsyncCorrected),
        .hColorPixelCorrected(hColorPixelCorrected),
        .hColorPixelUVCCorrected(hColorPixelUVCCorrected)
    );

    // overlay is already part of the pixel
    wire [17:0] hColorPixelLCD = hColorPixelCorrected;
    wire [17:0] hColorPixelUVC = hColorPixelUVCCorrected;

    // The USB tap shares the corrected/overlaid source pixels with panel
    // writes, but has its own line buffers and clock crossing. The emulator
    // core and the LCD timing are unchanged.
    reg capture_vsync_d;
    reg [15:0] capture_hsync_delay;
    always @(posedge hClk) begin
        if (reset) begin
            capture_vsync_d <= 0;
            capture_hsync_delay <= 0;
        end else begin
            capture_vsync_d <= hVsyncCorrected;
            capture_hsync_delay <= {capture_hsync_delay[14:0],hHsyncCorrected};
        end
    end
    assign capture_frame_start = hVsyncCorrected && !capture_vsync_d;
    // Match the panel writer's delayed mode-3 falling edge: the pixel output
    // pipeline can still contain pixels when the PPU first leaves mode 3.
    assign capture_line_end = capture_hsync_delay[15] && !capture_hsync_delay[14];
    assign capture_valid = hValidCorrected && !reset;
    assign capture_pixel = LCD_EN ? hColorPixelUVC : 18'h3ffff;
    ST7785_panel_master u_ST7785_panel_master(
        .appear_off (appear_off),
        .gClk(gClk),
        .nRST(LCD_INIT_DONE),
        .hClk(hClk),
        .hValid(hValidCorrected),
        .hHsync(hHsyncCorrected),
        .hVsync(hVsyncCorrected),
        .hColorPixel(hColorPixelLCD),


        .lcd_on(gb_lcd_on),
        .LCD_EN(LCD_EN),
        .LCD_DE(LCD_ENABLE),
        .LCD_HSYNC(LCD_HSYNC),
        .LCD_VSYNC(LCD_VSYNC),
        .LCD_GENLOCK(LCD_GENLOCK),
        .LCD_DB(LCD_DB)
    );

endmodule

module color_correction(
    input                     hClk,

    input                     hCorrectLCD,
    input                     hCorrectUVC,

    input                     hValid,
    input                     hHsync,
    input                     hVsync,
    input       [17:0]        hColorPixel,     // {B,G,R} 6 bit
    input       [35:0]        hLinPixel,       // {B,G,R} 12 bit linear

    output                    hValidCorrected,
    output                    hHsyncCorrected,
    output                    hVsyncCorrected,
    output      [17:0]        hColorPixelCorrected,
    output      [17:0]        hColorPixelUVCCorrected
);
    // LCD: generated LUT (gbc_color_lut.v, tools/gbc_color) on the linear
    // pixel from pixel_enhance, or the plain 6-bit pixel when disabled.
    // UVC: original matrix, unchanged. All outputs have LAT clocks latency
    // (the LUT's); valid pulses from pixel_enhance are 4+ clocks apart.
    localparam LAT = 7;

    wire [5:0] red   = hColorPixel[5:0];
    wire [5:0] green = hColorPixel[11:6];
    wire [5:0] blue  = hColorPixel[17:12];

    wire [9:0] r10 = (red * 'd13) + (green * 'd2) + blue; // 999
    wire [7:0] g8 = (green * 'd3) + blue; // 252
    wire [9:0] b10 = (red * 'd3) + (green * 'd2) + (blue * 'd11); // 1008

    wire        lutValid;
    wire [17:0] lutPixel;
    gbc_color_lut u_gbc_color_lut (
        .clk       (hClk),
        .valid_in  (hValid),
        .lin_in    (hLinPixel),
        .valid_out (lutValid),
        .rgb_out   (lutPixel)
    );

    // keep these short delays out of BSRAM
    reg [LAT-1:0] dValid /* synthesis syn_srlstyle = "registers" */;
    reg [LAT-1:0] dHsync /* synthesis syn_srlstyle = "registers" */;
    reg [LAT-1:0] dVsync /* synthesis syn_srlstyle = "registers" */;
    reg [LAT-1:0] dLut /* synthesis syn_srlstyle = "registers" */;
    reg [17:0]    dRaw [0:LAT-1] /* synthesis syn_srlstyle = "registers" */;
    reg [17:0]    dUVC [0:LAT-1] /* synthesis syn_srlstyle = "registers" */;
    integer k;
    always@(posedge hClk)
    begin
        dValid <= {dValid[LAT-2:0], hValid};
        dHsync <= {dHsync[LAT-2:0], hHsync};
        dVsync <= {dVsync[LAT-2:0], hVsync};
        dLut   <= {dLut[LAT-2:0],   hCorrectLCD};
        dRaw[0] <= {blue, green, red};
        dUVC[0] <= ~hCorrectUVC ? {blue, green, red} : {b10[9:4], g8[7:2], r10[9:4]};
        for (k = 1; k < LAT; k = k + 1) begin
            dRaw[k] <= dRaw[k-1];
            dUVC[k] <= dUVC[k-1];
        end
    end

    assign hValidCorrected         = dValid[LAT-1];
    assign hHsyncCorrected         = dHsync[LAT-1];
    assign hVsyncCorrected         = dVsync[LAT-1];
    assign hColorPixelCorrected    = dLut[LAT-1] ? lutPixel : dRaw[LAT-1];
    assign hColorPixelUVCCorrected = dUVC[LAT-1];

endmodule
