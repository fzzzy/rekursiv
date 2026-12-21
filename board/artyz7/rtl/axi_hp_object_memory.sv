// SPDX-License-Identifier: Apache-2.0 WITH SHL-2.1
// Bridges OBJEKT's 40-bit word object body memory interface onto Zynq PS
// 64-bit AXI3 HP0 (pointing into DDR3 at BASE_ADDR, 8 bytes per 40-bit word).
//
// MEMORY_WORDS = 8,388,608 -> 64 MiB of DDR3 at [BASE_ADDR, BASE_ADDR + 64 MiB).
// Runs synchronously on clk_i (which also drives S_AXI_HP0_ACLK).
module axi_hp_object_memory #(
    parameter logic [31:0] BASE_ADDR    = 32'h0800_0000,
    parameter integer      MEMORY_WORDS = 8388608
)(
    input  logic        clk_i,
    input  logic        rst_i,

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
    typedef enum logic [2:0] {
        IDLE,
        WRITE_REQ,
        WRITE_RESP,
        READ_REQ,
        READ_RESP,
        DONE
    } state_t;

    state_t      state;
    logic [31:0] addr_q;
    logic [63:0] wdata_q;
    logic        aw_done, w_done;
    logic [39:0] rdata_q;
    logic        err_q;

    wire in_range = ({8'd0, mem_addr_i} < 32'(MEMORY_WORDS)) && !mem_addr_i[23];

    // Constant AXI3 single-beat 64-bit transfer properties
    assign m_axi_awid    = 6'd0;
    assign m_axi_awaddr  = addr_q;
    assign m_axi_awlen   = 4'd0;       // 1 beat
    assign m_axi_awsize  = 3'd3;       // 8 bytes (64-bit)
    assign m_axi_awburst = 2'b01;      // INCR
    assign m_axi_awlock  = 2'b00;
    assign m_axi_awcache = 4'b0011;    // Normal non-cacheable bufferable
    assign m_axi_awprot  = 3'b000;
    assign m_axi_awqos   = 4'd0;
    assign m_axi_awvalid = (state == WRITE_REQ) && !aw_done;

    assign m_axi_wid     = 6'd0;
    assign m_axi_wdata   = wdata_q;
    assign m_axi_wstrb   = 8'hFF;
    assign m_axi_wlast   = 1'b1;
    assign m_axi_wvalid  = (state == WRITE_REQ) && !w_done;

    assign m_axi_bready  = (state == WRITE_RESP);

    assign m_axi_arid    = 6'd0;
    assign m_axi_araddr  = addr_q;
    assign m_axi_arlen   = 4'd0;
    assign m_axi_arsize  = 3'd3;
    assign m_axi_arburst = 2'b01;
    assign m_axi_arlock  = 2'b00;
    assign m_axi_arcache = 4'b0011;
    assign m_axi_arprot  = 3'b000;
    assign m_axi_arqos   = 4'd0;
    assign m_axi_arvalid = (state == READ_REQ);

    assign m_axi_rready  = (state == READ_RESP);

    assign mem_ready_o     = (state == IDLE);
    assign mem_rsp_valid_o = (state == DONE);
    assign mem_rsp_data_o  = rdata_q;
    assign mem_rsp_error_o = err_q;

    always_ff @(posedge clk_i) begin
        if (rst_i) begin
            state   <= IDLE;
            addr_q  <= '0;
            wdata_q <= '0;
            aw_done <= 1'b0;
            w_done  <= 1'b0;
            rdata_q <= '0;
            err_q   <= 1'b0;
        end else begin
            unique case (state)
                IDLE: begin
                    if (mem_valid_i) begin
                        addr_q  <= BASE_ADDR + {5'd0, mem_addr_i, 3'b000};
                        wdata_q <= {24'd0, mem_data_i};
                        aw_done <= 1'b0;
                        w_done  <= 1'b0;
                        if (!in_range) begin
                            rdata_q <= '0;
                            err_q   <= 1'b1;
                            state   <= DONE;
                        end else if (mem_write_i) begin
                            state <= WRITE_REQ;
                        end else begin
                            state <= READ_REQ;
                        end
                    end
                end

                WRITE_REQ: begin
                    logic next_aw, next_w;
                    next_aw = aw_done || (m_axi_awvalid && m_axi_awready);
                    next_w  = w_done  || (m_axi_wvalid  && m_axi_wready);
                    aw_done <= next_aw;
                    w_done  <= next_w;
                    if (next_aw && next_w) state <= WRITE_RESP;
                end

                WRITE_RESP: begin
                    if (m_axi_bvalid) begin
                        rdata_q <= '0;
                        err_q   <= (m_axi_bresp != 2'b00);
                        state   <= DONE;
                    end
                end

                READ_REQ: begin
                    if (m_axi_arvalid && m_axi_arready) state <= READ_RESP;
                end

                READ_RESP: begin
                    if (m_axi_rvalid) begin
                        rdata_q <= m_axi_rdata[39:0];
                        err_q   <= (m_axi_rresp != 2'b00);
                        state   <= DONE;
                    end
                end

                DONE: begin
                    if (mem_rsp_ready_i) state <= IDLE;
                end

                default: state <= IDLE;
            endcase
        end
    end
endmodule
