/******************************************************************************
Copyright 2022 GOWIN SEMICONDUCTOR CORPORATION

Permission is hereby granted, free of charge, to any person obtaining a copy
of this software and associated documentation files (the "Software"), to deal
in the Software without restriction, including without limitation the rights
to use, copy, modify, merge, publish, distribute, sublicense, and/or sell
copies of the Software, and to permit persons to whom the Software is
furnished to do so, subject to the following conditions:

The above copyright notice and this permission notice shall be included in all
copies or substantial portions of the Software.

The Software is used with products manufacturered by GOWIN Semconductor only
unless otherwise authorized by GOWIN Semiconductor.

THE SOFTWARE IS PROVIDED "AS IS", WITHOUT WARRANTY OF ANY KIND, EXPRESS OR
IMPLIED, INCLUDING BUT NOT LIMITED TO THE WARRANTIES OF MERCHANTABILITY,
FITNESS FOR A PARTICULAR PURPOSE AND NONINFRINGEMENT. IN NO EVENT SHALL THE
AUTHORS OR COPYRIGHT HOLDERS BE LIABLE FOR ANY CLAIM, DAMAGES OR OTHER
LIABILITY, WHETHER IN AN ACTION OF CONTRACT, TORT OR OTHERWISE, ARISING FROM,
OUT OF OR IN CONNECTION WITH THE SOFTWARE OR THE USE OR OTHER DEALINGS IN THE
SOFTWARE.
******************************************************************************/
`include "usb_defs.v"
`include "uvc_defs.v"
`include "uac_defs.v"
`include "uart_defs.v"

