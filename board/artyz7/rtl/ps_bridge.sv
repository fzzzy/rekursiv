// SPDX-License-Identifier: Apache-2.0 WITH SHL-2.1
// AXI3 slave connected to Zynq PS M_AXI_GP0 (at 0x4000_0000).
// Gives the ARM Cortex-A9 PS direct register access to:
//   - Soft reset & status of LOGIK/OBJEKT
//   - Boot stream port (streams 64-bit boot_stream records into LOGIK/OBJEKT)
//   - OBJEKT backing-store mailbox (serves page faults / save / refill from DDR3!)
//   - Keyboard & mouse event injection into workstation.sv
//   - 8 host status hex rows shown on the right HDMI debug panel
//
// Register map (byte offsets from 0x4000_0000, 32-bit word aligned):
//   0x000  CTRL/STATUS (r/w):
//            read:  [0] halted, [1] booted, [2] service, [3] soft_rst,
//                   [4] boot_pending, [5] frame_visible, [6] reboot_req,
//                   [11:8] fault, [31:16] pc
//            write: [0] soft_rst (1 = hold Rekursiv core in reset & clear reboot_req; resets to 1!)
//   0x004  BOOT_LO (w): low 32 bits of 64-bit boot_stream record
//   0x008  BOOT_HI (w): high 32 bits; launches record (kind 1/3) or start (kind 2)
//   0x00C  BUILD   (r): {8'PAGER_BITS, 24'CODE_WORDS}
//   0x010  IO_REFUSED (r): last refused I/O request from LOGIK
//   0x014  MAGIC   (r): 32'h524B_5A37 ("RKZ7")
//   0x020..0x03C  DEBUG[0..7] (r): LOGIK's 0xf00..0xf1f debug words
//   0x040..0x05C  HOST_DISPLAY[0..7] (r/w): 8 rows for right-hand HDMI hex panel
//   0x060  HID_KEY (w): [7:0] key_code, [8] key_down -> 1-cycle pulse to workstation
//   0x064  HID_MOUSE (w): [0] x_step, [1] x_neg, [2] y_step, [3] y_neg, [4] button_state, [5] update_btn
//   0x068  FB_ADDR (r/w): [13:0] word address in display_fb BRAM (auto-increments on FB_DATA read)
//   0x06C  FB_DATA (r): 32-bit packed monochrome framebuffer word at FB_ADDR
//   0x070  CURSOR_XY (r): [10:0] cursor_x, [26:16] cursor_y
//   0x074  DISPLAY_INFO (r): [10:0] visible_width, [21:11] visible_height,
//                            [27:22] visible_stride, [31] frame_visible
//   0x080..0x0EC  OBJEKT backing-store mailbox (matches disk_processor.sv +0x80):
//            0x080  MB_STATUS (r): [0] request waiting
//            0x084  MB_OP     (r)
//            0x088  MB_REF_LO (r)   0x08C  MB_REF_HI (r)
//            0x090  MB_CLS_LO (r)   0x094  MB_CLS_HI (r)
//            0x098  MB_SIZE   (r)   0x09C  MB_COND   (r)
//            0x0A0  MB_OFFSET (r)
//            0x0A4  MB_DAT_LO (r)   0x0A8  MB_DAT_HI (r)
//            0x0C0  MB_RSP_STATUS (w)
//            0x0C4  MB_RSP_REF_LO (w)  0x0C8 MB_RSP_REF_HI (w)
//            0x0CC  MB_RSP_CLS_LO (w)  0x0D0 MB_RSP_CLS_HI (w)
//            0x0D4  MB_RSP_SIZE   (w)  0x0D8 MB_RSP_COND   (w)
//            0x0DC  MB_RSP_DAT_LO (w)  0x0E0 MB_RSP_DAT_HI (w)
//            0x0E4  MB_RSP_SEND   (w)  writing any value sends reply to OBJEKT
//   0x0F0..0x10C  PERF[0..7] (r): perf_counters.sv BCD decimal counter rows
module ps_bridge (
    input  logic        clk_i,
    input  logic        rst_i,

    // Zynq PS M_AXI_GP0 (32-bit AXI3 slave)
    input  logic [11:0] s_axi_awid,
    input  logic [31:0] s_axi_awaddr,
    input  logic [3:0]  s_axi_awlen,
    input  logic [2:0]  s_axi_awsize,
    input  logic [1:0]  s_axi_awburst,
    input  logic        s_axi_awvalid,
    output logic        s_axi_awready,

    input  logic [11:0] s_axi_wid,
    input  logic [31:0] s_axi_wdata,
    input  logic [3:0]  s_axi_wstrb,
    input  logic        s_axi_wlast,
    input  logic        s_axi_wvalid,
    output logic        s_axi_wready,

    output logic [11:0] s_axi_bid,
    output logic [1:0]  s_axi_bresp,
    output logic        s_axi_bvalid,
    input  logic        s_axi_bready,

    input  logic [11:0] s_axi_arid,
    input  logic [31:0] s_axi_araddr,
    input  logic [3:0]  s_axi_arlen,
    input  logic [2:0]  s_axi_arsize,
    input  logic [1:0]  s_axi_arburst,
    input  logic        s_axi_arvalid,
    output logic        s_axi_arready,

    output logic [11:0] s_axi_rid,
    output logic [31:0] s_axi_rdata,
    output logic [1:0]  s_axi_rresp,
    output logic        s_axi_rlast,
    output logic        s_axi_rvalid,
    input  logic        s_axi_rready,

    // Machine control & boot stream
    output logic        soft_rst_o,
    output logic [63:0] boot_record_o,
    output logic        boot_valid_o,
    input  logic        boot_ready_i,
    output logic        start_o,

    input  logic        halted_i,
    input  logic        booted_i,
    input  logic        service_i,
    input  logic        frame_visible_i,
    input  logic        reboot_req_i,
    input  logic [3:0]  fault_i,
    input  logic [15:0] pc_i,
    input  logic [31:0] build_i,
    input  logic [31:0] io_refused_i,
    input  logic [31:0] debug_i [8],
    input  logic [31:0] perf_i [8],
    output logic [31:0] host_display_o [8],

    // OBJEKT backing-store channel
    input  logic        store_valid_i,
    output logic        store_ready_o,
    input  logic [3:0]  store_op_i,
    input  logic [39:0] store_ref_i,
    input  logic [39:0] store_class_i,
    input  logic [23:0] store_size_i,
    input  logic        store_cond_i,
    input  logic [23:0] store_offset_i,
    input  logic [39:0] store_data_i,

    output logic        store_rsp_valid_o,
    input  logic        store_rsp_ready_i,
    output logic [3:0]  store_rsp_status_o,
    output logic [39:0] store_rsp_ref_o,
    output logic [39:0] store_rsp_class_o,
    output logic [23:0] store_rsp_size_o,
    output logic        store_rsp_cond_o,
    output logic [39:0] store_rsp_data_o,

    // HID injection -> workstation.sv
    output logic        key_valid_o,
    output logic [7:0]  key_code_o,
    output logic        key_down_o,
    output logic        mouse_x_step_o,
    output logic        mouse_x_neg_o,
    output logic        mouse_y_step_o,
    output logic        mouse_y_neg_o,
    output logic        mouse_button_o,

    // Framebuffer readback + live cursor coordinates
    output logic [13:0] fb_addr_o,
    input  logic [31:0] fb_data_i,
    input  logic        fb_busy_i,
    input  logic [10:0] cursor_x_i,
    input  logic [10:0] cursor_y_i,
    input  logic [10:0] visible_width_i,
    input  logic [10:0] visible_height_i,
    input  logic [5:0]  visible_stride_i
);
    // ---------------------------------------------------------------------
    // Single-beat AXI3 write & read handlers
    // ---------------------------------------------------------------------
    logic        aw_have, w_have, b_valid;
    logic [11:0] aw_id_q, b_id_q;
    logic [11:0] aw_addr_q;
    logic [31:0] w_data_q;

    assign s_axi_awready = !aw_have && !b_valid;
    assign s_axi_wready  = !w_have  && !b_valid;
    assign s_axi_bid     = b_id_q;
    assign s_axi_bresp   = 2'b00;
    assign s_axi_bvalid  = b_valid;

    wire do_write = (aw_have || (s_axi_awvalid && s_axi_awready)) &&
                    (w_have  || (s_axi_wvalid  && s_axi_wready))  && !b_valid;
    wire [11:0] wr_addr = aw_have ? aw_addr_q : s_axi_awaddr[11:0];
    wire [31:0] wr_data = w_have  ? w_data_q  : s_axi_wdata;
    wire [11:0] wr_id   = aw_have ? aw_id_q   : s_axi_awid;

    logic        r_valid;
    logic [11:0] r_id_q;
    logic [31:0] r_data_q;
    // Framebuffer readback address & freshness handshake (waits if LOGIK wrote on this cycle)
    logic [13:0] fb_addr_q;
    logic        fb_fresh;
    assign fb_addr_o = fb_addr_q;
    wire reading_fb = (s_axi_araddr[11:2] == 10'h01B); // 0x06C
    assign s_axi_arready = !r_valid && (!reading_fb || fb_fresh);
    assign s_axi_rid     = r_id_q;
    assign s_axi_rdata   = r_data_q;
    assign s_axi_rresp   = 2'b00;
    assign s_axi_rlast   = 1'b1;
    assign s_axi_rvalid  = r_valid;

    // ---------------------------------------------------------------------
    // Boot port & soft reset
    // ---------------------------------------------------------------------
    logic        soft_rst_q;
    logic        reboot_req_q, reboot_btn_q;
    logic [63:0] boot_rec_q;
    logic        boot_valid_q, start_q;

    assign soft_rst_o    = soft_rst_q;
    assign boot_record_o = boot_rec_q;
    assign boot_valid_o  = boot_valid_q;
    assign start_o       = start_q;

    // ---------------------------------------------------------------------
    // Backing-store mailbox registers
    // ---------------------------------------------------------------------
    logic        mb_req_valid;
    logic [3:0]  mb_op;
    logic [39:0] mb_ref, mb_class, mb_data;
    logic [23:0] mb_size, mb_offset;
    logic        mb_cond;

    logic        mb_rsp_valid;
    logic [3:0]  mb_rsp_status;
    logic [39:0] mb_rsp_ref, mb_rsp_class, mb_rsp_data;
    logic [23:0] mb_rsp_size;
    logic        mb_rsp_cond;

    assign store_ready_o      = !mb_req_valid && !mb_rsp_valid;
    assign store_rsp_valid_o  = mb_rsp_valid;
    assign store_rsp_status_o = mb_rsp_status;
    assign store_rsp_ref_o    = mb_rsp_ref;
    assign store_rsp_class_o  = mb_rsp_class;
    assign store_rsp_size_o   = mb_rsp_size;
    assign store_rsp_cond_o   = mb_rsp_cond;
    assign store_rsp_data_o   = mb_rsp_data;

    // Read mux
    logic [31:0] rd_val;
    always_comb begin
        rd_val = 32'd0;
        case (s_axi_araddr[11:2])
            10'h000: rd_val = {pc_i, 4'd0, fault_i, 1'b0, reboot_req_q, frame_visible_i, boot_valid_q,
                               soft_rst_q, service_i, booted_i, halted_i};
            10'h003: rd_val = build_i;
            10'h004: rd_val = io_refused_i;
            10'h005: rd_val = 32'h524B_5A37; // "RKZ7"
            // 0x020..0x03C: LOGIK debug[0..7]
            10'h008: rd_val = debug_i[0];
            10'h009: rd_val = debug_i[1];
            10'h00A: rd_val = debug_i[2];
            10'h00B: rd_val = debug_i[3];
            10'h00C: rd_val = debug_i[4];
            10'h00D: rd_val = debug_i[5];
            10'h00E: rd_val = debug_i[6];
            10'h00F: rd_val = debug_i[7];
            // 0x040..0x05C: host_display[0..7]
            10'h010: rd_val = host_display_o[0];
            10'h011: rd_val = host_display_o[1];
            10'h012: rd_val = host_display_o[2];
            10'h013: rd_val = host_display_o[3];
            10'h014: rd_val = host_display_o[4];
            10'h015: rd_val = host_display_o[5];
            10'h016: rd_val = host_display_o[6];
            10'h017: rd_val = host_display_o[7];
            // 0x068..0x074: framebuffer readback & cursor/display info
            10'h01A: rd_val = {18'd0, fb_addr_q};
            10'h01B: rd_val = fb_data_i;
            10'h01C: rd_val = {5'd0, cursor_y_i, 5'd0, cursor_x_i};
            10'h01D: rd_val = {frame_visible_i, 3'd0, visible_stride_i, visible_height_i, visible_width_i};
            // 0x080..0x0A8: mailbox request
            10'h020: rd_val = {30'd0, mb_rsp_valid, mb_req_valid};
            10'h021: rd_val = {28'd0, mb_op};
            10'h022: rd_val = mb_ref[31:0];
            10'h023: rd_val = {24'd0, mb_ref[39:32]};
            10'h024: rd_val = mb_class[31:0];
            10'h025: rd_val = {24'd0, mb_class[39:32]};
            10'h026: rd_val = {8'd0, mb_size};
            10'h027: rd_val = {31'd0, mb_cond};
            10'h028: rd_val = {8'd0, mb_offset};
            10'h029: rd_val = mb_data[31:0];
            10'h02A: rd_val = {24'd0, mb_data[39:32]};
            // 0x0F0..0x10C: perf_counters[0..7] (BCD decimal digits)
            10'h03C: rd_val = perf_i[0];
            10'h03D: rd_val = perf_i[1];
            10'h03E: rd_val = perf_i[2];
            10'h03F: rd_val = perf_i[3];
            10'h040: rd_val = perf_i[4];
            10'h041: rd_val = perf_i[5];
            10'h042: rd_val = perf_i[6];
            10'h043: rd_val = perf_i[7];
            default: rd_val = 32'd0;
        endcase
    end

    always_ff @(posedge clk_i) begin
        if (rst_i) begin
            aw_have <= 1'b0; w_have <= 1'b0; b_valid <= 1'b0;
            aw_id_q <= '0;   b_id_q <= '0;   aw_addr_q <= '0; w_data_q <= '0;
            r_valid <= 1'b0; r_id_q <= '0;   r_data_q  <= '0;
            soft_rst_q   <= 1'b1; // hold Rekursiv in reset until PS initializes DDR3 & boots
            reboot_req_q <= 1'b0;
            reboot_btn_q <= 1'b0;
            boot_rec_q   <= '0;
            boot_valid_q <= 1'b0;
            start_q      <= 1'b0;
            for (int i = 0; i < 8; i++) host_display_o[i] <= '0;
            mb_req_valid <= 1'b0; mb_rsp_valid <= 1'b0;
            mb_op <= '0; mb_ref <= '0; mb_class <= '0; mb_data <= '0;
            mb_size <= '0; mb_offset <= '0; mb_cond <= 1'b0;
            mb_rsp_status <= '0; mb_rsp_ref <= '0; mb_rsp_class <= '0;
            mb_rsp_data <= '0; mb_rsp_size <= '0; mb_rsp_cond <= 1'b0;
            key_valid_o <= 1'b0; key_code_o <= '0; key_down_o <= 1'b0;
            mouse_x_step_o <= 1'b0; mouse_x_neg_o <= 1'b0;
            mouse_y_step_o <= 1'b0; mouse_y_neg_o <= 1'b0;
            mouse_button_o <= 1'b0;
            fb_addr_q <= 14'd0;
            fb_fresh  <= 1'b0;
        end else begin
            // Refresh framebuffer data latch whenever Port A is not busy with a LOGIK write
            if (!fb_busy_i) fb_fresh <= 1'b1;
            // Single-cycle HID pulses clear automatically
            key_valid_o    <= 1'b0;
            mouse_x_step_o <= 1'b0;
            mouse_y_step_o <= 1'b0;

            // Clear pending boot handshake when LOGIK/OBJEKT accepts
            if (boot_valid_q && boot_ready_i) boot_valid_q <= 1'b0;
            // Latch BTN0 reboot request on rising edge; firmware clears it by asserting soft_rst
            reboot_btn_q <= reboot_req_i;
            if (reboot_req_i && !reboot_btn_q) reboot_req_q <= 1'b1;
            if (soft_rst_q) begin
                reboot_req_q <= 1'b0;
                boot_valid_q <= 1'b0;
                start_q      <= 1'b0;
                mb_req_valid <= 1'b0;
                mb_rsp_valid <= 1'b0;
            end

            // Capture incoming OBJEKT backing-store request
            if (!soft_rst_q && store_valid_i && store_ready_o) begin
                mb_req_valid <= 1'b1;
                mb_op        <= store_op_i;
                mb_ref       <= store_ref_i;
                mb_class     <= store_class_i;
                mb_size      <= store_size_i;
                mb_cond      <= store_cond_i;
                mb_offset    <= store_offset_i;
                mb_data      <= store_data_i;
            end
            if (mb_rsp_valid && store_rsp_ready_i) begin
                mb_rsp_valid <= 1'b0;
            end

            // AXI Read
            if (s_axi_arvalid && s_axi_arready) begin
                r_valid  <= 1'b1;
                r_id_q   <= s_axi_arid;
                r_data_q <= rd_val;
                if (reading_fb) begin
                    fb_addr_q <= fb_addr_q + 14'd1;
                    fb_fresh  <= 1'b0;
                end
            end else if (r_valid && s_axi_rready) begin
                r_valid <= 1'b0;
            end

            // AXI Write capture
            if (b_valid && s_axi_bready) b_valid <= 1'b0;
            if (do_write) begin
                aw_have <= 1'b0;
                w_have  <= 1'b0;
                b_valid <= 1'b1;
                b_id_q  <= wr_id;
                case (wr_addr[11:2])
                    10'h000: soft_rst_q <= wr_data[0];
                    10'h001: boot_rec_q[31:0] <= wr_data;
                    10'h002: begin
                        boot_rec_q[63:32] <= wr_data;
                        if (wr_data[31:30] == 2'd2)      start_q      <= 1'b1;
                        else if (wr_data[31:30] != 2'd0) boot_valid_q <= 1'b1;
                    end
                    // Host display rows 0x040..0x05C
                    10'h010: host_display_o[0] <= wr_data;
                    10'h011: host_display_o[1] <= wr_data;
                    10'h012: host_display_o[2] <= wr_data;
                    10'h013: host_display_o[3] <= wr_data;
                    10'h014: host_display_o[4] <= wr_data;
                    10'h015: host_display_o[5] <= wr_data;
                    10'h016: host_display_o[6] <= wr_data;
                    10'h017: host_display_o[7] <= wr_data;
                    // HID injection
                    10'h018: begin
                        key_valid_o <= 1'b1;
                        key_code_o  <= wr_data[7:0];
                        key_down_o  <= wr_data[8];
                    end
                    10'h019: begin
                        mouse_x_step_o <= wr_data[0];
                        mouse_x_neg_o  <= wr_data[1];
                        mouse_y_step_o <= wr_data[2];
                        mouse_y_neg_o  <= wr_data[3];
                        if (wr_data[5]) mouse_button_o <= wr_data[4];
                    end
                    // Framebuffer readback address 0x068
                    10'h01A: begin
                        fb_addr_q <= wr_data[13:0];
                        fb_fresh  <= 1'b0;
                    end
                    // Mailbox response 0x0C0..0x0E4
                    10'h030: mb_rsp_status       <= wr_data[3:0];
                    10'h031: mb_rsp_ref[31:0]    <= wr_data;
                    10'h032: mb_rsp_ref[39:32]   <= wr_data[7:0];
                    10'h033: mb_rsp_class[31:0]  <= wr_data;
                    10'h034: mb_rsp_class[39:32] <= wr_data[7:0];
                    10'h035: mb_rsp_size         <= wr_data[23:0];
                    10'h036: mb_rsp_cond         <= wr_data[0];
                    10'h037: mb_rsp_data[31:0]   <= wr_data;
                    10'h038: mb_rsp_data[39:32]  <= wr_data[7:0];
                    10'h039: begin
                        mb_req_valid <= 1'b0;
                        mb_rsp_valid <= 1'b1;
                    end
                    default: begin end
                endcase
            end else begin
                if (s_axi_awvalid && s_axi_awready) begin
                    aw_have   <= 1'b1;
                    aw_id_q   <= s_axi_awid;
                    aw_addr_q <= s_axi_awaddr[11:0];
                end
                if (s_axi_wvalid && s_axi_wready) begin
                    w_have   <= 1'b1;
                    w_data_q <= s_axi_wdata;
                end
            end
        end
    end
endmodule
