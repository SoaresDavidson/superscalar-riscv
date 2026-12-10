// Unit testbench for load_pipe, wired to a real data_mem. Spec: wiki
// Memory.md, "Caminho do load: load_pipe".
//
// Same scheme as store_buffer_tb: drive inputs 1 time unit after the edge,
// check the outputs of the current cycle, tick() to cross an edge.
//
// The testbench plays the neighbours of the load_pipe:
//   AGU (load)    : agu_valid / agu_resp / agu_op / agu_lsq_idx / agu_color,
//                   held until agu_ready (back-pressure).
//   Load buffer   : reissue_* (reissue), and watches ex_*.
//   Store buffer  : answers the search with fw_match / fw_full / fw_data /
//                   fw_idx, set by each case.
//   Completion    : lsu_resp_ready (1 unless a case says so).
// The data memory is the real data_mem; its contents are preloaded through
// the hierarchy and its write port stays idle.
//
// MODE picks the memory latency and how often rd_ready drops, as in
// data_mem_tb: every case must give the same result in every mode.
//   MODE = 0: LAT = 1, rd_ready always 1
//   MODE = 1: LAT = 3, rd_ready always 1
//   MODE = 2: LAT = 2, rd_ready drops in about 30% of the cycles
//
// Cases:
//   P1  reset                          P7  response held with lsu_resp_ready = 0
//   P2  every size and sign in every   P8  one load per cycle (LAT = 1)
//       position of the doubleword     P9  flush with a read in flight
//   P3  forwarding (fw_full)           P10 flush with a load waiting in E2
//   P4  partial cover: the load waits  P11 reissue alone
//   P5  reissue and AGU load in the
//       same cycle: the older goes
//   P6  AGU load with an exception
module load_pipe_tb;
  import execute_pkg::*;
  import memory_pkg::*;

  parameter int MODE = 0;

  localparam int LAT       = (MODE == 1) ? 3 : (MODE == 2) ? 2 : 1;
  localparam int STALL_PCT = (MODE == 2) ? 30 : 0;

  // ---------------------------------------------------------------------------
  // DUT ports
  // ---------------------------------------------------------------------------
  logic clk = 1'b0, reset, flush;

  logic      agu_valid, agu_ready;
  fu_resp_t  agu_resp;
  exec_op_t  agu_op;
  lsq_idx_t  agu_lsq_idx;
  sb_ptr_t   agu_color;

  logic      reissue_valid, reissue_ready;
  lsq_idx_t  reissue_idx;
  xlen_t     reissue_addr;
  exec_op_t  reissue_op;
  sb_ptr_t   reissue_color;
  tag_t      reissue_dst_tag;
  age_t      reissue_age;

  xlen_t     fw_addr;
  exec_op_t  fw_op;
  sb_ptr_t   fw_color;
  logic      fw_match, fw_full;
  xlen_t     fw_data;
  sb_ptr_t   fw_idx;

  logic      ex_valid;
  lsq_idx_t  ex_idx;
  xlen_t     ex_addr;
  exec_op_t  ex_op;
  sb_ptr_t   ex_color;
  tag_t      ex_dst_tag;
  age_t      ex_age;
  logic      ex_fw_match, ex_fw_full;
  sb_ptr_t   ex_fw_idx;

  logic      rd_valid, rd_ready;
  xlen_t     rd_addr;
  logic      rd_resp_valid;
  xlen_t     rd_resp_data;

  logic      lsu_resp_valid, lsu_resp_ready;
  fu_resp_t  lsu_resp;

  // data_mem write port: idle
  logic       wr_valid = 1'b0, wr_ready;
  dmem_wr_t   wr = '0;

  // Struct ports of the DUT, packed from and unpacked to the flat signals the
  // cases drive and check.
  ld_info_t  reissue;
  fw_req_t   fw_req;
  fw_resp_t  fw_resp;
  ld_ex_t    ex;
  assign reissue.idx     = reissue_idx;
  assign reissue.addr    = reissue_addr;
  assign reissue.op      = reissue_op;
  assign reissue.color   = reissue_color;
  assign reissue.dst_tag = reissue_dst_tag;
  assign reissue.age     = reissue_age;
  assign fw_addr         = fw_req.addr;
  assign fw_op           = fw_req.op;
  assign fw_color        = fw_req.color;
  assign fw_resp.match   = fw_match;
  assign fw_resp.full    = fw_full;
  assign fw_resp.data    = fw_data;
  assign fw_resp.idx     = fw_idx;
  assign ex_idx          = ex.ld.idx;
  assign ex_addr         = ex.ld.addr;
  assign ex_op           = ex.ld.op;
  assign ex_color        = ex.ld.color;
  assign ex_dst_tag      = ex.ld.dst_tag;
  assign ex_age          = ex.ld.age;
  assign ex_fw_match     = ex.fw.match;
  assign ex_fw_full      = ex.fw.full;
  assign ex_fw_idx       = ex.fw.idx;

  initial forever #5 clk = ~clk;

  load_pipe dut (
      .clk, .reset, .flush,
      .agu_valid, .agu_ready, .agu_resp, .agu_op, .agu_lsq_idx, .agu_color,
      .reissue_valid, .reissue_ready, .reissue,
      .fw_req, .fw_resp,
      .ex_valid, .ex,
      .rd_valid, .rd_ready, .rd_addr, .rd_resp_valid, .rd_resp_data,
      .lsu_resp_valid, .lsu_resp_ready, .lsu_resp
  );
