// SPDX-License-Identifier: Apache-2.0 WITH SHL-2.1
// Arty Z7-20 HDMI 640x480@60Hz color-bar + moving marker test pattern.
// Reuses rekursiv's tmds_encoder and tmds_serialiser directly.
module artyz7_hdmi_test (
    input  logic       clk_i,
    input  logic [3:0] btn_i,
    output logic [3:0] led_o,
    output logic       hdmi_tx_clk_p,
    output logic       hdmi_tx_clk_n,
    output logic [2:0] hdmi_tx_d_p,
    output logic [2:0] hdmi_tx_d_n
);
    // 125 MHz -> VCO = 125 / 2 * 16.125 = 1007.8125 MHz
    // clk_x5  = VCO / 8  = 125.9766 MHz
    // clk_pix = VCO / 40 =  25.1953 MHz (640x480 @ 59.99 Hz)
    logic clk_fb, clk_pix_raw, clk_x5_raw, clk_pix, clk_x5, locked;

    MMCME2_BASE #(
        .BANDWIDTH       ("OPTIMIZED"),
        .CLKIN1_PERIOD   (8.0),
        .DIVCLK_DIVIDE   (2),
        .CLKFBOUT_MULT_F (16.125),
        .CLKOUT0_DIVIDE_F(8.0),
        .CLKOUT1_DIVIDE  (40)
    ) mmcm (
        .CLKIN1  (clk_i),
        .CLKFBIN (clk_fb),
        .CLKFBOUT(clk_fb),
        .CLKFBOUTB(),
        .CLKOUT0 (clk_x5_raw),
        .CLKOUT0B(),
        .CLKOUT1 (clk_pix_raw),
        .CLKOUT1B(),
        .CLKOUT2 (), .CLKOUT2B(),
        .CLKOUT3 (), .CLKOUT3B(),
        .CLKOUT4 (), .CLKOUT5 (), .CLKOUT6 (),
        .LOCKED  (locked),
        .PWRDWN  (1'b0),
        .RST     (btn_i[0])
    );

    BUFG bufg_pix (.I(clk_pix_raw), .O(clk_pix));
    BUFG bufg_x5  (.I(clk_x5_raw),  .O(clk_x5));

    // Synchronize reset to clk_pix
    logic [3:0] rst_pipe = 4'hf;
    always_ff @(posedge clk_pix or negedge locked) begin
        if (!locked) rst_pipe <= 4'hf;
        else         rst_pipe <= {rst_pipe[2:0], 1'b0};
    end
    wire rst = rst_pipe[3];

    // Standard 640x480 @ 60 Hz timing
    localparam int H_ACTIVE = 640, H_FRONT = 16, H_SYNC = 96, H_TOTAL = 800;
    localparam int V_ACTIVE = 480, V_FRONT = 10, V_SYNC = 2,  V_TOTAL = 525;

    logic [9:0] h_cnt, v_cnt;
    logic [23:0] frame_cnt;

    always_ff @(posedge clk_pix) begin
        if (rst) begin
            h_cnt     <= '0;
            v_cnt     <= '0;
            frame_cnt <= '0;
        end else if (h_cnt == H_TOTAL - 1) begin
            h_cnt <= '0;
            if (v_cnt == V_TOTAL - 1) begin
                v_cnt     <= '0;
                frame_cnt <= frame_cnt + 24'd1;
            end else begin
                v_cnt <= v_cnt + 10'd1;
            end
        end else begin
            h_cnt <= h_cnt + 10'd1;
        end
    end

    wire de    = (h_cnt < H_ACTIVE) && (v_cnt < V_ACTIVE);
    wire hsync = ~((h_cnt >= H_ACTIVE + H_FRONT) && (h_cnt < H_ACTIVE + H_FRONT + H_SYNC));
    wire vsync = ~((v_cnt >= V_ACTIVE + V_FRONT) && (v_cnt < V_ACTIVE + V_FRONT + V_SYNC));

    // 8 SMPTE-style color bars (80px each) + border + moving white square so we can see liveness
    // Hold BTN1 to switch to a 1-bit Smalltalk-style checkerboard pattern!
    logic [7:0] r, g, b;
    wire [2:0] bar = h_cnt[9:0] / 10'd80;
    wire border = (h_cnt == 0 || h_cnt == H_ACTIVE - 1 || v_cnt == 0 || v_cnt == V_ACTIVE - 1);
    wire [9:0] box_x = {frame_cnt[7:0], 2'b00};
    wire in_box = (h_cnt >= box_x && h_cnt < box_x + 10'd24) &&
                  (v_cnt >= 10'd420 && v_cnt < 10'd444);

    always_comb begin
        logic px;
        px = 1'b0;
        {r, g, b} = 24'h000000;
        if (btn_i[1]) begin
            // Smalltalk-80 style 1-bit grey desktop dither + crisp white window frame
            if (h_cnt >= 80 && h_cnt < 560 && v_cnt >= 60 && v_cnt < 420) begin
                if (h_cnt < 84 || h_cnt >= 556 || v_cnt < 64 || v_cnt >= 416 || (v_cnt >= 84 && v_cnt < 88))
                    px = 1'b0; // black border / title bar divider
                else
                    px = 1'b1; // white window interior
            end else begin
                px = h_cnt[0] ^ v_cnt[0]; // classic 50% stipple desktop
            end
            {r, g, b} = px ? 24'hF0F0F0 : 24'h181818;
        end else if (border || in_box) begin
            {r, g, b} = 24'hFFFFFF;
        end else begin
            unique case (bar)
                3'd0: {r, g, b} = 24'hFFFFFF; // White
                3'd1: {r, g, b} = 24'hFFFF00; // Yellow
                3'd2: {r, g, b} = 24'h00FFFF; // Cyan
                3'd3: {r, g, b} = 24'h00FF00; // Green
                3'd4: {r, g, b} = 24'hFF00FF; // Magenta
                3'd5: {r, g, b} = 24'hFF0000; // Red
                3'd6: {r, g, b} = 24'h0000FF; // Blue
                3'd7: {r, g, b} = 24'h000000; // Black
            endcase
        end
    end

    logic [9:0] tmds_b, tmds_g, tmds_r;
    tmds_encoder enc_b (.clk(clk_pix), .d(b), .c({vsync, hsync}), .de(de), .q(tmds_b));
    tmds_encoder enc_g (.clk(clk_pix), .d(g), .c(2'b00),          .de(de), .q(tmds_g));
    tmds_encoder enc_r (.clk(clk_pix), .d(r), .c(2'b00),          .de(de), .q(tmds_r));

    tmds_serialiser ser_b   (.clk_pix, .clk_x5, .rst, .d(tmds_b),         .tmds_p(hdmi_tx_d_p[0]), .tmds_n(hdmi_tx_d_n[0]));
    tmds_serialiser ser_g   (.clk_pix, .clk_x5, .rst, .d(tmds_g),         .tmds_p(hdmi_tx_d_p[1]), .tmds_n(hdmi_tx_d_n[1]));
    tmds_serialiser ser_r   (.clk_pix, .clk_x5, .rst, .d(tmds_r),         .tmds_p(hdmi_tx_d_p[2]), .tmds_n(hdmi_tx_d_n[2]));
    tmds_serialiser ser_clk (.clk_pix, .clk_x5, .rst, .d(10'b0000011111), .tmds_p(hdmi_tx_clk_p),  .tmds_n(hdmi_tx_clk_n));

    // LED0: MMCM locked, LED1: ~1 Hz frame heartbeat, LED2: BTN1 mode, LED3: ~0.5 Hz heartbeat
    assign led_o[0] = locked;
    assign led_o[1] = frame_cnt[5];
    assign led_o[2] = btn_i[1];
    assign led_o[3] = frame_cnt[6];
endmodule