module usb_desc #(
        parameter DEFAULT_SCALE_2X = 1'b1,
        // Vendor ID to report in device descriptor.
        parameter VENDORID = 16'h0403,
        // Product ID to report in device descriptor.
        parameter PRODUCTID = 16'h6010,
        // Product version to report in device descriptor.
        parameter VERSIONBCD = 16'h0100,
        // Optional description of manufacturer (max 126 characters).
        parameter VENDORSTR = "ModRetro",
        parameter VENDORSTR_LEN = 8,
        // Optional description of product (max 126 characters).
        parameter PRODUCTSTR = "Chromatic - Player XX",
        parameter PRODUCTSTR_LEN = 21,
        // Optional product serial number (max 126 characters).
        parameter SERIALSTR = "012345678",
        parameter SERIALSTR_LEN = 9,
        // Support high speed mode.
        parameter HSSUPPORT = 0,
        // Set to true if the device never draws power from the USB bus.
        parameter SELFPOWERED = 0
)
(

        input        CLK,
        input        RESET,
        input  [7:0] playerNum,
        input  [63:0] serial,
        input  [15:0] i_descrom_raddr,
        output [7:0] o_descrom_rdat,
        output [15:0] o_desc_dev_addr,
        output [15:0] o_desc_dev_len,
        output [15:0] o_desc_qual_addr,
        output [15:0] o_desc_qual_len,
        output [15:0] o_desc_fscfg_addr,
        output [15:0] o_desc_fscfg_len,
        output [15:0] o_desc_hscfg_addr,
        output [15:0] o_desc_hscfg_len,
        output [15:0] o_desc_oscfg_addr,
        output [15:0] o_desc_strlang_addr,
        output [15:0] o_desc_strvendor_addr,
        output [15:0] o_desc_strvendor_len,
        output [15:0] o_desc_strproduct_addr,
        output [15:0] o_desc_strproduct_len,
        output [15:0] o_desc_strserial_addr,
        output [15:0] o_desc_strserial_len,
        output       o_descrom_have_strings
);
    // Truncate descriptor data to keep only the necessary pieces;
    // either just the full-speed stuff, || full-speed plus high-speed,
    // || full-speed plus high-speed plus string descriptors.


    // Descriptor ROM
    //   addr DESC_DEV_ADDR, +DESC_DEV_LEN     : device descriptor
    //   addr DESC_QUAL_ADDR, +DESC_QUAL_LEN   : device qualifier
    //   addr DESC_FSCFG_ADDR, +DESC_FSCFG_LEN : full speed configuration descriptor
    //         ^sama as^                       : high speed configuration descriptor
    //   addr DESC_OSCFG_ADDR, +DESC_OSCFG_LEN : other_speed_configuration hack
    //   addr DESC_STRLANG_ADDR                : string descriptor 0 = supported languages
    //                                         : 3 string descriptors: vendor, product, serial
    localparam  DESC_DEV_ADDR         = 0;
    localparam  DESC_DEV_LEN          = 18;
    localparam  DESC_QUAL_ADDR        = 20;
    localparam  DESC_QUAL_LEN         = 10;
    localparam  DESC_FSCFG_ADDR       = 32;
    // Bus sniffer build: the UVC function (226 bytes) is removed.
    localparam  DESC_UAC_ADDR = DESC_FSCFG_ADDR + 9;
    localparam  DESC_UAC_LEN = 110 + 7 + 1;
    localparam  DESC_CDCIF_ADDR       = DESC_UAC_ADDR + DESC_UAC_LEN;

    localparam AC_CS_START = DESC_UAC_ADDR + 8 + 0;
    localparam DESC_AC_SIZE =  DESC_UAC_ADDR + 51 + 11 + 1 - AC_CS_START;
    localparam CDC_IAD_BASE = 0; // Relative to DESC_CDCIF_ADDR
    localparam CDC_IAD_LEN  = 8;

    localparam CDC_CTRL_IF_BASE = CDC_IAD_BASE + CDC_IAD_LEN;
    localparam CDC_CTRL_IF_LEN  = 9;

    localparam CDC_HEADER_BASE = CDC_CTRL_IF_BASE + CDC_CTRL_IF_LEN;
    localparam CDC_HEADER_LEN  = 5;

    localparam CDC_UNION_BASE = CDC_HEADER_BASE + CDC_HEADER_LEN;
    localparam CDC_UNION_LEN  = 5;

    localparam CDC_CALL_MGMT_BASE = CDC_UNION_BASE + CDC_UNION_LEN;
    localparam CDC_CALL_MGMT_LEN  = 5;

    localparam CDC_ACM_BASE = CDC_CALL_MGMT_BASE + CDC_CALL_MGMT_LEN;
    localparam CDC_ACM_LEN  = 4;

    localparam CDC_NOTIFY_EP_BASE = CDC_ACM_BASE + CDC_ACM_LEN;
    localparam CDC_NOTIFY_EP_LEN  = 7;

    localparam CDC_CLASS_DATA_BASE = CDC_NOTIFY_EP_BASE + CDC_NOTIFY_EP_LEN;
    localparam CDC_CLASS_DATA_LEN  = 9;

    localparam CDC_DATA_IN_EP_BASE = CDC_CLASS_DATA_BASE + CDC_CLASS_DATA_LEN;
    localparam CDC_DATA_IN_EP_LEN = 7;

    localparam CDC_DATA_OUT_EP_BASE = CDC_DATA_IN_EP_BASE + CDC_DATA_IN_EP_LEN;
    localparam CDC_DATA_OUT_EP_LEN = 7;

    localparam  DESC_CDCIF_LEN        = CDC_IAD_LEN + CDC_CTRL_IF_LEN + CDC_HEADER_LEN + CDC_UNION_LEN + CDC_CALL_MGMT_LEN + CDC_ACM_LEN + CDC_NOTIFY_EP_LEN + CDC_CLASS_DATA_LEN + CDC_DATA_IN_EP_LEN + CDC_DATA_OUT_EP_LEN;
    localparam DESC_MSOS_LEN = 0;
    localparam  DESC_FSCFG_LEN        = DESC_UAC_LEN + 9 + DESC_CDCIF_LEN + DESC_MSOS_LEN;
    localparam  DESC_HSCFG_ADDR       = DESC_FSCFG_ADDR;
    localparam  DESC_HSCFG_LEN        = DESC_FSCFG_LEN;
    localparam  DESC_OSCFG_ADDR       = DESC_HSCFG_ADDR + DESC_HSCFG_LEN;
    localparam  DESC_OSCFG_LEN        = 13;
    localparam  DESC_STRLANG_ADDR     = DESC_OSCFG_ADDR + DESC_OSCFG_LEN;
    localparam  DESC_STRVENDOR_ADDR   = DESC_STRLANG_ADDR + 4;
    localparam  DESC_STRVENDOR_LEN    = 2 + 2*VENDORSTR_LEN;
    localparam  DESC_STRPRODUCT_ADDR  = DESC_STRVENDOR_ADDR + DESC_STRVENDOR_LEN;
    localparam  DESC_STRPRODUCT_LEN   = 2 + 2*PRODUCTSTR_LEN;
    localparam  DESC_STRSERIAL_ADDR   = DESC_STRPRODUCT_ADDR + DESC_STRPRODUCT_LEN;
    localparam  DESC_STRSERIAL_LEN    = 2 + 2*SERIALSTR_LEN;
    localparam  DESC_END_ADDR         = DESC_STRSERIAL_ADDR + DESC_STRSERIAL_LEN;


    assign  o_desc_dev_addr        = DESC_DEV_ADDR        ;
    assign  o_desc_dev_len         = DESC_DEV_LEN         ;
    assign  o_desc_qual_addr       = DESC_QUAL_ADDR       ;
    assign  o_desc_qual_len        = DESC_QUAL_LEN        ;
    assign  o_desc_fscfg_addr      = DESC_FSCFG_ADDR      ;
    assign  o_desc_fscfg_len       = DESC_FSCFG_LEN       ;
    assign  o_desc_hscfg_addr      = DESC_HSCFG_ADDR      ;
    assign  o_desc_hscfg_len       = DESC_HSCFG_LEN       ;
    assign  o_desc_oscfg_addr      = DESC_OSCFG_ADDR      ;
    assign  o_desc_strlang_addr    = DESC_STRLANG_ADDR    ;
    assign  o_desc_strvendor_addr  = DESC_STRVENDOR_ADDR  ;
    assign  o_desc_strvendor_len   = DESC_STRVENDOR_LEN   ;
    assign  o_desc_strproduct_addr = DESC_STRPRODUCT_ADDR ;
    assign  o_desc_strproduct_len  = DESC_STRPRODUCT_LEN  ;
    assign  o_desc_strserial_addr  = DESC_STRSERIAL_ADDR  ;
    assign  o_desc_strserial_len   = DESC_STRSERIAL_LEN   ;


    // Truncate descriptor data to keep only the necessary pieces;
    // either just the full-speed stuff, || full-speed plus high-speed,
    // || full-speed plus high-speed plus string descriptors.
    localparam descrom_have_strings = (VENDORSTR_LEN > 0 || PRODUCTSTR_LEN > 0 || SERIALSTR_LEN > 0);
    localparam descrom_len = (HSSUPPORT || descrom_have_strings)?((descrom_have_strings)? DESC_END_ADDR : DESC_OSCFG_ADDR + DESC_OSCFG_LEN) : DESC_FSCFG_ADDR + DESC_FSCFG_LEN;
    localparam descrom_addr_highest = $clog2(descrom_len) - 1;
    assign o_descrom_have_strings = descrom_have_strings;
    reg [7:0] descrom [0 : descrom_len-1];
    integer i;
    integer z;

    reg [7:0] playerNum_prev;
    always @(posedge CLK or posedge RESET)
      if(RESET) begin
        playerNum_prev <= 'd0;
        // 18 bytes device descriptor
        descrom[0]  <= 8'h12;// bLength = 18 bytes
        descrom[1]  <= `USB_DESCTYPE_DEVICE;// bDescriptorType = device descriptor
        descrom[2]  <= (HSSUPPORT)? 8'h00 :8'h10;// bcdUSB = 1.10 || 2.00
        descrom[3]  <= (HSSUPPORT)? 8'h02 :8'h01;
        descrom[4]  <= 8'hEF;// bDeviceClass = USB Miscellaneous Class
        descrom[5]  <= 8'h02;// bDeviceSubClass = Common Class
        descrom[6]  <= 8'h01;// bDeviceProtocol = Interface Association Descriptor
        descrom[7]  <= 8'h40;// 08: 40:bMaxPacketSize0 = 64 bytes
        descrom[8]  <= VENDORID[7 : 0];// idVendor
        descrom[9]  <= VENDORID[15 :8];
        descrom[10] <= 'd0;//PRODUCTID[7 :0];// idProduct
        descrom[11] <= PRODUCTID[15 :8];
        descrom[12] <= VERSIONBCD[7 : 0];// bcdDevice
        descrom[13] <= VERSIONBCD[15 : 8];
        descrom[14] <= (VENDORSTR_LEN > 0)?  8'h01: 8'h00;// iManufacturer
        descrom[15] <= (PRODUCTSTR_LEN > 0)? 8'h02: 8'h00;// iProduct
        descrom[16] <= (SERIALSTR_LEN > 0)?  8'h03: 8'h00;// iSerialNumber
        descrom[17] <= 8'h01;                  // bNumConfigurations = 1
        // 2 bytes padding
        descrom[18] <= 8'h00;
        descrom[19] <= 8'h00;
//======USB Device Qualifier Configuration Descriptor
        // 10 bytes device qualifier
        descrom[DESC_QUAL_ADDR + 0] <= 8'h0a;// bLength = 10 bytes
        descrom[DESC_QUAL_ADDR + 1] <= 8'h06;// bDescriptorType = device qualifier
        descrom[DESC_QUAL_ADDR + 2] <= 8'h00;
        descrom[DESC_QUAL_ADDR + 3] <= 8'h02;// bcdUSB = 2.0
        descrom[DESC_QUAL_ADDR + 4] <= 8'h01;// bDeviceClass = Communication Device Class
        descrom[DESC_QUAL_ADDR + 5] <= 8'h00;// bDeviceSubClass = none
        descrom[DESC_QUAL_ADDR + 6] <= 8'h00;// bDeviceProtocol = none
        descrom[DESC_QUAL_ADDR + 7] <= 8'h40;// bMaxPacketSize0 = 64 bytes
        descrom[DESC_QUAL_ADDR + 8] <= 8'h00;// bNumConfigurations = 0
        descrom[DESC_QUAL_ADDR + 9] <= 8'h00;// bReserved
         // 2 bytes padding
        descrom[DESC_QUAL_ADDR + 10] <= 8'h00;
        descrom[DESC_QUAL_ADDR + 11] <= 8'h00;
//======USB Configuration Descriptor
        //---------------- Configuration header -----------------
        descrom[DESC_FSCFG_ADDR + 0] <= 8'h09;// 0 bLength = 9 bytes
        descrom[DESC_FSCFG_ADDR + 1] <= `USB_DESCTYPE_CONFIGURATION;// 1 bDescriptorType = configuration descriptor
        descrom[DESC_FSCFG_ADDR + 2] <= DESC_FSCFG_LEN[7:0];// 2 wTotalLength L
        descrom[DESC_FSCFG_ADDR + 3] <= DESC_FSCFG_LEN[15:8];// 3 wTotalLength H
        descrom[DESC_FSCFG_ADDR + 4] <= 8'h04;// 4 bNumInterfaces = 4 (CDC 0-1, UAC 2-3)
        descrom[DESC_FSCFG_ADDR + 5] <= 8'h01;// 5 bConfigurationValue = 1
        descrom[DESC_FSCFG_ADDR + 6] <= 8'h00;// 6 iConfiguration - index of string
        descrom[DESC_FSCFG_ADDR + 7] <= (SELFPOWERED)? 8'hc0 : 8'h80; // 7 bmAttributes
        descrom[DESC_FSCFG_ADDR + 8] <= 8'hFA;// 8 bMaxPower = 500 mA
        // (UVC video function removed for the bus sniffer build)

        /* UAC Interface*/
        // Stick to UAC 2.0 revision. The difference between revisions is HUGE.
        //---------------- Interface Association Descriptor -----------------
        descrom[DESC_UAC_ADDR + 0 + 0]  <= 8'h08;// 0 bLength
        descrom[DESC_UAC_ADDR + 0 + 1] <= `USB_DESCTYPE_INTERFACE_ASSOCIATION;// 1 bDescriptorType - Interface Association
        descrom[DESC_UAC_ADDR + 0 + 2] <= `UAC_INTERFACE_BASE;// 2 bFirstInterface - AudioControl i/f
        descrom[DESC_UAC_ADDR + 0 + 3] <= 8'h02;// 3 bInterfaceCount - 2 Interfaces
        descrom[DESC_UAC_ADDR + 0 + 4] <= `USB_CLASS_AUDIO;// 4 bFunctionClass - Video Class
        descrom[DESC_UAC_ADDR + 0 + 5] <= 8'h00;// 5 bFunctionSubClass - Undefined
        descrom[DESC_UAC_ADDR + 0 + 6] <= `AF_VERSION_02_00;// 6 bFunctionProtocol - AF_VERSION_02_00
        descrom[DESC_UAC_ADDR + 0 + 7] <= 8'h02;// 7 iFunction - index of string


        //---------------- Audio Control (AC) Interface Descriptor -------------
        descrom[DESC_UAC_ADDR + 8 + 0] <= 8'h09;// 0 bLength
        descrom[DESC_UAC_ADDR + 8 + 1] <= `USB_DESCTYPE_INTERFACE;// 1 bDescriptorType
        descrom[DESC_UAC_ADDR + 8 + 2] <= `UAC_AC_INTERFACE;// 2 bInterfaceNumber
        descrom[DESC_UAC_ADDR + 8 + 3] <= 8'h00;// 3 bAlternateSetting
        descrom[DESC_UAC_ADDR + 8 + 4] <= 8'h00;// 4 bNumEndpoints
        descrom[DESC_UAC_ADDR + 8 + 5] <= `USB_CLASS_AUDIO;// 5 bInterfaceClass
        descrom[DESC_UAC_ADDR + 8 + 6] <= `USB_AUDIO_CONTROL;// 6 bInterfaceSubClass
        descrom[DESC_UAC_ADDR + 8 + 7] <= `AF_VERSION_02_00;// 7 bInterafceProtocol
        descrom[DESC_UAC_ADDR + 8 + 8] <= 8'h02;// 8 iInterface - Index of string
        //---------------- Audio Control CS Interface Header -----------------
        descrom[DESC_UAC_ADDR + 17 + 0] <= 8'h09;// 0 bLength
        descrom[DESC_UAC_ADDR + 17 + 1] <= `USB_DESCTYPE_CS_INTERFACE;// 1 bDescriptorType
        descrom[DESC_UAC_ADDR + 17 + 2] <= `UAC_HEADER;// 2 bDescriptorSubType
        descrom[DESC_UAC_ADDR + 17 + 3] <= 8'h00;// 3-4 bcdADC 0x0200
        descrom[DESC_UAC_ADDR + 17 + 4] <= 8'h02;
        descrom[DESC_UAC_ADDR + 17 + 5] <= 8'h0B;// 5 bCategory (AUDIO/VIDEO?)
        descrom[DESC_UAC_ADDR + 17 + 6] <= DESC_AC_SIZE[7:0];// 6-7 wTotalLength
        descrom[DESC_UAC_ADDR + 17 + 7] <= DESC_AC_SIZE[15:8];
        descrom[DESC_UAC_ADDR + 17 + 8] <= 8'h00;// 8 bmControls

        //---------------- Audio Control CS Interface Clock Source -------------
        descrom[DESC_UAC_ADDR + 26 + 0] <= 8'h08;// 0 bLength
        descrom[DESC_UAC_ADDR + 26 + 1] <= `USB_DESCTYPE_CS_INTERFACE;// 1 bDescriptorType
        descrom[DESC_UAC_ADDR + 26 + 2] <= `UAC2_CLOCK_SOURCE;// 2 bDescriptorSubType
        descrom[DESC_UAC_ADDR + 26 + 3] <= 8'h01;// 3 bClockID
        descrom[DESC_UAC_ADDR + 26 + 4] <= 8'h01;// 4 bmClockAttributes (internal fixed)
        descrom[DESC_UAC_ADDR + 26 + 5] <= 8'h01;// 5 bmControls
        descrom[DESC_UAC_ADDR + 26 + 6] <= 8'h02;// 6 bAssocTerminal
        descrom[DESC_UAC_ADDR + 26 + 7] <= 8'h00;// 7 iClockSource

        //---------------- Audio Control CS Interface Input Terminal -----------
        descrom[DESC_UAC_ADDR + 34 + 0] <= 8'h11;// 0 bLength
        descrom[DESC_UAC_ADDR + 34 + 1] <= `USB_DESCTYPE_CS_INTERFACE;// 1 bDescriptorType
        descrom[DESC_UAC_ADDR + 34 + 2] <= `UAC_INPUT_TERMINAL;// 2 bDescriptorSubType
        descrom[DESC_UAC_ADDR + 34 + 3] <= 8'h02;// 3 bTerminalID
        descrom[DESC_UAC_ADDR + 34 + 4] <= {`UAC_TERMINAL_LINE_CONNECTOR}[7:0];// 4-5 wTerminalType: line input
        descrom[DESC_UAC_ADDR + 34 + 5] <= {`UAC_TERMINAL_LINE_CONNECTOR}[15:8];
        descrom[DESC_UAC_ADDR + 34 + 6] <= 8'h00;// 6 bAssocTerminal
        descrom[DESC_UAC_ADDR + 34 + 7] <= 8'h01;// 7 bCSourceID
        descrom[DESC_UAC_ADDR + 34 + 8] <= 8'h02;// 8 bNrChannels
        descrom[DESC_UAC_ADDR + 34 + 9] <= 8'h03;// 9-12 bmChannelConfig (L/R)
        descrom[DESC_UAC_ADDR + 34 + 10] <= 8'h00;
        descrom[DESC_UAC_ADDR + 34 + 11] <= 8'h00;
        descrom[DESC_UAC_ADDR + 34 + 12] <= 8'h00;
        descrom[DESC_UAC_ADDR + 34 + 13] <= 8'h00;// 13 iChannelNames
        descrom[DESC_UAC_ADDR + 34 + 14] <= 8'h00;// 14-15 bmControls
        descrom[DESC_UAC_ADDR + 34 + 15] <= 8'h00;
        descrom[DESC_UAC_ADDR + 34 + 16] <= 8'h00;// 16 iTerminal

        //---------------- Audio Control CS Interface Output Terminal ----------
        descrom[DESC_UAC_ADDR + 51 + 0] <= 8'h0C;// 0 bLength
        descrom[DESC_UAC_ADDR + 51 + 1] <= `USB_DESCTYPE_CS_INTERFACE;// 1 bDescriptorType
        descrom[DESC_UAC_ADDR + 51 + 2] <= `UAC_OUTPUT_TERMINAL;// 2 bDescriptorSubType
        descrom[DESC_UAC_ADDR + 51 + 3] <= 8'h03;// 3 bTerminalID
        descrom[DESC_UAC_ADDR + 51 + 4] <= {`UAC_TERMINAL_STREAMING}[7:0];// 4-5 wTerminalType ???
        descrom[DESC_UAC_ADDR + 51 + 5] <= {`UAC_TERMINAL_STREAMING}[15:8];
        descrom[DESC_UAC_ADDR + 51 + 6] <= 8'h00;// 6 bAssocTerminal
        descrom[DESC_UAC_ADDR + 51 + 7] <= 8'h02;// 7 bSourceID
        descrom[DESC_UAC_ADDR + 51 + 8] <= 8'h01;// 8 bCSourceID
        descrom[DESC_UAC_ADDR + 51 + 9] <= 8'h00;// 9-10 bmControls
        descrom[DESC_UAC_ADDR + 51 + 10] <= 8'h00;
        descrom[DESC_UAC_ADDR + 51 + 11] <= 8'h00;// 11 iTerminal

        //---------------- Audio Streaming (AS) Interface Descriptor -----------
        //Alt0: no EP
        descrom[DESC_UAC_ADDR + 63 + 0] <= 8'h09;// 0 bLength
        descrom[DESC_UAC_ADDR + 63 + 1] <= `USB_DESCTYPE_INTERFACE;// 1 bDescriptorType
        descrom[DESC_UAC_ADDR + 63 + 2] <= `UAC_AS_INTERFACE;// 2 bInterfaceNumber
        descrom[DESC_UAC_ADDR + 63 + 3] <= 8'h00;// 3 bAlternateSetting
        descrom[DESC_UAC_ADDR + 63 + 4] <= 8'h00;// 4 bNumEndpoints
        descrom[DESC_UAC_ADDR + 63 + 5] <= `USB_CLASS_AUDIO;// 5 bInterfaceClass
        descrom[DESC_UAC_ADDR + 63 + 6] <= `USB_AUDIO_STREAMING;// 6 bInterfaceSubClass
        descrom[DESC_UAC_ADDR + 63 + 7] <= `AF_VERSION_02_00;// 7 bInterafceProtocol
        descrom[DESC_UAC_ADDR + 63 + 8] <= 8'h00;// 8 iInterface - Index of string
        //Alt1: EP
        descrom[DESC_UAC_ADDR + 72 + 0] <= 8'h09;// 0 bLength
        descrom[DESC_UAC_ADDR + 72 + 1] <= `USB_DESCTYPE_INTERFACE;// 1 bDescriptorType
        descrom[DESC_UAC_ADDR + 72 + 2] <= `UAC_AS_INTERFACE;// 2 bInterfaceNumber
        descrom[DESC_UAC_ADDR + 72 + 3] <= 8'h01;// 3 bAlternateSetting
        descrom[DESC_UAC_ADDR + 72 + 4] <= 8'h01;// 4 bNumEndpoints
        descrom[DESC_UAC_ADDR + 72 + 5] <= `USB_CLASS_AUDIO;// 5 bInterfaceClass
        descrom[DESC_UAC_ADDR + 72 + 6] <= `USB_AUDIO_STREAMING;// 6 bInterfaceSubClass
        descrom[DESC_UAC_ADDR + 72 + 7] <= `AF_VERSION_02_00;// 7 bInterafceProtocol
        descrom[DESC_UAC_ADDR + 72 + 8] <= 8'h00;// 8 iInterface - Index of string
        //---------------- Audio Streaming CS Interface --------------------
        descrom[DESC_UAC_ADDR + 81 + 0] <= 8'h10;// 0 bLength
        descrom[DESC_UAC_ADDR + 81 + 1] <= `USB_DESCTYPE_CS_INTERFACE;// 1 bDescriptorType
        descrom[DESC_UAC_ADDR + 81 + 2] <= `UAC_AS_GENERAL;// 2 bDescriptorSubType
        descrom[DESC_UAC_ADDR + 81 + 3] <= 8'h03;// 3 bTerminalLink
        descrom[DESC_UAC_ADDR + 81 + 4] <= 8'h00;// 4 bmControls
        descrom[DESC_UAC_ADDR + 81 + 5] <= `UAC_FORMAT_TYPE_I;// 5 bFormatType
        descrom[DESC_UAC_ADDR + 81 + 6] <= {`UAC_FORMAT_TYPE_I_PCM}[7:0];// 6-9 bmFormats
        descrom[DESC_UAC_ADDR + 81 + 7] <= {`UAC_FORMAT_TYPE_I_PCM}[15:8];
        descrom[DESC_UAC_ADDR + 81 + 8] <= {`UAC_FORMAT_TYPE_I_PCM}[23:16];
        descrom[DESC_UAC_ADDR + 81 + 9] <= {`UAC_FORMAT_TYPE_I_PCM}[31:24];
        descrom[DESC_UAC_ADDR + 81 + 10] <= 8'h02;// 13 bNrChannels
        descrom[DESC_UAC_ADDR + 81 + 11] <= 8'h03;// 11-14 bmChannelConfig
        descrom[DESC_UAC_ADDR + 81 + 12] <= 8'h00;
        descrom[DESC_UAC_ADDR + 81 + 13] <= 8'h00;
        descrom[DESC_UAC_ADDR + 81 + 14] <= 8'h00;
        descrom[DESC_UAC_ADDR + 81 + 15] <= 8'h00;// 15 iChannelNames

        //---------------- Audio Streaming CS Interface Format Type -----------
        descrom[DESC_UAC_ADDR + 97 + 0] <= 8'h06;// 0 bLength
        descrom[DESC_UAC_ADDR + 97 + 1] <= `USB_DESCTYPE_CS_INTERFACE;// 1 bDescriptorType
        descrom[DESC_UAC_ADDR + 97 + 2] <= `UAC_FORMAT_TYPE;// 2 bDescriptorSubType
        descrom[DESC_UAC_ADDR + 97 + 3] <= `UAC_FORMAT_TYPE_I;// 3 bFormatType
        descrom[DESC_UAC_ADDR + 97 + 4] <= 8'h02;// 4 bSubframeSize
        descrom[DESC_UAC_ADDR + 97 + 5] <= 8'h10;// 5 bBitResolution

        //Standard AS Isochronous Data Endpoint Descriptor
        descrom[DESC_UAC_ADDR + 103 + 0] <= 8'h07;// 0 bLength
        descrom[DESC_UAC_ADDR + 103 + 1] <= `USB_DESCTYPE_ENDPOINT;// 1 bDescriptorType
        descrom[DESC_UAC_ADDR + 103 + 2] <= (`AUDIO_DATA_EP_NUM | 8'h80);// 2 bEndpointAddress - IN Endpoint
        descrom[DESC_UAC_ADDR + 103 + 3] <= 8'h05;// 3 bmAttributes - Isochronous EP (Asynchronous)
        descrom[DESC_UAC_ADDR + 103 + 4] <= {`UAC_PACKET_SIZE}[7:0];// 4 wMaxPacketSize: 1024-byte transaction
        descrom[DESC_UAC_ADDR + 103 + 5] <= {3'd0, 2'b00,{`UAC_PACKET_SIZE}[10:8]};// 5 wMaxPacketSize
        descrom[DESC_UAC_ADDR + 103 + 6] <= 8'h01;// 6 bInterval

        //CS AS Isochronous Data Endpoint Descriptor
        descrom[DESC_UAC_ADDR + 110 + 0] <= 8'h08;// 0 bLength
        descrom[DESC_UAC_ADDR + 110 + 1] <= `USB_DESCTYPE_CS_ENDPOINT;// 1 bDescriptorType
        descrom[DESC_UAC_ADDR + 110 + 2] <= `UAC_EP_GENERAL;// 2 bDescriptorSubType
        descrom[DESC_UAC_ADDR + 110 + 3] <= 8'h00;// 3 bmAttributes
        descrom[DESC_UAC_ADDR + 110 + 4] <= 8'h00;// 4 bmControls
        descrom[DESC_UAC_ADDR + 110 + 5] <= 8'h00;// 5 bLockDelayUnits
        descrom[DESC_UAC_ADDR + 110 + 6] <= 8'h00;// 6 wLockDelay
        descrom[DESC_UAC_ADDR + 110 + 7] <= 8'h00;// 6 wLockDelay

	if (DESC_CDCIF_LEN != 0) begin
        /*CDC Interface*/
        //---------------- Interface Association Descriptor -----------------
        descrom[DESC_CDCIF_ADDR + CDC_IAD_BASE + 0]  <= 8'h08;// 0 bLength
        descrom[DESC_CDCIF_ADDR + CDC_IAD_BASE + 1] <= `USB_DESCTYPE_INTERFACE_ASSOCIATION;// 1 bDescriptorType - Interface Association
        descrom[DESC_CDCIF_ADDR + CDC_IAD_BASE + 2] <= `UART_BASE_IFACE;// 2 bFirstInterface - VideoControl i/f
        descrom[DESC_CDCIF_ADDR + CDC_IAD_BASE + 3] <= 8'h02;// 3 bInterfaceCount - 2 Interfaces
        descrom[DESC_CDCIF_ADDR + CDC_IAD_BASE + 4] <= `USB_CLASS_COMMUNICATIONS;// 4 bFunctionClass - CDC
        descrom[DESC_CDCIF_ADDR + CDC_IAD_BASE + 5] <= 8'h02;// 5 bFunctionSubClass - abstract control
        descrom[DESC_CDCIF_ADDR + CDC_IAD_BASE + 6] <= 8'h00;// 6 bFunctionProtocal - No protocol
        descrom[DESC_CDCIF_ADDR + CDC_IAD_BASE + 7] <= 8'h00;// 7 iFunction - index of string

        //---------------- Interface Descriptor -----------------
        descrom[DESC_CDCIF_ADDR + CDC_CTRL_IF_BASE + 0] <= 8'h09;// bLength = 9 bytes
        descrom[DESC_CDCIF_ADDR + CDC_CTRL_IF_BASE + 1] <= 8'h04;// bDescriptorType = interface descriptor
        descrom[DESC_CDCIF_ADDR + CDC_CTRL_IF_BASE + 2] <= `UART_CTRL_IFACE;// bInterfaceNumber = 2
        descrom[DESC_CDCIF_ADDR + CDC_CTRL_IF_BASE + 3] <= 8'h00;// bAlternateSetting = 0
        descrom[DESC_CDCIF_ADDR + CDC_CTRL_IF_BASE + 4] <= 8'h01;// bNumEndpoints = 1
        descrom[DESC_CDCIF_ADDR + CDC_CTRL_IF_BASE + 5] <= 8'h02;// bInterfaceClass = CDC
        descrom[DESC_CDCIF_ADDR + CDC_CTRL_IF_BASE + 6] <= 8'h02;// bInterfaceSubClass = ACM
        descrom[DESC_CDCIF_ADDR + CDC_CTRL_IF_BASE + 7] <= 8'h00;// bInterafceProtocol = none
        descrom[DESC_CDCIF_ADDR + CDC_CTRL_IF_BASE + 8] <= 8'h01;// iFunction (string index) = 0

        //----------------- CDC Header Descriptor -----------------
        descrom[DESC_CDCIF_ADDR + CDC_HEADER_BASE + 0] <= 8'h05;// bLength
        descrom[DESC_CDCIF_ADDR + CDC_HEADER_BASE + 1] <= 8'h24;// bDescriptorType = CS_INTERFACE
        descrom[DESC_CDCIF_ADDR + CDC_HEADER_BASE + 2] <= 8'h00;// bDescriptorSubType = Header functional descriptor
        descrom[DESC_CDCIF_ADDR + CDC_HEADER_BASE + 3] <= 8'h20;// bcdCDC v1.20, minor
        descrom[DESC_CDCIF_ADDR + CDC_HEADER_BASE + 4] <= 8'h01;// bcdCDC v1.20, major
        //----------------- CDC Union Descriptor -----------------
        descrom[DESC_CDCIF_ADDR + CDC_UNION_BASE + 0] <= 8'h05;// bLength
        descrom[DESC_CDCIF_ADDR + CDC_UNION_BASE + 1] <= 8'h24;// bDescriptorType = CS_INTERFACE
        descrom[DESC_CDCIF_ADDR + CDC_UNION_BASE + 2] <= 8'h06;// bDescriptorSubType = Union functional descriptor
        descrom[DESC_CDCIF_ADDR + CDC_UNION_BASE + 3] <= `UART_CTRL_IFACE;// bMasterInterface = Communication class interface
        descrom[DESC_CDCIF_ADDR + CDC_UNION_BASE + 4] <= `UART_DATA_IFACE;// bSlaveInterface = Data class interface
        //----------------- CDC Mgmt Descriptor -----------------
        descrom[DESC_CDCIF_ADDR + CDC_CALL_MGMT_BASE + 0] <= 8'h05;// bLength
        descrom[DESC_CDCIF_ADDR + CDC_CALL_MGMT_BASE + 1] <= 8'h24;// bDescriptorType = CS_INTERFACE
        descrom[DESC_CDCIF_ADDR + CDC_CALL_MGMT_BASE + 2] <= 8'h01;// bDescriptorSubType = Call management functional descriptor
        descrom[DESC_CDCIF_ADDR + CDC_CALL_MGMT_BASE + 3] <= 8'h03;// bmCapabilities = Device handles call management itself
        descrom[DESC_CDCIF_ADDR + CDC_CALL_MGMT_BASE + 4] <= `UART_DATA_IFACE;// bDataInterface = Data class interface
        //----------------- CDC ACM Descriptor -----------------
        descrom[DESC_CDCIF_ADDR + CDC_ACM_BASE +  0] <= 8'h04;// bLength
        descrom[DESC_CDCIF_ADDR + CDC_ACM_BASE +  1] <= 8'h24;// bDescriptorType = CS_INTERFACE
        descrom[DESC_CDCIF_ADDR + CDC_ACM_BASE +  2] <= 8'h02;// bDescriptorSubType = Abstract control management functional descriptor
        descrom[DESC_CDCIF_ADDR + CDC_ACM_BASE +  3] <= 8'h03;// bmCapabilities = Coding and Control, Comm Feature

        //----------------- CDC Notification Endpoint Descriptor -----------------
        descrom[DESC_CDCIF_ADDR + CDC_NOTIFY_EP_BASE + 0] <= 8'h07;// bLength = 7 bytes
        descrom[DESC_CDCIF_ADDR + CDC_NOTIFY_EP_BASE + 1] <= 8'h05;// bDescriptorType = endpoint descriptor
        descrom[DESC_CDCIF_ADDR + CDC_NOTIFY_EP_BASE + 2] <= 8'h84;// bEndpointAddress
        descrom[DESC_CDCIF_ADDR + CDC_NOTIFY_EP_BASE + 3] <= 8'h03;// bmAttributes = 3
        descrom[DESC_CDCIF_ADDR + CDC_NOTIFY_EP_BASE + 4] <= 8'h08;// wMaxPacketSize = 8, lsb
        descrom[DESC_CDCIF_ADDR + CDC_NOTIFY_EP_BASE + 5] <= 8'h00;// wMaxPacketSize = 0, msb
        descrom[DESC_CDCIF_ADDR + CDC_NOTIFY_EP_BASE + 6] <= 8'h07;// bInterval = 8 ms

        //----------------- CDC Class Data Interface Descriptor -----------------
        descrom[DESC_CDCIF_ADDR + CDC_CLASS_DATA_BASE + 0] <= 8'h09;// bLength = 9 bytes
        descrom[DESC_CDCIF_ADDR + CDC_CLASS_DATA_BASE + 1] <= 8'h04;// bDescriptorType = interface descriptor
        descrom[DESC_CDCIF_ADDR + CDC_CLASS_DATA_BASE + 2] <= `UART_DATA_IFACE;// bInterfaceNumber = 3
        descrom[DESC_CDCIF_ADDR + CDC_CLASS_DATA_BASE + 3] <= 8'h00;// bAlternateSetting
        descrom[DESC_CDCIF_ADDR + CDC_CLASS_DATA_BASE + 4] <= 8'h02;// bNumEndpoints = 2
        descrom[DESC_CDCIF_ADDR + CDC_CLASS_DATA_BASE + 5] <= 8'h0A;// bInterfaceClass, Data IF
        descrom[DESC_CDCIF_ADDR + CDC_CLASS_DATA_BASE + 6] <= 8'h00;// bInterfaceSubClass, None
        descrom[DESC_CDCIF_ADDR + CDC_CLASS_DATA_BASE + 7] <= 8'h00;// bInterfaceProtocol, None
        descrom[DESC_CDCIF_ADDR + CDC_CLASS_DATA_BASE + 8] <= 8'h00;// iFunction (string index) = 0
        //----------------- Bulk IN Endpoint Descriptor -----------------
        descrom[DESC_CDCIF_ADDR + CDC_DATA_IN_EP_BASE + 0] <= 8'h07;// bLength = 7 bytes
        descrom[DESC_CDCIF_ADDR + CDC_DATA_IN_EP_BASE + 1] <= 8'h05;// bDescriptorType = endpoint descriptor
        descrom[DESC_CDCIF_ADDR + CDC_DATA_IN_EP_BASE + 2] <= 8'h83;// bEndpointAddress
        descrom[DESC_CDCIF_ADDR + CDC_DATA_IN_EP_BASE + 3] <= 8'h02;// bmAttributes = Bulk
        descrom[DESC_CDCIF_ADDR + CDC_DATA_IN_EP_BASE + 4] <= 8'h00;
        descrom[DESC_CDCIF_ADDR + CDC_DATA_IN_EP_BASE + 5] <= 8'h02;// wMaxPacketSize = 512 bytes
        descrom[DESC_CDCIF_ADDR + CDC_DATA_IN_EP_BASE + 6] <= 8'h00;// bInterval = 0 ms
        //----------------- Bulk OUT Endpoint Descriptor -----------------
        descrom[DESC_CDCIF_ADDR + CDC_DATA_OUT_EP_BASE + 0] <= 8'h07;// bLength = 7 bytes
        descrom[DESC_CDCIF_ADDR + CDC_DATA_OUT_EP_BASE + 1] <= 8'h05;// bDescriptorType = endpoint descriptor
        descrom[DESC_CDCIF_ADDR + CDC_DATA_OUT_EP_BASE + 2] <= 8'h03;// bEndpointAddress
        descrom[DESC_CDCIF_ADDR + CDC_DATA_OUT_EP_BASE + 3] <= 8'h02;// TransferType = Bulk
        descrom[DESC_CDCIF_ADDR + CDC_DATA_OUT_EP_BASE + 4] <= 8'h00;
        descrom[DESC_CDCIF_ADDR + CDC_DATA_OUT_EP_BASE + 5] <= 8'h02;// wMaxPacketSize = 512 bytes
        descrom[DESC_CDCIF_ADDR + CDC_DATA_OUT_EP_BASE + 6] <= 8'h00;// bInterval = 0 ms
	end

        //Other Speed Addr
        descrom[DESC_OSCFG_ADDR + 0]  <= 8'h07;//
        descrom[DESC_OSCFG_ADDR + 1]  <= 8'h00;// 12 bytes padding
        descrom[DESC_OSCFG_ADDR + 2]  <= 8'h00;
        descrom[DESC_OSCFG_ADDR + 3]  <= 8'h00;
        descrom[DESC_OSCFG_ADDR + 4]  <= 8'h00;
        descrom[DESC_OSCFG_ADDR + 5]  <= 8'h00;
        descrom[DESC_OSCFG_ADDR + 6]  <= 8'h00;
        descrom[DESC_OSCFG_ADDR + 7]  <= 8'h00;
        descrom[DESC_OSCFG_ADDR + 8]  <= 8'h00;
        descrom[DESC_OSCFG_ADDR + 9]  <= 8'h00;
        descrom[DESC_OSCFG_ADDR + 10] <= 8'h00;
        descrom[DESC_OSCFG_ADDR + 11] <= 8'h00;
        descrom[DESC_OSCFG_ADDR + 12] <= 8'h00;

        if(descrom_len > DESC_STRLANG_ADDR)
        begin
            // string descriptor 0 (supported languages)
            descrom[DESC_STRLANG_ADDR + 0] <= 8'h04;                // bLength = 4
            descrom[DESC_STRLANG_ADDR + 1] <= 8'h03;                // bDescriptorType = string descriptor
            descrom[DESC_STRLANG_ADDR + 2] <= 8'h09;
            descrom[DESC_STRLANG_ADDR + 3] <= 8'h04;         // wLangId[0] = 0x0409 = English U.S.
            descrom[DESC_STRVENDOR_ADDR + 0] <= 2 + 2*VENDORSTR_LEN;
            descrom[DESC_STRVENDOR_ADDR + 1] <= 8'h03;
            for(i = 0; i < VENDORSTR_LEN; i = i + 1) begin
                for(z = 0; z < 8; z = z + 1) begin
                    descrom[DESC_STRVENDOR_ADDR+ 2*i + 2][z] <= VENDORSTR[(VENDORSTR_LEN - 1 -i)*8+z];
                end
                descrom[DESC_STRVENDOR_ADDR+ 2*i + 3] <= 8'h00;
            end
            descrom[DESC_STRPRODUCT_ADDR + 0] <= 2 + 2*PRODUCTSTR_LEN;
            descrom[DESC_STRPRODUCT_ADDR + 1] <= 8'h03;
            for(i = 0; i < PRODUCTSTR_LEN; i = i + 1) begin
                for(z = 0; z < 8; z = z + 1) begin
                    descrom[DESC_STRPRODUCT_ADDR + 2*i + 2][z] <= PRODUCTSTR[(PRODUCTSTR_LEN - 1 - i)*8+z];
                end
                descrom[DESC_STRPRODUCT_ADDR + 2*i + 3] <= 8'h00;
            end
            descrom[DESC_STRSERIAL_ADDR + 0] <= 2 + 2*SERIALSTR_LEN;
            descrom[DESC_STRSERIAL_ADDR + 1] <= 8'h03;
            for(i = 0; i < SERIALSTR_LEN; i = i + 1) begin
                for(z = 0; z < 8; z = z + 1) begin
                    descrom[DESC_STRSERIAL_ADDR + 2*i + 2][z] <= SERIALSTR[(SERIALSTR_LEN - 1 - i)*8+z];
                end
                descrom[DESC_STRSERIAL_ADDR + 2*i + 3] <= 8'h00;
            end
        end
      end
      else
      begin
        playerNum_prev <= playerNum;
        if(playerNum_prev != playerNum)
        begin
            descrom[10] <= playerNum;
            if(playerNum[7:4] > 9)
                descrom[DESC_STRPRODUCT_ADDR + 19*2 + 2] <= 8'h37 + {4'd0, playerNum[7:4]};
            else
                descrom[DESC_STRPRODUCT_ADDR + 19*2 + 2] <= 8'h30 + {4'd0, playerNum[7:4]};

            if(playerNum[3:0] > 9)
                descrom[DESC_STRPRODUCT_ADDR + 20*2 + 2] <= 8'h37 + {4'd0, playerNum[3:0]};
            else
                descrom[DESC_STRPRODUCT_ADDR + 20*2 + 2] <= 8'h30 + {4'd0, playerNum[3:0]};
        end
      end
    assign o_descrom_rdat = descrom[i_descrom_raddr[descrom_addr_highest:0]];
endmodule
