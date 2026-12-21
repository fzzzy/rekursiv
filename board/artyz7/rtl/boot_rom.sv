// SPDX-License-Identifier: Apache-2.0 WITH SHL-2.1
// Simple ROM-based boot stream sequencer for bring-up without an external
// disk processor. Streams 64-bit boot_stream records from a $readmemh file
// into LOGIK/OBJEKT until a kind=2 (start) or kind=0 (end) record is reached.
module boot_rom #(
    parameter integer DEPTH = 512,
    parameter         BOOT_FILE = "hello_boot.mem"
)(
    input  logic        clk_i,
    input  logic        rst_i,
    output logic [63:0] record_o,
    output logic        boot_valid_o,
    input  logic        boot_ready_i,
    output logic        start_o,
    output logic [31:0] status_o
);
    localparam integer AW = $clog2(DEPTH);

    logic [63:0] mem [0:DEPTH-1];
    initial begin
        for (int i = 0; i < DEPTH; i++) mem[i] = 64'd0;
        $readmemh(BOOT_FILE, mem);
    end

    logic [AW-1:0] addr;
    logic [63:0]   cur;
    logic          loaded, done;

    wire [1:0] kind = cur[63:62];
    assign record_o     = cur;
    assign boot_valid_o = loaded && !done && (kind == 2'd1 || kind == 2'd3);
    assign start_o      = loaded && !done && (kind == 2'd2);
    assign status_o     = {15'd0, done, 16'(addr)};

    always_ff @(posedge clk_i) begin
        if (rst_i) begin
            addr   <= '0;
            cur    <= '0;
            loaded <= 1'b0;
            done   <= 1'b0;
        end else if (!loaded) begin
            cur    <= mem[addr];
            loaded <= 1'b1;
        end else if (!done) begin
            if (kind == 2'd0) begin
                done <= 1'b1;
            end else if (kind == 2'd2) begin
                // Hold start_o high so rekursiv_system latches gc_enable/gc_entry and starts LOGIK
            end else if (boot_valid_o && boot_ready_i) begin
                if (addr == AW'(DEPTH - 1)) begin
                    done <= 1'b1;
                end else begin
                    addr   <= addr + 1'b1;
                    loaded <= 1'b0;
                end
            end
        end
    end
endmodule
