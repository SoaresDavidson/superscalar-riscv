// Core top: every pipeline block that exists, wired together.
//
//   fetch -> PipeFifo -> decode -> dispatch -> PRFRename -> rs_int -> alu (R)
//                                                        -> rs_int -> alu (I)
//                                                        -> rs_int -> branch_unit
//                                                        -> rs_mem -> agu -> store_buffer, load_pipe
//                                           -> retire_team (ROB) -> commit -> PRFRename
//   alu R / alu I / Branch Unit / agu / load_pipe -> completion -> PRFRename, RS wakeup, ROB
//
// Two integer pipelines (decision 18): the R one reads src1 and src2, the I
// one reads only src1 and always takes imm as the second operand, so two
// integer instructions execute in the same cycle. The rs_int picks the
// pipeline with alu_pipe_of(op, use_imm).
//
// Memory (wiki Memory.md, decision 17): store_buffer, load_buffer and
// load_pipe live here. Dispatch reserves their entries (sb_*/lb_*); the AGU
// hands a store to the store buffer and a load to the load pipe; the ROB
// commit (st_commit/ld_commit) frees them.
//
// What the core leaves as ports, for a testbench (or the future RTL):
//   - instruction memory: synchronous, one read port per slot (fetch);
//   - data memory: the data_mem ports (dmem_rd_* from load_pipe, dmem_wr_*
//     from store_buffer). Like the instruction memory, it stays outside, so
//     the synthesis can put an SRAM macro there (data_mem_sram);
//   - memory order violation: internal only. The load buffer drives
//     viol_valid/viol_age straight into the ROB, which marks the store and,
//     when the store commits, flushes everything younger and restarts Fetch
//     at the store pc + 4, with no trap (decision 17). A violation is a
//     normal event, not a failure. Testbenches read u_core.viol_valid.
//
// Flush: the ROB flush is total (it empties the pipeline at commit). Every
// block flushes on it. The FUs only know the selective flush by age, so the
// core blocks new requests during the flush instead (req_valid && !flush):
// nothing enters a FU in the flush cycle, Completion drops whatever leaves
// one in that cycle, and the FU output register empties at the edge. The
// PipeFifo also flushes on the Decode redirect (JAL): the bundles behind the
// JAL are on the wrong path.
/* verilator lint_off PINCONNECTEMPTY */
module core
  import execute_pkg::*;
  import dispatch_pkg::*;
