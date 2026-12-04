// Integration testbench: the whole core (rtl/core/core.sv), Memory included,
// running a program fetched from instruction memory.
//
// The testbench plays only what the core leaves as ports:
//   - instruction memory: synchronous, one read port per slot. The main
//     program sits at RESET_PC; the trap handler at mtvec (0, the ROB reset
//     value); every other word is a NOP (ADDI x0, x0, 0), which commits
//     nothing visible.
//   - data memory: a data_mem (rtl/memory/data_mem.sv) with read latency
//     MEM_LAT, on the core's dmem_* ports. Its initial contents come from
//     mem64() below; the reference model keeps its own copy.
//   - Branch Unit: absent (br_req_ready = 0). The program has no branches.
//
// Memory order violation (decision 17): the ROB marks the store and, when it
// commits, flushes everything younger and restarts Fetch at the store pc + 4.
// Section 1b forces one; the rest of the program is written so that no other
// load overlaps an older store still without an address (see "Store then
// load" below).
//
// Program, in sections:
//   1. ALU: dependencies inside a bundle, same register as source and
//      destination, x0 as destination, a 32-bit overflow.
//  1b. A violation: an SD whose data comes at the end of a chain of ALU
//      operations, and a younger LD from the same address with its base
//      ready. The load executes first and reads the old value; when the SD
//      executes the load buffer flags it, and the SD's commit flushes and
//      refetches the LD, which then reads the stored value.
//   2. Loads of every size and sign, a load to x0, a load whose address comes
//      from another load, and ALU work that finishes before them.
//   3. A barrier: one register (x19) summing every loaded value, so it is
//      ready only after the last load of section 2 answered.
//   4. Store then load at the same address. The stores take x19; the loads
//      take their base from ALU work on x19, so the stores execute first.
//      An older slow load holds the ROB head, so the stores are still in the
//      store buffer: one load is fully covered (forwarding), another only
//      partly (it waits for the store to leave and is reissued).
//   5. The same pattern with LB_ENTRIES - 1 loads to x0 partly covered by one
//      SB: they wait in the load buffer and fill it.
//   6. A slow load that holds the ROB head, then stores of every size, more
//      than the store buffer holds.
//   7. A long ALU chain (keeps tags and ROB rows in flight, fills RS INT).
//   8. A misaligned LD. The exception makes the ROB flush and redirect Fetch
//      to mtvec. The instructions behind it, loads included, are in flight
//      when the flush comes and must never commit. The handler reads x20,
//      which one of them overwrote speculatively: rename must recover the
//      committed mapping and reuse the tags freed by the flush.
//
// Checks: the commit stream (rd and value, in program order) against a
// reference model; the number of loads and stores committed; one flush to
// mtvec and at least one violation flush, to the pc after the SD of 1b, and
// no other; nothing commits after the handler; Fetch keeps running; the
// violation was raised; the final data memory against the reference;
// and that the hazards above really happened: forwarding, a reissued load,
// back-pressure and, with MEM_LAT >= 20, full load and store buffers and a
// read in flight at the flush.
module core_tb #(
    parameter bit DEEP2   = 1'b0,
    parameter int MEM_LAT = 1     // data memory read latency, >= 1
);
  import execute_pkg::*;
  import dispatch_pkg::*;
  import memory_pkg::*;

  localparam int    W        = 3;
  localparam int    MAX_CYC  = 3000 + 100 * MEM_LAT;
  localparam xlen_t RESET_PC = 64'h0000_1000;
  localparam xlen_t MTVEC    = 64'h0;
  localparam xlen_t BASE     = 64'h0000_8000;   // data area
  localparam int    IMEM_N   = 2048;            // words: 0x0000 to 0x1FFF
  localparam int    DMEM_N   = 512;             // doublewords (data_mem default)
  localparam logic [31:0] NOP = 32'h0000_0013;

  // No `timescale in the project: time is in simulator units, so the report
  // counts cycles, never ns or MHz.
  localparam string BAR  = "=========================================================";
  localparam string LINE = "---------------------------------------------------------";

  logic clk = 1'b0, reset;
  initial forever #5 clk = ~clk;

  int cyc;
  always @(posedge clk) cyc <= reset ? 0 : cyc + 1;

  // ---------------------------------------------------------------------------
  // Core and data memory
  // ---------------------------------------------------------------------------
  logic [W-1:0][XLEN-1:0] imem_addr;
  logic [W-1:0][31:0]     imem_rdata;

  logic      br_req_valid, br_resp_ready;
  fu_req_t   br_req;

  logic       dmem_rd_valid, dmem_rd_ready, dmem_rd_resp_valid;
  xlen_t      dmem_rd_addr, dmem_rd_resp_data;
  logic       dmem_wr_valid, dmem_wr_ready;
  xlen_t      dmem_wr_addr, dmem_wr_data;
  logic [7:0] dmem_wr_strb;
  logic       mem_viol_valid;
  age_t       mem_viol_age;

  logic [W-1:0] commit_valid;
  reg_t [W-1:0] commit_rd;
  tag_t [W-1:0] commit_tag;
  logic         rob_empty;

  core #(.W(W), .RESET_PC(RESET_PC), .DEEP2(DEEP2)) u_core (
      .clk, .reset,
      .imem_addr, .imem_rdata,
      .br_req_valid, .br_req_ready (1'b0), .br_req,
      .br_resp_valid (1'b0), .br_resp_ready, .br_resp ('0),
      .br_redirect   ('0),
      .dmem_rd_valid, .dmem_rd_ready, .dmem_rd_addr,
      .dmem_rd_resp_valid, .dmem_rd_resp_data,
      .dmem_wr_valid, .dmem_wr_ready, .dmem_wr_addr, .dmem_wr_data, .dmem_wr_strb,
      .mem_viol_valid, .mem_viol_age,
      .commit_valid, .commit_rd, .commit_tag, .rob_empty
  );

  data_mem #(.LAT(MEM_LAT), .DEPTH(DMEM_N)) u_dmem (
      .clk, .reset,
      .rd_valid      (dmem_rd_valid),
      .rd_ready      (dmem_rd_ready),
      .rd_addr       (dmem_rd_addr),
      .rd_resp_valid (dmem_rd_resp_valid),
      .rd_resp_data  (dmem_rd_resp_data),
      .wr_valid      (dmem_wr_valid),
      .wr_ready      (dmem_wr_ready),
      .wr_addr       (dmem_wr_addr),
      .wr_data       (dmem_wr_data),
      .wr_strb       (dmem_wr_strb)
  );

  // ---------------------------------------------------------------------------
  // Instruction memory
  // ---------------------------------------------------------------------------
  logic [31:0] imem [IMEM_N];

  for (genvar k = 0; k < W; k++) begin : g_imem
    always @(posedge clk) imem_rdata[k] <= imem[(imem_addr[k] >> 2) % IMEM_N];
  end

  // ---------------------------------------------------------------------------
  // Data: initial contents, and the reference model's copy. The data_mem
  // index wraps at DMEM_N doublewords, and so does the reference.
  // ---------------------------------------------------------------------------
  // Low word 0x9000_xxxx and high word 0x8000_xxxx: both negative, so signed
  // loads of every size sign-extend.
  function automatic logic [63:0] mem64(logic [63:0] a);
    logic [31:0] lo;
    lo = a[31:0] & 32'hFFFF_FFF8;
    return {32'h8000_0000 | (lo + 32'd4), 32'h9000_0000 | lo};
  endfunction

  function automatic int dw_idx(xlen_t a);
    return int'((a >> 3) % DMEM_N);
  endfunction

  logic [63:0] ref_mem [DMEM_N];

  function automatic xlen_t ref_load(exec_op_t op, xlen_t a);
    return load_extract(op, a[2:0], ref_mem[dw_idx(a)]);
  endfunction

  task automatic ref_store(exec_op_t op, xlen_t a, xlen_t d);
    xlen_t      m;
    logic [7:0] bm;
    int         i;
    bm = byte_mask(a, op);
    for (int b = 0; b < 8; b++) m[8*b +: 8] = {8{bm[b]}};
    i = dw_idx(a);
    ref_mem[i] = (ref_mem[i] & ~m) | (lane(a, d) & m);
  endtask

  // ---------------------------------------------------------------------------
  // Encoders (RV64I)
  // ---------------------------------------------------------------------------
  function automatic logic [31:0] enc_i(int imm, int rs1, int f3, int rd, logic [6:0] opc);
    return {12'(imm), 5'(rs1), 3'(f3), 5'(rd), opc};
  endfunction
  function automatic logic [31:0] enc_r(logic [6:0] f7, int rs2, int rs1, int f3, int rd, logic [6:0] opc);
    return {f7, 5'(rs2), 5'(rs1), 3'(f3), 5'(rd), opc};
  endfunction
  function automatic logic [31:0] enc_s(int imm, int rs2, int rs1, int f3);
    logic [11:0] i;
    i = 12'(imm);
    return {i[11:5], 5'(rs2), 5'(rs1), 3'(f3), i[4:0], 7'h23};
  endfunction

  function automatic logic [31:0] ADDI(int rd, int rs1, int imm); return enc_i(imm, rs1, 0, rd, 7'h13); endfunction
  function automatic logic [31:0] SLLI(int rd, int rs1, int sh);  return enc_i(sh & 63, rs1, 1, rd, 7'h13); endfunction
  function automatic logic [31:0] SRLI(int rd, int rs1, int sh);  return enc_i(sh & 63, rs1, 5, rd, 7'h13); endfunction
  function automatic logic [31:0] ADD (int rd, int rs1, int rs2); return enc_r(7'h00, rs2, rs1, 0, rd, 7'h33); endfunction
  function automatic logic [31:0] SUB (int rd, int rs1, int rs2); return enc_r(7'h20, rs2, rs1, 0, rd, 7'h33); endfunction
  function automatic logic [31:0] XOR (int rd, int rs1, int rs2); return enc_r(7'h00, rs2, rs1, 4, rd, 7'h33); endfunction
  function automatic logic [31:0] OR  (int rd, int rs1, int rs2); return enc_r(7'h00, rs2, rs1, 6, rd, 7'h33); endfunction
  function automatic logic [31:0] AND (int rd, int rs1, int rs2); return enc_r(7'h00, rs2, rs1, 7, rd, 7'h33); endfunction
  function automatic logic [31:0] SLT (int rd, int rs1, int rs2); return enc_r(7'h00, rs2, rs1, 2, rd, 7'h33); endfunction
  function automatic logic [31:0] ADDW(int rd, int rs1, int rs2); return enc_r(7'h00, rs2, rs1, 0, rd, 7'h3B); endfunction
  function automatic logic [31:0] LUI (int rd, int imm20);        return {20'(imm20), 5'(rd), 7'h37}; endfunction
  function automatic logic [31:0] LB  (int rd, int rs1, int imm); return enc_i(imm, rs1, 0, rd, 7'h03); endfunction
  function automatic logic [31:0] LH  (int rd, int rs1, int imm); return enc_i(imm, rs1, 1, rd, 7'h03); endfunction
  function automatic logic [31:0] LW  (int rd, int rs1, int imm); return enc_i(imm, rs1, 2, rd, 7'h03); endfunction
  function automatic logic [31:0] LD  (int rd, int rs1, int imm); return enc_i(imm, rs1, 3, rd, 7'h03); endfunction
  function automatic logic [31:0] LBU (int rd, int rs1, int imm); return enc_i(imm, rs1, 4, rd, 7'h03); endfunction
  function automatic logic [31:0] LHU (int rd, int rs1, int imm); return enc_i(imm, rs1, 5, rd, 7'h03); endfunction
  function automatic logic [31:0] LWU (int rd, int rs1, int imm); return enc_i(imm, rs1, 6, rd, 7'h03); endfunction
  function automatic logic [31:0] SB  (int rs2, int rs1, int imm); return enc_s(imm, rs2, rs1, 0); endfunction
  function automatic logic [31:0] SH  (int rs2, int rs1, int imm); return enc_s(imm, rs2, rs1, 1); endfunction
  function automatic logic [31:0] SW  (int rs2, int rs1, int imm); return enc_s(imm, rs2, rs1, 2); endfunction
  function automatic logic [31:0] SD  (int rs2, int rs1, int imm); return enc_s(imm, rs2, rs1, 3); endfunction

  // ---------------------------------------------------------------------------
  // Programs. main: everything up to and including the misaligned LD (index
  // exc), then the wrong path. handler: at mtvec.
  // ---------------------------------------------------------------------------
  localparam int MAIN_MAX = 160;
  localparam int NHAND    = 3;
  logic [31:0] main_prog [MAIN_MAX];
  logic [31:0] hand_prog [NHAND];
  int          n_main, exc, viol_sd;

  // ---------------------------------------------------------------------------
  // Reference model: runs main up to exc (excluded), then the handler, and
  // lists every (rd, value) the commit stream must show.
  // ---------------------------------------------------------------------------
  localparam int NEXP_MAX = MAIN_MAX + NHAND;
  logic [63:0] x [32];
  int          exp_rd  [NEXP_MAX];
  logic [63:0] exp_val [NEXP_MAX];
  int          n_exp, n_st, n_ld;

  function automatic exec_op_t load_op(logic [2:0] f3);
    case (f3)
      3'd0: return AGU_LB;
      3'd1: return AGU_LH;
      3'd2: return AGU_LW;
      3'd4: return AGU_LBU;
      3'd5: return AGU_LHU;
      3'd6: return AGU_LWU;
      default: return AGU_LD;
    endcase
  endfunction

  function automatic exec_op_t store_op(logic [2:0] f3);
    case (f3)
      3'd0: return AGU_SB;
      3'd1: return AGU_SH;
      3'd2: return AGU_SW;
      default: return AGU_SD;
    endcase
  endfunction

  task automatic step(input logic [31:0] i);
    logic [63:0] v, a, b2, imm_i, imm_s;
    int rd, rs1, rs2;
    logic [6:0] opc;
    logic [2:0] f3;
    logic writes;
    opc   = i[6:0];  f3 = i[14:12];
    rd    = i[11:7]; rs1 = i[19:15]; rs2 = i[24:20];
    a     = x[rs1];  b2 = x[rs2];
    imm_i = {{52{i[31]}}, i[31:20]};
    imm_s = {{52{i[31]}}, i[31:25], i[11:7]};
    writes = 1'b1;
    v      = '0;
    case (opc)
      7'h13: case (f3)
               3'd0: v = a + imm_i;
               3'd1: v = a << i[25:20];
               3'd5: v = a >> i[25:20];
               default: $fatal(1, "referência: OP-IMM f3 %0d não modelado", f3);
             endcase
      7'h33: case ({i[30], f3})
               4'b0000: v = a + b2;
               4'b1000: v = a - b2;
               4'b0100: v = a ^ b2;
               4'b0110: v = a | b2;
               4'b0111: v = a & b2;
               4'b0010: v = ($signed(a) < $signed(b2)) ? 64'd1 : 64'd0;
               default: $fatal(1, "referência: OP não modelado");
             endcase
      7'h3B: begin logic [31:0] s; s = a[31:0] + b2[31:0]; v = {{32{s[31]}}, s}; end
      7'h37: v = {{32{i[31]}}, i[31:12], 12'h000};
      7'h03: begin n_ld++; v = ref_load(load_op(f3), a + imm_i); end
      7'h23: begin writes = 1'b0; n_st++; ref_store(store_op(f3), a + imm_s, b2); end
      default: $fatal(1, "referência: opcode %h não modelado", opc);
    endcase
    if (writes && rd != 0) begin
      x[rd] = v;
      exp_rd[n_exp]  = rd;
      exp_val[n_exp] = v;
      n_exp++;
    end
  endtask

  task automatic reference();
    for (int r = 0; r < 32; r++) x[r] = '0;
    for (int k = 0; k < DMEM_N; k++) ref_mem[k] = mem64(BASE + 64'(8 * k));
    n_exp = 0; n_st = 0; n_ld = 0;
    for (int p = 0; p < exc; p++) step(main_prog[p]);
    for (int p = 0; p < NHAND; p++) step(hand_prog[p]);
  endtask

  // ---------------------------------------------------------------------------
  // Monitors
  // ---------------------------------------------------------------------------
  logic [63:0] val_by_tag [PRF_ENTRIES];   // last value written to each tag
  int n_commit_rd, n_commit_st, n_commit_ld, n_flush, n_fwd, n_reissue;
  int n_viol, n_vflush;                    // violations raised, violation flushes
  int rd_out;                              // data memory reads in flight
  logic seen_rs_stall, seen_int_full, seen_sb_full, seen_lb_full, seen_flush_rd;

  // Sample on the falling edge, when every registered output is stable.
  always @(negedge clk) begin
    if (!reset) begin
      for (int p = 0; p < 3; p++)
        if (u_core.wb_valid[p]) val_by_tag[u_core.wb_tag[p]] = u_core.wb_data[p];

      if (mem_viol_valid) n_viol++;

      if (u_core.flush) begin
        n_flush++;
        if (u_core.be_redirect_pc === RESET_PC + 64'(4 * (viol_sd + 1))) begin
          if (n_viol == 0)
            $fatal(1, "flush de violação (ciclo %0d) sem violação antes", cyc);
          n_vflush++;
        end else begin
          if (u_core.be_redirect_pc !== MTVEC)
            $fatal(1, "flush redireciona para %h, esperado mtvec %h ou %h (SD + 4)",
                   u_core.be_redirect_pc, MTVEC, RESET_PC + 64'(4 * (viol_sd + 1)));
          if (rd_out > 0 || u_core.u_load_pipe.e2_valid) seen_flush_rd = 1'b1;
        end
      end

      for (int k = 0; k < W; k++) begin
        if (commit_valid[k]) begin
          if (n_commit_rd >= n_exp)
            $fatal(1, "commit de registrador a mais: x%0d (ciclo %0d)", commit_rd[k], cyc);
          if (commit_rd[k] !== 5'(exp_rd[n_commit_rd]))
            $fatal(1, "commit %0d: rd = x%0d, esperado x%0d",
                   n_commit_rd, commit_rd[k], exp_rd[n_commit_rd]);
          if (val_by_tag[commit_tag[k]] !== exp_val[n_commit_rd])
            $fatal(1, "commit %0d (x%0d): valor %h, esperado %h",
                   n_commit_rd, commit_rd[k], val_by_tag[commit_tag[k]],
                   exp_val[n_commit_rd]);
          n_commit_rd++;
        end
        if (u_core.st_commit[k]) n_commit_st++;
        if (u_core.ld_commit[k]) n_commit_ld++;
      end

      rd_out = rd_out + int'(dmem_rd_valid && dmem_rd_ready) - int'(dmem_rd_resp_valid);
      if (u_core.ex_valid && u_core.ex_fw_full) n_fwd++;
      if (u_core.reissue_valid && u_core.reissue_ready) n_reissue++;
      if (u_core.sb_free == '0) seen_sb_full = 1'b1;
      if (u_core.lb_free == '0) seen_lb_full = 1'b1;
      if (u_core.dec_valid && !u_core.u_dispatch.rs_ok) seen_rs_stall = 1'b1;
      if (u_core.int_free == 4'd0) seen_int_full = 1'b1;
    end
  end

  // ---------------------------------------------------------------------------
  // Program and run
  // ---------------------------------------------------------------------------
  initial begin
    int p;
    p = 0;
    // 1. ALU. Bundle 0: dependencies inside the bundle (x2 needs x1, x3 needs both).
    main_prog[p++] = ADDI(1, 0, 5);
    main_prog[p++] = ADDI(2, 1, 3);
    main_prog[p++] = ADD (3, 1, 2);
    // Same register as source and destination; x0 as destination.
    main_prog[p++] = ADDI(1, 1, 1);
    main_prog[p++] = ADDI(0, 3, 7);          // writes nothing
    main_prog[p++] = SUB (4, 3, 1);
    // Base address of the data area, and a 32-bit overflow.
    main_prog[p++] = LUI (10, 32'h00008);    // x10 = 0x8000 = BASE
    main_prog[p++] = LUI (5, 32'h7FFFF);
    main_prog[p++] = ADDW(6, 5, 5);          // wraps and sign-extends

    // 1b. Violation. x23 is ready only after eight dependent ALU operations;
    // the LD has its base (x10) and nothing to wait for, so it leaves the
    // memory RS first and reads the initial contents of BASE + 296. The SD
    // then executes and the load buffer flags the LD. Nothing else touches
    // BASE + 296.
    main_prog[p++] = ADDI(23, 0, 1);
    for (int k = 0; k < 8; k++) main_prog[p++] = ADDI(23, 23, k + 1);
    viol_sd = p;
    main_prog[p++] = SD  (23, 10, 296);
    main_prog[p++] = LD  (24, 10, 296);      // younger, executes first
    main_prog[p++] = ADD (25, 24, 23);

    // 2. Loads: every size and sign, at several positions in the doubleword.
    main_prog[p++] = LD  (11, 10, 0);
    main_prog[p++] = LD  (12, 10, 8);
    main_prog[p++] = LW  (13, 10, 4);        // high word, negative: sign-extends
    main_prog[p++] = LWU (14, 10, 4);        // same word, zero-extended
    main_prog[p++] = LH  (15, 10, 18);       // 0x9000: sign-extends
    main_prog[p++] = LHU (16, 10, 22);
    main_prog[p++] = LB  (17, 10, 27);       // 0x90
    main_prog[p++] = LBU (18, 10, 31);
    main_prog[p++] = LD  (0, 10, 32);        // load to x0: writes nothing
    // ALU work independent of the loads finishes first (out of order).
    main_prog[p++] = XOR (20, 3, 4);
    main_prog[p++] = OR  (21, 1, 2);
    main_prog[p++] = AND (22, 3, 2);
    // A load whose address comes from another load: x11 >> 60 = 8.
    main_prog[p++] = SRLI(23, 11, 60);
    main_prog[p++] = SLLI(24, 23, 3);        // 64
    main_prog[p++] = ADD (25, 10, 24);
    main_prog[p++] = LD  (26, 25, 0);        // BASE + 64
    main_prog[p++] = SLT (27, 13, 0);        // negative lw result < 0
    // 8 more loads, then LW x8 (the barrier below waits for all of them).
    for (int k = 0; k < 8; k++) main_prog[p++] = LD (7, 10, 40 + 8 * k);
    main_prog[p++] = LW  (8, 10, 100);

    // 3. Barrier: x19 needs every load above.
    main_prog[p++] = ADD (19, 11, 12);
    main_prog[p++] = ADD (19, 19, 13);
    main_prog[p++] = ADD (19, 19, 14);
    main_prog[p++] = ADD (19, 19, 15);
    main_prog[p++] = ADD (19, 19, 16);
    main_prog[p++] = ADD (19, 19, 17);
    main_prog[p++] = ADD (19, 19, 18);
    main_prog[p++] = ADD (19, 19, 26);
    main_prog[p++] = ADD (19, 19, 7);
    main_prog[p++] = ADD (19, 19, 8);

    // 4. Store then load. The stores take x19, so they are ready as soon as
    // the barrier is; the loads take their base, x25, from four ALU
    // operations on x19 (x23 = 0). The memory RS holds at most four entries,
    // so by the time x25 is ready every store here has left it: the loads
    // never execute before the stores (no violation).
    // LD x8 is older than the stores and reads elsewhere: it holds the ROB
    // head, so the stores cannot commit and leave the store buffer, and it
    // holds the load pipe's E2, so the loads behind it are accepted only when
    // it answers. The store buffer still has the stores then.
    main_prog[p++] = AND (23, 19, 0);
    main_prog[p++] = ADDI(23, 23, 0);
    main_prog[p++] = ADDI(23, 23, 0);
    main_prog[p++] = ADD (25, 10, 23);       // x25 = BASE, after x19
    main_prog[p++] = LD  (8, 25, 200);       // holds the ROB head and E2
    main_prog[p++] = SD  (19, 10, 256);      // full cover for the loads below
    main_prog[p++] = SB  (19, 10, 266);      // one byte of the doubleword at 264
    main_prog[p++] = LD  (28, 25, 256);      // forwarding: the whole SD
    main_prog[p++] = LD  (9, 25, 264);       // partial cover: waits for the SB, reissued
    main_prog[p++] = LWU (29, 25, 260);      // high word of the SD
    main_prog[p++] = ADD (28, 28, 9);

    // 5. Fill the load buffer. Same pattern, with the base taken from x28,
    // which comes from the loads above: by the time it is ready, the store
    // below has left the memory RS (the loads of section 4 are older and go
    // first). LD x8 holds E2 for MEM_LAT cycles; meanwhile the loads to x0
    // behind it are partly covered by the SB, need no read, and are accepted
    // one per cycle into the waiting state.
    main_prog[p++] = AND (24, 28, 0);
    main_prog[p++] = ADDI(24, 24, 0);
    main_prog[p++] = ADD (24, 10, 24);       // x24 = BASE, after x28
    main_prog[p++] = LD  (8, 24, 208);       // holds the ROB head and E2
    main_prog[p++] = SB  (19, 10, 275);
    for (int k = 0; k < LB_ENTRIES - 1; k++) main_prog[p++] = LD (0, 24, 272);

    // 6. Stores of every size, 14 of them, more than the store buffer holds.
    // The load buffer paces the loads of section 5, so by the time the stores
    // arrive nothing older holds the ROB head and they would commit as fast as
    // they enter, never filling the store buffer. LD x8 below reads the memory
    // (MEM_LAT cycles) and holds the ROB head while the stores enter and wait.
    // They write BASE + 128 to BASE + 191, which no load reads.
    // Dispatch takes a bundle only if every store in it gets an entry, so with
    // a small store buffer a bundle of three stores can stall with entries
    // still free, and the buffer never fills. Two NOPs after each of the first
    // four stores keep one store per bundle whatever the fetch alignment (the
    // violation flush of section 1b restarts Fetch at SD + 4 and shifts it).
    main_prog[p++] = LD  (8, 10, 216);       // holds the ROB head
    main_prog[p++] = SD  (1, 10, 128);
    main_prog[p++] = ADDI(0, 0, 0);
    main_prog[p++] = ADDI(0, 0, 0);
    main_prog[p++] = SW  (2, 10, 136);
    main_prog[p++] = ADDI(0, 0, 0);
    main_prog[p++] = ADDI(0, 0, 0);
    main_prog[p++] = SW  (3, 10, 140);
    main_prog[p++] = ADDI(0, 0, 0);
    main_prog[p++] = ADDI(0, 0, 0);
    main_prog[p++] = SH  (4, 10, 144);
    main_prog[p++] = ADDI(0, 0, 0);
    main_prog[p++] = ADDI(0, 0, 0);
    main_prog[p++] = SH  (6, 10, 150);
    main_prog[p++] = SB  (20, 10, 152);
    main_prog[p++] = SB  (21, 10, 157);
    main_prog[p++] = SD  (22, 10, 160);
    main_prog[p++] = SD  (6, 10, 168);
    main_prog[p++] = SW  (5, 10, 176);
    main_prog[p++] = SB  (3, 10, 183);
    main_prog[p++] = SH  (2, 10, 184);
    main_prog[p++] = SD  (4, 10, 128);       // overwrites the first store
    main_prog[p++] = SB  (1, 10, 191);
    if (14 <= SB_ENTRIES) $fatal(1, "section 6 has 14 stores, SB_ENTRIES = %0d: it cannot fill the store buffer", SB_ENTRIES);

    // 7. A long chain, to keep tags and ROB rows in flight.
    main_prog[p++] = ADD (30, 28, 19);
    main_prog[p++] = ADDI(30, 30, 1);
    main_prog[p++] = ADDI(30, 30, 2);
    main_prog[p++] = ADDI(30, 30, 3);
    main_prog[p++] = ADD (29, 30, 27);
    main_prog[p++] = SUB (30, 29, 6);
    main_prog[p++] = ADDI(1, 1, 10);
    main_prog[p++] = ADDI(2, 2, 20);
    main_prog[p++] = ADDI(3, 3, 30);
    main_prog[p++] = ADD (31, 1, 2);
    main_prog[p++] = ADD (31, 31, 3);
    main_prog[p++] = XOR (31, 31, 30);

    // 8. The exception: an 8-byte load from an address that is a multiple of 4.
    exc = p;
    main_prog[p++] = LD  (9, 10, 4);
    // Wrong path: in flight when the flush comes, must never commit. Loads
    // that read the data memory, so a read is in flight at the flush.
    main_prog[p++] = ADDI(20, 0, 1);         // overwrites x20 speculatively
    main_prog[p++] = ADDI(21, 0, 2);
    for (int k = 0; k < 6; k++) main_prog[p++] = LD (22, 10, 8 * k);
    main_prog[p++] = ADD (9, 20, 21);
    n_main = p;
    if (n_main > MAIN_MAX) $fatal(1, "programa principal com %0d instruções, MAIN_MAX = %0d", n_main, MAIN_MAX);

    // Trap handler at mtvec: reads the committed x20, not the wrong-path one.
    hand_prog[0] = ADDI(9, 0, 12'h077);
    hand_prog[1] = ADDI(20, 20, 5);
    hand_prog[2] = ADD (21, 20, 9);

    for (int a = 0; a < IMEM_N; a++) imem[a] = NOP;
    for (int k = 0; k < n_main; k++) imem[(RESET_PC >> 2) + k] = main_prog[k];
    for (int k = 0; k < NHAND; k++) imem[(MTVEC >> 2) + k] = hand_prog[k];

    reference();

    n_commit_rd = 0; n_commit_st = 0; n_commit_ld = 0; n_flush = 0;
    n_fwd = 0; n_reissue = 0; rd_out = 0; n_viol = 0; n_vflush = 0;
    seen_rs_stall = 1'b0; seen_int_full = 1'b0;
    seen_sb_full = 1'b0; seen_lb_full = 1'b0; seen_flush_rd = 1'b0;

    $display("");
    $display("%s", BAR);
    $display(" Testbench core  -  DEEP2 = %0d, MEM_LAT = %0d, W = %0d", DEEP2, MEM_LAT, W);
    $display("%s", BAR);
    $display("    programa: %0d instruções, LD desalinhado no índice %0d; handler: %0d",
             n_main, exc, NHAND);
    $display("    esperado: %0d commits de registrador, %0d loads, %0d stores, 1 flush para mtvec e os de violação",
             n_exp, n_ld, n_st);

    reset = 1'b1;
    repeat (2) @(posedge clk);
    // After data_mem's own initial block, which clears the array at time 0.
    for (int k = 0; k < DMEM_N; k++) u_dmem.mem[k] = mem64(BASE + 64'(8 * k));
    #1 reset = 1'b0;

    while (n_commit_rd < n_exp && cyc < MAX_CYC) @(posedge clk);
    if (n_commit_rd < n_exp)
      $fatal(1, "timeout: %0d de %0d commits de registrador em %0d ciclos",
             n_commit_rd, n_exp, cyc);
    // The handler is followed by NOPs: nothing else may commit. The store
    // buffer drains in the meantime.
    repeat (40) @(posedge clk);
    while (!u_core.u_store_buffer.sb_empty && cyc < MAX_CYC) @(posedge clk);
    @(negedge clk);

    if (n_commit_rd !== n_exp)
      $fatal(1, "%0d commits de registrador, esperado %0d", n_commit_rd, n_exp);
    if (n_viol < 1)    $fatal(1, "nenhuma violação de ordem de memória: a seção 1b não a provocou");
    if (n_vflush < 1)  $fatal(1, "nenhum flush de violação");
    if (n_flush !== 1 + n_vflush)
      $fatal(1, "%0d flushes, esperado 1 para mtvec e %0d de violação", n_flush, n_vflush);
    if (n_commit_st !== n_st)
      $fatal(1, "%0d stores com commit, esperado %0d", n_commit_st, n_st);
    if (n_commit_ld !== n_ld)
      $fatal(1, "%0d loads com commit, esperado %0d", n_commit_ld, n_ld);
    if (!u_core.u_store_buffer.sb_empty)
      $fatal(1, "o store buffer não esvaziou em %0d ciclos", MAX_CYC);
    for (int k = 0; k < DMEM_N; k++)
      if (u_dmem.mem[k] !== ref_mem[k])
        $fatal(1, "memória de dados em %h: %h, esperado %h",
               BASE + 64'(8 * k), u_dmem.mem[k], ref_mem[k]);
    // NOPs keep flowing behind the handler, so the RS and the ROB are never
    // empty at a fixed instant; check instead that the core kept running.
    if (imem_addr[0] <= MTVEC + 64'(4 * NHAND))
      $fatal(1, "fetch parado em %h depois do handler", imem_addr[0]);
    if (!seen_rs_stall)  $fatal(1, "a RS nunca recusou um bundle: back-pressure não exercitado");
    if (!seen_int_full)  $fatal(1, "a RS INT nunca encheu");
    if (n_fwd < 2)       $fatal(1, "%0d loads com forwarding, esperado ao menos 2", n_fwd);
    if (n_reissue < 1)   $fatal(1, "nenhum load reemitido: a cobertura parcial não esperou o store");
    // Sections 5 and 6 fill the buffers while LD x8 waits MEM_LAT cycles for
    // the memory: one waiting load enters per cycle, so it takes a slow
    // memory. The read cut by the flush also needs one, since a fast read
    // answers before the misaligned LD reaches the ROB head.
    if (MEM_LAT >= 20) begin
      if (!seen_lb_full)  $fatal(1, "o load buffer nunca encheu");
      if (!seen_sb_full)  $fatal(1, "o store buffer nunca encheu");
      if (!seen_flush_rd) $fatal(1, "nenhum load em voo no flush");
    end

    $display("");
    $display("%s", LINE);
    $display("  commits de registrador : %0d de %0d", n_commit_rd, n_exp);
    $display("  loads com commit       : %0d de %0d", n_commit_ld, n_ld);
    $display("  stores com commit      : %0d de %0d", n_commit_st, n_st);
    $display("  flushes                : %0d (%0d de violação, %0d violações)", n_flush, n_vflush, n_viol);
    $display("  forwarding / reemissão : %0d / %0d", n_fwd, n_reissue);
    $display("  buffers cheios         : load %0d, store %0d; leitura em voo no flush: %0d",
             seen_lb_full, seen_sb_full, seen_flush_rd);
    $display("  memória de dados       : igual à referência");
    $display("  ciclos                 : %0d", cyc);
    $display("  RESULTADO              : TODAS AS CONFERÊNCIAS OK");
    $display("%s", LINE);
    $display("");
    $display("PASS core_tb DEEP2=%0d MEM_LAT=%0d: %0d commits de registrador (%0d loads, %0d stores), %0d flushes (%0d de violação), %0d ciclos",
             DEEP2, MEM_LAT, n_exp, n_ld, n_st, n_flush, n_vflush, cyc);
    $finish;
  end

endmodule
