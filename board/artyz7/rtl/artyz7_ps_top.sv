// SPDX-License-Identifier: Apache-2.0 WITH SHL-2.1
// Rekursiv Stage 2 on Digilent Arty Z7-20 (xc7z020clg400-1):
//   - Full LOGIK (CODE_WORDS=8192) + NUMERIK (FP32/FP64)
//   - OBJEKT (PAGER_BITS=13 -> 8,192 resident objects! MEMORY_WORDS=8,388,608 -> 64 MiB in DDR3)
//   - Zynq-7020 Processing System (PS7) providing:
//       * S_AXI_HP0 (64-bit) -> DDR3 object body RAM at 0x0800_0000..0x0BFF_FFFF
//       * M_AXI_GP0 (32-bit) -> ps_bridge at 0x4000_0000 (boot, backing-store mailbox, HID, status)
//   - Full workstation.sv + 640x480 display.sv + 16x16 cursor + HDMI TX
module artyz7_ps_top #(
    parameter integer PAGER_BITS   = 13,
    parameter integer CODE_WORDS   = 8192,
    parameter integer MEMORY_WORDS = 8388608,
    parameter integer CPU_DIV      = 40,
    parameter integer CLK_HZ       = 25_195_313
)(
    // Zynq PS fixed I/O and DDR3 pins
    inout  wire [14:0] DDR_addr,
    inout  wire [2:0]  DDR_ba,
    inout  wire        DDR_cas_n,
    inout  wire        DDR_ck_n,
    inout  wire        DDR_ck_p,
    inout  wire        DDR_cke,
    inout  wire        DDR_cs_n,
    inout  wire [3:0]  DDR_dm,
    inout  wire [31:0] DDR_dq,
    inout  wire [3:0]  DDR_dqs_n,
    inout  wire [3:0]  DDR_dqs_p,
    inout  wire        DDR_odt,
    inout  wire        DDR_ras_n,
    inout  wire        DDR_reset_n,
    inout  wire        DDR_we_n,
    inout  wire        FIXED_IO_ddr_vrn,
    inout  wire        FIXED_IO_ddr_vrp,
    inout  wire [53:0] FIXED_IO_mio,
    inout  wire        FIXED_IO_ps_clk,
    inout  wire        FIXED_IO_ps_porb,
    inout  wire        FIXED_IO_ps_srstb,

    // PL I/O
    input  logic       clk_i,
    input  logic [1:0] sw_i,
    input  logic [3:0] btn_i,
    output logic [3:0] led_o,
    output logic       hdmi_tx_clk_p,
    output logic       hdmi_tx_clk_n,
    output logic [2:0] hdmi_tx_d_p,
    output logic [2:0] hdmi_tx_d_n
);
    // ---------------------------------------------------------------------
    // Clocks: 125 MHz -> VCO = 1007.8125 MHz
    //   clk_x5  = 125.9766 MHz (TMDS 5x DDR serializer)
    //   clk_pix =  25.1953 MHz (640x480 @ 59.99 Hz video)
    //   clk_cpu =  25.1953 MHz (phase-aligned LOGIK/OBJEKT + AXI GP0/HP0 clock)
    // ---------------------------------------------------------------------
    logic clk_fb, clk_x5_raw, clk_pix_raw, clk_cpu_raw, clk_x5, clk_pix, clk_cpu, locked;

    MMCME2_BASE #(
        .BANDWIDTH       ("OPTIMIZED"),
        .CLKIN1_PERIOD   (8.0),
        .DIVCLK_DIVIDE   (2),
        .CLKFBOUT_MULT_F (16.125),
        .CLKOUT0_DIVIDE_F(8.0),
        .CLKOUT1_DIVIDE  (40),
        .CLKOUT2_DIVIDE  (CPU_DIV)
    ) mmcm (
        .CLKIN1  (clk_i),
        .CLKFBIN (clk_fb),
        .CLKFBOUT(clk_fb),
        .CLKFBOUTB(),
        .CLKOUT0 (clk_x5_raw),  .CLKOUT0B(),
        .CLKOUT1 (clk_pix_raw), .CLKOUT1B(),
        .CLKOUT2 (clk_cpu_raw), .CLKOUT2B(),
        .CLKOUT3 (), .CLKOUT3B(),
        .CLKOUT4 (), .CLKOUT5 (), .CLKOUT6 (),
        .LOCKED  (locked),
        .PWRDWN  (1'b0),
        .RST     (1'b0)
    );

    BUFG bufg_x5  (.I(clk_x5_raw),  .O(clk_x5));
    BUFG bufg_pix (.I(clk_pix_raw), .O(clk_pix));
    BUFG bufg_cpu (.I(clk_cpu_raw), .O(clk_cpu));

    logic [7:0]  rst_shift = 8'hff;
    logic [3:0]  btn_s1, btn_s2, btn_q;
    logic [17:0] btn0_db_cnt;
    logic        btn0_debounced;
    always_ff @(posedge clk_cpu or negedge locked) begin
        if (!locked) begin
            rst_shift      <= 8'hff;
            btn_s1         <= '0;
            btn_s2         <= '0;
            btn_q          <= '0;
            btn0_db_cnt    <= '0;
            btn0_debounced <= 1'b0;
        end else begin
            btn_s1    <= btn_i;
            btn_s2    <= btn_s1;
            btn_q     <= btn_s2;
            rst_shift <= {rst_shift[6:0], 1'b0};
            // Require ~10.4 ms (2^18 cycles @ 25.2 MHz) stable state on BTN0
            if (btn_s2[0] == btn0_debounced) begin
                btn0_db_cnt <= '0;
            end else if (&btn0_db_cnt) begin
                btn0_debounced <= btn_s2[0];
                btn0_db_cnt    <= '0;
            end else begin
                btn0_db_cnt <= btn0_db_cnt + 18'd1;
            end
        end
    end

    wire rst_hdmi   = !locked;
    wire rst_bridge = rst_shift[7];
    logic soft_rst;
    wire rst_cpu    = rst_bridge || soft_rst;

    // ---------------------------------------------------------------------
    // Zynq-7020 Processing System (PS7) block design wrapper
    // ---------------------------------------------------------------------
    // M_AXI_GP0 (32-bit, PS -> PL)
    logic [11:0] gp0_awid, gp0_wid, gp0_bid, gp0_arid, gp0_rid;
    logic [31:0] gp0_awaddr, gp0_wdata, gp0_araddr, gp0_rdata;
    logic [3:0]  gp0_awlen, gp0_wstrb, gp0_arlen;
    logic [2:0]  gp0_awsize, gp0_arsize;
    logic [1:0]  gp0_awburst, gp0_bresp, gp0_arburst, gp0_rresp;
    logic        gp0_awvalid, gp0_awready, gp0_wlast, gp0_wvalid, gp0_wready;
    logic        gp0_bvalid, gp0_bready, gp0_arvalid, gp0_arready;
    logic        gp0_rlast, gp0_rvalid, gp0_rready;

    // S_AXI_HP0 (64-bit, PL -> PS DDR3)
    logic [5:0]  hp0_awid, hp0_wid, hp0_bid, hp0_arid, hp0_rid;
    logic [31:0] hp0_awaddr, hp0_araddr;
    logic [63:0] hp0_wdata, hp0_rdata;
    logic [7:0]  hp0_wstrb;
    logic [3:0]  hp0_awlen, hp0_awcache, hp0_awqos, hp0_arlen, hp0_arcache, hp0_arqos;
    logic [2:0]  hp0_awsize, hp0_awprot, hp0_arsize, hp0_arprot;
    logic [1:0]  hp0_awburst, hp0_awlock, hp0_bresp, hp0_arburst, hp0_arlock, hp0_rresp;
    logic        hp0_awvalid, hp0_awready, hp0_wlast, hp0_wvalid, hp0_wready;
    logic        hp0_bvalid, hp0_bready, hp0_arvalid, hp0_arready;
    logic        hp0_rlast, hp0_rvalid, hp0_rready;

    ps7_bd ps7 (
        .DDR_addr, .DDR_ba, .DDR_cas_n, .DDR_ck_n, .DDR_ck_p, .DDR_cke, .DDR_cs_n,
        .DDR_dm, .DDR_dq, .DDR_dqs_n, .DDR_dqs_p, .DDR_odt, .DDR_ras_n, .DDR_reset_n, .DDR_we_n,
        .FIXED_IO_ddr_vrn, .FIXED_IO_ddr_vrp, .FIXED_IO_mio,
        .FIXED_IO_ps_clk, .FIXED_IO_ps_porb, .FIXED_IO_ps_srstb,
        .axi_clk(clk_cpu),

        .M_AXI_GP0_awid   (gp0_awid),    .M_AXI_GP0_awaddr (gp0_awaddr),
        .M_AXI_GP0_awlen  (gp0_awlen),   .M_AXI_GP0_awsize (gp0_awsize),
        .M_AXI_GP0_awburst(gp0_awburst), .M_AXI_GP0_awvalid(gp0_awvalid),
        .M_AXI_GP0_awready(gp0_awready),
        .M_AXI_GP0_wid    (gp0_wid),     .M_AXI_GP0_wdata  (gp0_wdata),
        .M_AXI_GP0_wstrb  (gp0_wstrb),   .M_AXI_GP0_wlast  (gp0_wlast),
        .M_AXI_GP0_wvalid (gp0_wvalid),  .M_AXI_GP0_wready (gp0_wready),
        .M_AXI_GP0_bid    (gp0_bid),     .M_AXI_GP0_bresp  (gp0_bresp),
        .M_AXI_GP0_bvalid (gp0_bvalid),  .M_AXI_GP0_bready (gp0_bready),
        .M_AXI_GP0_arid   (gp0_arid),    .M_AXI_GP0_araddr (gp0_araddr),
        .M_AXI_GP0_arlen  (gp0_arlen),   .M_AXI_GP0_arsize (gp0_arsize),
        .M_AXI_GP0_arburst(gp0_arburst), .M_AXI_GP0_arvalid(gp0_arvalid),
        .M_AXI_GP0_arready(gp0_arready),
        .M_AXI_GP0_rid    (gp0_rid),     .M_AXI_GP0_rdata  (gp0_rdata),
        .M_AXI_GP0_rresp  (gp0_rresp),   .M_AXI_GP0_rlast  (gp0_rlast),
        .M_AXI_GP0_rvalid (gp0_rvalid),  .M_AXI_GP0_rready (gp0_rready),

        .S_AXI_HP0_awid   (hp0_awid),    .S_AXI_HP0_awaddr (hp0_awaddr),
        .S_AXI_HP0_awlen  (hp0_awlen),   .S_AXI_HP0_awsize (hp0_awsize),
        .S_AXI_HP0_awburst(hp0_awburst), .S_AXI_HP0_awlock (hp0_awlock),
        .S_AXI_HP0_awcache(hp0_awcache), .S_AXI_HP0_awprot (hp0_awprot),
        .S_AXI_HP0_awqos  (hp0_awqos),   .S_AXI_HP0_awvalid(hp0_awvalid),
        .S_AXI_HP0_awready(hp0_awready),
        .S_AXI_HP0_wid    (hp0_wid),     .S_AXI_HP0_wdata  (hp0_wdata),
        .S_AXI_HP0_wstrb  (hp0_wstrb),   .S_AXI_HP0_wlast  (hp0_wlast),
        .S_AXI_HP0_wvalid (hp0_wvalid),  .S_AXI_HP0_wready (hp0_wready),
        .S_AXI_HP0_bid    (hp0_bid),     .S_AXI_HP0_bresp  (hp0_bresp),
        .S_AXI_HP0_bvalid (hp0_bvalid),  .S_AXI_HP0_bready (hp0_bready),
        .S_AXI_HP0_arid   (hp0_arid),    .S_AXI_HP0_araddr (hp0_araddr),
        .S_AXI_HP0_arlen  (hp0_arlen),   .S_AXI_HP0_arsize (hp0_arsize),
        .S_AXI_HP0_arburst(hp0_arburst), .S_AXI_HP0_arlock (hp0_arlock),
        .S_AXI_HP0_arcache(hp0_arcache), .S_AXI_HP0_arprot (hp0_arprot),
        .S_AXI_HP0_arqos  (hp0_arqos),   .S_AXI_HP0_arvalid(hp0_arvalid),
        .S_AXI_HP0_arready(hp0_arready),
        .S_AXI_HP0_rid    (hp0_rid),     .S_AXI_HP0_rdata  (hp0_rdata),
        .S_AXI_HP0_rresp  (hp0_rresp),   .S_AXI_HP0_rlast  (hp0_rlast),
        .S_AXI_HP0_rvalid (hp0_rvalid),  .S_AXI_HP0_rready (hp0_rready)
    );

    // ---------------------------------------------------------------------
    // PS Bridge (boot port, backing-store mailbox, HID, status)
    // ---------------------------------------------------------------------
    logic [63:0] record;
    logic        boot_valid, boot_ready, start_request, start;
    logic        booted, halted, service, frame_visible, frame_inside, frame_cursor;
    logic [3:0]  fault;
    logic [15:0] pc;
    logic [31:0] debug [8], host_rows [8], perf_rows [8], io_refused;
    wire  [31:0] build = {8'(PAGER_BITS), 24'(CODE_WORDS)};

    logic        store_valid, store_ready, store_rsp_valid, store_rsp_ready, store_cond, store_rsp_cond;
    logic [3:0]  store_op, store_rsp_status;
    logic [39:0] store_ref, store_class, store_data, store_rsp_ref, store_rsp_class, store_rsp_data;
    logic [23:0] store_size, store_offset, store_rsp_size;

    logic        key_valid, key_down, mouse_x_step, mouse_x_neg, mouse_y_step, mouse_y_neg, mouse_btn;
    logic [7:0]  key_code;
    logic [13:0] fb_addr;
    logic [31:0] fb_data;
    logic        fb_busy;
    logic [10:0] cursor_x, cursor_y, visible_width, visible_height;
    logic [5:0]  visible_stride;

    ps_bridge bridge (
        .clk_i(clk_cpu), .rst_i(rst_bridge),
        .s_axi_awid(gp0_awid), .s_axi_awaddr(gp0_awaddr), .s_axi_awlen(gp0_awlen),
        .s_axi_awsize(gp0_awsize), .s_axi_awburst(gp0_awburst),
        .s_axi_awvalid(gp0_awvalid), .s_axi_awready(gp0_awready),
        .s_axi_wid(gp0_wid), .s_axi_wdata(gp0_wdata), .s_axi_wstrb(gp0_wstrb),
        .s_axi_wlast(gp0_wlast), .s_axi_wvalid(gp0_wvalid), .s_axi_wready(gp0_wready),
        .s_axi_bid(gp0_bid), .s_axi_bresp(gp0_bresp),
        .s_axi_bvalid(gp0_bvalid), .s_axi_bready(gp0_bready),
        .s_axi_arid(gp0_arid), .s_axi_araddr(gp0_araddr), .s_axi_arlen(gp0_arlen),
        .s_axi_arsize(gp0_arsize), .s_axi_arburst(gp0_arburst),
        .s_axi_arvalid(gp0_arvalid), .s_axi_arready(gp0_arready),
        .s_axi_rid(gp0_rid), .s_axi_rdata(gp0_rdata), .s_axi_rresp(gp0_rresp),
        .s_axi_rlast(gp0_rlast), .s_axi_rvalid(gp0_rvalid), .s_axi_rready(gp0_rready),

        .soft_rst_o(soft_rst),
        .boot_record_o(record), .boot_valid_o(boot_valid), .boot_ready_i(boot_ready),
        .start_o(start_request),
        .halted_i(halted), .booted_i(booted), .service_i(service),
        .frame_visible_i(frame_visible), .reboot_req_i(btn0_debounced), .fault_i(fault), .pc_i(pc),
        .build_i(build), .io_refused_i(io_refused),
        .debug_i(debug), .perf_i(perf_rows), .host_display_o(host_rows),

        .store_valid_i(store_valid), .store_ready_o(store_ready), .store_op_i(store_op),
        .store_ref_i(store_ref), .store_class_i(store_class), .store_size_i(store_size),
        .store_cond_i(store_cond), .store_offset_i(store_offset), .store_data_i(store_data),
        .store_rsp_valid_o(store_rsp_valid), .store_rsp_ready_i(store_rsp_ready),
        .store_rsp_status_o(store_rsp_status), .store_rsp_ref_o(store_rsp_ref),
        .store_rsp_class_o(store_rsp_class), .store_rsp_size_o(store_rsp_size),
        .store_rsp_cond_o(store_rsp_cond), .store_rsp_data_o(store_rsp_data),

        .key_valid_o(key_valid), .key_code_o(key_code), .key_down_o(key_down),
        .mouse_x_step_o(mouse_x_step), .mouse_x_neg_o(mouse_x_neg),
        .mouse_y_step_o(mouse_y_step), .mouse_y_neg_o(mouse_y_neg),
        .mouse_button_o(mouse_btn),
        .fb_addr_o(fb_addr), .fb_data_i(fb_data), .fb_busy_i(fb_busy),
        .cursor_x_i(cursor_x), .cursor_y_i(cursor_y),
        .visible_width_i(visible_width), .visible_height_i(visible_height),
        .visible_stride_i(visible_stride)
    );

    // ---------------------------------------------------------------------
    // Boot handshake
    // ---------------------------------------------------------------------
    logic logik_boot_ready, svc_ready, svc_sent, rsp_valid;
    wire  record_service = record[63:62] == 2'd3;
    wire  svc_valid = boot_valid && record_service && !svc_sent;
    assign boot_ready = record_service ? (svc_sent && rsp_valid) : logik_boot_ready;

    logic        gc_enable;
    logic [15:0] gc_entry;
    assign start = start_request && halted && !booted;

    always_ff @(posedge clk_cpu) begin
        if (rst_cpu) begin
            booted    <= 1'b0;
            gc_enable <= 1'b0;
            gc_entry  <= '0;
        end else if (start) begin
            gc_enable <= record[16];
            gc_entry  <= record[47:32];
        end else if (start_request && !halted) begin
            booted <= 1'b1;
        end
    end
    always_ff @(posedge clk_cpu) begin
        if (rst_cpu) svc_sent <= 1'b0;
        else if (svc_valid && svc_ready) svc_sent <= 1'b1;
        else if (svc_sent && rsp_valid)  svc_sent <= 1'b0;
    end

    // Monitor controls (BTN2 toggles pause/monitor, BTN3 flips page)
    logic monitor, monitor_page;
    always_ff @(posedge clk_cpu) begin
        if (rst_cpu) begin
            monitor      <= 1'b0;
            monitor_page <= 1'b0;
        end else begin
            if (btn_s2[2] && !btn_q[2]) monitor <= !monitor;
            if (btn_s2[3] && !btn_q[3]) monitor_page <= !monitor_page;
        end
    end

    // ---------------------------------------------------------------------
    // LOGIK + NUMERIK + OBJEKT
    // ---------------------------------------------------------------------
    logic gc_valid, gc_ready, gc_response, gc_response_ready, gc_committed, gc_explicit, gc_active;
    logic [3:0]  gc_operation, gc_status;
    logic [39:0] gc_data, gc_root, gc_result;

    logic cmd_valid, cmd_ready, rsp_ready, retired, dispatched, speculative, stream, advance;
    logic [23:0] sp, esp, csp, cstkr, scan_control;
    logic [39:0] estkr, symbol, object, scan_evaluation, scan_vr, objekt_index, objekt_selected;
    logic [31:0] scan_register;
    logic [15:0] scan_address;
    logic [3:0]  pager, index, read, rsp_status;
    logic [2:0]  register, vr;
    logic [1:0]  memory;
    logic        prepare, prepared, load_vr, alloc_scan, check_type;
    logic [23:0] alloc_size;
    logic [39:0] data, expected_type, rsp_data;

    logic io_valid, io_ready, io_write, io_response, io_response_ready, io_error, irq, low_space;
    logic [31:0] io_address, io_data, io_result;

    logic mem_valid, mem_ready, mem_write, mem_rsp_valid, mem_rsp_ready, mem_rsp_error;
    logic [23:0] mem_addr;
    logic [39:0] mem_data, mem_rsp_data;

    /* verilator lint_off PINCONNECTEMPTY */
    logik #(.CODE_WORDS(CODE_WORDS)) processor (
        .clk_i(clk_cpu), .rst_i(rst_cpu),
        .boot_valid_i(boot_valid && !record_service), .boot_ready_o(logik_boot_ready),
        .boot_space_i(record[57:56]), .boot_addr_i(record[47:32]),
        .boot_lane_i(record[50:48]), .boot_data_i(record[31:0]),
        .gc_enable_i(gc_enable), .gc_entry_i(gc_entry),
        .gc_active_o(gc_active), .gc_explicit_o(gc_explicit),
        .gc_valid_o(gc_valid), .gc_ready_i(gc_ready),
        .gc_operation_o(gc_operation), .gc_data_o(gc_data), .gc_root_o(gc_root),
        .gc_response_i(gc_response), .gc_response_ready_o(gc_response_ready),
        .gc_status_i(gc_status), .gc_result_i(gc_result),
        .gc_committed_i(gc_committed), .last_status_o(),
        .start_i(start), .entry_i(record[15:0]), .resume_i(1'b0), .irq_i(irq),
        .low_space_i(low_space), .pending_o(),
        .halted_o(halted), .service_o(service), .service_code_o(), .fault_o(fault),
        .retire_o(retired), .dispatch_o(dispatched), .pause_i(monitor),
        .cmd_valid_o(cmd_valid), .cmd_ready_i(cmd_ready),
        .pager_o(pager), .index_o(index), .register_o(register), .memory_o(memory),
        .prepare_o(prepare), .prepared_o(prepared),
        .read_o(read), .load_vr_o(load_vr), .vr_o(vr),
        .alloc_size_o(alloc_size), .alloc_scan_o(alloc_scan), .speculative_o(speculative),
        .stream_o(stream), .advance_o(advance),
        .data_o(data), .check_type_o(check_type), .expected_type_o(expected_type),
        .rsp_valid_i(rsp_valid), .rsp_ready_o(rsp_ready),
        .rsp_status_i(rsp_status), .rsp_data_i(rsp_data),
        .io_valid_o(io_valid), .io_ready_i(io_ready),
        .io_write_o(io_write), .io_address_o(io_address), .io_data_o(io_data),
        .io_response_i(io_response), .io_response_ready_o(io_response_ready),
        .io_error_i(io_error), .io_result_i(io_result),
        .device_result_o(),
        .pc_o(pc), .upcor_o(), .mark_o(), .sp_o(sp), .esp_o(esp), .csp_o(csp), .ap_o(), .apc_o(),
        .estkr_o(estkr), .cstkr_o(cstkr), .symbol_o(symbol), .object_o(object),
        .q_o(), .product_o(), .flags_o(), .fp_flags_o(), .lastcc_o(),
        .ucar_o(), .namarg_o(),
        .dbg_addr_i(scan_address), .dbg_rf_o(scan_register), .dbg_estk_o(scan_evaluation),
        .dbg_cstk_o(scan_control),
        .dbg_code_valid_o(), .dbg_code_data_o(), .dbg_code_type_o(), .dbg_root_o()
    );

    objekt #(.EARLY_MEMORY(1), .PAGER_BITS(PAGER_BITS), .MEMORY_WORDS(MEMORY_WORDS), .DEBUG_PORT(0)) core (
        .clk_i(clk_cpu), .rst_i(rst_cpu), .run_i(!halted), .low_space_o(low_space),
        .gc_enable_i(gc_enable), .gc_active_i(gc_active), .gc_explicit_i(gc_explicit),
        .gc_valid_i(gc_valid), .gc_ready_o(gc_ready), .gc_operation_i(gc_operation),
        .gc_data_i(gc_data), .gc_root_i(gc_root),
        .gc_response_o(gc_response), .gc_response_ready_i(gc_response_ready),
        .gc_status_o(gc_status), .gc_result_o(gc_result), .gc_committed_o(gc_committed),
        .cmd_valid_i(cmd_valid), .cmd_ready_o(cmd_ready),
        .pager_i(pager), .index_i(index), .register_i(register), .memory_i(memory),
        .prepare_i(prepare), .prepared_i(prepared),
        .read_i(read), .load_vr_i(load_vr), .vr_i(vr),
        .alloc_size_i(alloc_size), .alloc_scan_i(alloc_scan), .speculative_i(speculative),
        .stream_i(stream), .advance_i(advance),
        .data_i(data), .check_type_i(check_type), .expected_type_i(expected_type),
        .svc_valid_i(svc_valid), .svc_ready_o(svc_ready), .svc_op_i(record[61:58]),
        .svc_ref_i('0), .svc_class_i(record[39:0]), .svc_base_i('0), .svc_size_i('0),
        .svc_repr_i(record[39:0]), .svc_flags_i('0), .svc_code_i(record[57:52]),
        .rsp_valid_o(rsp_valid), .rsp_ready_i(rsp_ready || halted),
        .rsp_status_o(rsp_status), .rsp_data_o(rsp_data),
        .mem_valid_o(mem_valid), .mem_ready_i(mem_ready),
        .mem_write_o(mem_write), .mem_addr_o(mem_addr), .mem_data_o(mem_data),
        .mem_rsp_valid_i(mem_rsp_valid), .mem_rsp_ready_o(mem_rsp_ready),
        .mem_rsp_data_i(mem_rsp_data), .mem_rsp_error_i(mem_rsp_error),
        .store_valid_o(store_valid), .store_ready_i(store_ready), .store_op_o(store_op),
        .store_ref_o(store_ref), .store_class_o(store_class), .store_size_o(store_size),
        .store_cond_o(store_cond), .store_offset_o(store_offset), .store_data_o(store_data),
        .store_rsp_valid_i(store_rsp_valid), .store_rsp_ready_o(store_rsp_ready),
        .store_rsp_status_i(store_rsp_status), .store_rsp_ref_i(store_rsp_ref),
        .store_rsp_class_i(store_rsp_class), .store_rsp_size_i(store_rsp_size),
        .store_rsp_cond_i(store_rsp_cond), .store_rsp_data_i(store_rsp_data),
        .dbg_next_identity_o(), .dbg_body_cursor_o(), .dbg_maintenance_o(),
        .dbg_class_code_i(2'd0), .dbg_class_valid_o(), .dbg_compact_class_o(),
        .dbg_vr_i(scan_slot[2:0]), .dbg_vr_o(scan_vr), .dbg_idx_o(objekt_index), .dbg_reg_o(),
        .dbg_prepared_ref_o(), .dbg_prepared_index_o(), .dbg_prepared_address_o(), .dbg_prepared_status_o(),
        .dbg_stream_ref_o(), .dbg_stream_index_o(), .dbg_stream_address_o(), .dbg_stream_status_o(),
        .dbg_selected_o(), .dbg_ref_o(objekt_selected),
        .dbg_class_o(), .dbg_size_o(), .dbg_base_o(), .dbg_repr_o(), .dbg_flags_o(),
        .dbg_slot_i('0), .dbg_valid_o(),
        .dbg_entry_ref_o(), .dbg_entry_class_o(), .dbg_entry_size_o(), .dbg_entry_base_o(),
        .dbg_entry_repr_o(), .dbg_entry_flags_o()
    );
    /* verilator lint_on PINCONNECTEMPTY */

    // 64 MiB DDR3 object memory over Zynq S_AXI_HP0 (base 0x0800_0000)
    axi_hp_object_memory #(
        .BASE_ADDR   (32'h0800_0000),
        .MEMORY_WORDS(MEMORY_WORDS)
    ) object_ram (
        .clk_i(clk_cpu), .rst_i(rst_bridge), .core_rst_i(rst_cpu),
        .mem_valid_i(mem_valid), .mem_ready_o(mem_ready), .mem_write_i(mem_write),
        .mem_addr_i(mem_addr), .mem_data_i(mem_data),
        .mem_rsp_valid_o(mem_rsp_valid), .mem_rsp_ready_i(mem_rsp_ready),
        .mem_rsp_data_o(mem_rsp_data), .mem_rsp_error_o(mem_rsp_error),
        .m_axi_awid(hp0_awid), .m_axi_awaddr(hp0_awaddr), .m_axi_awlen(hp0_awlen),
        .m_axi_awsize(hp0_awsize), .m_axi_awburst(hp0_awburst), .m_axi_awlock(hp0_awlock),
        .m_axi_awcache(hp0_awcache), .m_axi_awprot(hp0_awprot), .m_axi_awqos(hp0_awqos),
        .m_axi_awvalid(hp0_awvalid), .m_axi_awready(hp0_awready),
        .m_axi_wid(hp0_wid), .m_axi_wdata(hp0_wdata), .m_axi_wstrb(hp0_wstrb),
        .m_axi_wlast(hp0_wlast), .m_axi_wvalid(hp0_wvalid), .m_axi_wready(hp0_wready),
        .m_axi_bid(hp0_bid), .m_axi_bresp(hp0_bresp),
        .m_axi_bvalid(hp0_bvalid), .m_axi_bready(hp0_bready),
        .m_axi_arid(hp0_arid), .m_axi_araddr(hp0_araddr), .m_axi_arlen(hp0_arlen),
        .m_axi_arsize(hp0_arsize), .m_axi_arburst(hp0_arburst), .m_axi_arlock(hp0_arlock),
        .m_axi_arcache(hp0_arcache), .m_axi_arprot(hp0_arprot), .m_axi_arqos(hp0_arqos),
        .m_axi_arvalid(hp0_arvalid), .m_axi_arready(hp0_arready),
        .m_axi_rid(hp0_rid), .m_axi_rdata(hp0_rdata), .m_axi_rresp(hp0_rresp),
        .m_axi_rlast(hp0_rlast), .m_axi_rvalid(hp0_rvalid), .m_axi_rready(hp0_rready)
    );

    // ---------------------------------------------------------------------
    // 640x480 @ 60 Hz video raster
    // ---------------------------------------------------------------------
    localparam int H_ACTIVE = 640, H_FRONT = 16, H_SYNC = 96, H_TOTAL = 800;
    localparam int V_ACTIVE = 480, V_FRONT = 10, V_SYNC = 2,  V_TOTAL = 525;

    logic [9:0] x = '0, y = '0;
    always_ff @(posedge clk_pix) begin
        if (rst_hdmi) begin
            x <= '0; y <= '0;
        end else if (x == H_TOTAL - 1) begin
            x <= '0;
            y <= (y == V_TOTAL - 1) ? '0 : y + 1'b1;
        end else begin
            x <= x + 1'b1;
        end
    end

    // ---------------------------------------------------------------------
    // Devices: identity, workstation (HID/timers/events), cursor, display, debug
    // ---------------------------------------------------------------------
    logic        io_pending;
    logic [23:0] frame_rgb, cursor_rgb;
    logic        cursor_visible, cursor_inside;

    wire        io_debug       = io_address[31:5] == 27'h78; // 0xf00-0xf1f
    wire        io_identity    = io_address < 32'h00c && !io_write;
    wire [31:0] io_bank        = io_address - 32'h510;
    wire        io_display     = io_address >= 32'h510 && io_address < 32'h548;
    wire [31:0] io_cursor_bank = io_address - 32'h410;
    wire        io_cursor      = io_address >= 32'h410 && io_address < 32'h448;
    wire        io_station     = io_address >= 32'h100 && io_address < 32'h410;

    logic [31:0] identity, display_result, cursor_result, station_result;
    logic        display_error, cursor_error, station_error;

    always_comb unique case (io_address[3:2])
        2'd0:    identity = 32'h524b494f; // "RKIO"
        2'd1:    identity = 32'h00010001;
        default: identity = 32'h0000007f;
    endcase

    display #(.MAX_WIDTH(16), .MAX_HEIGHT(16)) cursor (
        .clk_i(clk_cpu), .rst_i(rst_cpu),
        .valid_i(io_valid && io_ready && io_cursor), .write_i(io_write),
        .offset_i(io_cursor_bank[5:0]), .data_i(io_data),
        .result_o(cursor_result), .error_o(cursor_error),
        .video_clk_i(clk_pix), .x_i(x - cursor_x[9:0]), .y_i(y - cursor_y[9:0]),
        .visible_o(cursor_visible), .inside_o(cursor_inside), .rgb_o(cursor_rgb)
    );
    assign frame_cursor = cursor_visible && cursor_inside && (cursor_rgb == 24'h000000);

    workstation #(.CLK_HZ(CLK_HZ)) station (
        .clk_i(clk_cpu), .rst_i(rst_cpu),
        .valid_i(io_valid && io_ready && io_station), .write_i(io_write),
        .address_i(io_address[11:0]), .data_i(io_data),
        .result_o(station_result), .error_o(station_error), .irq_o(irq),
        .x_step_i(mouse_x_step), .x_negative_i(mouse_x_neg),
        .y_step_i(mouse_y_step), .y_negative_i(mouse_y_neg),
        .key_valid_i(key_valid), .key_code_i(key_code), .key_down_i(key_down),
        .button_i(mouse_btn), .cursor_x_o(cursor_x), .cursor_y_o(cursor_y)
    );

    display_fb screen (
        .clk_i(clk_cpu), .rst_i(rst_cpu),
        .valid_i(io_valid && io_ready && io_display), .write_i(io_write),
        .offset_i(io_bank[5:0]), .data_i(io_data),
        .result_o(display_result), .error_o(display_error),
        .fb_addr_i(fb_addr), .fb_data_o(fb_data), .fb_busy_o(fb_busy),
        .visible_width_o(visible_width), .visible_height_o(visible_height),
        .visible_stride_o(visible_stride),
        .video_clk_i(clk_pix), .x_i(x), .y_i(y),
        .visible_o(frame_visible), .inside_o(frame_inside), .rgb_o(frame_rgb)
    );

    assign io_ready    = !io_pending;
    assign io_response = io_pending;

    always_ff @(posedge clk_cpu) begin
        if (rst_cpu) begin
            io_pending <= 1'b0;
            io_refused <= '0;
            io_error   <= 1'b0;
            io_result  <= '0;
            for (int i = 0; i < 8; i++) debug[i] <= '0;
        end else if (io_valid && io_ready) begin
            if (io_display ? display_error : io_cursor ? cursor_error :
                io_station ? station_error : !(io_debug || io_identity))
                io_refused <= {io_write, io_address[30:0]};
            io_pending <= 1'b1;
            io_error   <= io_display ? display_error : io_cursor ? cursor_error :
                          io_station ? station_error : !(io_debug || io_identity);
            io_result  <= io_display  ? display_result :
                          io_cursor   ? cursor_result  :
                          io_station  ? station_result :
                          io_identity ? identity :
                          io_write    ? 32'd0 : debug[io_address[4:2]];
            if (io_write && io_debug) debug[io_address[4:2]] <= io_data;
        end else if (io_response && io_response_ready) begin
            io_pending <= 1'b0;
        end
    end

    perf_counters #(.CLK_HZ(CLK_HZ)) counters (
        .clk_i(clk_cpu), .rst_i(rst_cpu),
        .retire_i(retired && !gc_active), .dispatch_i(dispatched),
        .command_i(cmd_valid && cmd_ready), .collecting_i(gc_active),
        .store_i(store_valid && store_ready), .rows_o(perf_rows)
    );

    // Monitor scan of registers, VRs, and stacks
    logic [5:0]  scan_slot;
    logic        scan_hold;
    logic [31:0] snap_register [16];
    logic [39:0] snap_evaluation [16], snap_vr [8];
    logic [23:0] snap_control [16];
    logic [39:0] monitor_left [16], monitor_right [16];

    always_comb begin
        unique case (scan_slot[5:4])
            2'd0:    scan_address = {12'd0, scan_slot[3:0]};
            2'd1:    scan_address = 16'(sp - 24'(scan_slot[3:0]));
            2'd2:    scan_address = 16'(csp - 24'(scan_slot[3:0]));
            default: scan_address = '0;
        endcase
    end
    always_ff @(posedge clk_cpu) begin
        if (rst_cpu) begin
            scan_slot <= '0;
            scan_hold <= 1'b0;
        end else begin
            scan_hold <= !scan_hold;
            if (scan_hold) begin
                unique case (scan_slot[5:4])
                    2'd0: snap_register[scan_slot[3:0]]   <= scan_register;
                    2'd1: snap_evaluation[scan_slot[3:0]] <= scan_evaluation;
                    2'd2: snap_control[scan_slot[3:0]]    <= scan_control;
                    default: if (scan_slot[3] == 1'b0) snap_vr[scan_slot[2:0]] <= scan_vr;
                endcase
                scan_slot <= scan_slot == 6'd55 ? '0 : scan_slot + 1'b1;
            end
        end
    end
    always_comb begin
        for (int i = 0; i < 16; i++) begin
            monitor_left[i]  = monitor_page ? snap_evaluation[i] : {8'd0, snap_register[i]};
            monitor_right[i] = monitor_page ? {16'd0, snap_control[i]} : '0;
        end
        if (!monitor_page) begin
            for (int i = 0; i < 8; i++) monitor_right[i] = snap_vr[i];
            monitor_right[8]  = symbol;
            monitor_right[9]  = object;
            monitor_right[10] = {24'd0, pc};
            monitor_right[11] = {4'd0, sp[11:0], esp[11:0], csp[11:0]};
            monitor_right[12] = estkr;
            monitor_right[13] = {16'd0, cstkr};
            monitor_right[14] = objekt_index;
            monitor_right[15] = objekt_selected;
        end
    end

    // ---------------------------------------------------------------------
    // Debug, host, & monitor hex panels
    // ---------------------------------------------------------------------
    logic [31:0] rows [10], rows_shown [10], right_shown [8];
    logic        peek_shown, monitor_shown;
    logic [39:0] monitor_left_shown [16], monitor_right_shown [16];

    always_comb begin
        for (int i = 0; i < 8; i++) rows[i] = debug[i];
        rows[8] = {pc, fault, 3'b0, soft_rst, 3'b0, halted, 3'b0, booted};
        rows[9] = build;
        if (fault != 0) rows[7] = io_refused;
    end

    always_ff @(posedge clk_pix) if (x == 0 && y == V_ACTIVE) begin
        rows_shown          <= rows;
        right_shown         <= (btn_s2[1] || sw_i[0]) ? perf_rows : host_rows;
        peek_shown          <= btn_s2[1] && !monitor;
        monitor_shown       <= monitor;
        monitor_left_shown  <= monitor_left;
        monitor_right_shown <= monitor_right;
    end

    logic ink, panel, right_ink, right_panel;
    hex_display #(.ROWS(10), .LEFT(0)) text (
        .clk_i(clk_pix), .x_i(x), .y_i(y), .values_i(rows_shown),
        .ink_o(ink), .panel_o(panel)
    );
    hex_display #(.ROWS(8), .LEFT(320)) right_text (
        .clk_i(clk_pix), .x_i(x), .y_i(y), .values_i(right_shown),
        .ink_o(right_ink), .panel_o(right_panel)
    );

    logic mon_ink_l, mon_panel_l, mon_ink_r, mon_panel_r;
    hex_display #(.ROWS(16), .LEFT(16), .TOP(16), .DIGITS(10), .SCALE(3), .PITCH(28)) monitor_l (
        .clk_i(clk_pix), .x_i(x), .y_i(y), .values_i(monitor_left_shown),
        .ink_o(mon_ink_l), .panel_o(mon_panel_l)
    );
    hex_display #(.ROWS(16), .LEFT(336), .TOP(16), .DIGITS(10), .SCALE(3), .PITCH(28)) monitor_r (
        .clk_i(clk_pix), .x_i(x), .y_i(y), .values_i(monitor_right_shown),
        .ink_o(mon_ink_r), .panel_o(mon_panel_r)
    );

    logic [9:0] x_d, y_d;
    always_ff @(posedge clk_pix) begin x_d <= x; y_d <= y; end

    logic       active;
    logic [7:0] r, g, b;
    always_comb begin
        active = (x_d < H_ACTIVE) && (y_d < V_ACTIVE);
        if (!active) {r, g, b} = '0;
        else if (monitor_shown)
            {r, g, b} = (mon_ink_l || mon_ink_r) ? 24'hFFFFFF :
                        (mon_panel_l || mon_panel_r) ? 24'h604010 : 24'h000000;
        else if (frame_visible && fault == 0 && !peek_shown)
            {r, g, b} = !frame_inside ? 24'h303030 : frame_cursor ? ~frame_rgb : frame_rgb;
        else if (ink || right_ink) {r, g, b} = 24'hFFFFFF;
        else if (panel)            {r, g, b} = fault != 0 ? 24'h800000 : 24'h102060;
        else if (right_panel)      {r, g, b} = (peek_shown || sw_i[0]) ? 24'h402060 : 24'h104020;
        else                       {r, g, b} = 24'h000000;
    end

    logic [7:0] r_q, g_q, b_q;
    logic       hs_q, vs_q, de_q;
    always_ff @(posedge clk_pix) begin
        r_q  <= r; g_q <= g; b_q <= b;
        de_q <= active;
        hs_q <= ~((x_d >= H_ACTIVE + H_FRONT) && (x_d < H_ACTIVE + H_FRONT + H_SYNC));
        vs_q <= ~((y_d >= V_ACTIVE + V_FRONT) && (y_d < V_ACTIVE + V_FRONT + V_SYNC));
    end

    logic [9:0] tmds_b, tmds_g, tmds_r;
    tmds_encoder enc_b (.clk(clk_pix), .d(b_q), .c({vs_q, hs_q}), .de(de_q), .q(tmds_b));
    tmds_encoder enc_g (.clk(clk_pix), .d(g_q), .c(2'b00),        .de(de_q), .q(tmds_g));
    tmds_encoder enc_r (.clk(clk_pix), .d(r_q), .c(2'b00),        .de(de_q), .q(tmds_r));

    tmds_serialiser ser_b   (.clk_pix, .clk_x5, .rst(rst_hdmi), .d(tmds_b),         .tmds_p(hdmi_tx_d_p[0]), .tmds_n(hdmi_tx_d_n[0]));
    tmds_serialiser ser_g   (.clk_pix, .clk_x5, .rst(rst_hdmi), .d(tmds_g),         .tmds_p(hdmi_tx_d_p[1]), .tmds_n(hdmi_tx_d_n[1]));
    tmds_serialiser ser_r   (.clk_pix, .clk_x5, .rst(rst_hdmi), .d(tmds_r),         .tmds_p(hdmi_tx_d_p[2]), .tmds_n(hdmi_tx_d_n[2]));
    tmds_serialiser ser_clk (.clk_pix, .clk_x5, .rst(rst_hdmi), .d(10'b0000011111), .tmds_p(hdmi_tx_clk_p),  .tmds_n(hdmi_tx_clk_n));

    logic [23:0] heartbeat = '0;
    always_ff @(posedge clk_pix) heartbeat <= heartbeat + 1'b1;
    assign led_o[0] = booted && (fault == 4'd0);
    assign led_o[1] = (fault != 4'd0);
    assign led_o[2] = frame_visible;
    assign led_o[3] = heartbeat[23];
endmodule
