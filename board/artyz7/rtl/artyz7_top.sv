// SPDX-License-Identifier: Apache-2.0 WITH SHL-2.1
// Rekursiv on Digilent Arty Z7-20 (xc7z020clg400-1) — Stage 1 Bring-Up:
//   - Full LOGIK (8192-word control store) + NUMERIK (FP32/FP64)
//   - OBJEKT (PAGER_BITS=12 -> 4096 resident slots)
//   - On-chip BRAM object body memory (4096 x 40-bit words)
//   - ROM boot sequencer (hello.uc or display.uc; switchable via SW0 + BTN0 reset)
//   - 640x480 @ 60 Hz HDMI TX with hex_display debug/perf/monitor panels & display.sv
//
// Controls:
//   BTN0 : Reset machine (re-runs selected boot ROM)
//   SW0  : 0 = boot hello.uc (RKV1 + object alloc + counter), 1 = boot display.uc (640x480 bitmap)
//   BTN1 : Hold to peek debug + perf panels over a published framebuffer
//   BTN2 : Toggle register/stack monitor pause mode
//   BTN3 : Switch monitor page (0 = regs/VRs/PC, 1 = eval/control stacks)
module artyz7_top #(
    parameter integer PAGER_BITS   = 12,
    parameter integer CODE_WORDS   = 8192,
    parameter integer MEMORY_WORDS = 4096,
    parameter         HELLO_BOOT   = "hello_boot.mem",
    parameter         DISPLAY_BOOT = "display_boot.mem"
)(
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
    //   clk_pix =  25.1953 MHz (640x480 @ 59.99 Hz video clock)
    //   clk_cpu =  25.1953 MHz (phase-aligned LOGIK/OBJEKT clock)
    // ---------------------------------------------------------------------
    logic clk_fb, clk_x5_raw, clk_pix_raw, clk_cpu_raw, clk_x5, clk_pix, clk_cpu, locked;

    MMCME2_BASE #(
        .BANDWIDTH       ("OPTIMIZED"),
        .CLKIN1_PERIOD   (8.0),
        .DIVCLK_DIVIDE   (2),
        .CLKFBOUT_MULT_F (16.125),
        .CLKOUT0_DIVIDE_F(8.0),
        .CLKOUT1_DIVIDE  (40),
        .CLKOUT2_DIVIDE  (40)
    ) mmcm (
        .CLKIN1  (clk_i),
        .CLKFBIN (clk_fb),
        .CLKFBOUT(clk_fb),
        .CLKFBOUTB(),
        .CLKOUT0 (clk_x5_raw),
        .CLKOUT0B(),
        .CLKOUT1 (clk_pix_raw),
        .CLKOUT1B(),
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

    // Synchronize inputs & reset to clk_cpu
    logic [7:0] rst_shift = 8'hff;
    logic [3:0] btn_s1, btn_s2, btn_q;
    logic [1:0] sw_s1, sw_s2;

    always_ff @(posedge clk_cpu or negedge locked) begin
        if (!locked) begin
            rst_shift <= 8'hff;
            btn_s1    <= '0;
            btn_s2    <= '0;
            btn_q     <= '0;
            sw_s1     <= '0;
            sw_s2     <= '0;
        end else begin
            btn_s1 <= btn_i;
            btn_s2 <= btn_s1;
            btn_q  <= btn_s2;
            sw_s1  <= sw_i;
            sw_s2  <= sw_s1;
            if (btn_s2[0]) rst_shift <= 8'hff;
            else           rst_shift <= {rst_shift[6:0], 1'b0};
        end
    end

    wire rst_hdmi = !locked;
    wire rst_cpu  = rst_shift[7];

    // ---------------------------------------------------------------------
    // Boot ROMs (select hello.uc vs display.uc via SW0, latched out of reset)
    // ---------------------------------------------------------------------
    logic        boot_sel_display;
    always_ff @(posedge clk_cpu) begin
        if (rst_cpu) boot_sel_display <= sw_s2[0];
    end

    logic [63:0] hello_rec, disp_rec, record;
    logic        hello_valid, disp_valid, boot_valid, boot_ready;
    logic        hello_start, disp_start, start_request, start;
    logic [31:0] hello_status, disp_status, boot_status;

    boot_rom #(.DEPTH(512), .BOOT_FILE(HELLO_BOOT)) rom_hello (
        .clk_i(clk_cpu), .rst_i(rst_cpu || boot_sel_display),
        .record_o(hello_rec), .boot_valid_o(hello_valid),
        .boot_ready_i(boot_ready && !boot_sel_display),
        .start_o(hello_start), .status_o(hello_status)
    );

    boot_rom #(.DEPTH(512), .BOOT_FILE(DISPLAY_BOOT)) rom_disp (
        .clk_i(clk_cpu), .rst_i(rst_cpu || !boot_sel_display),
        .record_o(disp_rec), .boot_valid_o(disp_valid),
        .boot_ready_i(boot_ready && boot_sel_display),
        .start_o(disp_start), .status_o(disp_status)
    );

    assign record        = boot_sel_display ? disp_rec    : hello_rec;
    assign boot_valid    = boot_sel_display ? disp_valid  : hello_valid;
    assign start_request = boot_sel_display ? disp_start  : hello_start;
    assign boot_status   = boot_sel_display ? disp_status : hello_status;

    logic        booted, halted, service;
    logic [3:0]  fault;
    logic [15:0] pc;
    logic        logik_boot_ready, svc_ready, svc_sent, rsp_valid;
    wire         record_service = record[63:62] == 2'd3;
    wire         svc_valid = boot_valid && record_service && !svc_sent;
    assign       boot_ready = record_service ? (svc_sent && rsp_valid) : logik_boot_ready;

    logic        gc_enable;
    logic [15:0] gc_entry;
    assign       start = start_request && halted && !booted;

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

    // ---------------------------------------------------------------------
    // Monitor controls (BTN2 toggles pause/monitor, BTN3 flips page)
    // ---------------------------------------------------------------------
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

    logic io_valid, io_ready, io_write, io_response, io_response_ready, io_error, low_space;
    logic [31:0] io_address, io_data, io_result;

    logic mem_valid, mem_ready, mem_write, mem_rsp_valid, mem_rsp_ready, mem_rsp_error;
    logic [23:0] mem_addr;
    logic [39:0] mem_data, mem_rsp_data;

    logic store_valid;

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
        .start_i(start), .entry_i(record[15:0]), .resume_i(1'b0), .irq_i(1'b0),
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

    objekt #(.PAGER_BITS(PAGER_BITS), .MEMORY_WORDS(MEMORY_WORDS), .DEBUG_PORT(0)) core (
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
        // Backing store tied off for Stage 1 (no paging needed for hello.uc / display.uc)
        .store_valid_o(store_valid), .store_ready_i(1'b0), .store_op_o(),
        .store_ref_o(), .store_class_o(), .store_size_o(), .store_cond_o(),
        .store_offset_o(), .store_data_o(),
        .store_rsp_valid_i(1'b0), .store_rsp_ready_o(),
        .store_rsp_status_i(4'd0), .store_rsp_ref_i('0), .store_rsp_class_i('0),
        .store_rsp_size_i('0), .store_rsp_cond_i(1'b0), .store_rsp_data_i('0),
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

    // On-chip BRAM object body memory (Stage 1; replaced by Zynq PS DDR3 HP0 in Stage 2)
    bram_object_memory #(.MEMORY_WORDS(MEMORY_WORDS)) object_ram (
        .clk_i(clk_cpu), .rst_i(rst_cpu),
        .mem_valid_i(mem_valid), .mem_ready_o(mem_ready), .mem_write_i(mem_write),
        .mem_addr_i(mem_addr), .mem_data_i(mem_data),
        .mem_rsp_valid_o(mem_rsp_valid), .mem_rsp_ready_i(mem_rsp_ready),
        .mem_rsp_data_o(mem_rsp_data), .mem_rsp_error_o(mem_rsp_error)
    );

    // ---------------------------------------------------------------------
    // 640x480 @ 60 Hz video raster
    // ---------------------------------------------------------------------
    localparam int H_ACTIVE = 640, H_FRONT = 16, H_SYNC = 96, H_TOTAL = 800;
    localparam int V_ACTIVE = 480, V_FRONT = 10, V_SYNC = 2,  V_TOTAL = 525;

    logic [9:0] x = '0, y = '0;
    always_ff @(posedge clk_pix) begin
        if (rst_hdmi) begin
            x <= '0;
            y <= '0;
        end else if (x == H_TOTAL - 1) begin
            x <= '0;
            y <= (y == V_TOTAL - 1) ? '0 : y + 1'b1;
        end else begin
            x <= x + 1'b1;
        end
    end

    // ---------------------------------------------------------------------
    // Devices: identity (0x000-0x00b), display (0x510-0x547), debug (0xf00-0xf1f)
    // ---------------------------------------------------------------------
    logic        io_pending;
    logic [31:0] debug [8], io_refused, perf_rows [8];
    logic        frame_visible, frame_inside;
    logic [23:0] frame_rgb;

    wire        io_debug    = io_address[31:5] == 27'h78; // 0xf00-0xf1f
    wire        io_identity = io_address < 32'h00c && !io_write;
    wire [31:0] io_bank     = io_address - 32'h510;
    wire        io_display  = io_address >= 32'h510 && io_address < 32'h548;

    logic [31:0] identity, display_result;
    logic        display_error;

    always_comb unique case (io_address[3:2])
        2'd0:    identity = 32'h524b494f; // "RKIO"
        2'd1:    identity = 32'h00010001;
        default: identity = 32'h00000040; // display bitmap upload only
    endcase

    display screen (
        .clk_i(clk_cpu), .rst_i(rst_cpu),
        .valid_i(io_valid && io_ready && io_display), .write_i(io_write),
        .offset_i(io_bank[5:0]), .data_i(io_data),
        .result_o(display_result), .error_o(display_error),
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
            if (io_display ? display_error : !(io_debug || io_identity))
                io_refused <= {io_write, io_address[30:0]};
            io_pending <= 1'b1;
            io_error   <= io_display ? display_error : !(io_debug || io_identity);
            io_result  <= io_display  ? display_result :
                          io_identity ? identity :
                          io_write    ? 32'd0 : debug[io_address[4:2]];
            if (io_write && io_debug) debug[io_address[4:2]] <= io_data;
        end else if (io_response && io_response_ready) begin
            io_pending <= 1'b0;
        end
    end

    perf_counters #(.CLK_HZ(25_195_313)) counters (
        .clk_i(clk_cpu), .rst_i(rst_cpu),
        .retire_i(retired && !gc_active), .dispatch_i(dispatched),
        .command_i(cmd_valid && cmd_ready), .collecting_i(gc_active),
        .store_i(1'b0), .rows_o(perf_rows)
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
    // Debug & performance hex panels (sampled cleanly on vblank)
    // ---------------------------------------------------------------------
    logic [31:0] rows [10], rows_shown [10], perf_shown [8];
    logic        peek_shown, monitor_shown;
    logic [39:0] monitor_left_shown [16], monitor_right_shown [16];

    always_comb begin
        for (int i = 0; i < 8; i++) rows[i] = debug[i];
        rows[8] = {pc, fault, 3'b0, boot_sel_display, 3'b0, halted, 3'b0, booted};
        rows[9] = {8'(PAGER_BITS), 24'(CODE_WORDS)};
        if (fault != 0) rows[7] = io_refused;
    end

    always_ff @(posedge clk_pix) if (x == 0 && y == V_ACTIVE) begin
        rows_shown         <= rows;
        perf_shown         <= perf_rows;
        perf_shown[7]      <= boot_status;
        peek_shown         <= btn_s2[1] && !monitor;
        monitor_shown      <= monitor;
        monitor_left_shown <= monitor_left;
        monitor_right_shown <= monitor_right;
    end

    logic ink, panel, perf_ink, perf_panel;
    hex_display #(.ROWS(10), .LEFT(0)) text (
        .clk_i(clk_pix), .x_i(x), .y_i(y), .values_i(rows_shown),
        .ink_o(ink), .panel_o(panel)
    );
    hex_display #(.ROWS(8), .LEFT(320)) perf_text (
        .clk_i(clk_pix), .x_i(x), .y_i(y), .values_i(perf_shown),
        .ink_o(perf_ink), .panel_o(perf_panel)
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

    // Match display/hex_display 1-cycle pipeline latency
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
            {r, g, b} = !frame_inside ? 24'h303030 : frame_rgb;
        else if (ink || perf_ink) {r, g, b} = 24'hFFFFFF;
        else if (panel)           {r, g, b} = fault != 0 ? 24'h800000 : 24'h102060;
        else if (perf_panel)      {r, g, b} = 24'h104020;
        else                      {r, g, b} = 24'h000000;
    end

    // Register video & sync signals before TMDS encoding
    logic [7:0] r_q, g_q, b_q;
    logic       hs_q, vs_q, de_q;
    always_ff @(posedge clk_pix) begin
        r_q  <= r;
        g_q  <= g;
        b_q  <= b;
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

    // LEDs: LED0 = booted & healthy, LED1 = fault, LED2 = frame_visible, LED3 = heartbeat
    logic [23:0] heartbeat = '0;
    always_ff @(posedge clk_pix) heartbeat <= heartbeat + 1'b1;
    assign led_o[0] = booted && (fault == 4'd0);
    assign led_o[1] = (fault != 4'd0);
    assign led_o[2] = frame_visible;
    assign led_o[3] = heartbeat[23];
endmodule