#(
    parameter int    W        = 3,      // retire_team requires 3
    parameter xlen_t RESET_PC = '0,
    parameter int    FQ_DEPTH = 4,      // bundles in the Fetch -> Decode FIFO
    parameter bit    DEEP2    = 1'b0    // retire_team variant
) (
    input  logic                    clk,
    input  logic                    reset,   // synchronous, active high

    // Instruction memory (fetch)
    output logic [W-1:0][XLEN-1:0]  imem_addr,
    input  logic [W-1:0][31:0]      imem_rdata,

    // Data memory (data_mem ports)
    output logic                    dmem_rd_valid,
    input  logic                    dmem_rd_ready,
    output xlen_t                   dmem_rd_addr,      // aligned to 8 bytes
    input  logic                    dmem_rd_resp_valid,
    input  xlen_t                   dmem_rd_resp_data,
    output logic                    dmem_wr_valid,
    input  logic                    dmem_wr_ready,
    output xlen_t                   dmem_wr_addr,      // aligned to 8 bytes
    output xlen_t                   dmem_wr_data,      // bytes already in place
    output logic [7:0]              dmem_wr_strb,

    // Commit stream (observation)
    output logic [W-1:0]            commit_valid,
    output reg_t [W-1:0]            commit_rd,
    output tag_t [W-1:0]            commit_tag,
    output logic                    rob_empty
);

  localparam int WB_N   = 4;   // write-back buses: ALU R, Branch Unit, load, ALU I
  // PRF read ports: 0-1 ALU R, 2-3 Branch Unit, 4-5 AGU, 6 ALU I (src1 only)
  localparam int READ_N = 7;
  // ROB response ports: ALU R, Branch Unit, AGU, load, ALU I
  localparam int ROB_N  = 5;
  localparam int FQ_W   = W + W * XLEN + W * 32;   // {slot_valid, pc, inst}
  localparam int SB_CNT_W = $clog2(SB_ENTRIES + 1);
  localparam int LB_CNT_W = $clog2(LB_ENTRIES + 1);

  // ---------------------------------------------------------------------------
  // Wires
  // ---------------------------------------------------------------------------
  // fetch -> PipeFifo
  logic                        f_valid, f_ready;
  logic [W-1:0]                f_slot_valid;
  logic [W-1:0][31:0]          f_inst;
  logic [W-1:0][XLEN-1:0]      f_pc;

  // PipeFifo -> decode
  logic                        d_in_valid, d_in_ready;
  logic [FQ_W-1:0]             fq_in, fq_out;
  logic [W-1:0]                d_slot_valid;
  logic [W-1:0][31:0]          d_inst;
  logic [W-1:0][XLEN-1:0]      d_pc;

  // decode -> fetch (JAL)
  logic                        dec_redirect_valid;
  xlen_t                       dec_redirect_pc;

  // ROB -> fetch
  logic                        be_redirect_valid;
  xlen_t                       be_redirect_pc;

  // decode -> dispatch / rename
  logic                        dec_valid, dec_ready;
  uop_t [W-1:0]                dec_uop;
  logic [W-1:0][W-1:0]         dep_rs1, dep_rs2, dep_rd;

  // dispatch <-> rename
  logic                        ren_dispatch_valid, ren_dispatch_ready;
  logic [W-1:0]                ren_slot_valid, ren_writes_rd;
  logic [W-1:0][REG_W-1:0]     ren_rs1, ren_rs2, ren_rd;
  logic                        ren_rob_ready, ren_rs_ready;
  logic [W-1:0][1:0]           ren_src_ready;
  logic [W-1:0][TAG_W-1:0]     ren_src1_tag, ren_src2_tag, ren_dst_tag, ren_old_tag;

  // dispatch <-> ROB
  logic [5:0]                  rob_free;
  age_t [W-1:0]                rob_age;
  logic [W-1:0]                rob_alloc;
  rob_entry_t [W-1:0]          rob_entry;
  uop_t [W-1:0]                rob_uop;

  // dispatch -> RS
  logic [3:0]                  int_free;
  logic [W-1:0]                int_wr;
  rs_int_entry_t [W-1:0]       int_entry;
  logic [2:0]                  mem_free;
  logic [W-1:0]                mem_wr;
  rs_mem_entry_t [W-1:0]       mem_entry;

  // write-back buses
  logic [WB_N-1:0]             wb_valid;
  logic [WB_N-1:0][TAG_W-1:0]  wb_tag;
  logic [WB_N-1:0][XLEN-1:0]   wb_data;

  // PRF read ports
  logic [READ_N-1:0][TAG_W-1:0] rd_tag;
  logic [READ_N-1:0]            rd_valid;
  logic [READ_N-1:0][XLEN-1:0]  rd_data;

  // RS -> FUs
  logic                        alu_r_rs_valid, alu_r_req_ready;
  fu_req_t                     alu_r_req;
  logic                        alu_i_rs_valid, alu_i_req_ready;
  fu_req_t                     alu_i_req;
  logic                        br_req_valid, br_req_ready;     
  fu_req_t                     br_req;                         
  logic                        agu_rs_valid, agu_req_ready;
  fu_req_t                     agu_req;
  lsq_idx_t                    agu_req_lsq_idx;
  sb_ptr_t                     agu_req_color;

  // FUs -> completion
  logic                        alu_r_resp_valid, alu_r_resp_ready;
  fu_resp_t                    alu_r_resp;
  logic                        alu_i_resp_valid, alu_i_resp_ready;
  fu_resp_t                    alu_i_resp;
  logic                        br_resp_valid, br_resp_ready;   
  fu_resp_t                    br_resp;                        
  redirect_t                   br_redirect;  
  logic                        agu_resp_ready;

  // completion -> ROB
  logic [ROB_N-1:0]            rob_resp_valid;
  fu_resp_t [ROB_N-1:0]        rob_resp;

  // ROB -> rename
  tag_t [W-1:0]                commit_old_tag;

  // ROB -> fetch, Memory and every block
  logic                        flush;      // total flush
  logic [W-1:0]                st_commit, ld_commit;
  logic                        lsu_ready;

  // AGU -> Memory (side fields of the AGU response)
  logic                        agu_resp_valid, agu_is_load;
  fu_resp_t                    agu_resp;
  xlen_t                       agu_store_data;
  exec_op_t                    agu_op;
  lsq_idx_t                    agu_lsq_idx;
  sb_ptr_t                     agu_color;
  logic                        lp_agu_ready;

  // Dispatch <-> store buffer, load buffer
  logic [SB_CNT_W-1:0]         sb_free;
  sb_ptr_t                     sb_tail;
  logic [W-1:0]                sb_alloc;
  logic [LB_CNT_W-1:0]         lb_free;
  lb_ptr_t                     lb_tail;
  logic [W-1:0]                lb_alloc;

  // load_pipe -> completion
  logic                        lsu_resp_valid, lsu_resp_ready;
  fu_resp_t                    lsu_resp;

  // store buffer <-> load buffer, load pipe
  logic                        sb_ret_valid;
  sb_ptr_t                     sb_ret_idx;
  xlen_t                       fw_addr, fw_data;
  exec_op_t                    fw_op;
  sb_ptr_t                     fw_color, fw_idx;
  logic                        fw_match, fw_full;

  // load pipe -> load buffer
  logic                        ex_valid, ex_fw_match, ex_fw_full;
  lsq_idx_t                    ex_idx;
  xlen_t                       ex_addr;
  exec_op_t                    ex_op;
  sb_ptr_t                     ex_color, ex_fw_idx;
  tag_t                        ex_dst_tag;
  age_t                        ex_age;

  // load buffer -> load pipe (reissue)
  logic                        reissue_valid, reissue_ready;
  lsq_idx_t                    reissue_idx;
  xlen_t                       reissue_addr;
  exec_op_t                    reissue_op;
  sb_ptr_t                     reissue_color;
  tag_t                        reissue_dst_tag;
  age_t                        reissue_age;

  // load buffer -> ROB (memory order violation)
  logic                        viol_valid;
  age_t                        viol_age;

  // ---------------------------------------------------------------------------
  // Front end
  // ---------------------------------------------------------------------------
  fetch #(.WIDTH(W), .RESET_PC(RESET_PC)) u_fetch (
      .clk, .reset,
      .imem_addr, .imem_rdata,
      .out_valid      (f_valid),
      .out_ready      (f_ready),
      .out_slot_valid (f_slot_valid),
      .out_inst       (f_inst),
      .out_pc         (f_pc),
      .dec_redirect_valid, .dec_redirect_pc,
      .be_redirect_valid, .be_redirect_pc
  );

  assign fq_in = {f_slot_valid, f_pc, f_inst};
  assign {d_slot_valid, d_pc, d_inst} = fq_out;

  PipeFifo #(.DATA_W(FQ_W), .DEPTH(FQ_DEPTH)) u_fetch_q (
      .clk, .reset,
      .flush     (flush || dec_redirect_valid),
      .in_valid  (f_valid),
      .in_ready  (f_ready),
      .in_data   (fq_in),
      .out_valid (d_in_valid),
      .out_ready (d_in_ready),
      .out_data  (fq_out)
  );

  decode #(.WIDTH(W)) u_decode (
      .clk, .reset, .flush,
      .in_valid       (d_in_valid),
      .in_ready       (d_in_ready),
      .in_slot_valid  (d_slot_valid),
      .in_inst        (d_inst),
      .in_pc          (d_pc),
      .out_valid      (dec_valid),
      .out_ready      (dec_ready),
      .out_uop        (dec_uop),
      .out_dep_rs1    (dep_rs1),
      .out_dep_rs2    (dep_rs2),
      .out_dep_rd     (dep_rd),
      .redirect_valid (dec_redirect_valid),
      .redirect_pc    (dec_redirect_pc),
      .out_slot_kill  ()     // the killed slots already arrive with uop.valid = 0
  );

  // ---------------------------------------------------------------------------
  // Dispatch and rename
  // ---------------------------------------------------------------------------
  dispatch #(.W(W)) u_dispatch (
      .clk, .reset, .flush,
      .dec_valid, .dec_uop, .dec_ready,
      .ren_dispatch_valid, .ren_slot_valid, .ren_rs1, .ren_rs2, .ren_rd,
      .ren_writes_rd, .ren_rob_ready, .ren_rs_ready,
      .ren_dispatch_ready, .ren_src_ready, .ren_src1_tag, .ren_src2_tag,
      .ren_dst_tag, .ren_old_tag,
      .rob_free, .rob_age, .rob_alloc, .rob_entry, .rob_uop,
      .int_free, .int_wr, .int_entry,
      .mem_free, .mem_wr, .mem_entry,
      .sb_free, .sb_tail, .sb_alloc,
      .lb_free, .lb_tail, .lb_alloc
  );

  PRFRename #(.XLEN(XLEN), .ENTRIES(PRF_ENTRIES), .W(W), .WB_N(WB_N), .READ_N(READ_N)) u_rename (
      .clk, .reset, .flush,
      .dispatch_valid (ren_dispatch_valid),
      .slot_valid     (ren_slot_valid),
      .rs1            (ren_rs1),
      .rs2            (ren_rs2),
      .rd             (ren_rd),
      .writes_rd      (ren_writes_rd),
      .rs1_dep        (dep_rs1),
      .rs2_dep        (dep_rs2),
      .rd_dep         (dep_rd),
      .rob_ready      (ren_rob_ready),
      .rs_ready       (ren_rs_ready),
      .dispatch_ready (ren_dispatch_ready),
      .src_ready      (ren_src_ready),
      .src1_tag       (ren_src1_tag),
      .src2_tag       (ren_src2_tag),
      .dst_tag        (ren_dst_tag),
      .old_tag        (ren_old_tag),
      .wb_valid, .wb_tag, .wb_data,
      .read_tag       (rd_tag),
      .read_valid     (rd_valid),
      .read_data      (rd_data),
      .commit_valid, .commit_rd, .commit_tag, .commit_old_tag
  );

  // ---------------------------------------------------------------------------
  // Issue
  // ---------------------------------------------------------------------------
  rs_int #(.W(W), .WB_N(WB_N)) u_rs_int (
      .clk, .reset, .flush,
      .wr (int_wr), .wr_entry (int_entry), .free (int_free),
      .wb_valid, .wb_tag,
      .alu_r_req_valid  (alu_r_rs_valid),
      .alu_r_req_ready,
      .alu_r_req,
      .alu_r_read_tag   (rd_tag[1:0]),
      .alu_r_read_valid (rd_valid[1:0]),
      .alu_r_read_data  (rd_data[1:0]),
      .alu_i_req_valid  (alu_i_rs_valid),
      .alu_i_req_ready,
      .alu_i_req,
      .alu_i_read_tag   (rd_tag[6]),
      .alu_i_read_valid (rd_valid[6]),
      .alu_i_read_data  (rd_data[6]),
      .br_req_valid, .br_req_ready, .br_req,
      .br_read_tag    (rd_tag[3:2]),
      .br_read_valid  (rd_valid[3:2]),
      .br_read_data   (rd_data[3:2])
  );

  rs_mem #(.W(W), .WB_N(WB_N)) u_rs_mem (
      .clk, .reset, .flush,
      .wr (mem_wr), .wr_entry (mem_entry), .free (mem_free),
      .wb_valid, .wb_tag,
      .agu_req_valid  (agu_rs_valid),
      .agu_req_ready,
      .agu_req,
      .agu_req_lsq_idx, .agu_req_color,
      .agu_read_tag   (rd_tag[5:4]),
      .agu_read_valid (rd_valid[5:4]),
      .agu_read_data  (rd_data[5:4])
  );

  // ---------------------------------------------------------------------------
  // Execute. The ROB flush is total, so no request enters a FU during it and
  // flush_age is not used (see the header).
  // ---------------------------------------------------------------------------
  // R pipeline: two registers (src2, or imm when use_imm says so).
  alu #(.IMM_ONLY(1'b0)) u_alu_r (
      .clk, .reset, .flush, .flush_age ('0),
      .req_valid  (alu_r_rs_valid && !flush),
      .req_ready  (alu_r_req_ready),
      .req        (alu_r_req),
      .resp_valid (alu_r_resp_valid),
      .resp_ready (alu_r_resp_ready),
      .resp       (alu_r_resp)
  );

  // I pipeline: register and immediate. src2 arrives as 0 from the rs_int and
  // is ignored here; LUI, AUIPC and the JAL link run on this one.
  alu #(.IMM_ONLY(1'b1)) u_alu_i (
      .clk, .reset, .flush, .flush_age ('0),
      .req_valid  (alu_i_rs_valid && !flush),
      .req_ready  (alu_i_req_ready),
      .req        (alu_i_req),
      .resp_valid (alu_i_resp_valid),
      .resp_ready (alu_i_resp_ready),
      .resp       (alu_i_resp)
  );

  branch_unit u_branch_unit (
      .clk, .reset, .flush, .flush_age ('0),
      .req_valid  (br_req_valid && !flush),
      .req_ready  (br_req_ready),
      .req        (br_req),
      .resp_valid (br_resp_valid),
      .resp_ready (br_resp_ready),
      .resp       (br_resp),
      .redirect   (br_redirect)
  );

  // AGU response ready: a load waits for the load pipe; a store (and a load
  // with an exception, which load_pipe takes with agu_ready = 1) only needs
  // the completion, which is always ready.
  logic agu_ready;
  assign agu_ready = agu_resp_ready && (!agu_is_load || lp_agu_ready);

  agu u_agu (
      .clk, .reset, .flush, .flush_age ('0),
      .req_valid    (agu_rs_valid && !flush),
      .req_ready    (agu_req_ready),
      .req          (agu_req),
      .req_lsq_idx  (agu_req_lsq_idx),
      .req_color    (agu_req_color),
      .resp_valid   (agu_resp_valid),
      .resp_ready   (agu_ready),
      .resp         (agu_resp),
      .resp_is_load (agu_is_load),
      .resp_store_data (agu_store_data),
      .resp_op      (agu_op),
      .resp_lsq_idx (agu_lsq_idx),
      .resp_color   (agu_color)
  );

  // ---------------------------------------------------------------------------
  // Memory. A store goes to the store buffer (and to the load buffer's
  // violation check) in the cycle the AGU hands it over; it has no ready,
  // the reservation at dispatch holds its place. Nothing is handed over in
  // the flush cycle: the store's entry is being freed.
  // ---------------------------------------------------------------------------
  logic st_go, sx_go;
  logic  agu_exc;
  xlen_t agu_addr;
  age_t  agu_age;
  assign agu_exc  = agu_resp.exception;
  assign agu_addr = agu_resp.result;
  assign agu_age  = agu_resp.age;
  assign st_go   = agu_resp_valid && agu_ready && !agu_is_load && !flush;
  assign sx_go   = st_go && !agu_exc;

  store_buffer #(.W(W)) u_store_buffer (
      .clk, .reset, .flush,
      .sb_alloc, .sb_free, .sb_tail,
      .st_valid  (st_go),
      .st_resp   (agu_resp),
      .st_data   (agu_store_data),
      .st_op     (agu_op),
      .st_idx    (agu_lsq_idx),
      .st_commit, .lsu_ready,
      .wr_valid  (dmem_wr_valid),
      .wr_ready  (dmem_wr_ready),
      .wr_addr   (dmem_wr_addr),
      .wr_data   (dmem_wr_data),
      .wr_strb   (dmem_wr_strb),
      .ret_valid (sb_ret_valid),
      .ret_idx   (sb_ret_idx),
      .fw_addr, .fw_op, .fw_color,
      .fw_match, .fw_full, .fw_data, .fw_idx,
      .sb_empty  ()     // fence: decision 9, open
  );

  load_pipe u_load_pipe (
      .clk, .reset, .flush,
      .agu_valid   (agu_resp_valid && agu_is_load),
      .agu_ready   (lp_agu_ready),
      .agu_resp, .agu_op, .agu_lsq_idx, .agu_color,
      .reissue_valid, .reissue_ready, .reissue_idx, .reissue_addr,
      .reissue_op, .reissue_color, .reissue_dst_tag, .reissue_age,
      .fw_addr, .fw_op, .fw_color,
      .fw_match, .fw_full, .fw_data, .fw_idx,
      .ex_valid, .ex_idx, .ex_addr, .ex_op, .ex_color, .ex_dst_tag, .ex_age,
      .ex_fw_match, .ex_fw_full, .ex_fw_idx,
      .rd_valid      (dmem_rd_valid),
      .rd_ready      (dmem_rd_ready),
      .rd_addr       (dmem_rd_addr),
      .rd_resp_valid (dmem_rd_resp_valid),
      .rd_resp_data  (dmem_rd_resp_data),
      .lsu_resp_valid, .lsu_resp_ready, .lsu_resp
  );

  load_buffer #(.W(W)) u_load_buffer (
      .clk, .reset, .flush,
      .lb_alloc, .lb_free, .lb_tail,
      .ex_valid, .ex_idx, .ex_addr, .ex_op, .ex_color, .ex_dst_tag, .ex_age,
      .ex_fw_match, .ex_fw_full, .ex_fw_idx,
      .ex_done   (),    // load_pipe takes the same decision from the search
      .ret_valid (sb_ret_valid),
      .ret_idx   (sb_ret_idx),
      .reissue_valid, .reissue_ready, .reissue_idx, .reissue_addr,
      .reissue_op, .reissue_color, .reissue_dst_tag, .reissue_age,
      .sx_valid  (sx_go),
      .sx_addr   (agu_addr),
      .sx_op     (agu_op),
      .sx_age    (agu_age),
      .viol_valid,
      .viol_age,
      .ld_commit
  );

  // ---------------------------------------------------------------------------
  // Completion and ROB
  // ---------------------------------------------------------------------------
  completion u_completion (
      .clk, .reset, .flush,
      .alu_r_resp_valid, .alu_r_resp_ready, .alu_r_resp,
      .alu_i_resp_valid, .alu_i_resp_ready, .alu_i_resp,
      .br_resp_valid,  .br_resp_ready,  .br_resp,
      .agu_resp_valid, .agu_resp_ready, .agu_resp, .agu_is_load,
      .lsu_resp_valid, .lsu_resp_ready, .lsu_resp,
      .wb_valid, .wb_tag, .wb_data,
      .rob_resp_valid, .rob_resp
  );

  retire_team #(.W(W), .WB_N(ROB_N), .DEEP2(DEEP2)) u_rob (
      .clk, .reset,
      .rob_alloc, .rob_entry, .rob_uop,
      .rob_sys_kind     ('0),            // no sys_kind in uop_t yet
      .rob_free, .rob_age,
      .resp_valid       (rob_resp_valid),
      .resp             (rob_resp),
      .redirect         (br_redirect),
      .viol_valid,
      .viol_age,
      .commit_valid, .commit_rd, .commit_tag, .commit_old_tag,
      .flush,
      .be_redirect_valid, .be_redirect_pc,
      .st_commit, .ld_commit, .lsu_ready,
      .mtvec_wr_valid   (1'b0),          // no CSR instructions execute yet
      .mtvec_wr_data    ('0),
      .csr_rd_addr      ('0),
      .csr_rd_data      (),
      .csr_rd_hit       (),
      .rob_empty,
      .rob_full         (),
      .flush_busy       ()
  );

endmodule
/* verilator lint_on PINCONNECTEMPTY */