`ifdef USE_SDF  // N3: delays of the LibreLane netlist (make test LEVEL=3)
  initial $sdf_annotate(`SDF_FILE, dut, , "sdf_annotate.log", "MAXIMUM");
`endif

`ifdef USE_SDF
  // N3: the memory answers 10 ns after the edge (#0.1 at the 100 ns unit of
  // the gate-level run), the input delay the STA assumes. Changing the DUT's
  // inputs at the edge itself would beat the clock to its flops, which gets
  // there later through the clock tree: a hold violation of the testbench,
  // not of the circuit.
  logic  mem_rd_ready, mem_rd_resp_valid;
  xlen_t mem_rd_resp_data;
  assign #0.1 rd_ready      = mem_rd_ready;
  assign #0.1 rd_resp_valid = mem_rd_resp_valid;
  assign #0.1 rd_resp_data  = mem_rd_resp_data;
  data_mem #(.LAT(LAT), .STALL_PCT(STALL_PCT)) u_mem (
      .clk, .reset,
      .rd_valid, .rd_ready(mem_rd_ready), .rd_addr,
      .rd_resp_valid(mem_rd_resp_valid), .rd_resp_data(mem_rd_resp_data),
      .wr_valid, .wr_ready, .wr
  );
`else
  data_mem #(.LAT(LAT), .STALL_PCT(STALL_PCT)) u_mem (
      .clk, .reset,
      .rd_valid, .rd_ready, .rd_addr, .rd_resp_valid, .rd_resp_data,
      .wr_valid, .wr_ready, .wr
  );
`endif

  // ---------------------------------------------------------------------------
  // Checking
  // ---------------------------------------------------------------------------
  string cur;
  int    checks;

  task automatic chk(logic cond, string msg);
    checks++;
    if (cond !== 1'b1) $fatal(1, "[%s] %s", cur, msg);
  endtask

  task automatic tick();
    @(posedge clk);
    #1;
  endtask

  task automatic settle();
    #1;
  endtask

  // The memory word at a byte address (doubleword index = addr[11:3]).
  task automatic preload(xlen_t a, xlen_t d);
    u_mem.mem[a[11:3]] = d;
  endtask

  // Expected load result from a doubleword, written independently of the
  // RTL: bytes picked one by one, then extended.
  function automatic xlen_t expect_load(exec_op_t op, xlen_t a, xlen_t word);
    int     n, off;
    logic   sgn;
    xlen_t  r;
    logic [7:0] b;
    case (op)
      AGU_LB:  begin n = 1; sgn = 1'b1; end
      AGU_LBU: begin n = 1; sgn = 1'b0; end
      AGU_LH:  begin n = 2; sgn = 1'b1; end
      AGU_LHU: begin n = 2; sgn = 1'b0; end
      AGU_LW:  begin n = 4; sgn = 1'b1; end
      AGU_LWU: begin n = 4; sgn = 1'b0; end
      default: begin n = 8; sgn = 1'b0; end
    endcase
    off = int'(a[2:0]);
    r   = '0;
    for (int i = 0; i < n; i++) begin
      b = word[8 * (off + i) +: 8];
      r[8 * i +: 8] = b;
    end
    if (sgn && r[8 * n - 1])
      for (int i = 8 * n; i < 64; i++) r[i] = 1'b1;
    return r;
  endfunction

  // ---------------------------------------------------------------------------
  // Neighbours
  // ---------------------------------------------------------------------------
  task automatic idle();
    flush          = 1'b0;
    agu_valid      = 1'b0;
    agu_resp       = '0;
    agu_op         = AGU_LD;
    agu_lsq_idx    = '0;
    agu_color      = '0;
    reissue_valid       = 1'b0;
    reissue_idx         = '0;
    reissue_addr        = '0;
    reissue_op          = AGU_LD;
    reissue_color       = '0;
    reissue_dst_tag     = '0;
    reissue_age         = '0;
    fw_match       = 1'b0;
    fw_full        = 1'b0;
    fw_data        = '0;
    fw_idx         = '0;
    lsu_resp_ready = 1'b1;
  endtask

  task automatic do_reset();
    idle();
    reset = 1'b1;
    tick();
    reset = 1'b0;
  endtask

  // Drives an AGU load response (does not tick).
  task automatic set_agu(xlen_t a, exec_op_t op, tag_t tag, age_t age, int idx, logic exc);
    fu_resp_t r;
    r           = '0;
    r.result    = a;
    r.dst_tag   = tag;
    r.wr_en     = 1'b1;
    r.age       = age;
    r.exception = exc;
    r.cause     = exc_cause_t'(exc ? CAUSE_LOAD_MISALIGNED : CAUSE_NONE);
    agu_valid   = 1'b1;
    agu_resp    = r;
    agu_op      = op;
    agu_lsq_idx = lsq_idx_t'(idx);
    agu_color   = sb_ptr_t'(idx + 1);
  endtask

  task automatic set_rq(xlen_t a, exec_op_t op, tag_t tag, age_t age, int idx);
    reissue_valid   = 1'b1;
    reissue_addr    = a;
    reissue_op      = op;
    reissue_dst_tag = tag;
    reissue_age     = age;
    reissue_idx     = lsq_idx_t'(idx);
    reissue_color   = sb_ptr_t'(idx + 2);
  endtask

  // Holds the AGU load until it is accepted; checks the ex_* report of the
  // accept cycle. Leaves the testbench right after the accepting edge.
  task automatic agu_load(xlen_t a, exec_op_t op, tag_t tag, age_t age, int idx);
    logic done;
    set_agu(a, op, tag, age, idx, 1'b0);
    done = 1'b0;
    for (int t = 0; t < 100 && !done; t++) begin
      settle();
      chk(fw_addr === a && fw_op === op && fw_color === agu_color, "the search uses the AGU load");
      if (agu_ready) begin
        chk(ex_valid === 1'b1, "ex_valid in the accept cycle");
        chk(ex_addr === a && ex_op === op && ex_dst_tag === tag && ex_age === age &&
            ex_idx === lsq_idx_t'(idx) && ex_color === agu_color, "ex_* carry the load");
        chk(ex_fw_match === fw_match && ex_fw_full === fw_full && ex_fw_idx === fw_idx,
            "ex_fw_* carry the search answer");
        done = 1'b1;
      end else begin
        chk(ex_valid === 1'b0, "no ex_valid before the accept");
      end
      tick();
    end
    chk(done, "the AGU load is accepted");
    agu_valid = 1'b0;
  endtask

  // Waits for a response and checks it.
  task automatic expect_resp(xlen_t data, tag_t tag, age_t age);
    logic got;
    got = 1'b0;
    for (int t = 0; t < 100 && !got; t++) begin
      settle();
      if (lsu_resp_valid && lsu_resp_ready) begin
        chk(lsu_resp.result === data,
            $sformatf("lsu_resp.result %h, expected %h", lsu_resp.result, data));
        chk(lsu_resp.dst_tag === tag && lsu_resp.age === age, "dst_tag and age of the load");
        chk(lsu_resp.wr_en === 1'b1 && lsu_resp.exception === 1'b0, "wr_en = 1, no exception");
        got = 1'b1;
      end
      tick();
    end
    chk(got, "the response arrives");
  endtask

  task automatic expect_no_resp(int cycles, string what);
    for (int t = 0; t < cycles; t++) begin
      settle();
      chk(lsu_resp_valid === 1'b0, what);
      tick();
    end
  endtask

  // ---------------------------------------------------------------------------
  // Cases
  // ---------------------------------------------------------------------------
  // Icarus 12.0 takes no assignment pattern on an unpacked array, not even in
  // a declaration: both tables are filled element by element below.
  exec_op_t ops [7];
  int       sizes [7];
  int       n_cycles;
  logic     got;

  initial begin
    checks = 0;

    ops[0] = AGU_LB;  ops[1] = AGU_LBU; ops[2] = AGU_LH; ops[3] = AGU_LHU;
    ops[4] = AGU_LW;  ops[5] = AGU_LWU; ops[6] = AGU_LD;
    sizes[0] = 1; sizes[1] = 1; sizes[2] = 2; sizes[3] = 2;
    sizes[4] = 4; sizes[5] = 4; sizes[6] = 8;

    // P1: after reset nothing moves.
    cur = "P1 reset";
    do_reset();
    settle();
    chk(lsu_resp_valid === 1'b0, "no response");
    chk(rd_valid === 1'b0,       "no read");
    chk(ex_valid === 1'b0,       "no execution");
    chk(reissue_ready === 1'b0,       "no reissue taken");

    // P2: every load size and sign, in every aligned position.
    cur = "P2 sizes and signs";
    preload(64'h100, 64'h8877_6655_F433_2281);
    preload(64'h108, 64'h7F00_80FF_0102_8000);
    for (int w = 0; w < 2; w++)
      for (int k = 0; k < 7; k++)
        for (int off = 0; off < 8; off += sizes[k]) begin
          xlen_t a, word;
          a    = 64'h100 + 64'(8 * w + off);
          word = (w == 0) ? 64'h8877_6655_F433_2281 : 64'h7F00_80FF_0102_8000;
          agu_load(a, ops[k], tag_t'(5 + k), age_t'(10 + off), off);
          expect_resp(expect_load(ops[k], a, word), tag_t'(5 + k), age_t'(10 + off));
        end

    // P3: forwarding. The store buffer covers the load: no memory read, the
    // data comes from fw_data (already in the lanes of the doubleword).
    cur = "P3 forwarding";
    do_reset();
    preload(64'h200, 64'h1111_1111_1111_1111);
    fw_match = 1'b1;
    fw_full  = 1'b1;
    fw_data  = 64'hDEAD_BEEF_CAFE_F00D;
    fw_idx   = sb_ptr_t'(3);
    set_agu(64'h204, AGU_LW, tag_t'(9), age_t'(20), 1, 1'b0);
    settle();
    chk(rd_valid === 1'b0, "a covered load does not read the memory");
    agu_load(64'h204, AGU_LW, tag_t'(9), age_t'(20), 1);
    fw_match = 1'b0;
    fw_full  = 1'b0;
    expect_resp(expect_load(AGU_LW, 64'h204, 64'hDEAD_BEEF_CAFE_F00D), tag_t'(9), age_t'(20));

    // P4: partial cover. Accepted at once, reported to the load buffer as
    // waiting, no read and no response.
    cur = "P4 partial cover";
    do_reset();
    fw_match = 1'b1;
    fw_full  = 1'b0;
    fw_idx   = sb_ptr_t'(5);
    set_agu(64'h300, AGU_LD, tag_t'(11), age_t'(30), 2, 1'b0);
    settle();
    chk(agu_ready === 1'b1,    "accepted in the first cycle");
    chk(rd_valid === 1'b0,     "no read");
    chk(ex_valid === 1'b1 && ex_fw_match === 1'b1 && ex_fw_full === 1'b0 &&
        ex_fw_idx === sb_ptr_t'(5), "the load buffer sees the partial cover");
    tick();
    agu_valid = 1'b0;
    fw_match  = 1'b0;
    expect_no_resp(8, "a waiting load gives no response");

    // P5: a reissued load and an AGU load in the same cycle: the older goes
    // first, the other gets ready = 0 and goes after.
    cur = "P5 reissue against AGU";
    do_reset();
    preload(64'h400, 64'h4444_4444_4444_4444);
    preload(64'h408, 64'h5555_5555_5555_5555);
    // reissue older (age 40 < 41)
    set_rq(64'h400, AGU_LD, tag_t'(12), age_t'(40), 3);
    set_agu(64'h408, AGU_LD, tag_t'(13), age_t'(41), 4, 1'b0);
    got = 1'b0;
    for (int t = 0; t < 100 && !got; t++) begin
      settle();
      chk(agu_ready === 1'b0, "the younger AGU load waits");
      chk(fw_addr === 64'h400, "the search uses the reissued load");
      if (reissue_ready) begin
        chk(ex_valid === 1'b1 && ex_idx === lsq_idx_t'(3) && ex_color === sb_ptr_t'(5),
            "ex_* carry the reissued load");
        got = 1'b1;
      end
      tick();
    end
    chk(got, "the reissued load is taken");
    reissue_valid = 1'b0;
    expect_resp(64'h4444_4444_4444_4444, tag_t'(12), age_t'(40));
    agu_load(64'h408, AGU_LD, tag_t'(13), age_t'(41), 4);
    expect_resp(64'h5555_5555_5555_5555, tag_t'(13), age_t'(41));
    // AGU older (age 50 < 51)
    set_rq(64'h400, AGU_LD, tag_t'(14), age_t'(51), 3);
    agu_load(64'h408, AGU_LD, tag_t'(15), age_t'(50), 4);
    expect_resp(64'h5555_5555_5555_5555, tag_t'(15), age_t'(50));
    got = 1'b0;
    for (int t = 0; t < 100 && !got; t++) begin
      settle();
      got = reissue_ready;
      tick();
    end
    chk(got, "the reissued load goes after");
    reissue_valid = 1'b0;
    expect_resp(64'h4444_4444_4444_4444, tag_t'(14), age_t'(51));
    // ages across the wrap of the counter: 2^AGE_W - 1 is older than 1
    set_rq(64'h400, AGU_LD, tag_t'(16), age_t'(1), 3);
    agu_load(64'h408, AGU_LD, tag_t'(17), '1, 4);
    expect_resp(64'h5555_5555_5555_5555, tag_t'(17), '1);
    got = 1'b0;
    for (int t = 0; t < 100 && !got; t++) begin
      settle();
      got = reissue_ready;
      tick();
    end
    reissue_valid = 1'b0;
    expect_resp(64'h4444_4444_4444_4444, tag_t'(16), age_t'(1));

    // P6: an AGU load with an exception is taken and ignored: the exception
    // goes to the ROB through the completion, not through here.
    cur = "P6 exception";
    do_reset();
    set_agu(64'h501, AGU_LD, tag_t'(18), age_t'(60), 5, 1'b1);
    settle();
    chk(agu_ready === 1'b1, "taken at once");
    chk(ex_valid === 1'b0,  "not reported to the load buffer");
    chk(rd_valid === 1'b0,  "no read");
    tick();
    agu_valid = 1'b0;
    expect_no_resp(6, "no response for a load with an exception");

    // P7: the completion holds the response. The data that came from the
    // memory stays in E2, and a new load waits.
    cur = "P7 lsu_resp_ready = 0";
    do_reset();
    preload(64'h600, 64'h6060_6060_6060_6061);
    preload(64'h608, 64'h7070_7070_7070_7071);
    lsu_resp_ready = 1'b0;
    agu_load(64'h600, AGU_LD, tag_t'(19), age_t'(70), 6);
    for (int t = 0; t < LAT + 12; t++) begin
      set_agu(64'h608, AGU_LD, tag_t'(20), age_t'(71), 7, 1'b0);
      // half of the cycles the next load is a covered one: it waits too
      fw_match = t[0];
      fw_full  = t[0];
      settle();
      chk(agu_ready === 1'b0, "E2 busy: the next load waits");
      chk(rd_valid === 1'b0,  "E2 busy: no read");
      tick();
    end
    fw_match = 1'b0;
    fw_full  = 1'b0;
    settle();
    chk(lsu_resp_valid === 1'b1, "the response is offered");
    chk(lsu_resp.result === 64'h6060_6060_6060_6061, "the held data is the memory word");
    lsu_resp_ready = 1'b1;
    expect_resp(64'h6060_6060_6060_6061, tag_t'(19), age_t'(70));
    agu_load(64'h608, AGU_LD, tag_t'(20), age_t'(71), 7);
    expect_resp(64'h7070_7070_7070_7071, tag_t'(20), age_t'(71));

    // P8: with LAT = 1 and the memory always ready, one load per cycle.
    cur = "P8 throughput";
    if (LAT == 1 && STALL_PCT == 0) begin
      do_reset();
      for (int i = 0; i < 8; i++) preload(64'h700 + 64'(8 * i), 64'h0700 + 64'(i));
      n_cycles = 0;
      for (int i = 0; i < 8; i++) begin
        set_agu(64'h700 + 64'(8 * i), AGU_LD, tag_t'(21 + i), age_t'(80 + i), i, 1'b0);
        settle();
        chk(agu_ready === 1'b1, $sformatf("load %0d accepted without a bubble", i));
        if (i > 0) chk(lsu_resp_valid === 1'b1 && lsu_resp.result === 64'h0700 + 64'(i - 1),
                       $sformatf("response of load %0d in the same cycle", i - 1));
        tick();
      end
      agu_valid = 1'b0;
      expect_resp(64'h0707, tag_t'(28), age_t'(87));
    end

    // P9: flush with a read in flight. The response of the cancelled read is
    // dropped; the next load gets its own data.
    cur = "P9 flush with a read in flight";
    do_reset();
    preload(64'h800, 64'hBAD0_BAD0_BAD0_BAD0);
    preload(64'h808, 64'h900D_900D_900D_900D);
    agu_load(64'h800, AGU_LD, tag_t'(30), age_t'(90), 8);
    flush = 1'b1;
    settle();
    chk(lsu_resp_valid === 1'b0, "no response in the flush cycle");
    chk(ex_valid === 1'b0 && rd_valid === 1'b0, "nothing is accepted in the flush cycle");
    tick();
    flush = 1'b0;
    agu_load(64'h808, AGU_LD, tag_t'(31), age_t'(91), 9);
    expect_resp(64'h900D_900D_900D_900D, tag_t'(31), age_t'(91));
    expect_no_resp(LAT + 4, "the cancelled read gives no response");

    // P10: flush with a load waiting in E2 (the completion holds it).
    cur = "P10 flush with a load in E2";
    do_reset();
    lsu_resp_ready = 1'b0;
    agu_load(64'h800, AGU_LD, tag_t'(32), age_t'(92), 8);
    for (int t = 0; t < LAT + 6; t++) tick();
    flush = 1'b1;
    tick();
    flush = 1'b0;
    lsu_resp_ready = 1'b1;
    expect_no_resp(4, "the flushed load gives no response");
    agu_load(64'h808, AGU_LD, tag_t'(33), age_t'(93), 9);
    expect_resp(64'h900D_900D_900D_900D, tag_t'(33), age_t'(93));

    // P11: a reissue alone takes the path like an AGU load.
    cur = "P11 reissue alone";
    do_reset();
    preload(64'h900, 64'hFFFF_FFFF_8000_0001);
    set_rq(64'h904, AGU_LW, tag_t'(34), age_t'(94), 10);
    got = 1'b0;
    for (int t = 0; t < 100 && !got; t++) begin
      settle();
      got = reissue_ready;
      tick();
    end
    chk(got, "the reissue is taken");
    reissue_valid = 1'b0;
    expect_resp(64'hFFFF_FFFF_FFFF_FFFF, tag_t'(34), age_t'(94));

    // P12: two flushes while the answer of a cancelled read is still coming.
    // A new load must not read before that answer arrives: with two answers
    // pending, one drop bit could not tell which to discard.
    cur = "P12 flush twice with a read in flight";
    do_reset();
    preload(64'hA00, 64'hAAAA_0000_0000_0001);
    preload(64'hA08, 64'hBBBB_0000_0000_0002);
    preload(64'hA10, 64'hCCCC_0000_0000_0003);
    agu_load(64'hA00, AGU_LD, tag_t'(35), age_t'(95), 11);
    flush = 1'b1;
    tick();
    flush = 1'b0;
    set_agu(64'hA08, AGU_LD, tag_t'(36), age_t'(96), 12, 1'b0);
    tick();   // B may be accepted here only if A's answer arrives in this cycle
    agu_valid = 1'b0;
    flush = 1'b1;
    tick();
    flush = 1'b0;
    agu_load(64'hA10, AGU_LD, tag_t'(37), age_t'(97), 13);
    expect_resp(64'hCCCC_0000_0000_0003, tag_t'(37), age_t'(97));
    expect_no_resp(LAT + 4, "no answer of a cancelled read leaks out");

    $display("load_pipe_tb (MODE=%0d): %0d checks. PASS", MODE, checks);
    $finish;
  end

  initial begin
    #2000000;
    $fatal(1, "timeout");
  end

endmodule
