// SPDX-License-Identifier: Apache-2.0 WITH SHL-2.1
// Writable microcode, abstract instruction memory (NAM), and opcode map (CSMAP).
//
// The halted programming interface writes 32-bit lanes. A word becomes readable
// only after every required lane is present: eight lanes for microcode, two for
// NAM, one for CSMAP. Reset invalidates images without resetting the large data
// arrays. This permits memory inference and prevents execution of stale data.
//
// The control store is a two-port RAM with registered reads, so it maps to FPGA
// block RAM. Port A fetches at the sequencer's next PC: the instruction for a PC
// is ready on the cycle that PC begins, so fetch timing is unchanged. Port B
// takes programming writes and serves the collector's code roots and the debug
// reads, each one cycle after its address. Per-word lane-valid bits live in a
// small separate RAM. Reset clears that RAM with a sweep of one word per cycle;
// clearing_o holds off programming and start until the sweep finishes.
//
// Book pp. 66-68 and 174 describe a pipelined fetch. fetch_nam_i captures an
// opcode and operand from OLD APC. fetch_map_i captures the entry for the OLD
// opcode. Both can retire together; there is deliberately no opcode forwarding.
// Microcode must explicitly prime/refill the pipeline around control transfers.
// The project preserves these dependencies, not the original clock schedule.
module logik_store #(
    parameter integer CODE_WORDS = 256,
    parameter integer NAM_WORDS = 256
) (
    input logic clk_i, rst_i, retire_i,
    input logic boot_write_i,
    input logic [1:0] boot_space_i,
    input logic [15:0] boot_address_i,
    input logic [2:0] boot_lane_i,
    input logic [31:0] boot_data_i,
    output logic boot_fault_o,
    input logic [15:0] fetch_address_i,
    output logic clearing_o,
    input logic root_select_i,
    output logic [255:0] instruction_o,
    output logic instruction_valid_o,
    input logic [1:0] apc_operation_i,
    input logic [39:0] bus_i,
    input logic fetch_nam_i, fetch_map_i, ahead_i, take_operand_i, wrnam_i,
    input logic runtime_root_write_i, input logic [4:0] runtime_root_address_i,
    output logic [39:0] runtime_root_o,
    output logic fetch_fault_o,
    output logic [23:0] apc_o,
    output logic [15:0] dispatch_o,
    output logic [29:0] operand_o,
    input logic [15:0] debug_address_i, root_address_i,
    output logic [39:0] root_literal_o, root_type_o, root_extra_o,
    output logic debug_valid_o,
    output logic [39:0] debug_literal_o, debug_type_o, debug_root_o
);
    `include "rekursiv_control.svh"
    localparam integer CODE_BITS = $clog2(CODE_WORDS);
    localparam integer NAM_BITS = $clog2(NAM_WORDS);
    logic [255:0] control_store [0:CODE_WORDS-1];
    logic [7:0] lanes_written [0:CODE_WORDS-1];
    /* verilator lint_off UNUSEDPARAM */
    localparam NAM_STYLE = NAM_WORDS > 256 ? "block" : "distributed";
    /* verilator lint_on UNUSEDPARAM */
    (* ram_style = NAM_STYLE *) logic [31:0] nam_low [0:NAM_WORDS-1];
    (* ram_style = NAM_STYLE *) logic [7:0] nam_high [0:NAM_WORDS-1];
    object_word_t nam_q;
    logic nam_loaded;
    micro_address_t opcode_map [0:1023];
    logic [1:0] nam_valid [0:NAM_WORDS-1];
    logic [1023:0] map_valid;
    stack_address_t apc;
    logic [24:0] next_apc;
    logic [9:0] opcode;
    logic [29:0] operand, held_operand;
    logic buffered_valid;
    micro_address_t dispatch;
    // GC observes only reference-bearing fields of this complete decoded word.
    /* verilator lint_off UNUSEDSIGNAL */
    microinstruction_t inspected_word, root_word;
    /* verilator lint_on UNUSEDSIGNAL */
    object_word_t extra_roots [0:31];
    logic [63:0] roots_valid;
    logic write_control, write_nam, write_map, write_root;

    // Keep NAM on one synchronous read and one lane-enabled write port.
    wire load_nam = retire_i && wrnam_i;
    wire boot_nam = boot_write_i && write_nam;
    wire [NAM_BITS-1:0] nam_address = load_nam ? apc[NAM_BITS-1:0] : boot_address_i[NAM_BITS-1:0];
    always_ff @(posedge clk_i) begin
        if (load_nam || (boot_nam && !boot_lane_i[0]))
            nam_low[nam_address] <= load_nam ? bus_i[31:0] : boot_data_i;
        if (load_nam || (boot_nam && boot_lane_i[0]))
            nam_high[nam_address] <= load_nam ? bus_i[39:32] : boot_data_i[7:0];
    end

    // Keep the synchronous memory output free of reset and bypass muxes.
    always_ff @(posedge clk_i) begin
        if (retire_i && fetch_nam_i)
            nam_q <= {nam_high[apc[NAM_BITS-1:0]], nam_low[apc[NAM_BITS-1:0]]};
    end
    assign {opcode, operand} = nam_loaded ? nam_q : '0;

    // Invalidate both lanes alongside the control-store sweep. Supported
    // profiles have no more NAM words than control words.
    initial if (NAM_WORDS > CODE_WORDS) $error("NAM exceeds reset sweep");
    logic [CODE_BITS-1:0] clear_index;
    always_ff @(posedge clk_i) begin
        if (clearing_o)
            nam_valid[NAM_BITS'(clear_index)] <= 2'b00;
        else if (load_nam)
            nam_valid[nam_address] <= 2'b11;
        else if (boot_nam)
            nam_valid[nam_address][boot_lane_i[0]] <= 1'b1;
    end

    // Port A: fetch.
    logic [255:0] fetch_word;
    logic [7:0] fetch_lanes;
    logic fetch_in_range;
    always_ff @(posedge clk_i) begin
        fetch_word <= control_store[fetch_address_i[CODE_BITS-1:0]];
        fetch_lanes <= lanes_written[fetch_address_i[CODE_BITS-1:0]];
        fetch_in_range <= {16'b0, fetch_address_i} < CODE_WORDS;
    end
    assign instruction_o = fetch_in_range ? fetch_word : 256'b0;
    assign instruction_valid_o = fetch_in_range && &fetch_lanes && !clearing_o;

    // Port B: programming writes, then collector roots or debug reads.
    wire program_control = boot_write_i && write_control;
    wire [15:0] port_b_address = program_control ? boot_address_i :
        root_select_i ? root_address_i : debug_address_i;
    logic [255:0] port_b_word;
    logic [7:0] port_b_lanes;
    logic port_b_in_range;
    always_ff @(posedge clk_i) begin
        for (int b = 0; b < 32; b++)
            if (program_control && b / 4 == {29'b0, boot_lane_i})
                control_store[port_b_address[CODE_BITS-1:0]][8*b +: 8] <= boot_data_i[8*(b%4) +: 8];
        port_b_word <= control_store[port_b_address[CODE_BITS-1:0]];
        port_b_lanes <= lanes_written[port_b_address[CODE_BITS-1:0]];
        port_b_in_range <= {16'b0, port_b_address} < CODE_WORDS;
    end
    // Every word reads as invalid until the reset sweep has finished.
    wire port_b_valid = port_b_in_range && &port_b_lanes && !clearing_o;

    // Lane-valid bits: one write port shared by the reset sweep and programming.
    always_ff @(posedge clk_i) begin
        if (rst_i) begin
            clearing_o <= 1'b1;
            clear_index <= '0;
        end else if (clearing_o) begin
            lanes_written[clear_index] <= '0;
            clear_index <= clear_index + 1'b1;
            if (clear_index == CODE_BITS'(CODE_WORDS - 1)) clearing_o <= 1'b0;
        end else if (program_control) begin
            lanes_written[boot_address_i[CODE_BITS-1:0]] <=
                lanes_written[boot_address_i[CODE_BITS-1:0]] | (8'b1 << boot_lane_i);
        end
    end

    always_comb begin
        write_control = boot_space_i == 0 && {16'b0, boot_address_i} < CODE_WORDS;
        write_nam = boot_space_i == 1 && {16'b0, boot_address_i} < NAM_WORDS && boot_lane_i < 2;
        write_map = boot_space_i == 2 && boot_address_i < 1024 && boot_lane_i == 0;
        write_root = boot_space_i == 3 && boot_address_i < 32 && boot_lane_i < 2;
        boot_fault_o = boot_write_i && !(write_control || write_nam || write_map || write_root);

        next_apc = {1'b0, apc};
        unique case (apc_operation_i)
            APC_BUS: next_apc = {1'b0, bus_i[23:0]};
            APC_INCREMENT: next_apc = {1'b0, apc} + 1'b1;
            // STEPAPC uses an unsigned offset, as specified on book p. 150.
            APC_STEP: next_apc = {1'b0, apc} + {1'b0, bus_i[23:0]};
            default: ;
        endcase
        fetch_fault_o = next_apc[24] ||
            ((apc_operation_i == APC_BUS || apc_operation_i == APC_STEP) && bus_i[39:24] != 0);
        if (wrnam_i && {8'b0, apc} >= NAM_WORDS) fetch_fault_o = 1'b1;
        if (fetch_nam_i) begin
            if ({8'b0, apc} >= NAM_WORDS) fetch_fault_o = 1'b1;
            else if (nam_valid[apc[NAM_BITS-1:0]] != 2'b11) fetch_fault_o = 1'b1;
        end
        if (fetch_map_i && !map_valid[opcode]) fetch_fault_o = 1'b1;
    end

    always_ff @(posedge clk_i) begin
        if (rst_i) begin
            map_valid <= '0; roots_valid<='0;
            apc <= '0;
            nam_loaded <= 0;
            buffered_valid <= 0;
            held_operand <= '0;
            dispatch <= '0;
        end else begin
            // boot_write_i is gated by the top-level HALTED state. Execution and
            // programming cannot race, so an outstanding command sees stable
            // control bits without needing to duplicate the entire control word.
            if (boot_write_i) begin
                if (write_control) begin
                    // Written through port B above.
                end else if (write_nam) begin
                    // Separate port below.
                end else if(write_root) begin
                    if(boot_lane_i==0) extra_roots[boot_address_i[4:0]][31:0]<=boot_data_i;
                    else extra_roots[boot_address_i[4:0]][39:32]<=boot_data_i[7:0];
                    roots_valid[boot_address_i[4:0]*2+{31'b0,boot_lane_i[0]}]<=1;
                end else if (write_map) begin
                    opcode_map[boot_address_i[9:0]] <= boot_data_i[15:0];
                    map_valid[boot_address_i[9:0]] <= 1'b1;
                end
            end
            if (retire_i) begin
                // Explicit roots are generic tagged storage. Retire gates this
                // write together with other local effects; the collector freezes
                // mutator retirement, so registrations cannot change mid-scan.
                if (runtime_root_write_i) begin
                    extra_roots[runtime_root_address_i] <= bus_i;
                    roots_valid[runtime_root_address_i*2 +: 2] <= 2'b11;
                end
                apc <= next_apc[23:0];
                if (take_operand_i) buffered_valid <= 0;
                if (fetch_nam_i) begin
                    // The RAM output holds the newest operand. Keep the
                    // previous one visible until its handler dispatches.
                    if (!buffered_valid || take_operand_i) held_operand <= operand;
                    buffered_valid <= ahead_i;
                    nam_loaded <= 1;
                end
                if (fetch_map_i) dispatch <= opcode_map[opcode];
            end
        end
    end

    // The collector and debug reads use tagged constants embedded in microcode.
    // Raw NAM opcode words are not roots: their high bits are code. Both reads
    // come from port B, one cycle after their address.
    assign debug_valid_o = port_b_valid;
    assign inspected_word = port_b_valid ? port_b_word : 256'b0;
    assign debug_literal_o = inspected_word.immediate;
    assign debug_type_o = inspected_word.object_enable && inspected_word.check_type ?
        inspected_word.expected_type : 40'b0;
    assign root_word = inspected_word;
    assign root_literal_o=root_word.immediate;
    assign root_type_o=root_word.object_enable && root_word.check_type ? root_word.expected_type : 40'b0;
    assign root_extra_o=root_address_i<32 && roots_valid[root_address_i[4:0]*2 +: 2]==2'b11 ?
        extra_roots[root_address_i[4:0]] : 40'b0;
    // A separate read port avoids feeding the collector's D-bus-derived root
    // address back into the mutator D bus through Root selection.
    assign runtime_root_o = roots_valid[runtime_root_address_i*2 +: 2] == 2'b11 ?
        extra_roots[runtime_root_address_i] : 40'b0;
    assign debug_root_o = debug_address_i < 32 && roots_valid[debug_address_i[4:0]*2 +: 2] == 2'b11 ?
        extra_roots[debug_address_i[4:0]] : 40'b0;
    assign apc_o = apc;
    assign dispatch_o = dispatch;
    assign operand_o = buffered_valid ? held_operand : operand;
endmodule
