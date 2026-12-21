// SPDX-License-Identifier: Apache-2.0 WITH SHL-2.1
// Observe accepted chip requests after power-on. Writes, refresh and row
// changes end a run. Hits consume no SDRAM bandwidth and do not end a run.
module memory_stats (
    input logic clk, enabled, read_request, chip_request, chip_write, refresh,
    input logic [22:0] addr
);
    longint reads = 0, physical = 0, writes = 0, runs = 0;
    int length = 0, longest = 0;
    logic [22:0] last;
    always @(posedge clk) if (enabled) begin
        if (read_request) reads++;
        if (refresh) length = 0;
        if (chip_request) begin
            if (chip_write) begin
                writes++;
                length = 0;
            end else begin
                physical++;
                if (length != 0 && last[22:8] == addr[22:8] && addr == last + 1) length++;
                else begin
                    runs++;
                    length = 1;
                end
                last = addr;
                if (length > longest) longest = length;
            end
        end
    end
    final $display("memory reads=%0d cache_hits=%0d chip_reads=%0d writes=%0d runs=%0d sequential=%0d longest=%0d",
                   reads, reads-physical, physical, writes, runs, physical-runs, longest);
endmodule
