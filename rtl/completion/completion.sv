// Completion: takes the responses of the five result sources (ALU R, ALU I,
// Branch Unit, AGU, load data from Memory) and, in the same cycle:
//   - drives the register write-back buses (PRFRename wb_*, RS wakeup), one
//     per source that writes a register: ALU R, Branch Unit, load, ALU I;
//   - drives the ROB response ports (retire_team resp_valid/resp), one per
//     source that finishes an instruction: ALU R, Branch Unit, AGU, load,
//     ALU I.
// The two integer pipelines (decision 18) each get their OWN write-back bus
// and ROB port, appended at the end so the existing indices do not move.
// Sharing would cap both at one completion per cycle between them, which is
// exactly what splitting the ALU set out to remove -- unlike the AGU, a
// 1-cycle ALU has a result to retire every cycle, so there is nothing rare
// to arbitrate.
// Wiring table: rtl/issue/README.md. Spec: docs/completion/Completion.md.

// STATUS: v1. agu_is_load comes from the agu resp_is_load output (Completion.md, item 1).
// Unused on purpose: clk and reset (Completion is combinational; every block
// takes them).
module completion
  import execute_pkg::*;
#(
    localparam int WB_N  = 4, // write-back buses: ALU R, Branch Unit, load, ALU I
    localparam int ROB_N = 5 // ROB ports: ALU R, Branch Unit, AGU, load, ALU I
) (
    input  logic clk,
    input  logic reset,
    input  logic flush, // total flush from the ROB

    // Result sources (resp_valid / resp_ready / resp of each one)
    input  logic alu_r_resp_valid,
    output logic alu_r_resp_ready,
    input  fu_resp_t alu_r_resp,

    input  logic alu_i_resp_valid,
    output logic alu_i_resp_ready,
    input  fu_resp_t alu_i_resp,

    input  logic br_resp_valid,
    output logic br_resp_ready,
    input  fu_resp_t br_resp,

    input  logic agu_resp_valid,
    output logic agu_resp_ready,
    input  fu_resp_t agu_resp,
    input  logic agu_is_load, // the AGU response is a load (valid with agu_resp_valid)

    input  logic lsu_resp_valid, // load data back from Memory
    output logic lsu_resp_ready,
    input  fu_resp_t lsu_resp,

    // Register write-back: PRFRename wb_* and RS wb_*
    output logic [WB_N-1:0] wb_valid,
    output tag_t [WB_N-1:0] wb_tag, // meaningful only with wb_valid
    output xlen_t [WB_N-1:0] wb_data, // meaningful only with wb_valid

    // ROB responses: retire_team resp_valid / resp
    output logic [ROB_N-1:0] rob_resp_valid,
    output fu_resp_t [ROB_N-1:0] rob_resp
);

  logic unused;
  assign unused = &{1'b0, clk, reset};

  // Always ready: PRFRename has no wb_ready, the ROB has no ready either, and
  // every source has its own bus. A response is consumed in the cycle it is
  // valid, also during a flush (when it is dropped).
  assign alu_r_resp_ready = 1'b1;
  assign alu_i_resp_ready = 1'b1;
  assign br_resp_ready    = 1'b1;
  assign agu_resp_ready   = 1'b1;
  assign lsu_resp_ready   = 1'b1;

  // Register write-back: bus 0 ALU R, bus 1 Branch Unit, bus 2 load,
  // bus 3 ALU I.
  // The AGU has no bus: its result is an address, not a register value.
  logic [WB_N-1:0] wsrc_valid;
  fu_resp_t [WB_N-1:0] wsrc;

  assign wsrc_valid[0] = alu_r_resp_valid;
  assign wsrc[0] = alu_r_resp;
  assign wsrc_valid[1] = br_resp_valid;
  assign wsrc[1] = br_resp;
  assign wsrc_valid[2] = lsu_resp_valid;
  assign wsrc[2] = lsu_resp;
  assign wsrc_valid[3] = alu_i_resp_valid;
  assign wsrc[3] = alu_i_resp;

  for (genvar p = 0; p < WB_N; p++) begin : g_wb
    // Never read wsrc[p].field (Icarus, AGENTS.md): copy the element first.
    fu_resp_t r;
    logic     unused_r;
    assign r        = wsrc[p];
    assign unused_r = &{1'b0, r.age, r.cause};   // only the ROB needs these

    // Only a real destination writes and wakes up dependents: not a branch or
    // a store (wr_en = 0), not tag 0 (x0, never allocated), not an
    // instruction that raised an exception.
    assign wb_valid[p] = wsrc_valid[p] && !flush && r.wr_en && (r.dst_tag != '0) && !r.exception;
    assign wb_tag[p] = r.dst_tag;
    assign wb_data[p] = r.result;
  end

  // ROB responses: port 0 ALU R, 1 Branch Unit, 2 AGU, 3 load, 4 ALU I.
  // The AGU answers only for stores and for exceptions. A load without an
  // exception finishes on port 3, when its data arrives: answering on port 2
  // would let the ROB commit the load before its register has a value.
  // Ports 1, 2 and 3 are bound to their role inside retire_team (the branch
  // redirect and the exception ports), so the new one is appended as 4, which
  // behaves like port 0: plain completion, never an exception.
  logic [ROB_N-1:0] rsrc_valid;

  assign rsrc_valid[0] = alu_r_resp_valid;
  assign rsrc_valid[1] = br_resp_valid;
  assign rsrc_valid[2] = agu_resp_valid && (!agu_is_load || agu_resp.exception);
  assign rsrc_valid[3] = lsu_resp_valid;
  assign rsrc_valid[4] = alu_i_resp_valid;

  assign rob_resp_valid = flush ? '0 : rsrc_valid;

  assign rob_resp[0] = alu_r_resp;
  assign rob_resp[1] = br_resp;
  assign rob_resp[2] = agu_resp;
  assign rob_resp[3] = lsu_resp;
  assign rob_resp[4] = alu_i_resp;

endmodule
