// SPDX-License-Identifier: Apache-2.0 WITH SHL-2.1
// Simple single-cycle on-chip BRAM object body memory for bring-up before
// Zynq PS DDR3 AXI HP0 is wired in.
module bram_object_memory #(
    parameter integer MEMORY_WORDS = 4096
)(
    input  logic        clk_i,
    input  logic        rst_i,
    input  logic        mem_valid_i,
    output logic        mem_ready_o,
    input  logic        mem_write_i,
    input  logic [23:0] mem_addr_i,
    input  logic [39:0] mem_data_i,
    output logic        mem_rsp_valid_o,
    input  logic        mem_rsp_ready_i,
    output logic [39:0] mem_rsp_data_o,
    output logic        mem_rsp_error_o
);
    localparam integer AW = $clog2(MEMORY_WORDS);
    (* ram_style = "block" *) logic [39:0] ram [0:MEMORY_WORDS-1];

    logic        pending;
    logic        err_q;
    logic [39:0] rdata_q;

    wire in_range = ({8'd0, mem_addr_i} < 32'(MEMORY_WORDS)) && !mem_addr_i[23];
    wire accept   = mem_valid_i && mem_ready_o;

    assign mem_ready_o     = !pending;
    assign mem_rsp_valid_o = pending;
    assign mem_rsp_data_o  = rdata_q;
    assign mem_rsp_error_o = err_q;

    always_ff @(posedge clk_i) begin
        if (rst_i) begin
            pending <= 1'b0;
            err_q   <= 1'b0;
            rdata_q <= '0;
        end else begin
            if (accept) begin
                pending <= 1'b1;
                err_q   <= !in_range;
                if (in_range) begin
                    if (mem_write_i) begin
                        ram[mem_addr_i[AW-1:0]] <= mem_data_i;
                        rdata_q <= '0;
                    end else begin
                        rdata_q <= ram[mem_addr_i[AW-1:0]];
                    end
                end else begin
                    rdata_q <= '0;
                end
            end else if (pending && mem_rsp_ready_i) begin
                pending <= 1'b0;
            end
        end
    end
endmodule
