// SPDX-License-Identifier: Apache-2.0 WITH SHL-2.1
// MEGA65 R6 top level for the first rekursiv bring-up. The machine runs at
// 25.2 or 50.4 MHz; its debug display and status are drawn at 640x480 60 Hz on the
// HDMI connector (plain DVI) and the VGA connector. Both clocks come from one
// MMCM, so their crossing is timed as a synchronous path.
//
// Mainboard LEDs: ULED blinks while configured; green once the boot stream has
// run without a fault; red on a processor fault.
//
// Port names follow the MiSTer2MEGA65 R6 pin constraint file.
module mega65_top #(parameter integer MEMORY_PROFILE = 1, parameter bit FAST_CORE = 0, parameter integer NAM_WORDS = 256, STACK_WORDS = 32) (
    input  logic       clk_i,            // 100 MHz

    // HDMI connector
    output logic       tmds_clk_p_o,
    output logic       tmds_clk_n_o,
    output logic [2:0] tmds_data_p_o,
    output logic [2:0] tmds_data_n_o,
    output logic       hdmi_hiz_en_o,
    output logic       hdmi_ls_oe_n_o,

    // VGA connector, through the ADV7125 video DAC
    output logic [7:0] vga_red_o,
    output logic [7:0] vga_green_o,
    output logic [7:0] vga_blue_o,
    output logic       vga_hs_o,
    output logic       vga_vs_o,
    output logic       vdac_clk_o,
    output logic       vdac_sync_n_o,
    output logic       vdac_blank_n_o,
    output logic       vdac_psave_n_o,

    // Mainboard LEDs
    output logic       led_o,
    output logic       led_g_n_o,
    output logic       led_r_n_o,

    // Internal full-size SD card slot, in SPI mode (D3 is chip select)
    output logic       sd2_clk_o,
    output logic       sd2_reset_o,
    output logic       sd2_mosi_o,
    input  logic       sd2_miso_i,
    // SDRAM (IS42S16320F)
    output logic        sdram_clk_o,
    output logic        sdram_cke_o,
    output logic        sdram_cs_n_o,
    output logic        sdram_ras_n_o,
    output logic        sdram_cas_n_o,
    output logic        sdram_we_n_o,
    output logic [1:0]  sdram_ba_o,
    output logic [12:0] sdram_a_o,
    output logic        sdram_dqml_o,
    output logic        sdram_dqmh_o,
    inout  wire  [15:0] sdram_dq_io,
    // Rear microSD slot, held deselected
    output logic       sd_clk_o,
    output logic       sd_reset_o,
    output logic       sd_mosi_o,

    // Everything below is held inactive so the board's peripherals stay idle.
    output logic       f_density_o,
    output logic       f_motora_o,
    output logic       f_motorb_o,
    output logic       f_selecta_o,
    output logic       f_selectb_o,
    output logic       f_side1_o,
    output logic       f_stepdir_o,
    output logic       f_step_o,
    output logic       f_wdata_o,
    output logic       f_wgate_o,

    output logic       cart_en_o,
    output logic       cart_ctrl_en_o,
    output logic       cart_ctrl_dir_o,
    output logic       cart_data_en_o,
    output logic       cart_data_dir_o,
    output logic       cart_addr_en_o,
    output logic       cart_haddr_dir_o,
    output logic       cart_laddr_dir_o,
    output logic       cart_reset_oe_n_o,
    output logic       cart_game_oe_n_o,
    output logic       cart_exrom_oe_n_o,
    output logic       cart_nmi_oe_n_o,
    output logic       cart_irq_oe_n_o,
    output logic       cart_roml_oe_n_o,
    output logic       cart_romh_oe_n_o,

    output logic       iec_reset_n_o,
    output logic       iec_atn_n_o,
    output logic       iec_clk_en_n_o,
    output logic       iec_clk_n_o,
    output logic       iec_data_en_n_o,
    output logic       iec_data_n_o,
    output logic       iec_srq_en_n_o,
    output logic       iec_srq_n_o,

    output logic       eth_reset_o,
    output logic       eth_txen_o,
    output logic       hr_cs0_o,
    output logic       hr_reset_o,
    output logic       qspicsn_o,
    output logic       audio_pdn_n_o,
    output logic       joystick_5v_disable_o,
    output logic       pmod1_en_o,
    output logic       pmod2_en_o,

    // Keyboard: clock and LED data out, key data in.
    output logic       kb_io0_o,
    output logic       kb_io1_o,
    input  logic       kb_io2_i,

    // Joystick ports. Each line has an input and an output that pulls it
    // low; the outputs stay high. The paddle capacitors are left to charge.
    input  logic       fa_up_n_i, fa_down_n_i, fa_left_n_i, fa_right_n_i, fa_fire_n_i,
    input  logic       fb_up_n_i, fb_down_n_i, fb_left_n_i, fb_right_n_i, fb_fire_n_i,
    output logic       fa_up_n_o, fa_down_n_o, fa_left_n_o, fa_right_n_o, fa_fire_n_o,
    output logic       fb_up_n_o, fb_down_n_o, fb_left_n_o, fb_right_n_o, fb_fire_n_o,
    output logic       paddle_drain_o
);
    // ---------------------------------------------------------------------
    // Idle levels, matching the MiSTer2MEGA65 R6 top level.
    // ---------------------------------------------------------------------
    assign {f_density_o, f_motora_o, f_motorb_o, f_selecta_o, f_selectb_o,
            f_side1_o, f_stepdir_o, f_step_o, f_wdata_o, f_wgate_o} = '1;

    assign cart_en_o = 1'b0;
    assign {cart_ctrl_en_o, cart_data_en_o, cart_addr_en_o} = '1;
    assign {cart_ctrl_dir_o, cart_data_dir_o, cart_haddr_dir_o, cart_laddr_dir_o} = '0;
    assign {cart_reset_oe_n_o, cart_game_oe_n_o, cart_exrom_oe_n_o, cart_nmi_oe_n_o,
            cart_irq_oe_n_o, cart_roml_oe_n_o, cart_romh_oe_n_o} = '1;

    assign {iec_reset_n_o, iec_atn_n_o, iec_clk_n_o, iec_data_n_o, iec_srq_n_o} = '1;
    assign {iec_clk_en_n_o, iec_data_en_n_o, iec_srq_en_n_o} = '1;

    assign eth_reset_o           = 1'b1;
    assign eth_txen_o            = 1'b0;
    assign hr_cs0_o              = 1'b1;
    assign hr_reset_o            = 1'b1;
    assign qspicsn_o             = 1'b1;
    assign audio_pdn_n_o         = 1'b0;
    assign joystick_5v_disable_o = 1'b0;
    assign pmod1_en_o            = 1'b0;
    assign pmod2_en_o            = 1'b0;
    assign {fa_up_n_o, fa_down_n_o, fa_left_n_o, fa_right_n_o, fa_fire_n_o} = '1;
    assign {fb_up_n_o, fb_down_n_o, fb_left_n_o, fb_right_n_o, fb_fire_n_o} = '1;
    assign paddle_drain_o        = 1'b0;

    // ---------------------------------------------------------------------
    // Clocks: VCO = 100 / 5 * 31.5 = 630 MHz.
    //   CLKOUT2 126 MHz  TMDS serialiser (5x pixel)
    //   CLKOUT1 25.2 MHz pixel clock
    //   CLKOUT0 25.2 or 50.4 MHz machine clock (fractional divider)
    // ---------------------------------------------------------------------
    logic clk_pix, clk_x5, clk_cpu, clk_pix_raw, clk_x5_raw, clk_cpu_raw, clk_fb, locked;

    MMCME2_BASE #(
        .CLKIN1_PERIOD   (10.0),
        .DIVCLK_DIVIDE   (5),
        .CLKFBOUT_MULT_F (31.5),
        .CLKOUT0_DIVIDE_F(FAST_CORE ? 12.5 : 25.0),
        .CLKOUT1_DIVIDE  (25),
        .CLKOUT2_DIVIDE  (5)
    ) mmcm (
        .CLKIN1(clk_i), .CLKFBIN(clk_fb), .CLKFBOUT(clk_fb), .CLKFBOUTB(),
        .CLKOUT0(clk_cpu_raw), .CLKOUT0B(), .CLKOUT1(clk_pix_raw), .CLKOUT1B(),
        .CLKOUT2(clk_x5_raw), .CLKOUT2B(), .CLKOUT3(), .CLKOUT3B(),
        .CLKOUT4(), .CLKOUT5(), .CLKOUT6(),
        .LOCKED(locked), .PWRDWN(1'b0), .RST(1'b0)
    );

    BUFG bufg_x5  (.I(clk_x5_raw),  .O(clk_x5));
    BUFG bufg_pix (.I(clk_pix_raw), .O(clk_pix));
    BUFG bufg_cpu (.I(clk_cpu_raw), .O(clk_cpu));

    logic [7:0] rst_pix_shift = '1, rst_cpu_shift = '1;
    always_ff @(posedge clk_pix or negedge locked)
        if (!locked) rst_pix_shift <= '1;
        else         rst_pix_shift <= {rst_pix_shift[6:0], 1'b0};
    always_ff @(posedge clk_cpu or negedge locked)
        if (!locked) rst_cpu_shift <= '1;
        else         rst_cpu_shift <= {rst_cpu_shift[6:0], 1'b0};
    wire rst = rst_pix_shift[7];
    wire rst_cpu = rst_cpu_shift[7];

    // ---------------------------------------------------------------------
    // The machine
    // ---------------------------------------------------------------------
    logic [31:0] debug [8];
    logic        booted, halted, service;
    logic [3:0]  fault;
    logic [15:0] pc;

    logic [31:0] disk_rows [8], perf_rows [8];
    logic [79:0] keys_held;
    logic [39:0] monitor_left [16], monitor_right [16];
    logic        monitor, monitor_page;
    logic        frame_visible, frame_inside, frame_cursor;
    logic [23:0] frame_rgb;
    logic [31:0] build, io_refused;
    logic [15:0] sdram_dq_out;
    logic        sdram_dq_oe, memory_tested, memory_failed;
    logic [22:0] memory_failed_address;
    assign sdram_dq_io = sdram_dq_oe ? sdram_dq_out : 16'bz;
    // The chip samples mid-cycle: send it the inverted machine clock.
    ODDR #(.DDR_CLK_EDGE("SAME_EDGE")) sdram_clk_fwd (
        .C(clk_cpu), .CE(1'b1), .D1(1'b0), .D2(1'b1), .R(1'b0), .S(1'b0), .Q(sdram_clk_o)
    );
    rekursiv_system #(.MEMORY_PROFILE(MEMORY_PROFILE), .NAM_WORDS(NAM_WORDS), .STACK_WORDS(STACK_WORDS),
                      .CLK_HZ(FAST_CORE ? 50_400_000 : 25_200_000), .FIRMWARE("loader.mem")) machine (
        .clk_i(clk_cpu), .rst_i(rst_cpu),
        .sd_clk_o(sd2_clk_o), .sd_cs_n_o(sd2_reset_o), .sd_mosi_o(sd2_mosi_o),
        .sd_miso_i(sd2_miso_i), .disk_display_o(disk_rows),
        .sdram_cke_o, .sdram_cs_n_o, .sdram_ras_n_o, .sdram_cas_n_o, .sdram_we_n_o,
        .sdram_ba_o, .sdram_a_o, .sdram_dqml_o, .sdram_dqmh_o,
        .sdram_dq_o(sdram_dq_out), .sdram_dq_oe_o(sdram_dq_oe), .sdram_dq_i(sdram_dq_io),
        .memory_tested_o(memory_tested), .memory_failed_o(memory_failed),
        .memory_failed_address_o(memory_failed_address),
        .debug_o(debug), .perf_o(perf_rows), .keys_held_o(keys_held),
        .pause_i(monitor), .monitor_page_i(monitor_page),
        .monitor_left_o(monitor_left), .monitor_right_o(monitor_right), .video_clk_i(clk_pix), .video_x_i(x), .video_y_i(y),
        .video_visible_o(frame_visible), .video_inside_o(frame_inside), .video_rgb_o(frame_rgb),
        .video_cursor_o(frame_cursor),
        .kb_clock_o(kb_io0_o), .kb_data_o(kb_io1_o), .kb_data_i(kb_io2_i),
        .joy_a_n_i({fa_fire_n_i, fa_right_n_i, fa_left_n_i, fa_down_n_i, fa_up_n_i}),
        .joy_b_n_i({fb_fire_n_i, fb_right_n_i, fb_left_n_i, fb_down_n_i, fb_up_n_i}),
        .build_o(build), .io_refused_o(io_refused), .booted_o(booted), .halted_o(halted), .service_o(service),
        .fault_o(fault), .pc_o(pc)
    );

    logic [26:0] blink = '0;
    always_ff @(posedge clk_i) blink <= blink + 1'b1;
    assign led_o     = blink[26];
    assign led_g_n_o = !(booted && fault == 0);
    assign led_r_n_o = fault == 0 && !memory_failed;

    // ---------------------------------------------------------------------
    // 640x480 at 60 Hz: 800 x 525 total, both syncs active low.
    // ---------------------------------------------------------------------
    localparam int H_ACTIVE = 640, H_FRONT = 16, H_SYNC = 96, H_TOTAL = 800;
    localparam int V_ACTIVE = 480, V_FRONT = 10, V_SYNC = 2,  V_TOTAL = 525;

    logic [9:0] x = '0, y = '0;
    always_ff @(posedge clk_pix) begin
        if (x == H_TOTAL - 1) begin
            x <= '0;
            y <= (y == V_TOTAL - 1) ? '0 : y + 1'b1;
        end else begin
            x <= x + 1'b1;
        end
    end

    // Rows 0-7: the debug display. Row 8: PC, fault, memory check, halted, booted.
    // Row 9: this core's pager table bits (top byte) and control store words.
    logic [31:0] rows [10];
    always_comb begin
        for (int i = 0; i < 8; i++) rows[i] = debug[i];
        // Memory check: 1 passed, e failed (rows 6 shows the failing address).
        rows[8] = {pc, fault, memory_failed ? 4'he : {3'b0, memory_tested}, 3'b0, halted, 3'b0, booted};
        rows[9] = build;
        // After a fault, row 7 shows the last refused device request.
        if (fault != 0) rows[7] = io_refused;
        if (memory_failed) rows[6] = {9'd0, memory_failed_address};
    end

    // Holding RESTORE shows the panels over the desktop, with the live
    // performance counters in place of the disk processor's rows.
    //
    // RUN/STOP+RESTORE enters the monitor: LOGIK pauses at its next
    // instruction boundary and the screen shows its registers and stacks.
    // A cursor key turns the page; RESTORE leaves and the machine resumes.
    // The monitor also works on a halted or faulted machine.
    localparam int KEY_CURSOR_RIGHT = 2, KEY_CURSOR_DOWN = 7, KEY_RUN_STOP = 63,
                   KEY_CURSOR_UP = 73, KEY_CURSOR_LEFT = 74, KEY_RESTORE = 75;
    wire restore = keys_held[KEY_RESTORE];
    wire cursor = keys_held[KEY_CURSOR_RIGHT] || keys_held[KEY_CURSOR_DOWN] ||
                  keys_held[KEY_CURSOR_UP] || keys_held[KEY_CURSOR_LEFT];
    logic restore_q, cursor_q;
    always_ff @(posedge clk_cpu) begin
        restore_q <= restore;
        cursor_q <= cursor;
        if (rst_cpu) begin
            monitor <= 1'b0;
            monitor_page <= 1'b0;
        end else begin
            if (restore && !restore_q) begin
                if (monitor) monitor <= 1'b0;
                else if (keys_held[KEY_RUN_STOP]) begin
                    monitor <= 1'b1;
                    monitor_page <= 1'b0;
                end
            end
            if (monitor && cursor && !cursor_q) monitor_page <= !monitor_page;
        end
    end
    wire peek = restore && !monitor;

    // The disk processor's display, in a second panel on the right.
    assign sd_clk_o   = 1'b0;
    assign sd_reset_o = 1'b1;
    assign sd_mosi_o  = 1'b1;

    // Sample both panels' values once per frame, during vertical blanking,
    // so a value that changes mid-frame is not drawn half old, half new.
    logic [31:0] rows_shown [10], disk_shown [8];
    logic        peek_shown, monitor_shown;
    logic [39:0] monitor_left_shown [16], monitor_right_shown [16];
    always_ff @(posedge clk_pix) if (x == 0 && y == V_ACTIVE) begin
        rows_shown <= rows;
        disk_shown <= peek ? perf_rows : disk_rows;
        peek_shown <= peek;
        monitor_shown <= monitor;
        monitor_left_shown <= monitor_left;
        monitor_right_shown <= monitor_right;
    end

    logic ink, panel, sd_ink, sd_panel;
    hex_display #(.ROWS(10), .LEFT(0)) text (.clk_i(clk_pix), .x_i(x), .y_i(y), .values_i(rows_shown),
                                            .ink_o(ink), .panel_o(panel));
    hex_display #(.ROWS(8), .LEFT(320)) sd_text (.clk_i(clk_pix), .x_i(x), .y_i(y),
                                                 .values_i(disk_shown), .ink_o(sd_ink),
                                                 .panel_o(sd_panel));

    // The monitor's two panels: sixteen 40-bit rows each, at three times scale.
    logic mon_ink_l, mon_panel_l, mon_ink_r, mon_panel_r;
    hex_display #(.ROWS(16), .LEFT(16), .TOP(16), .DIGITS(10), .SCALE(3), .PITCH(28)) monitor_l (
        .clk_i(clk_pix), .x_i(x), .y_i(y), .values_i(monitor_left_shown),
        .ink_o(mon_ink_l), .panel_o(mon_panel_l));
    hex_display #(.ROWS(16), .LEFT(336), .TOP(16), .DIGITS(10), .SCALE(3), .PITCH(28)) monitor_r (
        .clk_i(clk_pix), .x_i(x), .y_i(y), .values_i(monitor_right_shown),
        .ink_o(mon_ink_r), .panel_o(mon_panel_r));

    // Match the display's one-cycle latency for position and blanking.
    logic [9:0] x_d, y_d;
    always_ff @(posedge clk_pix) begin x_d <= x; y_d <= y; end

    logic       active;
    logic [7:0] r, g, b;
    always_comb begin
        active = (x_d < H_ACTIVE) && (y_d < V_ACTIVE);
        // A published frame replaces the panels unless the processor faults
        // or RESTORE is held.
        if (!active)        {r, g, b} = '0;
        else if (monitor_shown)
            {r, g, b} = mon_ink_l || mon_ink_r ? 24'hFFFFFF :
                        mon_panel_l || mon_panel_r ? 24'h604010 : 24'h000000;
        else if (frame_visible && fault == 0 && !peek_shown)
            {r, g, b} = !frame_inside ? 24'h303030 : frame_cursor ? ~frame_rgb : frame_rgb;
        else if (ink || sd_ink) {r, g, b} = 24'hFFFFFF;
        else if (panel)     {r, g, b} = fault != 0 ? 24'h800000 : 24'h102060;
        else if (sd_panel)  {r, g, b} = peek_shown ? 24'h402060 : 24'h104020;
        else                {r, g, b} = 24'h000000;
    end

    logic [7:0] r_q, g_q, b_q;
    logic       hs_q, vs_q, de_q;
    always_ff @(posedge clk_pix) begin
        {r_q, g_q, b_q} <= {r, g, b};
        de_q <= active;
        hs_q <= ~((x_d >= H_ACTIVE + H_FRONT) && (x_d < H_ACTIVE + H_FRONT + H_SYNC));
        vs_q <= ~((y_d >= V_ACTIVE + V_FRONT) && (y_d < V_ACTIVE + V_FRONT + V_SYNC));
    end

    // ---------------------------------------------------------------------
    // VGA through the ADV7125: inverted pixel clock puts its sampling edge
    // mid-pixel.
    // ---------------------------------------------------------------------
    assign vga_red_o      = r_q;
    assign vga_green_o    = g_q;
    assign vga_blue_o     = b_q;
    assign vga_hs_o       = hs_q;
    assign vga_vs_o       = vs_q;
    assign vdac_sync_n_o  = 1'b0;
    assign vdac_blank_n_o = 1'b1;
    assign vdac_psave_n_o = 1'b1;

    ODDR #(.DDR_CLK_EDGE("SAME_EDGE")) vdac_clk_fwd (
        .C(clk_pix), .CE(1'b1), .D1(1'b0), .D2(1'b1), .R(1'b0), .S(1'b0), .Q(vdac_clk_o)
    );

    // ---------------------------------------------------------------------
    // DVI on the HDMI connector. Channel 0 = blue + syncs, 1 = green, 2 = red.
    // ---------------------------------------------------------------------
    assign hdmi_hiz_en_o  = 1'b0;
    assign hdmi_ls_oe_n_o = 1'b0;

    logic [9:0] tmds [3];
    tmds_encoder enc_b (.clk(clk_pix), .d(b_q), .c({vs_q, hs_q}), .de(de_q), .q(tmds[0]));
    tmds_encoder enc_g (.clk(clk_pix), .d(g_q), .c(2'b00),        .de(de_q), .q(tmds[1]));
    tmds_encoder enc_r (.clk(clk_pix), .d(r_q), .c(2'b00),        .de(de_q), .q(tmds[2]));

    for (genvar i = 0; i < 3; i++) begin : g_data
        tmds_serialiser ser (
            .clk_pix, .clk_x5, .rst, .d(tmds[i]),
            .tmds_p(tmds_data_p_o[i]), .tmds_n(tmds_data_n_o[i])
        );
    end
    tmds_serialiser ser_clk (
        .clk_pix, .clk_x5, .rst, .d(10'b0000011111),
        .tmds_p(tmds_clk_p_o), .tmds_n(tmds_clk_n_o)
    );
endmodule
