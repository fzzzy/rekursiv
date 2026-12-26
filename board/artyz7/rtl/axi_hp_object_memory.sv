// SPDX-License-Identifier: Apache-2.0 WITH SHL-2.1
// Cached bridge from OBJEKT's 40-bit word object body memory interface onto
// Zynq PS 64-bit AXI3 HP0 (pointing into DDR3 at BASE_ADDR, 8 bytes per word).
//
// Modeled directly on board/mega65/rtl/object_memory.sv (profile 6):
//   - Direct-mapped write-through BRAM cache (2**CACHE_BITS words; 2048 words = 3 RAMB36E1)
//   - FAST_HITS = 1: a read hit forwards directly from BRAM in 1 cycle
//   - Posted writes: a write updates the cache, completes in 1 cycle, and drains
//     in-order to DDR3 over S_AXI_HP0 via a 16-entry write queue
//   - Read misses wait for the write queue to drain before reading DDR3 so
//     reads always observe prior writes in order
//   - Reset split: `rst_i` resets the AXI3 HP0 interface on fabric/bridge reset,
//     while `core_rst_i` soft-resets the cache and OBJEKT channel while keeping
//     any in-flight HP0 AXI transaction alive so its response is drained and
//     discarded cleanly instead of corrupting a post-reset miss.
module axi_hp_object_memory #(
    parameter logic [31:0] BASE_ADDR    = 32'h0800_0000,
    parameter integer      MEMORY_WORDS = 8388608,
    parameter integer      CACHE_BITS   = 11,
    parameter integer      QUEUE_BITS   = 4,
    parameter bit          FAST_HITS    = 1
)(
    input  logic        clk_i,
    input  logic        rst_i,
    input  logic        core_rst_i,

    // OBJEKT memory channel
    input  logic        mem_valid_i,
    output logic        mem_ready_o,
    input  logic        mem_write_i,
    input  logic [23:0] mem_addr_i,
    input  logic [39:0] mem_data_i,
    output logic        mem_rsp_valid_o,
    input  logic        mem_rsp_ready_i,
    output logic [39:0] mem_rsp_data_o,
    output logic        mem_rsp_error_o,

    // Zynq PS S_AXI_HP0 (64-bit AXI3 master)
    output logic [5:0]  m_axi_awid,
    output logic [31:0] m_axi_awaddr,
    output logic [3:0]  m_axi_awlen,
    output logic [2:0]  m_axi_awsize,
    output logic [1:0]  m_axi_awburst,
    output logic [1:0]  m_axi_awlock,
    output logic [3:0]  m_axi_awcache,
    output logic [2:0]  m_axi_awprot,
    output logic [3:0]  m_axi_awqos,
    output logic        m_axi_awvalid,
    input  logic        m_axi_awready,

    output logic [5:0]  m_axi_wid,
    output logic [63:0] m_axi_wdata,
    output logic [7:0]  m_axi_wstrb,
    output logic        m_axi_wlast,
    output logic        m_axi_wvalid,
    input  logic        m_axi_wready,

    input  logic [5:0]  m_axi_bid,
    input  logic [1:0]  m_axi_bresp,
    input  logic        m_axi_bvalid,
    output logic        m_axi_bready,

    output logic [5:0]  m_axi_arid,
    output logic [31:0] m_axi_araddr,
    output logic [3:0]  m_axi_arlen,
    output logic [2:0]  m_axi_arsize,
    output logic [1:0]  m_axi_arburst,
    output logic [1:0]  m_axi_arlock,
    output logic [3:0]  m_axi_arcache,
    output logic [2:0]  m_axi_arprot,
    output logic [3:0]  m_axi_arqos,
    output logic        m_axi_arvalid,
    input  logic        m_axi_arready,

    input  logic [5:0]  m_axi_rid,
    input  logic [63:0] m_axi_rdata,
    input  logic [1:0]  m_axi_rresp,
    input  logic        m_axi_rlast,
    input  logic        m_axi_rvalid,
    output logic        m_axi_rready
);
    // ---------------------------------------------------------------------
    // Direct-mapped BRAM cache: {valid, tag, word}
    // ---------------------------------------------------------------------
    localparam integer TAG_BITS   = 23 - CACHE_BITS;
    localparam integer ENTRY_BITS = 41 + TAG_BITS;

    (* ram_style = "block" *) logic [ENTRY_BITS-1:0] cache [0:(1 << CACHE_BITS)-1];
    logic [ENTRY_BITS-1:0] cache_q, cache_d;
    logic                  cache_we;
    logic [CACHE_BITS-1:0] cache_wa;

    always_ff @(posedge clk_i) begin
        if (cache_we) cache[cache_wa] <= cache_d;
        cache_q <= cache[mem_addr_i[CACHE_BITS-1:0]];
    end

    // ---------------------------------------------------------------------
    // Write queue draining to DDR3 over AXI3 HP0
    // ---------------------------------------------------------------------
    logic [62:0]           queue [0:(1 << QUEUE_BITS)-1];
    logic [QUEUE_BITS-1:0] queue_head, queue_tail;
    logic [QUEUE_BITS:0]   queue_count;
    wire                   queue_empty = (queue_count == 0);
    wire                   queue_full  = queue_count[QUEUE_BITS];
    wire  [62:0]           queue_front = queue[queue_head];

    // ---------------------------------------------------------------------
    // Backend AXI3 HP0 single-transfer engine (survives core_rst_i to drain)
    // ---------------------------------------------------------------------
    typedef enum logic [2:0] {
        AXI_IDLE,
        AXI_WREQ,
        AXI_WRESP,
        AXI_RREQ,
        AXI_RRESP
    } axi_state_t;

    axi_state_t  axi_state;
    logic [31:0] axi_addr_q;
    logic [63:0] axi_wdata_q;
    logic        aw_done, w_done;
    logic [39:0] axi_rdata_q;
    logic        axi_rerr_q;
    logic        axi_rd_done;
    // Set if core_rst_i asserted while an AXI transaction was already in flight,
    // so the delayed reply is drained from HP0 and discarded rather than handed
    // to a post-reset miss.
    logic        axi_discard;

    // Constant AXI3 single-beat 64-bit transfer properties
    assign m_axi_awid    = 6'd0;
    assign m_axi_awaddr  = axi_addr_q;
    assign m_axi_awlen   = 4'd0;
    assign m_axi_awsize  = 3'd3;       // 8 bytes (64-bit)
    assign m_axi_awburst = 2'b01;      // INCR
    assign m_axi_awlock  = 2'b00;
    assign m_axi_awcache = 4'b0011;
    assign m_axi_awprot  = 3'b000;
    assign m_axi_awqos   = 4'd0;
    assign m_axi_awvalid = (axi_state == AXI_WREQ) && !aw_done;

    assign m_axi_wid     = 6'd0;
    assign m_axi_wdata   = axi_wdata_q;
    assign m_axi_wstrb   = 8'hFF;
    assign m_axi_wlast   = 1'b1;
    assign m_axi_wvalid  = (axi_state == AXI_WREQ) && !w_done;

    assign m_axi_bready  = (axi_state == AXI_WRESP);

    assign m_axi_arid    = 6'd0;
    assign m_axi_araddr  = axi_addr_q;
    assign m_axi_arlen   = 4'd0;
    assign m_axi_arsize  = 3'd3;
    assign m_axi_arburst = 2'b01;
    assign m_axi_arlock  = 2'b00;
    assign m_axi_arcache = 4'b0011;
    assign m_axi_arprot  = 3'b000;
    assign m_axi_arqos   = 4'd0;
    assign m_axi_arvalid = (axi_state == AXI_RREQ);

    assign m_axi_rready  = (axi_state == AXI_RRESP);

    // ---------------------------------------------------------------------
    // Frontend OBJEKT cache controller
    // ---------------------------------------------------------------------
    typedef enum logic [2:0] {
        CLEAR,
        IDLE,
        LOOKUP,
        MISS,
        FILL,
        DONE
    } state_t;

    state_t                state;
    logic [CACHE_BITS-1:0] clear_index;
    logic [22:0]           request_addr;
    logic [39:0]           held_data;

    wire soft_rst   = rst_i || core_rst_i;
    wire in_range   = ({8'd0, mem_addr_i} < 32'(MEMORY_WORDS)) && !mem_addr_i[23];
    wire mem_accept = !soft_rst && mem_valid_i && mem_ready_o;
    wire hit        = cache_q[ENTRY_BITS-1] &&
                      (cache_q[ENTRY_BITS-2:40] == request_addr[22:CACHE_BITS]);
    wire fast_hit   = FAST_HITS && (state == LOOKUP) && hit;

    assign mem_ready_o     = !soft_rst && (state == IDLE) && !(mem_write_i && in_range && queue_full);
    assign mem_rsp_valid_o = !soft_rst && ((state == DONE) || fast_hit);
    assign mem_rsp_data_o  = fast_hit ? cache_q[39:0] : held_data;

    wire start_axi_write = !soft_rst && (axi_state == AXI_IDLE) && !queue_empty;
    wire start_axi_read  = !soft_rst && (axi_state == AXI_IDLE) && queue_empty && (state == MISS) && !axi_rd_done;

    always_comb begin
        cache_we = 1'b0;
        cache_wa = request_addr[CACHE_BITS-1:0];
        cache_d  = {1'b1, request_addr[22:CACHE_BITS], axi_rdata_q};
        if (state == CLEAR) begin
            cache_we = 1'b1;
            cache_wa = clear_index;
            cache_d  = '0;
        end else if (mem_accept && mem_write_i && in_range) begin
            cache_we = 1'b1;
            cache_wa = mem_addr_i[CACHE_BITS-1:0];
            cache_d  = {1'b1, mem_addr_i[22:CACHE_BITS], mem_data_i};
        end else if (state == FILL) begin
            cache_we = 1'b1;
        end
    end

    always_ff @(posedge clk_i) begin
        if (mem_accept && mem_write_i && in_range)
            queue[queue_tail] <= {mem_addr_i[22:0], mem_data_i};
    end

    // AXI3 HP0 backend FSM: only reset on rst_i so in-flight transactions
    // complete legally and drain across core_rst_i.
    always_ff @(posedge clk_i) begin
        if (rst_i) begin
            axi_state   <= AXI_IDLE;
            axi_addr_q  <= '0;
            axi_wdata_q <= '0;
            aw_done     <= 1'b0;
            w_done      <= 1'b0;
            axi_rdata_q <= '0;
            axi_rerr_q  <= 1'b0;
            axi_rd_done <= 1'b0;
            axi_discard <= 1'b0;
        end else begin
            axi_rd_done <= 1'b0;
            if (core_rst_i && axi_state != AXI_IDLE)
                axi_discard <= 1'b1;

            unique case (axi_state)
                AXI_IDLE: begin
                    axi_discard <= 1'b0;
                    if (start_axi_write) begin
                        axi_addr_q  <= BASE_ADDR + {6'd0, queue_front[62:40], 3'b000};
                        axi_wdata_q <= {24'd0, queue_front[39:0]};
                        aw_done     <= 1'b0;
                        w_done      <= 1'b0;
                        axi_state   <= AXI_WREQ;
                    end else if (start_axi_read) begin
                        axi_addr_q  <= BASE_ADDR + {6'd0, request_addr, 3'b000};
                        axi_state   <= AXI_RREQ;
                    end
                end
                AXI_WREQ: begin
                    logic next_aw, next_w;
                    next_aw = aw_done || (m_axi_awvalid && m_axi_awready);
                    next_w  = w_done  || (m_axi_wvalid  && m_axi_wready);
                    aw_done <= next_aw;
                    w_done  <= next_w;
                    if (next_aw && next_w) axi_state <= AXI_WRESP;
                end
                AXI_WRESP: begin
                    if (m_axi_bvalid) begin
                        axi_discard <= 1'b0;
                        axi_state   <= AXI_IDLE;
                    end
                end
                AXI_RREQ: begin
                    if (m_axi_arvalid && m_axi_arready) axi_state <= AXI_RRESP;
                end
                AXI_RRESP: begin
                    if (m_axi_rvalid) begin
                        if (!axi_discard && !core_rst_i) begin
                            axi_rdata_q <= m_axi_rdata[39:0];
                            axi_rerr_q  <= (m_axi_rresp != 2'b00);
                            axi_rd_done <= 1'b1;
                        end
                        axi_discard <= 1'b0;
                        axi_state   <= AXI_IDLE;
                    end
                end
                default: begin
                    axi_discard <= 1'b0;
                    axi_state   <= AXI_IDLE;
                end
            endcase
        end
    end

    // Frontend cache & write-queue FSM: reset on either rst_i or core_rst_i.
    always_ff @(posedge clk_i) begin
        if (soft_rst) begin
            state           <= CLEAR;
            clear_index     <= '0;
            request_addr    <= '0;
            held_data       <= '0;
            mem_rsp_error_o <= 1'b0;
            queue_head      <= '0;
            queue_tail      <= '0;
            queue_count     <= '0;
        end else begin
            // Write queue pointers & occupancy
            if (mem_accept && mem_write_i && in_range)
                queue_tail <= queue_tail + 1'b1;
            if (start_axi_write)
                queue_head <= queue_head + 1'b1;
            queue_count <= queue_count
                + (QUEUE_BITS+1)'(mem_accept && mem_write_i && in_range)
                - (QUEUE_BITS+1)'(start_axi_write);

            // Frontend cache FSM
            unique case (state)
                CLEAR: begin
                    clear_index <= clear_index + 1'b1;
                    if (&clear_index) state <= IDLE;
                end
                IDLE: if (mem_accept) begin
                    request_addr    <= mem_addr_i[22:0];
                    mem_rsp_error_o <= !in_range;
                    if (mem_write_i || !in_range) begin
                        held_data <= '0;
                        state     <= DONE;
                    end else begin
                        state     <= LOOKUP;
                    end
                end
                LOOKUP: begin
                    held_data <= cache_q[39:0];
                    if (hit) state <= (FAST_HITS && mem_rsp_ready_i) ? IDLE : DONE;
                    else     state <= MISS;
                end
                MISS: if (axi_rd_done) begin
                    held_data       <= axi_rdata_q;
                    mem_rsp_error_o <= axi_rerr_q;
                    state           <= axi_rerr_q ? DONE : FILL;
                end
                FILL: state <= DONE;
                DONE: if (mem_rsp_ready_i) state <= IDLE;
                default: state <= IDLE;
            endcase
        end
    end
endmodule
