// Load path (wiki decision 17; spec: wiki Memory.md, "Caminho do load:
// load_pipe"). Takes one load per cycle, from the AGU or reissued by the
// load buffer, searches the store buffer, reads the data memory, builds the
// result and answers the completion on lsu_resp.
//
// E1 (combinational, the cycle the load arrives): picks the source, the older
// by age when both offer a load; drives the store buffer search; decides from
// its answer:
//   no match           read the memory      accepted with rd_ready and E2 free
//   full cover         use fw_data          accepted with E2 free
//   partial cover      the load waits       accepted at once, no read, no E2
// Only in the accept cycle: ex_valid to the load buffer and ready to the
// source. Until then the source holds the load and the search repeats, so the
// search and the read request always see the same store buffer state.
//
// E2 (a register): the accepted load waiting for its data (from the memory)
// or holding it (forwarded, or a memory answer the completion did not take
// yet). One read in flight at a time: E2 stays busy until it answers.
//
// Flush: nothing is accepted, E2 empties, and a read already accepted still
// answers (the memory ignores the flush); the drop bit discards that answer
// and holds new reads until it arrives.
module load_pipe
  import execute_pkg::*;
  import memory_pkg::*;
(
    input  logic     clk,
    input  logic     reset,
    input  logic     flush,

    // AGU, with a load
    input  logic     agu_valid,
    output logic     agu_ready,
    input  fu_resp_t agu_resp,       // address in result; dst_tag, age, exception
    input  exec_op_t agu_op,
    input  lsq_idx_t agu_lsq_idx,
    input  sb_ptr_t  agu_color,

    // Reissue (load buffer)
    input  logic     reissue_valid,
    output logic     reissue_ready,
    input  ld_info_t reissue,

    // Store buffer search
    output fw_req_t  fw_req,
    input  fw_resp_t fw_resp,

    // Load buffer: the load accepted this cycle and the search answer for it
    output logic     ex_valid,
    output ld_ex_t   ex,

    // Data memory: read port
    output logic     rd_valid,
    input  logic     rd_ready,
    output xlen_t    rd_addr,        // aligned to 8 bytes
    input  logic     rd_resp_valid,
    input  xlen_t    rd_resp_data,

    // Completion
    output logic     lsu_resp_valid,
    input  logic     lsu_resp_ready,
    output fu_resp_t lsu_resp
);

  // ---------------------------------------------------------------------------
  // E1: source
  // ---------------------------------------------------------------------------
  // Fields of the AGU response, read once (Icarus: no struct field read inside
  // an always_* block).
  xlen_t agu_addr;
  tag_t  agu_tag;
  age_t  agu_age;
  logic  agu_exc;
  assign agu_addr = agu_resp.result;
  assign agu_tag  = agu_resp.dst_tag;
  assign agu_age  = agu_resp.age;
  assign agu_exc  = agu_resp.exception;

  logic unused_resp;   // fields of the AGU response the load path does not need
  assign unused_resp = &{1'b0, agu_resp.wr_en, agu_resp.cause};

  // Fields of the reissued load and of the search answer, read once.
  lsq_idx_t reissue_idx;
  xlen_t    reissue_addr;
  exec_op_t reissue_op;
  sb_ptr_t  reissue_color;
  tag_t     reissue_dst_tag;
  age_t     reissue_age;
  assign reissue_idx     = reissue.idx;
  assign reissue_addr    = reissue.addr;
  assign reissue_op      = reissue.op;
  assign reissue_color   = reissue.color;
  assign reissue_dst_tag = reissue.dst_tag;
  assign reissue_age     = reissue.age;

  logic  fw_match, fw_full;
  xlen_t fw_data;
  assign fw_match = fw_resp.match;
  assign fw_full  = fw_resp.full;
  assign fw_data  = fw_resp.data;

  logic agu_cand;       // an AGU load that takes the path (no exception)
  logic pick_reissue;   // the reissued load goes this cycle
  assign agu_cand     = agu_valid && !agu_exc;
  assign pick_reissue = reissue_valid && (!agu_cand || age_is_younger(agu_age, reissue_age));

  // The load in E1 this cycle: the reissued one or the AGU's, whichever
  // pick_reissue chose. The rest of E1 reads only these.
  logic     e1_valid;
  lsq_idx_t e1_idx;
  xlen_t    e1_addr;
  exec_op_t e1_op;
  sb_ptr_t  e1_color;
  tag_t     e1_tag;
  age_t     e1_age;
  assign e1_valid = (agu_cand || reissue_valid) && !flush;
  assign e1_idx   = pick_reissue ? reissue_idx     : agu_lsq_idx;
  assign e1_addr  = pick_reissue ? reissue_addr    : agu_addr;
  assign e1_op    = exec_op_t'(pick_reissue ? reissue_op : agu_op);
  assign e1_color = pick_reissue ? reissue_color   : agu_color;
  assign e1_tag   = pick_reissue ? reissue_dst_tag : agu_tag;
  assign e1_age   = pick_reissue ? reissue_age     : agu_age;

  assign fw_req.addr  = e1_addr;
  assign fw_req.op    = e1_op;
  assign fw_req.color = e1_color;

  // ---------------------------------------------------------------------------
  // E2 state
  // ---------------------------------------------------------------------------
  logic       e2_valid;
  logic       e2_have;   // the data is in e2_data (forwarded, or kept from the memory)
  xlen_t      e2_data;   // doubleword with the bytes in place
  exec_op_t   e2_op;
  logic [2:0] e2_off;
  tag_t       e2_tag;
  age_t       e2_age;
  logic       drop;      // a read accepted before a flush has not answered yet

  logic mem_ans;   // a memory answer for the load in E2
  assign mem_ans = rd_resp_valid && !drop;

  assign lsu_resp_valid = e2_valid && (e2_have || mem_ans) && !flush;

  logic e2_free;   // E2 can take a load at this edge
  assign e2_free = !e2_valid || (lsu_resp_valid && lsu_resp_ready);

  // ---------------------------------------------------------------------------
  // E1: decision and accept
  // ---------------------------------------------------------------------------
  logic partial, read_ok, accept;
  assign partial  = fw_match && !fw_full;
  assign read_ok  = !drop || rd_resp_valid;   // the dropped answer leaves this cycle
  assign rd_valid = e1_valid && !fw_match && e2_free && read_ok;
  assign rd_addr  = {dw_of(e1_addr), 3'b000};
  assign accept   = e1_valid && (partial || (fw_full && e2_free) || (rd_valid && rd_ready));

  assign agu_ready = (agu_valid && agu_exc) || (accept && !pick_reissue);
  assign reissue_ready  = accept && pick_reissue;

  assign ex_valid    = accept;
  assign ex.ld.idx     = e1_idx;
  assign ex.ld.addr    = e1_addr;
  assign ex.ld.op      = e1_op;
  assign ex.ld.color   = e1_color;
  assign ex.ld.dst_tag = e1_tag;
  assign ex.ld.age     = e1_age;
  assign ex.fw         = fw_resp;

  // ---------------------------------------------------------------------------
  // E2: response. A load to x0 has dst_tag 0, which the completion never
  // writes back, so wr_en is always 1 here.
  // ---------------------------------------------------------------------------
  // The extraction runs in a continuous assign: inside always_comb its
  // constant selects would trip Icarus ("sorry: constant selects").
  xlen_t word, result;
  assign word   = e2_have ? e2_data : rd_resp_data;
  assign result = load_extract(e2_op, e2_off, word);

  always_comb begin
    lsu_resp           = '0;
    lsu_resp.result    = result;
    lsu_resp.dst_tag   = e2_tag;
    lsu_resp.wr_en     = 1'b1;
    lsu_resp.age       = e2_age;
    lsu_resp.exception = 1'b0;
    lsu_resp.cause     = CAUSE_NONE;
  end

  logic [2:0] e1_off;
  assign e1_off = e1_addr[2:0];

  always_ff @(posedge clk) begin
    if (reset) begin
      e2_valid <= 1'b0;
      e2_have  <= 1'b0;
      drop     <= 1'b0;
    end else if (flush) begin
      // The read of the load in E2 has not answered: drop its answer later.
      drop     <= (drop && !rd_resp_valid) || (e2_valid && !e2_have && !rd_resp_valid);
      e2_valid <= 1'b0;
      e2_have  <= 1'b0;
    end else begin
      if (drop && rd_resp_valid) drop <= 1'b0;

      // Keep a memory answer the completion did not take.
      if (e2_valid && !e2_have && mem_ans) begin
        e2_have <= 1'b1;
        e2_data <= rd_resp_data;
      end
      if (lsu_resp_valid && lsu_resp_ready) begin
        e2_valid <= 1'b0;
        e2_have  <= 1'b0;
      end

      // A load that reads or is forwarded takes E2.
      if (accept && !partial) begin
        e2_valid <= 1'b1;
        e2_have  <= fw_full;
        e2_data  <= fw_data;
        e2_op    <= e1_op;
        e2_off   <= e1_off;
        e2_tag   <= e1_tag;
        e2_age   <= e1_age;
      end
    end
  end

endmodule
