// Reservation station INT: holds ALU and Branch Unit instructions until both
// sources are ready, then issues at most one per FU per cycle.
// Spec: docs/rs/RS.md.
//
// Entries hold tags only. At issue, the source tags of the selected entry
// drive the PRF read ports and fu_req_t.src1/src2 take the read data, in the
// same cycle.
//
// Three independent selectors, one per FU port (decision 18): the R integer
// pipeline, the I integer pipeline and the Branch Unit. The two integer
// pipelines are told apart by alu_pipe_of(op, use_imm) -- the op alone cannot
// do it, since ADD and ADDI are both ALU_ADD. The three ready sets are
// DISJOINT (every entry has exactly one destination port), so the selectors
// never contend and there is no cascade between them.
//
// The I pipeline takes its second operand from imm, so it needs ONE PRF read
// port, not two: alu_i_read_* is scalar.
module rs_int
  import execute_pkg::*;
  import dispatch_pkg::*;
#(
    parameter  int W       = 3,   // writes per cycle (bundle width)
    parameter  int ENTRIES = 8,   // RS_INT_ENTRIES
    parameter  int WB_N    = 4,   // buses: ALU R, Branch Unit, load, ALU I
    localparam int CNT_W   = $clog2(ENTRIES + 1),
    localparam int SLOT_W  = (W > 1) ? $clog2(W) : 1,  // slot index
    localparam int IDX_W   = $clog2(ENTRIES)            // entry index
) (
    input  logic clk,
    input  logic reset,
    input  logic flush,                              // empties the RS

    // Dispatch
    input  logic [W-1:0]               wr,           // int_wr
    input  rs_int_entry_t [W-1:0]      wr_entry,     // int_entry
    output logic [CNT_W-1:0]           free,         // int_free

    // Write-back buses (wakeup)
    input  logic [WB_N-1:0]            wb_valid,
    input  logic [WB_N-1:0][TAG_W-1:0] wb_tag,

    // ALU R (two registers): request and its two PRF read ports
    // (PRFRename read ports 0 and 1)
    output logic                       alu_r_req_valid,
    input  logic                       alu_r_req_ready,
    output fu_req_t                    alu_r_req,
    output logic [1:0][TAG_W-1:0]      alu_r_read_tag,
    /* verilator lint_off UNUSEDSIGNAL */
    input  logic [1:0]                 alu_r_read_valid,  // always 1 at issue, see RS.md
    /* verilator lint_on UNUSEDSIGNAL */
    input  logic [1:0][XLEN-1:0]       alu_r_read_data,

    // ALU I (register and immediate): one read port only, for src1
    // (PRFRename read port 6)
    output logic                       alu_i_req_valid,
    input  logic                       alu_i_req_ready,
    output fu_req_t                    alu_i_req,
    output logic [TAG_W-1:0]           alu_i_read_tag,
    /* verilator lint_off UNUSEDSIGNAL */
    input  logic                       alu_i_read_valid,  // always 1 at issue, see RS.md
    /* verilator lint_on UNUSEDSIGNAL */
    input  logic [XLEN-1:0]            alu_i_read_data,

    // Branch Unit: same shape (PRFRename read ports 2 and 3)
    output logic                       br_req_valid,
    input  logic                       br_req_ready,
    output fu_req_t                    br_req,
    output logic [1:0][TAG_W-1:0]      br_read_tag,
    /* verilator lint_off UNUSEDSIGNAL */
    input  logic [1:0]                 br_read_valid,   // always 1 at issue, see RS.md
    /* verilator lint_on UNUSEDSIGNAL */
    input  logic [1:0][XLEN-1:0]       br_read_data
);

  // ---------------------------------------------------------------------------
  // Entries
  // ---------------------------------------------------------------------------
  rs_int_entry_t q [ENTRIES];

  // Per-entry flags. Fields are read from a copy of q[i] (Icarus cannot read
  // q[i].field with a variable index).
  logic [ENTRIES-1:0] busy;
  logic [ENTRIES-1:0] rdy_alu_r;  // ready and bound to the R integer pipeline
  logic [ENTRIES-1:0] rdy_alu_i;  // ready and bound to the I integer pipeline
  logic [ENTRIES-1:0] rdy_br;     // ready and bound to the Branch Unit

  for (genvar i = 0; i < ENTRIES; i++) begin : g_entry
    /* verilator lint_off UNUSEDSIGNAL */
    rs_int_entry_t e;   // only busy, ready bits, op and use_imm are read here
    /* verilator lint_on UNUSEDSIGNAL */
    fu_kind_t      f;
    alu_pipe_t     pipe;
    logic          rdy;
    assign e            = q[i];
    assign busy[i]      = e.busy;
    assign f            = fu_of(e.op);
    assign pipe         = alu_pipe_of(e.op, e.use_imm);
    assign rdy          = e.busy && e.src1_ready && e.src2_ready;
    assign rdy_alu_r[i] = rdy && f == FU_ALU && pipe == ALU_PIPE_R;
    assign rdy_alu_i[i] = rdy && f == FU_ALU && pipe == ALU_PIPE_I;
    assign rdy_br[i]    = rdy && f == FU_BRANCH;
  end

  // Free entries at the start of the cycle. Entries freed by an issue in this
  // cycle are not counted until the next one.
  always_comb begin
    free = '0;
    for (int i = 0; i < ENTRIES; i++)
      if (!busy[i]) free = free + CNT_W'(1);
  end

  // ---------------------------------------------------------------------------
  // Allocation: the k-th slot with wr = 1 takes the k-th entry free at the
  // start of the cycle, counting from entry 0. `found` replaces `break`.
  // ---------------------------------------------------------------------------
  logic [ENTRIES-1:0] alloc;                  // entry i is written this cycle
  logic [SLOT_W-1:0]  alloc_slot [ENTRIES];   // source slot for entry i

  always_comb begin
    logic [ENTRIES-1:0] taken;
    logic               found;
    taken = '0;
    alloc = '0;
    for (int i = 0; i < ENTRIES; i++) alloc_slot[i] = '0;

    for (int k = 0; k < W; k++) begin
      found = 1'b0;
      if (wr[k])
        for (int i = 0; i < ENTRIES; i++)
          if (!busy[i] && !taken[i] && !found) begin
            taken[i]      = 1'b1;
            found         = 1'b1;
            alloc[i]      = 1'b1;
            alloc_slot[i] = SLOT_W'(k);
          end
    end
  end

  // Bundle entry routed to each RS entry. Meaningful only where alloc[i] = 1.
  rs_int_entry_t incoming [ENTRIES];

  for (genvar i = 0; i < ENTRIES; i++) begin : g_incoming
    assign incoming[i] = wr_entry[alloc_slot[i]];
  end

  // ---------------------------------------------------------------------------
  // Select and issue: one selector per FU port, lowest ready index first. The
  // loop runs downward so the last match (the lowest index) wins. Ready bits
  // are registered, so an entry woken in this cycle issues in the next one.
  // The three ready masks are disjoint, so the selectors are independent.
  // ---------------------------------------------------------------------------
  logic             alu_r_found, alu_i_found, br_found;
  logic [IDX_W-1:0] alu_r_idx,   alu_i_idx,   br_idx;

  always_comb begin
    alu_r_found = 1'b0;  alu_r_idx = '0;
    alu_i_found = 1'b0;  alu_i_idx = '0;
    br_found    = 1'b0;  br_idx    = '0;
    for (int i = ENTRIES - 1; i >= 0; i--) begin
      if (rdy_alu_r[i]) begin alu_r_found = 1'b1; alu_r_idx = IDX_W'(i); end
      if (rdy_alu_i[i]) begin alu_i_found = 1'b1; alu_i_idx = IDX_W'(i); end
      if (rdy_br[i])    begin br_found    = 1'b1; br_idx    = IDX_W'(i); end
    end
  end

  rs_int_entry_t sa, si, sb;   // selected entries
  assign sa = q[alu_r_idx];
  assign si = q[alu_i_idx];
  assign sb = q[br_idx];

  // Source tags and ready bits stay behind; the rest goes to the FU.
  /* verilator lint_off UNUSEDSIGNAL */
  function automatic fu_req_t make_req(rs_int_entry_t e, xlen_t v1, xlen_t v2);
    fu_req_t r;
    r             = '0;
    r.op          = e.op;
    r.src1        = v1;
    r.src2        = v2;
    r.imm         = e.imm;
    r.use_imm     = e.use_imm;
    r.pc          = e.pc;
    r.dst_tag     = e.dst_tag;
    r.wr_en       = e.wr_en;
    r.age         = e.age;
    r.pred_taken  = e.pred_taken;
    r.pred_target = e.pred_target;
    return r;
  endfunction
  /* verilator lint_on UNUSEDSIGNAL */

  assign alu_r_read_tag[0] = sa.src1_tag;
  assign alu_r_read_tag[1] = sa.src2_tag;
  assign alu_i_read_tag    = si.src1_tag;   // src2 is unused on this pipeline
  assign br_read_tag[0]    = sb.src1_tag;
  assign br_read_tag[1]    = sb.src2_tag;

  // No request during flush: the selected instruction is on the wrong path.
  assign alu_r_req_valid = alu_r_found && !flush;
  assign alu_i_req_valid = alu_i_found && !flush;
  assign br_req_valid    = br_found    && !flush;
  assign alu_r_req       = make_req(sa, alu_r_read_data[0], alu_r_read_data[1]);
  // src2 goes out as 0: the I pipeline takes its second operand from imm.
  assign alu_i_req       = make_req(si, alu_i_read_data, '0);
  assign br_req          = make_req(sb, br_read_data[0],  br_read_data[1]);

  logic alu_r_issue, alu_i_issue, br_issue;   // transfer to the FU at the next edge
  assign alu_r_issue = alu_r_req_valid && alu_r_req_ready;
  assign alu_i_issue = alu_i_req_valid && alu_i_req_ready;
  assign br_issue    = br_req_valid    && br_req_ready;

  // ---------------------------------------------------------------------------
  // Wakeup: a source becomes ready at the edge when a write-back bus carries
  // its tag. No value is copied; the write-back already wrote it to the PRF.
  // ---------------------------------------------------------------------------
  function automatic logic woke(tag_t                       t,
                                logic [WB_N-1:0]            v,
                                logic [WB_N-1:0][TAG_W-1:0] tg);
    logic r;
    r = 1'b0;
    for (int p = 0; p < WB_N; p++)
      if (v[p] && tg[p] == t) r = 1'b1;
    return r;
  endfunction

  // Sets the ready bit of every source woken this cycle; never clears one.
  function automatic rs_int_entry_t wake(rs_int_entry_t              e,
                                         logic [WB_N-1:0]            v,
                                         logic [WB_N-1:0][TAG_W-1:0] tg);
    rs_int_entry_t o;
    o = e;
    if (woke(e.src1_tag, v, tg)) o.src1_ready = 1'b1;
    if (woke(e.src2_tag, v, tg)) o.src2_ready = 1'b1;
    return o;
  endfunction

  // Candidate next values: the entry as it is (woken_q) and the entry being
  // written (woken_in), both after this cycle's wakeup.
  rs_int_entry_t woken_q  [ENTRIES];
  rs_int_entry_t woken_in [ENTRIES];

  for (genvar i = 0; i < ENTRIES; i++) begin : g_wake
    assign woken_q[i]  = wake(q[i],        wb_valid, wb_tag);
    assign woken_in[i] = wake(incoming[i], wb_valid, wb_tag);
  end

  // ---------------------------------------------------------------------------
  // State update. Reset and flush empty every entry, including a write of the
  // same cycle. Otherwise each entry is written (alloc), freed (issued) or
  // kept with its sources woken. An allocated entry was free at the start of
  // the cycle, so it is never the one being issued.
  // ---------------------------------------------------------------------------
  always_ff @(posedge clk) begin
    if (reset || flush) begin
      for (int i = 0; i < ENTRIES; i++) q[i] <= '0;
    end else begin
      for (int i = 0; i < ENTRIES; i++)
        if (alloc[i]) q[i] <= woken_in[i];
        else if ((alu_r_issue && alu_r_idx == IDX_W'(i)) ||
                 (alu_i_issue && alu_i_idx == IDX_W'(i)) ||
                 (br_issue    && br_idx    == IDX_W'(i)))
          q[i] <= '0;
        else q[i] <= woken_q[i];
    end
  end

endmodule
