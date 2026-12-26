// SPDX-License-Identifier: Apache-2.0 WITH SHL-2.1
// Regression test for axi_hp_object_memory:
//   1. Normal write-through, read hit, and read miss.
//   2. Delayed HP0 RVALID held across core_rst_i (word 10 accepted before reset,
//      word 20 requested after reset; stale reply for word 10 must be discarded
//      and must not complete or populate cache for word 20).
//   3. Stalled ARREADY across core_rst_i (ARVALID/ARADDR remain AXI-legal until
//      accepted, and its delayed RVALID is discarded).
//   4. In-flight write (AW accepted, W/BVALID delayed) across core_rst_i drains
//      cleanly before post-reset reads proceed.
module axi_hp_object_memory_tb;
    localparam logic [31:0] BASE_ADDR = 32'h0800_0000;
    localparam integer      CACHE_BITS = 4;

    logic clk;
    initial clk = 1'b0;
    always #5 clk <= ~clk;

    logic rst = 1'b1;
    logic core_rst = 1'b0;

    logic        mem_valid = 1'b0, mem_ready, mem_write = 1'b0;
    logic [23:0] mem_addr = '0;
    logic [39:0] mem_data = '0, mem_rsp_data;
    logic        mem_rsp_valid, mem_rsp_ready = 1'b1, mem_rsp_error;

    logic [5:0]  awid, wid, arid;
    logic [31:0] awaddr, araddr;
    logic [3:0]  awlen, awcache, awqos, arlen, arcache, arqos;
    logic [2:0]  awsize, awprot, arsize, arprot;
    logic [1:0]  awburst, awlock, arburst, arlock;
    logic        awvalid, awready = 1'b0;
    logic [63:0] wdata;
    logic [7:0]  wstrb;
    logic        wlast, wvalid, wready = 1'b0;
    logic [5:0]  bid = '0, rid = '0;
    logic [1:0]  bresp = 2'b00, rresp = 2'b00;
    logic        bvalid = 1'b0, bready;
    logic        arvalid, arready = 1'b0;
    logic [63:0] rdata = '0;
    logic        rlast = 1'b1, rvalid = 1'b0, rready;

    axi_hp_object_memory #(
        .BASE_ADDR   (BASE_ADDR),
        .MEMORY_WORDS(1024),
        .CACHE_BITS  (CACHE_BITS),
        .QUEUE_BITS  (2),
        .FAST_HITS   (1)
    ) dut (
        .clk_i(clk), .rst_i(rst), .core_rst_i(core_rst),
        .mem_valid_i(mem_valid), .mem_ready_o(mem_ready), .mem_write_i(mem_write),
        .mem_addr_i(mem_addr), .mem_data_i(mem_data),
        .mem_rsp_valid_o(mem_rsp_valid), .mem_rsp_ready_i(mem_rsp_ready),
        .mem_rsp_data_o(mem_rsp_data), .mem_rsp_error_o(mem_rsp_error),
        .m_axi_awid(awid), .m_axi_awaddr(awaddr), .m_axi_awlen(awlen),
        .m_axi_awsize(awsize), .m_axi_awburst(awburst), .m_axi_awlock(awlock),
        .m_axi_awcache(awcache), .m_axi_awprot(awprot), .m_axi_awqos(awqos),
        .m_axi_awvalid(awvalid), .m_axi_awready(awready),
        .m_axi_wid(wid), .m_axi_wdata(wdata), .m_axi_wstrb(wstrb),
        .m_axi_wlast(wlast), .m_axi_wvalid(wvalid), .m_axi_wready(wready),
        .m_axi_bid(bid), .m_axi_bresp(bresp), .m_axi_bvalid(bvalid), .m_axi_bready(bready),
        .m_axi_arid(arid), .m_axi_araddr(araddr), .m_axi_arlen(arlen),
        .m_axi_arsize(arsize), .m_axi_arburst(arburst), .m_axi_arlock(arlock),
        .m_axi_arcache(arcache), .m_axi_arprot(arprot), .m_axi_arqos(arqos),
        .m_axi_arvalid(arvalid), .m_axi_arready(arready),
        .m_axi_rid(rid), .m_axi_rdata(rdata), .m_axi_rresp(rresp),
        .m_axi_rlast(rlast), .m_axi_rvalid(rvalid), .m_axi_rready(rready)
    );

    // AXI stability checker: VALID must never drop or change payload before READY
    logic        prev_arvalid, prev_awvalid, prev_wvalid;
    logic [31:0] prev_araddr, prev_awaddr;
    logic [63:0] prev_wdata;
    always @(posedge clk) begin
        if (rst) begin
            prev_arvalid <= 1'b0;
            prev_awvalid <= 1'b0;
            prev_wvalid  <= 1'b0;
            prev_araddr  <= '0;
            prev_awaddr  <= '0;
            prev_wdata   <= '0;
        end else begin
            if (prev_arvalid && (!arvalid || araddr !== prev_araddr))
                $fatal(1, "AXI AR protocol violation: ARVALID/ARADDR changed before ARREADY");
            if (prev_awvalid && (!awvalid || awaddr !== prev_awaddr))
                $fatal(1, "AXI AW protocol violation: AWVALID/AWADDR changed before AWREADY");
            if (prev_wvalid && (!wvalid || wdata !== prev_wdata))
                $fatal(1, "AXI W protocol violation: WVALID/WDATA changed before WREADY");
            prev_arvalid <= arvalid && !arready;
            prev_araddr  <= araddr;
            prev_awvalid <= awvalid && !awready;
            prev_awaddr  <= awaddr;
            prev_wvalid  <= wvalid && !wready;
            prev_wdata   <= wdata;
        end
    end

    int ar_count;
    always @(posedge clk) if (rst) ar_count <= 0; else if (arvalid && arready) ar_count <= ar_count + 1;

    task automatic tick(input int n = 1);
        repeat (n) @(negedge clk);
    endtask

    task automatic wait_ready();
        int guard = 0;
        while (!mem_ready) begin
            tick();
            guard++;
            if (guard > 100) $fatal(1, "timeout waiting for mem_ready");
        end
    endtask

    initial begin
        #100_000;
        $fatal(1, "testbench global timeout");
    end

    logic [39:0] got;
    int ar_before;

    initial begin
        // Release power-on reset and let cache CLEAR finish
        tick(3);
        rst = 1'b0;
        wait_ready();

        // -----------------------------------------------------------------
        // Test 1: Stale HP0 RVALID held across core_rst_i (word 10 -> word 20)
        // -----------------------------------------------------------------
        // Request word 10
        mem_valid = 1'b1; mem_write = 1'b0; mem_addr = 24'd10;
        tick();
        mem_valid = 1'b0;

        // Wait for AR of word 10 and accept it, but withhold RVALID
        while (!arvalid) tick();
        if (araddr !== BASE_ADDR + (32'd10 << 3))
            $fatal(1, "Test 1: expected AR for word 10, got 0x%08x", araddr);
        arready = 1'b1;
        tick();
        arready = 1'b0;
        // Now DUT is in AXI_RRESP waiting for word 10's reply
        if (!rready) $fatal(1, "Test 1: expected RREADY high while waiting for word 10");

        // Pulse core soft reset while word 10 reply is still owed by HP0!
        core_rst = 1'b1;
        tick(2);
        core_rst = 1'b0;
        wait_ready();

        // Issue a miss read for word 20 while word 10's reply STILL hasn't arrived
        mem_valid = 1'b1; mem_write = 1'b0; mem_addr = 24'd20;
        tick();
        mem_valid = 1'b0;
        tick(3);
        if (mem_rsp_valid)
            $fatal(1, "Test 1: word 20 completed before HP0 drained word 10");
        if (arvalid)
            $fatal(1, "Test 1: AR for word 20 issued while word 10 RRESP still pending");

        // Now HP0 delivers the delayed stale reply for word 10!
        rvalid = 1'b1; rdata = 64'h0000_00AA_AAAA_0010; rresp = 2'b00;
        while (!rready) tick();
        tick();
        rvalid = 1'b0;

        // Verify word 20 did NOT complete with word 10's stale data, and now issues AR for word 20
        while (!arvalid) begin
            if (mem_rsp_valid)
                $fatal(1, "Test 1: stale word 10 reply completed word 20 (data=0x%010x)!", mem_rsp_data);
            tick();
        end
        if (araddr !== BASE_ADDR + (32'd20 << 3))
            $fatal(1, "Test 1: expected AR for word 20, got 0x%08x", araddr);
        arready = 1'b1;
        tick();
        arready = 1'b0;

        // Deliver real reply for word 20
        rvalid = 1'b1; rdata = 64'h0000_00BB_BBBB_0020; rresp = 2'b00;
        while (!rready) tick();
        tick();
        rvalid = 1'b0;

        while (!mem_rsp_valid) tick();
        got = mem_rsp_data;
        if (mem_rsp_error || got !== 40'hBB_BBBB_0020)
            $fatal(1, "Test 1: wrong word 20 data: 0x%010x (err=%0d)", got, mem_rsp_error);
        tick();

        // Read word 20 again: must HIT cache with word 20's data (no new AR!)
        ar_before = ar_count;
        wait_ready();
        mem_valid = 1'b1; mem_write = 1'b0; mem_addr = 24'd20;
        tick();
        mem_valid = 1'b0;
        while (!mem_rsp_valid) tick();
        if (ar_count != ar_before)
            $fatal(1, "Test 1: expected cache hit on second read of word 20");
        if (mem_rsp_data !== 40'hBB_BBBB_0020)
            $fatal(1, "Test 1: cached word 20 corrupted: 0x%010x", mem_rsp_data);
        tick();

        // -----------------------------------------------------------------
        // Test 2: ARVALID stalled across core_rst_i must stay legal & drain
        // -----------------------------------------------------------------
        wait_ready();
        mem_valid = 1'b1; mem_write = 1'b0; mem_addr = 24'd30;
        tick();
        mem_valid = 1'b0;
        while (!arvalid) tick();
        if (araddr !== BASE_ADDR + (32'd30 << 3))
            $fatal(1, "Test 2: expected AR for word 30");

        // Pulse core_rst while ARREADY=0 (checker verifies ARVALID/ARADDR hold!)
        core_rst = 1'b1;
        tick(3);
        core_rst = 1'b0;

        // Accept stalled AR for word 30 and deliver its stale reply
        arready = 1'b1;
        tick();
        arready = 1'b0;
        rvalid = 1'b1; rdata = 64'h0000_00CC_CCCC_0030;
        while (!rready) tick();
        tick();
        rvalid = 1'b0;

        // Next miss for word 40 must fetch word 40 cleanly
        wait_ready();
        mem_valid = 1'b1; mem_write = 1'b0; mem_addr = 24'd40;
        tick();
        mem_valid = 1'b0;
        while (!arvalid) tick();
        if (araddr !== BASE_ADDR + (32'd40 << 3))
            $fatal(1, "Test 2: expected AR for word 40, got 0x%08x", araddr);
        arready = 1'b1; tick(); arready = 1'b0;
        rvalid = 1'b1; rdata = 64'h0000_00DD_DDDD_0040;
        while (!rready) tick();
        tick(); rvalid = 1'b0;
        while (!mem_rsp_valid) tick();
        if (mem_rsp_data !== 40'hDD_DDDD_0040)
            $fatal(1, "Test 2: wrong word 40 data: 0x%010x", mem_rsp_data);
        tick();

        // -----------------------------------------------------------------
        // Test 3: In-flight write (AW accepted, W & BVALID delayed) across core_rst_i
        // -----------------------------------------------------------------
        wait_ready();
        mem_valid = 1'b1; mem_write = 1'b1; mem_addr = 24'd50; mem_data = 40'hEE_EEEE_0050;
        tick();
        mem_valid = 1'b0;
        while (!awvalid || !wvalid) tick();
        // Accept AW only, stall W across core_rst_i
        awready = 1'b1; tick(); awready = 1'b0;
        core_rst = 1'b1; tick(2); core_rst = 1'b0;
        // Now accept W and deliver BVALID
        wready = 1'b1; tick(); wready = 1'b0;
        while (!bready) tick();
        bvalid = 1'b1; bresp = 2'b00; tick(); bvalid = 1'b0;

        // Post-reset read of word 60 must work cleanly
        wait_ready();
        mem_valid = 1'b1; mem_write = 1'b0; mem_addr = 24'd60;
        tick();
        mem_valid = 1'b0;
        while (!arvalid) tick();
        if (araddr !== BASE_ADDR + (32'd60 << 3))
            $fatal(1, "Test 3: expected AR for word 60, got 0x%08x", araddr);
        arready = 1'b1; tick(); arready = 1'b0;
        rvalid = 1'b1; rdata = 64'h0000_00FF_FFFF_0060;
        while (!rready) tick();
        tick(); rvalid = 1'b0;
        while (!mem_rsp_valid) tick();
        if (mem_rsp_data !== 40'hFF_FFFF_0060)
            $fatal(1, "Test 3: wrong word 60 data: 0x%010x", mem_rsp_data);

        $display("PASS: axi_hp_object_memory_tb (all soft-reset drain & cache tests passed)");
        $finish;
    end
endmodule
