// Self-checking test for the functions in execute_pkg.
module execute_pkg_tb;
  import execute_pkg::*;

  integer errors = 0;

  task automatic check(input logic cond, input string msg);
    if (!cond) begin
      $display("FAIL: %s", msg);
      errors++;
    end
  endtask

  initial begin
    // --- fu_of: every op maps to the right FU ---
    check(fu_of(ALU_ADD)    == FU_ALU,    "ALU_ADD -> FU_ALU");
    check(fu_of(ALU_AUIPC)  == FU_ALU,    "ALU_AUIPC -> FU_ALU");
    check(fu_of(ALU_PC4)    == FU_ALU,    "ALU_PC4 -> FU_ALU");
    check(fu_of(ALU_ADDW)   == FU_ALU,    "ALU_ADDW -> FU_ALU");
    check(fu_of(AGU_LD)     == FU_AGU,    "AGU_LD -> FU_AGU");
    check(fu_of(OP_NONE)    == FU_NONE,   "OP_NONE -> FU_NONE");
    check( is_load(AGU_LD)  && is_load(AGU_LBU), "loads are loads");
    check(!is_load(AGU_SD)  && !is_load(ALU_ADD), "stores/ALU are not loads");
    check(fu_of(BR_BEQ)     == FU_BRANCH, "BR_BEQ -> FU_BRANCH");
    check(fu_of(BR_JALR)    == FU_BRANCH, "BR_JALR -> FU_BRANCH");
    check(fu_of(AGU_LB)     == FU_AGU,    "AGU_LB -> FU_AGU");
    check(fu_of(AGU_SW)     == FU_AGU,    "AGU_SW -> FU_AGU");
    check(fu_of(exec_op_t'(6'd63)) == FU_NONE, "unknown op -> FU_NONE");
    check(fu_of(exec_op_t'(6'd48)) == FU_NONE, "old MUL encoding -> FU_NONE");

    // --- alu_pipe_of: which integer pipeline runs an ALU op (decision 18) ---
    // Every two-register form with use_imm = 0 goes to the R pipeline, and the
    // same op with use_imm = 1 goes to the I pipeline.
    check(alu_pipe_of(ALU_ADD,  1'b0) == ALU_PIPE_R, "ADD -> R");
    check(alu_pipe_of(ALU_ADD,  1'b1) == ALU_PIPE_I, "ADDI -> I");
    check(alu_pipe_of(ALU_SUB,  1'b0) == ALU_PIPE_R, "SUB -> R");
    check(alu_pipe_of(ALU_AND,  1'b0) == ALU_PIPE_R, "AND -> R");
    check(alu_pipe_of(ALU_AND,  1'b1) == ALU_PIPE_I, "ANDI -> I");
    check(alu_pipe_of(ALU_OR,   1'b0) == ALU_PIPE_R, "OR -> R");
    check(alu_pipe_of(ALU_OR,   1'b1) == ALU_PIPE_I, "ORI -> I");
    check(alu_pipe_of(ALU_XOR,  1'b0) == ALU_PIPE_R, "XOR -> R");
    check(alu_pipe_of(ALU_XOR,  1'b1) == ALU_PIPE_I, "XORI -> I");
    check(alu_pipe_of(ALU_SLT,  1'b0) == ALU_PIPE_R, "SLT -> R");
    check(alu_pipe_of(ALU_SLT,  1'b1) == ALU_PIPE_I, "SLTI -> I");
    check(alu_pipe_of(ALU_SLTU, 1'b0) == ALU_PIPE_R, "SLTU -> R");
    check(alu_pipe_of(ALU_SLTU, 1'b1) == ALU_PIPE_I, "SLTIU -> I");
    check(alu_pipe_of(ALU_SLL,  1'b0) == ALU_PIPE_R, "SLL -> R");
    check(alu_pipe_of(ALU_SLL,  1'b1) == ALU_PIPE_I, "SLLI -> I");
    check(alu_pipe_of(ALU_SRL,  1'b0) == ALU_PIPE_R, "SRL -> R");
    check(alu_pipe_of(ALU_SRL,  1'b1) == ALU_PIPE_I, "SRLI -> I");
    check(alu_pipe_of(ALU_SRA,  1'b0) == ALU_PIPE_R, "SRA -> R");
    check(alu_pipe_of(ALU_SRA,  1'b1) == ALU_PIPE_I, "SRAI -> I");
    check(alu_pipe_of(ALU_ADDW, 1'b0) == ALU_PIPE_R, "ADDW -> R");
    check(alu_pipe_of(ALU_ADDW, 1'b1) == ALU_PIPE_I, "ADDIW -> I");
    check(alu_pipe_of(ALU_SUBW, 1'b0) == ALU_PIPE_R, "SUBW -> R");
    check(alu_pipe_of(ALU_SLLW, 1'b0) == ALU_PIPE_R, "SLLW -> R");
    check(alu_pipe_of(ALU_SLLW, 1'b1) == ALU_PIPE_I, "SLLIW -> I");
    check(alu_pipe_of(ALU_SRLW, 1'b0) == ALU_PIPE_R, "SRLW -> R");
    check(alu_pipe_of(ALU_SRLW, 1'b1) == ALU_PIPE_I, "SRLIW -> I");
    check(alu_pipe_of(ALU_SRAW, 1'b0) == ALU_PIPE_R, "SRAW -> R");
    check(alu_pipe_of(ALU_SRAW, 1'b1) == ALU_PIPE_I, "SRAIW -> I");

    // The three that read no register go to the I pipeline whatever use_imm
    // says. ALU_PC4 is the one that matters: Decode leaves its use_imm at 0.
    check(alu_pipe_of(ALU_LUI,   1'b1) == ALU_PIPE_I, "LUI -> I");
    check(alu_pipe_of(ALU_LUI,   1'b0) == ALU_PIPE_I, "LUI -> I even with use_imm=0");
    check(alu_pipe_of(ALU_AUIPC, 1'b1) == ALU_PIPE_I, "AUIPC -> I");
    check(alu_pipe_of(ALU_AUIPC, 1'b0) == ALU_PIPE_I, "AUIPC -> I even with use_imm=0");
    check(alu_pipe_of(ALU_PC4,   1'b0) == ALU_PIPE_I, "JAL link -> I with use_imm=0");
    check(alu_pipe_of(ALU_PC4,   1'b1) == ALU_PIPE_I, "JAL link -> I");

    // --- age_is_younger: plain ordering ---
    check( age_is_younger(8'd5,  8'd3), "5 is younger than 3");
    check(!age_is_younger(8'd3,  8'd5), "3 is not younger than 5");
    check(!age_is_younger(8'd7,  8'd7), "an age is not younger than itself");

    // --- age_is_younger: wraparound ---
    check( age_is_younger(8'd2,   8'd250), "2 is younger than 250 after wrap");
    check(!age_is_younger(8'd250, 8'd2),   "250 is older than 2 after wrap");
    check( age_is_younger(8'd0,   8'd255), "0 is younger than 255 after wrap");

    if (errors == 0) $display("PASS");
    else $fatal(1, "%0d check(s) failed", errors);
    $finish;
  end
endmodule
