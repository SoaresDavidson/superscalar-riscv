// Branch Unit: resolves the conditional branches and JALR, and compares the
// correct next PC with the one predicted by the Fetch. 1-cycle latency, same
// output register, handshake and selective flush as the ALU.
module branch_unit
  import execute_pkg::*;
(
  input  logic      clk,
  input  logic      reset,      // synchronous, active high
  input  logic      flush,      // a branch with age flush_age mispredicted
  input  age_t      flush_age,

  input  logic      req_valid,
  output logic      req_ready,
  input  fu_req_t   req,

  output logic      resp_valid,
  input  logic      resp_ready,
  output fu_resp_t  resp,

  output redirect_t redirect
);

  // Request fields read with continuous assignments: Icarus does not support
  // struct member selects inside always_comb.
  exec_op_t op;
  xlen_t    src1, src2, imm, pc;
  logic     pred_taken;
  xlen_t    pred_target;

  assign op          = req.op;
  assign src1        = req.src1;
  assign src2        = req.src2;
  assign imm         = req.imm;
  assign pc          = req.pc;
  assign pred_taken  = req.pred_taken;
  assign pred_target = req.pred_target;

  // Request field the Branch Unit does not use (ALU only)
  logic unused;
  assign unused = &{1'b0, req.use_imm};

  logic  taken;    // the branch jumps
  xlen_t target;   // where it jumps to, if it does

  always_comb begin
    target = pc + imm;

    case (op)
      BR_BEQ:  taken = (src1 == src2);
      BR_BNE:  taken = (src1 != src2);
      BR_BLT:  taken = ($signed(src1) <  $signed(src2));
      BR_BGE:  taken = ($signed(src1) >= $signed(src2) );
      BR_BLTU: taken = (src1 < src2);
      BR_BGEU: taken = (src1 >= src2);
      BR_JALR: begin
        taken = 1'b1;
        target = (src1 + imm) & ~xlen_t'(1);
      end
      default: taken = 1'b0;
    endcase
  end

  xlen_t link;
  assign link = pc + xlen_t'(4);   // next sequential PC; the JALR link value
  xlen_t actual, predicted;
  logic  misal, mispred;
  

  assign actual      = taken ? target : link;
  assign predicted   = pred_taken ? pred_target : link;
  assign misal       = taken && target[1];
  assign mispred     = (actual != predicted) && !misal;

  // Output register and handshake
  logic     valid_q;
  fu_resp_t resp_q;
  logic  mispred_q;   // the held response is a misprediction
  xlen_t actual_q;    // correct next PC of the held branch
  logic     kill_held;
  logic     accept;

  assign kill_held  = flush && valid_q && age_is_younger(resp_q.age, flush_age);
  assign resp_valid = valid_q && !kill_held;
  assign resp       = resp_q;
  assign req_ready  = !resp_valid || resp_ready;
  assign accept     = req_valid && req_ready &&
                      !(flush && age_is_younger(req.age, flush_age));

  always_ff @(posedge clk) begin
    if (reset) begin
      valid_q <= 1'b0;
    end else if (accept) begin
      valid_q          <= 1'b1;
      resp_q.result    <= misal ? target : link;
      resp_q.dst_tag   <= req.dst_tag;
      resp_q.wr_en     <= req.wr_en;
      resp_q.age       <= req.age;
      resp_q.exception <= misal;
      resp_q.cause     <= CAUSE_INST_MISALIGNED;
      mispred_q        <= mispred;
      actual_q         <= actual;
    end else if (req_ready) begin
      valid_q <= 1'b0;
    end
  end

  assign redirect.pc = actual_q;
  assign redirect.age = resp_q.age;
  assign redirect.valid = resp_valid && resp_ready && mispred_q;

endmodule
